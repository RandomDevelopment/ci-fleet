#!/usr/bin/env python3
"""Authenticated, read-only overview of expected controllers and retained reports."""
from __future__ import annotations

import argparse
from contextlib import suppress
from datetime import datetime, timezone
import hmac
from html import escape
from http.client import HTTPConnection, HTTPException
from http.server import BaseHTTPRequestHandler
import json
from pathlib import Path
import socket
from threading import Lock, Timer
import time

from status_receiver import BoundedHTTPServer, CONTROLLER_ID, StatusReceiver, read_secret, unique_object


MAX_INVENTORY_BYTES = 64 * 1024
MAX_READ_BYTES = 8 * 1024 * 1024
RECEIVER_READ_SECONDS = 3
INVENTORY_STATES = {"active", "drained", "disabled"}


def load_inventory(path):
    with path.open("rb") as stream:
        body = stream.read(MAX_INVENTORY_BYTES + 1)
    if len(body) > MAX_INVENTORY_BYTES:
        raise ValueError("inventory exceeds size limit")
    value = json.loads(body, object_pairs_hook=unique_object)
    if (not isinstance(value, dict) or set(value) != {"report_grace_seconds", "controllers"}
            or type(value["report_grace_seconds"]) is not int or value["report_grace_seconds"] < 1
            or not isinstance(value["controllers"], dict)):
        raise ValueError("invalid overview inventory")
    for controller, state in value["controllers"].items():
        if not CONTROLLER_ID.fullmatch(controller) or not isinstance(state, str) or state not in INVENTORY_STATES:
            raise ValueError("invalid overview inventory entry")
    return value["report_grace_seconds"], value["controllers"]


def read_latest(port, token):
    # Use a fixed loopback target and path. HTTPConnection does not follow redirects.
    connection = HTTPConnection("127.0.0.1", port, timeout=1)
    try:
        connection.connect()
        transport = connection.sock

        def interrupt_read():
            with suppress(OSError):
                transport.shutdown(socket.SHUT_RDWR)

        deadline = Timer(RECEIVER_READ_SECONDS, interrupt_read)
        deadline.start()
        try:
            connection.request("GET", "/v1/controllers", headers={"Authorization": f"Bearer {token}"})
            with connection.getresponse() as response:
                if response.status != 200 or response.getheader("Content-Type") != "application/json":
                    raise ValueError("invalid receiver response")
                length = response.length
                if (len(response.headers.get_all("Content-Length", [])) != 1
                        or response.getheader("Transfer-Encoding") is not None
                        or length is None or not 0 < length <= MAX_READ_BYTES):
                    raise ValueError("invalid receiver response length")
                body = response.read()
        finally:
            deadline.cancel()
            deadline.join()
    finally:
        connection.close()

    value = json.loads(body, object_pairs_hook=unique_object)
    if (not isinstance(value, dict) or set(value) != {"schema_version", "controllers"}
            or type(value["schema_version"]) is not int or value["schema_version"] != 1
            or not isinstance(value["controllers"], list)):
        raise ValueError("invalid receiver read schema")
    reports = {}
    for report in value["controllers"]:
        identity = report.get("controller") if isinstance(report, dict) else None
        controller = identity.get("id") if isinstance(identity, dict) else None
        if not isinstance(controller, str) or controller in reports:
            raise ValueError("invalid receiver controller")
        StatusReceiver.validate_report(report, controller)
        reports[controller] = report
    return reports


