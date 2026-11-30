#!/usr/bin/env python3
"""Serve the existing worker views through a systemd-activated socket."""

import grp
import os
from pathlib import Path
import socket
import sys

from endpoint_snapshot import SnapshotReader
from endpoint_ui import WorkerObserver
from observer_http import ObserverServer


def main(controller, *, base=Path("/var/lib/ci-fleet-observer"), group="ci-fleet-observer", port=80):
    try:
        if (os.geteuid() == 0 or os.environ.pop("LISTEN_PID", "") != str(os.getpid())
                or os.environ.pop("LISTEN_FDS", "") != "1"):
            raise ValueError
        credential = Path(os.environ["CREDENTIALS_DIRECTORY"]) / "backend-bearer"
        with credential.open("rb") as stream:
            bearer = stream.read(44).decode("ascii")
        reader = SnapshotReader(
            base, observer_gid=grp.getgrnam(group).gr_gid, controller=controller, backend_bearer=bearer,
        )
        with socket.socket(fileno=3) as listener:
            if listener.getsockname() != ("127.0.0.1", port):
                raise ValueError
            with ObserverServer(listener, WorkerObserver(reader)) as server:
                server.serve_forever()
    except (OSError, ValueError, KeyError):
        print("worker_observer_unavailable", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1] if len(sys.argv) == 2 else ""))
