#!/usr/bin/env python3
"""Manage the optional observer while the worker installer holds its locks."""

import argparse
from contextlib import closing, contextmanager
import fcntl
import grp
import os
from pathlib import Path
import re
import socket
import stat
import subprocess
import sys

from endpoint_jobs import PRIVATE_NAMES
from endpoint_snapshot import BEARER, CONTROLLER_ID
from endpoint_snapshot_sources import _rendered_env
import endpoint_snapshot_store as store


GROUP = "ci-fleet-observer"
SOCKET = f"{GROUP}.socket"
WEB = f"{GROUP}.service"
TIMER = f"{GROUP}-publish.timer"
PUBLISHER = f"{GROUP}-publish.service"
UNITS = (WEB, PUBLISHER, SOCKET, TIMER)
BOOT_TARGETS = {SOCKET: "sockets.target", TIMER: "timers.target"}
ENABLED_UNITS = tuple(BOOT_TARGETS)
PENDING = ".pending"


def require(condition, code):
    if not condition:
        raise ValueError(code)


def systemctl(*args, required=True):
    result = subprocess.run(["systemctl", *args], capture_output=True, text=True, timeout=35)
    require(not required or result.returncode == 0, "systemd_operation_failed")
    return result.stdout.strip() if result.returncode == 0 else None


def access_file(path):
    return store.read_bytes(path, gid=0, directory_mode=0o700, max_bytes=4096)


def check_access(directory):
    access = store.decode_json(access_file(directory / "access.json"))
    require(access == {
        "backend_credential_file": "/etc/ci-fleet/observer/backend-bearer",
        "gateway_evidence_file": "/etc/ci-fleet/observer/gateway.json",
    }, "invalid_observer_access_policy")
    gateway = store.decode_json(access_file(directory / "gateway.json"))
    require(gateway == {
        "operator_access": "authenticated-authorized-https",
        "upstream": "loopback-backend-bearer",
        "client_authentication_headers": "stripped",
    }, "invalid_observer_gateway_evidence")
    require(BEARER.fullmatch(access_file(directory / "backend-bearer").decode("ascii")),
            "invalid_observer_credential")


def trusted_directory(path, mode, gid, *, create=False):
    parent = store._open_directory(path.parent)
    try:
        if create:
            try:
                os.mkdir(path.name, 0o700, dir_fd=parent)
            except FileExistsError:
                pass
        with closing_directory(path) as descriptor:
            info = os.fstat(descriptor)
            store._no_acl(descriptor, "unsafe_observer_directory")
            if (create and info.st_uid == 0 and info.st_gid in {0, gid}
                    and stat.S_IMODE(info.st_mode) == 0o700 and (info.st_gid != gid or mode != 0o700)
                    and not os.listdir(descriptor)):
                os.fchown(descriptor, 0, gid)
                os.fchmod(descriptor, mode)
                info = os.fstat(descriptor)
            require(info.st_uid == 0 and info.st_gid == gid and stat.S_IMODE(info.st_mode) == mode,
                    "unsafe_observer_directory")
    finally:
        os.close(parent)


@contextmanager
def closing_directory(path):
    descriptor = store._open_directory(path)
    try:
        yield descriptor
    finally:
        os.close(descriptor)