def timestamp(value):
    try:
        return datetime.fromtimestamp(value, timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
    except (OSError, OverflowError, ValueError):
        return "Unrepresentable timestamp"


def fields(entries):
    return "<dl>" + "".join(f"<div><dt>{escape(label)}</dt><dd>{escape(str(value))}</dd></div>"
                            for label, value in entries) + "</dl>"


def byte_usage(used, total):
    def gibibytes(value):
        whole, hundredths = divmod(value * 100 // 2**30, 100)
        return f"{whole:,}.{hundredths:02d}"

    return f"{gibibytes(used)} of {gibibytes(total)} GiB used"


def report_details(report):
    config = report["configuration"]
    process = report["process"]
    runners = report["runners"]
    metrics = report["metrics"]
    docker = report["docker"]
    error = report["error"]
    status = fields([
        ("Reconciliation", report["reconciliation"]["state"]),
        ("Drift", report["drift"]["state"]),
        ("Process", f'{process["state"]}, {process["restart_count"]} restarts'),
        ("Runners", f'{runners["busy"]} busy / {runners["current"]} current / {runners["maximum"]} max'),
        ("Reported error", f'{error["code"]} ({error["message"]})' if error else "None reported"),
    ])
    resources = [
        ("CPU", f'{metrics["cpu"]["used_percent"]:.1f}% used, {metrics["cpu"]["logical"]} logical'),
        ("Load over 1 / 5 / 15 min", " / ".join(str(metrics["load"][key]) for key in ("one", "five", "fifteen"))),
        ("Memory", byte_usage(metrics["memory"]["total_bytes"] - metrics["memory"]["available_bytes"],
                              metrics["memory"]["total_bytes"])),
        ("Swap", byte_usage(metrics["swap"]["used_bytes"], metrics["swap"]["total_bytes"])),
    ]
    for key, label in (("root", "Root"), ("docker", "Docker")):
        disk = metrics["disk"][key]
        inodes = metrics["inodes"][key]
        resources += [(f"{label} disk", byte_usage(disk["used_bytes"], disk["total_bytes"])),
                      (f"{label} inodes", f'{inodes["used"]:,} of {inodes["total"]:,} used')]
    resources += [("Docker available", "Yes" if docker["healthy"] else "No"),
                  ("OOM recorded", "Yes" if docker["oom"] else "No")]
    if "network" in docker:
        network = docker["network"]
        resources += [("Docker subnets", f'{network["used"]} used / {network["free"]} free / '
                       f'{network["configured"]} configured / {network["legacy"]} legacy')]
    last_success = report["reconciliation"]["last_success_at"]
    details = fields([
        ("Desired commit", config["desired_commit"] or "Unavailable"),
        ("Applied commit", config["applied_commit"] or "Unavailable"),
        ("Controller version", report["controller"]["software_version"]),
        ("Boot time", timestamp(report["controller"]["boot_time"])),
        ("Last successful reconciliation", timestamp(last_success) if last_success is not None else "Unavailable"),
        ("SSH", report["controller"]["ssh"]),
        *(("Timer: " + name, report["timers"][name]) for name in ("reconciliation", "drift", "health", "cleanup")),
    ])
    return (f'<div class="report">{status}<h3>Configuration</h3>{details}'
            f'<h3>Reported resources</h3>{fields(resources)}</div>')


def controller_card(controller, state, report, now, grace, unavailable):
    evidence = ""
    if unavailable:
        freshness = "Report status unknown"
    elif report is None:
        freshness = "No retained report"
        if state == "active":
            freshness += " for active controller"
    else:
        age = now - report["generated_at"]
        if age < 0:
            freshness = "Report timestamp is ahead of the overview clock"
        elif age >= grace:
            freshness = "Missed report grace period" if state == "active" else "Report older than grace period"
        else:
            freshness = "Recent report"
        age_text = f"{age:,} seconds ago" if age >= 0 else f"{-age:,} seconds ahead"
        evidence = (f'<p class="timestamp">Generated {timestamp(report["generated_at"])} ({age_text})</p>'
                    f'{report_details(report)}')
    return (f'<article><div class="card-head"><h2>{escape(controller)}</h2>'
            f'<span class="inventory">{state.title()}</span></div>'
            f'<p class="freshness">{freshness}</p>{evidence}</article>')


def overview_page(inventory, grace, reports, now, notice, details=""):
    unavailable = reports is None
    notice = f'<p class="notice">{escape(notice)}</p>' if notice else ""
    details = f'<p class="details">{escape(details)}</p>' if details else ""
    reports = reports or {}
    unmatched = len(reports.keys() - inventory.keys())
    if unmatched:
        notice += f'<p class="notice">Reports outside reviewed inventory: {unmatched}</p>'
    cards = "".join(controller_card(controller, state, reports.get(controller), now, grace, unavailable)
                    for controller, state in sorted(inventory.items()))
    return f"""<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Fleet overview</title>
<style>
  :root {{color-scheme: light; font: 100%/1.5 system-ui,sans-serif; color: #172132; background: #f3f5f8}}
  body {{max-width: 88rem; margin: auto; padding: clamp(1rem, 3vw, 3rem)}}
  header {{display: flex; flex-wrap: wrap; align-items: start; justify-content: space-between; gap: 1rem}}
  h1 {{font-size: clamp(2rem, 4vw, 3rem); line-height: 1.1; margin: 0}}
  header p, .timestamp {{margin: .35rem 0; color: #46556b}}
  .heading, .card-head {{display: flex; flex-wrap: wrap; align-items: center}}
  .heading {{gap: .6rem 1rem}}
  @media (max-width: 52rem) {{.heading {{align-items: start; flex-direction: column}}}}
  .notice {{margin: 0; padding: .3rem .8rem; border-radius: 1rem; background: #e1e8f1; color: #29425e;
            font-size: .875rem; font-weight: 600; line-height: 1.45; text-wrap: balance}}
  .details {{margin-top: .55rem; color: inherit; text-wrap: pretty}}
  a {{color: #1f426d; background: white; padding: .45rem .9rem; border: 1px solid #acb9ca;
      border-radius: .35rem; font-weight: 600}}
  .context {{margin: 1rem 0; max-width: 70ch}}
  header:has(.notice) + .context {{color: #46556b}}
  .grid {{display: grid; grid-template-columns: repeat(auto-fit,minmax(min(100%, 29rem),1fr));
          align-items: start; gap: 1rem}}
  article {{background: white; border-radius: .85rem; overflow-wrap: anywhere}}
  .card-head {{gap: .5rem .75rem; padding: 1.1rem 1.2rem .25rem}}
  h2 {{font-size: 1.2rem; margin: 0}}
  h3 {{font-size: 1rem; margin: 1rem 0 .3rem}}
  .inventory {{background: #e8edf4; color: #394e69; border-radius: 1rem; padding: .16rem .6rem;
               font-size: .8rem; font-weight: 600}}
  .freshness {{font-weight: 600; color: #46556b; margin: 0 1.2rem 1rem}}
  .timestamp {{font-size: .9rem; margin: 0 1.2rem .7rem}}
  .report {{padding: .35rem 1.2rem 1rem; border-top: 1px solid #d8dfe8}}
  dl {{margin: 0; font-size: .9rem}}
  dl div {{display: grid; grid-template-columns: minmax(6rem, 2fr) minmax(0, 3fr);
           gap: .5rem; padding: .28rem 0; border-bottom: 1px solid #edf0f5}}
  dt {{color: #46556b}} dd {{margin: 0}}
</style></head>
<body><main>
<header><div><div class="heading"><h1>Fleet overview</h1>{notice}</div>
{details}<p>Viewed {timestamp(now)} · Grace period {grace:,} seconds</p></div>
<a href="/">Refresh overview</a></header>
<p class="context">Inventory lists the reviewed controller state. Reported values describe the time of generation.
A missing report can mean the controller has never reported or its report has expired.</p>
<div class="grid">{cards or "<p>No controllers in reviewed inventory.</p>"}</div>
</main></body></html>""".encode()


def create_server(port, inventory, grace, gateway_token, receiver_port, receiver_token, *, clock=time.time):
    if not gateway_token or not receiver_token or hmac.compare_digest(gateway_token, receiver_token):
        raise ValueError("gateway and receiver tokens must be distinct")
    gateway_auth = f"Bearer {gateway_token}".encode()
    read_slot = Lock()

    class Handler(BaseHTTPRequestHandler):
        def send_body(self, status, body=b"", content_type="text/plain; charset=utf-8"):
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Security-Policy",
                             "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; "
                             "frame-ancestors 'none'; form-action 'none'")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Referrer-Policy", "no-referrer")
            if status == 401:
                self.send_header("WWW-Authenticate", 'Bearer realm="ci-fleet-overview"')
            self.end_headers()
            if self.command != "HEAD":
                with suppress(OSError):
                    self.wfile.write(body)

        def do_GET(self):
            auth = self.headers.get_all("Authorization", [])
            if len(auth) != 1 or not hmac.compare_digest(auth[0].encode(), gateway_auth):
                self.send_body(401, b"Authentication required.\n")
                return
            if self.path != "/":
                self.send_body(404, b"Not found.\n")
                return
            reports = None
            notice = details = ""
            if read_slot.acquire(blocking=False):
                try:
                    reports = read_latest(receiver_port, receiver_token)
                except (OSError, HTTPException, ValueError, RecursionError, OverflowError):
                    notice = "The status receiver is unavailable"
                    details = "Only reviewed inventory is shown."
                finally:
                    read_slot.release()
            else:
                notice = "The overview is busy"
                details = "Only reviewed inventory is shown. Reload to try again."
            page = overview_page(inventory, grace, reports, int(clock()), notice, details)
            self.send_body(503 if reports is None else 200, page,
                           "text/html; charset=utf-8")

        do_HEAD = do_GET

        def log_message(self, format, *args):
            pass

    return BoundedHTTPServer(("127.0.0.1", port), Handler, max_requests=8, request_timeout=10)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--inventory", required=True, type=Path)
    parser.add_argument("--gateway-token-file", required=True, type=Path)
    parser.add_argument("--receiver-token-file", required=True, type=Path)
    parser.add_argument("--port", type=int, default=8081)
    parser.add_argument("--receiver-port", type=int, default=8080)
    args = parser.parse_args()
    if not all(1 <= port <= 65535 for port in (args.port, args.receiver_port)) or args.port == args.receiver_port:
        parser.error("use distinct loopback ports between 1 and 65535")
    try:
        grace, inventory = load_inventory(args.inventory)
        gateway = read_secret(args.gateway_token_file, textual=True).decode()
        reader = read_secret(args.receiver_token_file, textual=True).decode()
        server = create_server(args.port, inventory, grace, gateway, args.receiver_port, reader)
    except (ValueError, OSError, RecursionError):
        parser.error("check the reviewed inventory, service-owned token files, and loopback ports")
    with server:
        server.serve_forever()


if __name__ == "__main__":
    main()
