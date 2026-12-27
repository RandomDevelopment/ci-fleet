#!/usr/bin/env python3
"""Serve the existing worker views through a systemd-activated socket."""

from pathlib import Path
import sys

from endpoint_snapshot import SnapshotReader
from endpoint_ui import WorkerObserver
from observer_http import serve_activated


def main(controller, *, base=Path("/var/lib/ci-fleet-observer"), group="ci-fleet-observer", port=80):
    def make_observer(gid, bearer):
        reader = SnapshotReader(base, observer_gid=gid, controller=controller, backend_bearer=bearer)
        return WorkerObserver(reader)

    return serve_activated("worker", group, make_observer, port=port)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1] if len(sys.argv) == 2 else ""))