class Installation:
    def __init__(self, root):
        self.root = root
        self.base = root / "var/lib/ci-fleet-observer"
        self.access = root / "etc/ci-fleet/observer"
        self.systemd = root / "etc/systemd/system"
        self.rendered = root / "etc/ci-fleet/observer-units"

    def unit_ownership(self, unit):
        link = self.systemd / unit
        if os.path.lexists(link):
            require(store.read_selection(link) == str(self.rendered / unit), "observer_unit_conflict")
            return True
        return False

    def boot_path(self, unit):
        return self.systemd / (BOOT_TARGETS[unit] + ".wants") / unit

    def boot_link(self, unit):
        if unit not in BOOT_TARGETS:
            return None
        link = self.boot_path(unit)
        if os.path.lexists(link):
            require(store.read_selection(link) in {str(self.rendered / unit), str(self.systemd / unit)},
                    "observer_boot_link_conflict")
            return link
        return None

    def check_units(self, *, removing=False):
        managed = set()
        for unit in UNITS:
            boot_link = self.boot_link(unit)
            owned = self.unit_ownership(unit) or boot_link is not None
            fragment = systemctl("show", "--property=FragmentPath", "--value", unit)
            if fragment:
                expected = {str(self.systemd / unit), str(self.rendered / unit)}
                retiring = False
                if removing and not owned and fragment in expected and os.path.lexists(self.rendered / unit):
                    self.read_unit(unit)
                    retiring = True
                require((owned or retiring) and fragment in expected, "observer_unit_conflict")
                owned = owned or retiring
            require(not systemctl("show", "--property=DropInPaths", "--value", unit), "observer_unit_override")
            if owned:
                managed.add(unit)
        return managed

    def available_port(self):
        if (self.unit_ownership(SOCKET) or self.boot_link(SOCKET) is not None) \
                and systemctl("is-active", "--quiet", SOCKET, required=False) is not None:
            self.check_listener()
            return
        try:
            with closing(socket.socket()) as probe:
                probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                probe.bind(("127.0.0.1", 80 if self.root == Path("/") else 0))
        except OSError:
            raise ValueError("observer_loopback_port_unavailable") from None

    def check_listener(self):
        require(systemctl("show", "--property=Listen", "--value", SOCKET) == "127.0.0.1:80 (Stream)",
                "observer_listener_mismatch")

    def group(self, release=None):
        if self.root == Path("/"):
            try:
                group = grp.getgrnam(GROUP)
            except KeyError:
                if release is None:
                    raise
            else:
                require(not group.gr_mem, "unsafe_observer_group")
                return group.gr_gid
        if release is not None:
            args = ["systemd-sysusers", f"--root={self.root}", "-"]
            subprocess.run(args, check=True, capture_output=True, timeout=15,
                           input=(release / "host/ci-fleet-observer.sysusers.conf").read_bytes())
        group_file = self.root / "etc/group"
        return next(int(fields[2]) for fields in (line.split(":") for line in group_file.read_text().splitlines())
                    if fields[0] == GROUP)

    def storage(self, gid, *, create=False):
        require(gid > 0, "unsafe_observer_group")
        trusted_directory(self.base, 0o750, gid, create=create)
        trusted_directory(self.base / "exports", 0o750, gid, create=create)
        trusted_directory(self.base / "private", 0o700, 0, create=create)
        trusted_directory(self.rendered, 0o700, 0, create=create)

    def prepare(self, release):
        self.check_units()
        check_access(self.access)
        self.available_port()
        self.prepare_storage(release)

    def prepare_storage(self, release):
        self.storage(self.group(release), create=True)

    def authorize(self, release, controller):
        self.release_ref(release, controller)
        policy = _rendered_env(store.read_bytes(self.access.parent / "ci-fleet.env", directory_mode=0o700, gid=0))
        require(policy.get("CI_FLEET_ENDPOINT_UI_ENABLED") == "1" and policy.get("CI_FLEET_INSTANCE") == controller
                and policy.get("CI_FLEET_ENGINE_REF") == release.name, "policy_inactive")
        check_access(self.access)

    def release_ref(self, release, controller):
        release_ref = release.name
        require(re.fullmatch(r"[0-9a-f]{40}", release_ref) and CONTROLLER_ID.fullmatch(controller)
                and release == self.root / "opt/ci-fleet/releases" / release_ref, "invalid_observer_release")
        return release_ref

    def package(self, release, controller):
        release_ref = self.release_ref(release, controller)
        return {
            unit: (release / "host/systemd" / unit).read_text().replace(
                "@RELEASE@", f"/opt/ci-fleet/releases/{release_ref}").replace("@CONTROLLER@", controller)
            for unit in UNITS
        }

    def current_units(self, package):
        return all(self.unit_ownership(unit) and self.read_unit(unit) == contents.encode()
                   for unit, contents in package.items())

    def read_unit(self, unit):
        return store.read_bytes(self.rendered / unit, modes=(0o644,), directory_mode=0o700, gid=0, max_bytes=4096)

    def running(self):
        return all(self.boot_link(unit) is not None
                   and systemctl("is-active", "--quiet", unit, required=False) is not None
                   for unit in ENABLED_UNITS)

    def check(self, package):
        self.check_units()
        check_access(self.access)
        self.storage(self.group())
        require(not os.path.lexists(self.rendered / PENDING) and self.current_units(package) and self.running(),
                "observer_installation_drift")
        self.available_port()

    def enable(self, package):
        self.check_units()
        check_access(self.access)
        self.available_port()
        self.storage(self.group())
        pending = self.rendered / PENDING
        if not self.current_units(package):
            if not os.path.lexists(pending):
                pending.touch(mode=0o600, exist_ok=False)
            for unit, contents in package.items():
                staged = self.rendered / (unit + ".tmp")
                staged.unlink(missing_ok=True)
                with staged.open("x") as stream:
                    stream.write(contents)
                staged.chmod(0o644)
                staged.replace(self.rendered / unit)
                if not self.unit_ownership(unit):
                    (self.systemd / unit).symlink_to(self.rendered / unit)
        if os.path.lexists(pending):
            systemctl("daemon-reload")
            self.check_units()
            self.check_listener()
            systemctl("try-restart", WEB)
        if not self.running():
            self.check_listener()
            systemctl("enable", "--now", *ENABLED_UNITS)
        if systemctl("is-failed", "--quiet", WEB, required=False) is not None:
            systemctl("reset-failed", WEB)
        pending.unlink(missing_ok=True)
        self.check(package)

    def disabled(self):
        paths = (self.base, self.rendered, *(self.systemd / unit for unit in UNITS),
                 *(self.boot_path(unit) for unit in ENABLED_UNITS))
        return not any(os.path.lexists(path) for path in paths)

    def disable(self):
        if self.disabled():
            return
        owned = self.check_units(removing=True)
        for unit in (*ENABLED_UNITS, WEB, PUBLISHER):
            if unit in owned:
                systemctl("stop", unit, required=False)
                require(systemctl("show", "--property=ActiveState", "--value", unit) in {"inactive", "failed"},
                        "observer_unit_still_running")
        for unit in ENABLED_UNITS:
            if self.unit_ownership(unit):
                systemctl("disable", unit)
            boot_link = self.boot_link(unit)
            if boot_link is not None:
                boot_link.unlink()
        for unit in owned:
            (self.systemd / unit).unlink(missing_ok=True)
        systemctl("daemon-reload")
        self.remove_files(self.rendered, set(UNITS) | {unit + ".tmp" for unit in UNITS} | {PENDING})
        if os.path.lexists(self.base):
            with closing_directory(self.base):
                require({path.name for path in self.base.iterdir()} <= {"exports", "private"}, "unexpected_observer_state")
                self.remove_files(self.base / "exports", store.EXPORT_NAMES)
                self.remove_files(self.base / "private", PRIVATE_NAMES)
            self.base.rmdir()

    @staticmethod
    def remove_files(path, names):
        if os.path.lexists(path):
            with closing_directory(path) as directory:
                entries = os.listdir(directory)
                require(set(entries) <= names, "unexpected_observer_state")
                for entry in entries:
                    os.unlink(entry, dir_fd=directory)
            path.rmdir()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("prepare", "prepare-storage", "authorize", "check", "enable", "check-disabled", "disable"))
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--release", type=Path)
    parser.add_argument("--controller")
    args = parser.parse_args()
    installation = Installation(args.root)
    try:
        require(args.root == Path("/") or os.environ.get("CI_FLEET_TESTING") == "1", "fixture_root_requires_test_mode")
        if args.action == "authorize":
            installation.authorize(args.release, args.controller)
            return 0
        lock = Path(os.environ.get("CI_FLEET_INSTALLER_LOCK", args.root / "run/ci-fleet-installer.lock"))
        for fd, expected in ((6, args.root / "run/ci-fleet-role-admission.lock"), (9, lock)):
            require(os.path.samefile(f"/proc/self/fd/{fd}", expected), "installer_lock_required")
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if args.action == "check-disabled":
            require(installation.disabled(), "observer_installation_drift")
        elif args.action == "disable":
            installation.disable()
        else:
            package = installation.package(args.release, args.controller)
            if args.action == "prepare":
                installation.prepare(args.release)
            elif args.action == "prepare-storage":
                installation.prepare_storage(args.release)
            elif args.action == "enable":
                installation.enable(package)
            else:
                installation.check(package)
    except (OSError, ValueError, KeyError, StopIteration, subprocess.SubprocessError) as error:
        reason = str(error) if type(error) is ValueError and re.fullmatch(r"[a-z_]+", str(error)) else "invalid_or_unavailable"
        print(f"worker_observer_{reason}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
