#!/usr/bin/env python3
"""Read-only worker HTTP application for an already prepared loopback listener."""

from __future__ import annotations

from hashlib import sha256
import hmac
from pathlib import Path
import re
import secrets
from threading import Lock
import time
from urllib.parse import parse_qsl

from endpoint_diagnostics import diagnostic_export
from endpoint_jobs import RESULTS, record_key
from endpoint_snapshot import SnapshotError, SnapshotReader
from endpoint_snapshot_store import StoreError, encode_json
import endpoint_views as views
from observer_http import HTML, JSON, MAX_RESPONSE, RequestError

PAGE_SIZE = 50
CURSOR = re.compile(r"([0-9a-f]{64})\.([0-9a-f]{64})")
ASSET_DIR = Path(__file__).with_name("endpoint_ui_assets")
ASSETS = {"/worker.css": ("text/css; charset=utf-8", "worker.css"),
          "/worker.js": ("text/javascript; charset=utf-8", "worker.js")}
API = {"/api/v1/endpoint", "/api/v1/jobs", "/api/v1/capacity", "/api/v1/diagnostics"}
JOB_STATES = ("running", "completed", "unknown")


def job_query(query):
    if len(query) > 1024 or re.search(r"%(?![0-9a-fA-F]{2})", query):
        raise RequestError(400, "invalid_filters")
    try:
        pairs = parse_qsl(query, keep_blank_values=True, strict_parsing=True, errors="strict", max_num_fields=4)
    except ValueError:
        raise RequestError(400, "invalid_filters") from None
    params = dict(pairs)
    repo, state, result, cursor = (params.get(field, "") for field in ("repository", "state", "result", "cursor"))
    if (len(params) != len(pairs) or set(params) - {"repository", "state", "result", "cursor"}
            or not re.fullmatch(r"[A-Za-z0-9_./-]{0,140}", repo)
            or state and state not in JOB_STATES or result and result not in RESULTS):
        raise RequestError(400, "invalid_filters")
    if cursor and not CURSOR.fullmatch(cursor):
        raise RequestError(400, "invalid_cursor")
    return {key: value for key, value in (("repository", repo), ("state", state), ("result", result)) if value}, cursor


def row_anchor(row):
    kind, value = record_key(row)
    return sha256((kind + "\x00" + value).encode()).hexdigest()


def jobs_page(history, filters, cursor, cursor_key):
    generation = history["generation"]
    context = encode_json({"generation": generation, "export": history["export_fingerprint"], "filters": filters})

    def sign(anchor):
        return hmac.digest(cursor_key, context + anchor.encode("ascii"), "sha256").hex()

    rows = history["records"]
    repo, state, result = (filters.get(field, "") for field in ("repository", "state", "result"))
    matching = [row for row in rows
                if (not repo or repo.lower() in views.repository(row).lower())
                and (not state or state == row["state"]) and (not result or result == row.get("result"))]
    start = 0
    if cursor:
        anchor, signature = cursor.split(".")
        if not hmac.compare_digest(sign(anchor), signature):
            raise RequestError(409, "cursor_expired")
        for start, row in enumerate(matching, 1):
            if row_anchor(row) == anchor:
                break
        else:
            raise RequestError(409, "cursor_expired")
    page = matching[start:start + PAGE_SIZE]
    next_cursor = None
    if start + len(page) < len(matching):
        anchor = row_anchor(page[-1])
        next_cursor = anchor + "." + sign(anchor)
    return {key: value for key, value in history.items() if key not in {"records", "export_fingerprint"}} | {
        "read_schema_version": 1, "records": page, "matching": len(matching), "offset": start,
        "next_cursor": next_cursor,
    }


class WorkerObserver:
    def __init__(self, reader: SnapshotReader):
        self.reader = reader
        self._cursor_key = secrets.token_bytes(32)
        # The file reader keeps one validated job generation.
        self._read_lock = Lock()
        self.assets = {}
        for route, (content_type, name) in ASSETS.items():
            with (ASSET_DIR / name).open("rb") as asset:
                body = asset.read(MAX_RESPONSE + 1)
            if len(body) > MAX_RESPONSE:
                raise ValueError("asset_too_large")
            self.assets[route] = (content_type, body)

    def _authenticated(self, headers):
        try:
            self.reader.authenticate(headers)
        except SnapshotError:
            return False
        return True

    def _response(self, method, target, headers):
        if method not in {"GET", "HEAD"}:
            raise RequestError(405, "method_not_allowed")
        path, _, query = target.partition("?")
        if path not in views.PAGES and path not in API and path not in self.assets:
            raise RequestError(404, "not_found")
        is_jobs = path in {"/jobs", "/api/v1/jobs"}
        if query and not is_jobs:
            raise RequestError(400, "invalid_request")
        if path in self.assets:
            content_type, body = self.assets[path]
            return 200, content_type, body

        filters, cursor = job_query(query) if is_jobs else ({}, "")
        with self._read_lock:
            now = int(time.time())
            return self._read(path, headers, now, filters, cursor)

    def _read(self, path, headers, now, filters, cursor):
        is_jobs = path in {"/jobs", "/api/v1/jobs"}
        try:
            if path == "/":
                endpoint, history = self.reader.read_overview(headers, now=now)
                return 200, HTML, views.page(path, endpoint, now, filters, history=history)
            if is_jobs:
                history = self.reader.read_job_history(headers, now=now)
                evidence = jobs_page(history, filters, cursor, self._cursor_key)
            else:
                evidence = self.reader.read(headers, now=now)
        except (StoreError, SnapshotError) as error:
            if path in API:
                raise RequestError(503, "observation_unavailable") from None
            return 200, HTML, views.page(path, None, now, filters, unavailable=error.code)
        except RequestError as error:
            if path != "/jobs" or error.code != "cursor_expired":
                raise
            return 409, HTML, views.page(path, None, now, filters, unavailable=error.code)

        if path == "/api/v1/capacity":
            evidence = {"read_schema_version": 1, "schema_version": evidence["schema_version"],
                        "controller": evidence["controller"], "clock_state": evidence["clock_state"],
                        "published_at": evidence["published_at"], "publisher_freshness": evidence["publisher_freshness"],
                        "capacity": evidence["sources"]["capacity"]}
        if path == "/api/v1/diagnostics":
            evidence = diagnostic_export(evidence, now)
        if path == "/api/v1/endpoint":
            evidence = {"read_schema_version": 1, **evidence}
        if path in API:
            return 200, JSON, encode_json(evidence)
        return 200, HTML, views.page(path, evidence, now, filters)
