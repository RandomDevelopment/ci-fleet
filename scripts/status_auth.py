#!/usr/bin/env python3
from __future__ import annotations

import hashlib
import hmac
import os
from contextlib import contextmanager
from pathlib import Path
import stat
from typing import BinaryIO, Iterator, Mapping

AUTH_SCHEME = "CI-Fleet-HMAC-SHA256"


@contextmanager
def open_status_file(path: Path, owner: int) -> Iterator[BinaryIO]:
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != owner or stat.S_IMODE(info.st_mode) != 0o600:
            raise ValueError("status credentials require a regular file owned by the service user with mode 0600")
        yield stream


def read_status_key(path: Path, owner: int) -> bytes:
    with open_status_file(path, owner) as stream:
        size = os.fstat(stream.fileno()).st_size
        if not 32 <= size <= 128:
            raise ValueError("status key must contain 32-128 bytes")
        key = stream.read(129)
    if len(key) != size:
        raise ValueError("status key size changed while reading")
    return key


def canonical_request(controller: str, timestamp: int, nonce: str, body: bytes) -> bytes:
    digest = hashlib.sha256(body).hexdigest()
    return f"POST\n/v1/status\n{controller}\n{timestamp}\n{nonce}\n{digest}".encode()


def sign_headers(controller: str, body: bytes, key: bytes, *, timestamp: int, nonce: str) -> dict[str, str]:
    signature = hmac.new(key, canonical_request(controller, timestamp, nonce, body), hashlib.sha256).hexdigest()
    return {
        "Authorization": f"{AUTH_SCHEME} {signature}",
        "Content-Type": "application/json",
        "X-CI-Fleet-Controller": controller,
        "X-CI-Fleet-Timestamp": str(timestamp),
        "X-CI-Fleet-Nonce": nonce,
    }


def verify_headers(headers: Mapping[str, str], body: bytes, key: bytes) -> tuple[str, int, str]:
    values = {name.lower(): value for name, value in headers.items()}
    controller = values.get("x-ci-fleet-controller", "")
    nonce = values.get("x-ci-fleet-nonce", "")
    try:
        timestamp = int(values.get("x-ci-fleet-timestamp", ""))
    except ValueError as error:
        raise ValueError("invalid authentication timestamp") from error
    authorization = values.get("authorization", "")
    prefix = f"{AUTH_SCHEME} "
    if not authorization.startswith(prefix):
        raise ValueError("missing authentication signature")
    expected = hmac.new(key, canonical_request(controller, timestamp, nonce, body), hashlib.sha256).hexdigest()
    if not hmac.compare_digest(authorization[len(prefix):], expected):
        raise ValueError("invalid authentication signature")
    return controller, timestamp, nonce
