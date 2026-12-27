"""Bounded HTTP transport for authenticated, loopback-only observation views."""

import grp
import hmac
from http import HTTPStatus
import os
from pathlib import Path
import re
import socket
from socketserver import BaseServer, ThreadingTCPServer
import sys
from threading import BoundedSemaphore
import time

from endpoint_snapshot_store import encode_json, read_endpoint


MAX_HEADERS = 16 * 1024
MAX_RESPONSE = 1024 * 1024
HEADER_SECONDS = 5
IO_SECONDS = 30
MAX_CONNECTIONS = 16
MAX_HANDLERS = 4
TOKEN = re.compile(rb"[!#$%&'*+.^_`|~0-9A-Za-z-]+")
JSON = "application/json"
HTML = "text/html; charset=utf-8"
NO_STORE = (
    b"Cache-Control: no-store\r\n"
    b"Connection: close\r\n"
    b"Content-Security-Policy: default-src 'none'; style-src 'self'; script-src 'self'; "
    b"connect-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'\r\n"
    b"X-Content-Type-Options: nosniff\r\n"
    b"Referrer-Policy: no-referrer\r\n"
)


class RequestError(ValueError):
    def __init__(self, status, code):
        super().__init__(code)
        self.status, self.code = status, code


def receive_headers(connection, deadline):
    raw = bytearray()
    while not raw.endswith(b"\r\n\r\n"):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError
        if len(raw) == MAX_HEADERS:
            raise RequestError(431, "headers_too_large")
        connection.settimeout(remaining)
        chunk = connection.recv(min(4096, MAX_HEADERS - len(raw)))
        if not chunk:
            raise EOFError
        raw.extend(chunk)
        if b"\r\n\r\n" in raw and not raw.endswith(b"\r\n\r\n"):
            raise RequestError(400, "invalid_request")
    return parse_headers(raw[:-4])


def parse_headers(raw):
    request, *lines = raw.split(b"\r\n")
    match = re.fullmatch(rb"([^ ]+) (/[^ ]*) HTTP/1\.[01]", request)
    if not match or not TOKEN.fullmatch(match[1]) or not re.fullmatch(rb"[!-~]+", match[2]):
        raise RequestError(400, "invalid_request")
    headers = {}
    for line in lines:
        name, colon, value = line.partition(b":")
        if not colon or not TOKEN.fullmatch(name) or not re.fullmatch(rb"[\t -~]*", value):
            raise RequestError(400, "invalid_request")
        name = name.decode("ascii").lower()
        if name in headers:
            raise RequestError(400, "invalid_request")
        headers[name] = value.decode("ascii").strip(" \t")
    if (request.endswith(b"HTTP/1.1") and not headers.get("host")
            or {"transfer-encoding", "expect"} & headers.keys()
            or headers.get("content-length", "0") != "0"):
        raise RequestError(400, "invalid_request")
    return match[1].decode("ascii"), match[2].decode("ascii"), headers


class ObserverServer(ThreadingTCPServer):
    """Owns an already listening IPv4 loopback socket and never binds a port."""

    def __init__(self, listener: socket.socket, observer):
        if (listener.family != socket.AF_INET or listener.getsockname()[0] != "127.0.0.1"
                or not listener.getsockopt(socket.SOL_SOCKET, socket.SO_ACCEPTCONN)):
            raise ValueError("invalid_listener")
        BaseServer.__init__(self, listener.getsockname(), None)
        self.socket = listener
        self.observer = observer
        self.connections = BoundedSemaphore(MAX_CONNECTIONS)
        self.handlers = BoundedSemaphore(MAX_HANDLERS)

    def process_request(self, request, address):
        if not self.connections.acquire(blocking=False):
            self.close_request(request)
            return
        try:
            super().process_request(request, time.monotonic() + HEADER_SECONDS)
        except BaseException:
            self.connections.release()
            raise

    def process_request_thread(self, request, deadline):
        head = False
        try:
            try:
                method, target, headers = receive_headers(request, deadline)
            except RequestError as error:
                send_failure(request, error)
                return
            head = method == "HEAD"
            if not self.observer._authenticated(headers):
                send_failure(request, RequestError(401, "authentication_failed"), head=head)
                return
            if not self.handlers.acquire(blocking=False):
                send_failure(request, RequestError(503, "observer_busy"), head=head)
                return
            try:
                try:
                    status, content_type, body = self.observer._response(method, target, headers)
                    if len(body) > MAX_RESPONSE:
                        raise RequestError(503, "response_too_large")
                    send_response(request, status, content_type, body, head=head)
                except RequestError as error:
                    send_failure(request, error, head=head)
            finally:
                self.handlers.release()
        except (OSError, EOFError):
            pass
        except Exception:
            try:
                send_failure(request, RequestError(503, "observer_unavailable"), head=head)
            except OSError:
                pass
        finally:
            self.shutdown_request(request)
            self.connections.release()


def send_failure(connection, error, *, head=False):
    send_response(connection, error.status, JSON, encode_json({"error": error.code}), head=head)


def send_response(connection, status, content_type, body, *, head):
    extra = {401: b'WWW-Authenticate: Bearer realm="ci-fleet-observer"\r\n',
             405: b"Allow: GET, HEAD\r\n"}.get(status, b"")
    headers = (f"HTTP/1.1 {status} {HTTPStatus(status).phrase}\r\nContent-Type: {content_type}\r\n"
               f"Content-Length: {len(body)}\r\n").encode("ascii") + NO_STORE + extra + b"\r\n"
    connection.settimeout(IO_SECONDS)
    connection.sendall(headers if head else headers + body)


class SnapshotObserver:
    def __init__(self, base, gid, bearer):
        self.base, self.gid = base, gid
        self.bearer = "Bearer " + bearer
        self.styles = Path(__file__).with_name("tester_observer.css").read_bytes()

    def _authenticated(self, headers):
        return hmac.compare_digest(headers.get("authorization", ""), self.bearer)

    def _response(self, method, target, headers):
        if method not in {"GET", "HEAD"}:
            raise RequestError(405, "method_not_allowed")
        if target == self.css_path:
            return 200, "text/css; charset=utf-8", self.styles
        if target not in {"/", self.api_path}:
            raise RequestError(404, "not_found")
        try:
            snapshot = read_endpoint(self.base, self.gid)
            snapshot = self.current_snapshot(snapshot)
        except (OSError, TypeError, ValueError):
            if target == self.api_path:
                raise RequestError(503, "observation_unavailable") from None
            snapshot = None
        if target == "/":
            return 200, HTML, self.page(snapshot)
        return 200, JSON, encode_json(snapshot)


def serve_activated(role, group, make_observer, *, port=80):
    try:
        if (os.geteuid() == 0 or os.environ.pop("LISTEN_PID", "") != str(os.getpid())
                or os.environ.pop("LISTEN_FDS", "") != "1"):
            raise ValueError
        credential = Path(os.environ["CREDENTIALS_DIRECTORY"]) / "backend-bearer"
        with credential.open("rb") as stream:
            bearer = stream.read(44).decode("ascii")
        observer = make_observer(grp.getgrnam(group).gr_gid, bearer)
        with socket.socket(fileno=3) as listener:
            if listener.getsockname() != ("127.0.0.1", port):
                raise ValueError
            with ObserverServer(listener, observer) as server:
                server.serve_forever()
    except (OSError, ValueError, KeyError):
        print(f"{role}_observer_unavailable", file=sys.stderr)
        return 1
    return 0
