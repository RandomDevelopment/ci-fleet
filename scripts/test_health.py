#!/usr/bin/env python3
import configparser
import copy
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import health
from status_receiver import StatusReceiver

ROOT = Path(__file__).resolve().parents[1]


def healthy_snapshot():
    return {
        "controller_id": "example-ci-01",
        "desired_state": "active",
        "disks": {"root": {"used_percent": 20, "inode_used_percent": 10}, "docker": {"used_percent": 30, "inode_used_percent": 15}},
        "memory_available_percent": 75,
        "swap_used_percent": 0,
        "recent_oom": False,
        "docker_available": True,
        "controller": {"state": "running", "restart_count": 0, "oom_killed": False},
        "configured_capacity": {"min": 0, "max": 1},
        "effective_capacity": {"min": 0, "max": 1},
        "managed": {"running": 0, "inactive": 0, "unhealthy": 0, "restarting": 0},
        "stale": {"images": 0, "networks": 0, "volumes": 0, "build_cache_bytes": 0},
        "services": {"cleanup": "ok", "drift": "ok"},
        "timers": {"health": "ok", "cleanup": "ok", "drift": "ok", "updates": "ok"},
        "pending_reboot": False,
        "failed_packages": False,
        "clock_synchronized": True,
        "backup": "not_configured",
    }


def network_policy_values() -> dict[str, str]:
    return {
        "CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_COUNT": "1",
        "CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_0_BASE": "198.51.100.0/24",
        "CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_0_SIZE": "28",
        "CI_FLEET_DOCKER_NETWORKS_PER_RUNNER": "1",
        "CI_FLEET_DOCKER_NETWORK_RESERVE_SUBNETS": "1",
    }


class FleetUnitTests(unittest.TestCase):
    def unit(self, name, section, *, suffix=None):
        path = ROOT / "host/systemd" / f"ci-fleet-{name}.{suffix or section.lower()}"
        config = configparser.ConfigParser(interpolation=None)
        config.optionxform = str
        config.read_string(path.read_text())
        return config[section]

    def test_controller_disk_admission_mount_is_read_only_and_narrow(self):
        import yaml

        services = yaml.safe_load((ROOT / "deploy/compose.yaml").read_text())["services"]
        target = "/run/ci-fleet-disk-admission"
        mounts = [volume for volume in services["controller"]["volumes"]
                  if isinstance(volume, dict) and volume.get("target") == target]
        self.assertEqual(mounts, [{"type": "bind", "source": "${CI_FLEET_ROOT_PREFIX:-}/var/lib/ci-fleet/disk-admission",
                                   "target": target, "read_only": True, "bind": {"create_host_path": False}}])
        self.assertNotIn("volumes_from", services["controller"])

    def test_maintenance_schedules_and_service_targets(self):
        for name, interval in (("capacity", "30s"), ("health", "5min"), ("drift", "15min"),
                               ("reconcile", "5min"), ("cleanup", "hourly"), ("tester-health", "5m"),
                               ("tester-cleanup", "15m"), ("observer-publish", "30s"),
                               ("tester-observer-publish", "30s"), ("deployer-observer-publish", "30s")):
            with self.subTest(timer=name):
                timer = self.unit(name, "Timer")
                service = f"ci-fleet-{name}.service"
                self.assertEqual(timer.get("Unit", service), service)
                self.assertIn("ExecStart", self.unit(name, "Service"))
                key = "OnUnitInactiveSec" if name.endswith("-observer-publish") else "OnUnitActiveSec"
                self.assertEqual(timer["OnCalendar" if name == "cleanup" else key], interval)
        cleanup = self.unit("cleanup", "Service")
        self.assertEqual(cleanup["TimeoutStartSec"], "15min")
        self.assertEqual(cleanup["EnvironmentFile"], "/etc/ci-fleet/ci-fleet.env")
        self.assertEqual(cleanup["WorkingDirectory"], "/opt/ci-fleet/current")
        self.assertEqual(cleanup["ExecStart"], "/opt/ci-fleet/current/scripts/cleanup.sh --apply")

    def test_observers_have_only_loopback_and_their_own_backend_credential(self):
        for name, role in (("observer", ""), ("tester-observer", "-tester"), ("deployer-observer", "-deployer")):
            with self.subTest(role=role):
                listener = self.unit(name, "Socket")
                self.assertEqual({k: v for k, v in listener.items() if k.startswith("Listen")},
                                 {"ListenStream": "127.0.0.1:80"})
                self.assertEqual(listener["Accept"], "no")
                self.assertEqual(listener.get("Service", f"ci-fleet-{name}.service"), f"ci-fleet-{name}.service")
                self.assertNotIn("BindsTo", self.unit(name, "Unit", suffix="socket"))
                service = self.unit(name, "Service")
                self.assertEqual(service["LoadCredential"], f"backend-bearer:/etc/ci-fleet{role}/observer/backend-bearer")
                self.assertEqual(service["SupplementaryGroups"], f"ci-fleet-{name}")
                self.assertEqual(service["CapabilityBoundingSet"], "")
                self.assertEqual(service["ProtectSystem"], "strict")
                for option in ("DynamicUser", "PrivateNetwork", "NoNewPrivileges", "PrivateDevices", "ProtectHome"):
                    self.assertEqual(service[option], "yes", option)
                self.assertLessEqual({"-/run/docker.sock", "-/var/lib/docker", f"/etc/ci-fleet{role}",
                                      f"/var/lib/ci-fleet{role}"}, set(service["InaccessiblePaths"].split()))
                self.assertEqual((service["MemoryMax"], service["TasksMax"], service["CPUQuota"]), ("128M", "24", "25%"))


class HealthTests(unittest.TestCase):
    def test_first_lkg_rejects_invalid_filesystem_counters_before_rounding(self):
        counters = dict(f_blocks=100000, f_bfree=90000, f_bavail=80000, f_files=100000, f_ffree=90000, f_frsize=4096)
        for bad in (dict(f_files=0, f_ffree=0), dict(f_ffree=100001), dict(f_ffree=-1),
                    dict(f_blocks=0, f_bfree=0, f_bavail=0), dict(f_bfree=100001), dict(f_bavail=90001), dict(f_frsize=0)):
            for docker in (False, True):
                with self.subTest(bad=bad, docker=docker), patch.object(health.os, "statvfs", return_value=Mock(**(counters | bad))):
                    with self.assertRaises(ValueError):
                        health._disk("/fixture", strict=True, admission=docker)

    def test_first_lkg_rejects_duplicate_memory_readings(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "proc").mkdir()
            clean = "MemTotal: 100 kB\nMemAvailable: 80 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n"
            for field in ("MemTotal", "MemAvailable", "SwapTotal", "SwapFree"):
                with self.subTest(field=field):
                    (root / "proc/meminfo").write_text(f"{field}: 0 kB\n" + clean)
                    with self.assertRaises(ValueError):
                        health._memory_details(root, strict=True)

    def test_first_lkg_docker_usage_counts_reserved_blocks_and_rounds_up(self):
        # The installer uses df -P. 795 used and 205 available round up to 80%.
        disk = Mock(f_blocks=1100, f_bfree=305, f_bavail=205, f_files=100, f_ffree=90, f_frsize=4096)
        with tempfile.TemporaryDirectory() as directory, patch.object(health.os, "statvfs", return_value=disk):
            root = Path(directory)
            (root / "proc").mkdir()
            (root / "proc/meminfo").write_text("MemTotal: 100 kB\nMemAvailable: 80 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n")
            snapshot = health.collect_snapshot({"CI_FLEET_FIRST_LKG": "1"}, root=root,
                                               run=lambda args: health.subprocess.CompletedProcess(args, 1, "", ""))
            self.assertEqual(snapshot["disks"]["docker"]["used_percent"], 80)
            self.assertEqual(health._disk("/docker")["used_percent"], 72)

    def test_first_lkg_requires_quiescence_and_complete_maintenance(self):
        def run(args):
            code, output, diagnostic = 0, "", ""
            if args[0] == "journalctl" and fault == "partial-journal":
                diagnostic = "corrupt journal skipped"
            if args[:2] in (["docker", "inspect"], ["docker", "exec"]):
                code = 1
            if args[:2] == ["docker", "ps"] and fault == "runner":
                output = json.dumps(dict(State="running", Status="Up"))
            if args[0] == "timedatectl":
                output = "yes"
            if args[0] == "dpkg":
                audits.append(args)
            if args[0].endswith("/cleanup.sh"):
                output = "FIRST_LKG_INVENTORY missing\nDRY_RUN no changes made; pass --apply to remove eligible resources"
                if fault == "cleanup-controller":
                    output = output.replace("missing", "created")
                if fault == "cleanup-empty":
                    output = ""
                if fault == "cleanup-runner":
                    output = output.replace("missing", "invalid")
                if fault == "cleanup-storage":
                    output = "FIRST_LKG_INVENTORY exited\n" + output
                if fault == "cleanup-conflict":
                    output = "REPORT container runner state=running active-or-unknown-run\n" + output
            if args[:2] == ["systemctl", "is-active"]:
                output = "inactive" if fault == "inactive" else "active"
            if args[:2] == ["systemctl", "is-enabled"]:
                output = "disabled" if fault == "disabled" else "enabled"
            if args[:2] == ["systemctl", "show"]:
                if "--property=Result" in args:
                    output = "" if args[2] == fault else "success"
                else:
                    output = {"future": "1001s", "never": "0s"}.get(fault, "999s")
            return health.subprocess.CompletedProcess(args, code, output, diagnostic)

        with tempfile.TemporaryDirectory() as directory, patch.object(health.time, "clock_gettime", return_value=1000), \
                patch.object(health, "_disk", return_value={"used_percent": 1, "inode_used_percent": 1}), \
                patch.object(health.os, "getloadavg", return_value=(0, 0, 0)):
            root = Path(directory)
            (root / "proc").mkdir()
            (root / "proc/meminfo").write_text("MemTotal: 100 kB\nMemAvailable: 80 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n")
            timer = root / "etc/systemd/system/ci-fleet-capacity.timer"
            timer.parent.mkdir(parents=True)
            timer.touch()
            marker = root / "etc/debian_version"
            marker.touch()
            failure = root / "var/lib/ci-fleet/capacity/failure.json"
            failure.parent.mkdir(mode=0o700, parents=True)
            values = {"CI_FLEET_FIRST_LKG": "1", "CI_FLEET_CONTROLLER_STATE": "drained"}
            for fault in (None, "runner", "partial-journal", "ci-fleet-capacity.service", "ci-fleet-health.timer", "ci-fleet-health.service",
                          "future", "never", "capacity-null", "inactive", "disabled", "cleanup-controller",
                          "cleanup-empty", "cleanup-runner", "cleanup-storage", "cleanup-conflict", "no-marker"):
                with self.subTest(fault=fault):
                    audits = []
                    if fault == "capacity-null":
                        failure.write_text("null")
                        failure.chmod(0o600)
                    else:
                        failure.unlink(missing_ok=True)
                    if fault == "no-marker":
                        marker.unlink()
                    storage = {"CI_FLEET_DOCKER_STORAGE_RETENTION": "exclusive-fleet-daemon-v1"} if fault == "cleanup-storage" else {}
                    snapshot = health.collect_snapshot(values | storage, root=root, run=run)
                    report = health.evaluate(snapshot, health.Thresholds())
                    self.assertEqual(audits, [["dpkg", "--audit"]])
                    self.assertEqual(report["exit_code"], 2 if fault else 0, report)

    def test_first_lkg_requires_available_observations(self):
        entries = ["CI_FLEET_INSTANCE=worker", "CI_FLEET_CONFIG_REF=" + "b"*40]
        identity = json.dumps(entries + ["CI_FLEET_RUNNER_IMAGE=sha256:" + "d"*64,
                                         "CI_FLEET_GITHUB_APP_PRIVATE_KEY_FILE=/run/secrets/github_app_private_key",
                                         "CI_FLEET_APT_HTTP_PROXY=", "CI_FLEET_NO_PROXY=",
                                         "CI_FLEET_DOCKER_DEFAULT_BRIDGE_CIDR=",
                                         "CI_FLEET_DOCKER_NETWORKS_PER_RUNNER=0",
                                         "CI_FLEET_DOCKER_NETWORK_RESERVE_SUBNETS=0"])
        status = "{{.State.Status}} {{.Id}}"
        environment = "{{json .Config.Env}}"

        def run(args):
            key = args[3] if args[:2] == ["docker", "inspect"] else args[0]
            output = {status: "exited " + "a"*64, environment: identity, "{{.State.OOMKilled}}": "false",
                      "{{.RestartCount}}": "0", "timedatectl": "yes"}.get(key, "")
            code = int(key == "journalctl" or args[:2] == ["docker", "exec"])
            if args[:3] == ["docker", "ps", "-a"] and fault == "managed":
                self.assertIn("--no-trunc", args)
                output = invalid
            if args[0].endswith("/cleanup.sh"):
                output = "FIRST_LKG_INVENTORY exited " + "a"*64 + "\nDRY_RUN no changes made; pass --apply to remove eligible resources"
            if fault == "managed" and args[0].endswith("/cleanup.sh"):
                output = output.replace("INVENTORY exited", "INVENTORY managed exited")
            if fault == "different-report" and args[0].endswith("/cleanup.sh"):
                output = "REPORT container " + "c"*64 + " uncertain-ownership-or-unexpired\n" + output
            if key == fault:
                code, output = invalid
            return health.subprocess.CompletedProcess(args, code, output, "")

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "proc").mkdir()
            (root / "proc/meminfo").write_text("MemTotal: 100 kB\nMemAvailable: 80 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n")
            (root / "etc").mkdir()
            (root / "etc/debian_version").touch()
            values = {"CI_FLEET_FIRST_LKG": "1", "CI_FLEET_CONTROLLER_STATE": "drained",
                      "CI_FLEET_INSTANCE": "worker", "CI_FLEET_CONFIG_REF": "b"*40,
                      "CI_FLEET_CONTROLLER_IMAGE_DIGEST": "sha256:" + "c"*64,
                      "CI_FLEET_CONTROLLER_RUNTIME_IMAGE_ID": "sha256:" + "f"*64, "CI_FLEET_ENGINE_REF": "e"*40,
                      "CI_FLEET_RUNNER_RUNTIME_IMAGE_ID": "sha256:" + "d"*64,
                      "CI_FLEET_GITHUB_APP_PRIVATE_KEY_FILE": "/fixture/host-path",
                      "CI_FLEET_MIN_RUNNERS": "0", "CI_FLEET_MAX_RUNNERS": "0"}
            item = dict(ID="a"*64, Names="ci-fleet-controller-1", State="exited", Status="Exited (0)",
                        Image=values["CI_FLEET_CONTROLLER_RUNTIME_IMAGE_ID"],
                        Labels="io.randomdevelopment.ci-fleet.managed=true,com.docker.compose.service=controller,"
                               "io.randomdevelopment.ci-fleet.network-cleanup-lock=v2,com.docker.compose.oneoff=False,"
                               "org.opencontainers.image.revision=" + "e"*40 + ","
                               "com.docker.compose.project=ci-fleet,io.randomdevelopment.ci-fleet.reviewed-image=sha256:" + "c"*64)
            stopped = json.dumps(item)
            for fault, invalid in ((None, None), ("managed", stopped), ("managed", ""),
                                   ("managed", json.dumps(dict(item, ID="a"*63+"b"))),
                                   ("managed", json.dumps(dict(item, Names="runner-1"))),
                                   ("managed", json.dumps(dict(item, State="created"))),
                                   ("managed", json.dumps(dict(item, State="running"))),
                                   ("managed", json.dumps(dict(item, Labels=item["Labels"]+",io.randomdevelopment.ci-fleet.kind=runner"))),
                                   ("managed", stopped.replace("c"*64, "d"*64)),
                                   ("managed", stopped.replace("f"*64, "d"*64)),
                                   ("managed", json.dumps(dict(item, ImageID="sha256:" + "d"*64))),
                                   ("managed", stopped.replace("e"*40, "9"*40)),
                                   ("managed", stopped.replace("org.opencontainers.image.revision=" + "e"*40 + ",", "")),
                                   ("managed", json.dumps(dict(item, Labels=item["Labels"]+",org.opencontainers.image.revision="+"9"*40))),
                                   ("managed", stopped.replace("project=ci-fleet", "project=other")),
                                   ("managed", stopped.replace("lock=v2", "lock=v1")),
                                   ("managed", json.dumps(dict(item, Labels=item["Labels"]+",com.docker.compose.image=sha256:"+"d"*64))),
                                   ("managed", json.dumps(dict(item, Labels=item["Labels"]+",com.docker.compose.container-number=2"))),
                                   ("managed", stopped.replace("oneoff=False", "oneoff=True")),
                                   ("managed", '{"ID":"other",' + stopped[1:]),
                                   ("managed", '{"Image":"other",' + stopped[1:]),
                                   ("managed", json.dumps(dict(item, Labels=item["Labels"]+",io.randomdevelopment.ci-fleet.instance=other"))),
                                   ("managed", json.dumps(dict(item, Networks="unconfirmed"))),
                                   (environment, (0, json.dumps(entries + ["CI_FLEET_RUNNER_IMAGE=sha256:" + "f"*64]))),
                                   (environment, (0, json.dumps(entries + ["CI_FLEET_CONTROLLER_RUNTIME_IMAGE_ID=sha256:" + "d"*64]))),
                                   (environment, (0, json.dumps(entries + ["CI_FLEET_MAX_RUNNERS=1"]))),
                                   (environment, (0, json.dumps(entries + ["CI_FLEET_CONFIGURED_MAX_RUNNERS=9"]))),
                                   (environment, (0, json.dumps(entries + ["CI_FLEET_CONTROLLER_IMAGE_DIGEST=sha256:" + "d"*64]))),
                                   (environment, (0, json.dumps(entries + ["CI_FLEET_CONTROLLER_STATE=active"]))),
                                   (environment, (0, json.dumps(entries + ["CI_FLEET_POOL=other"]))),
                                   (environment, (0, json.dumps(entries + ["CI_FLEET_ENDPOINT_UI_ENABLED=1"]))),
                                   (environment, (0, identity.replace("/run/secrets/github_app_private_key", "/fixture/host-path"))),
                                   (environment, (0, identity.replace("PER_RUNNER=0", "PER_RUNNER=2"))),
                                   ("managed", stopped+"\n"+stopped), ("different-report", None), ("journalctl", (124, "")), ("dpkg", (124, "")),
                                   ("timedatectl", (124, "yes")), ("{{.State.OOMKilled}}", (124, "")),
                                   ("{{.State.OOMKilled}}", (0, "invalid")), ("{{.RestartCount}}", (0, "-1")),
                                   ("{{.RestartCount}}", (0, "bad")), ("{{.RestartCount}}", (124, "")),
                                   (status, (1, "running")), (status, (1, "exited")),
                                   (status, (0, "missing")), (environment, (124, "")),
                                   (status, (0, "exited " + "c"*64)), (status, (0, "exited abc")),
                                   (environment, (0, identity.replace("worker", "other"))),
                                   (environment, (0, identity.replace("b"*40, "c"*40))),
                                   (environment, (0, json.dumps(entries + entries[:1]))),
                                   (environment, (0, "")), (environment, (0, "null")),
                                   (environment, (0, json.dumps([*entries, 1]))),
                                   (environment, (0, json.dumps(dict(e.split("=") for e in entries)))),
                                   (environment, (0, json.dumps([entries[0] + "\nextra", entries[1]]))),
                                   (environment, (0, json.dumps([entries[0], entries[1] + "\nextra"]))),
                                   (environment, (0, json.dumps(["NOTE=x\n" + entries[0], entries[1]]))),
                                   (environment, (0, json.dumps([entries[0], "NOTE=x\n" + entries[1]])))):
                with self.subTest(fault=fault, invalid=invalid), patch.object(health, "_unit_state", return_value="ok"), \
                        patch.object(health, "_disk", return_value={"used_percent": 1, "inode_used_percent": 1}), \
                        patch.object(health.os, "getloadavg", return_value=(0, 0, 0)):
                    snapshot = health.collect_snapshot(values, root=root, run=run)
                    report = health.evaluate(snapshot, health.Thresholds())
                    allowed = fault is None or (fault == "managed" and invalid == stopped)
                    self.assertEqual(report["exit_code"], 0 if allowed else 2, report)

    def test_backup_only_runs_trusted_executables_and_discards_output(self):
        hook = Path("/fixture/backup")
        values = {"CI_FLEET_HEALTH_BACKUP_CHECK": str(hook)}
        with patch.object(Path, "stat") as metadata, patch.object(health.os, "access") as access:
            run = Mock()
            info = metadata.return_value
            info.st_uid, info.st_mode = 0, 0o755
            access.return_value = True
            run.return_value.stdout = run.return_value.stderr = "private"
            for code, expected in ((0, "ok"), (1, "failed")):
                run.return_value.returncode = code
                self.assertEqual(health._backup_state(values, run), expected)
                run.assert_called_once_with([str(hook)])
                run.reset_mock()
            for uid, mode, executable in ((1, 0o755, True), (0, 0o775, True), (0, 0o757, True), (0, 0o644, False)):
                info.st_uid, info.st_mode, access.return_value = uid, mode, executable
                self.assertEqual(health._backup_state(values, run), "failed")
            info.st_mode, access.return_value = 0o755, True
            self.assertEqual(health._backup_state({"CI_FLEET_HEALTH_BACKUP_CHECK": "relative"}, run), "failed")
            run.assert_not_called()

    def test_capacity_retention_limits(self) -> None:
        self.assertEqual(health.CAPACITY_RETENTION_SECONDS, 8 * 86400)
        self.assertEqual((health.CAPACITY_MAX_SAMPLES, health.CAPACITY_COMPACT_SAMPLES), (24000, 26000))

    def assert_unavailable_network(self, network: dict) -> None:
        self.assertEqual(network, {"configured": 16, "reserve": 1, "state": "unavailable"})
        snapshot = {**healthy_snapshot(), "docker_network_headroom": network}
        report = health.build_status_report(snapshot, health.evaluate(snapshot, health.Thresholds()), generated_at=1_000)
        self.assertNotIn("network", report["docker"])

    def test_healthy_active_host(self) -> None:
        report = health.evaluate(healthy_snapshot(), health.Thresholds())
        self.assertEqual(report["status"], "healthy")
        self.assertEqual(report["exit_code"], 0)
        self.assertEqual(report["controller"], "example-ci-01")

    def test_active_controller_requires_its_docker_socket_proxy(self) -> None:
        for proxy_available in (True, False):
            with self.subTest(proxy_available=proxy_available):
                calls = []

                def run(args):
                    calls.append(args)
                    if args[:2] == ["docker", "inspect"]:
                        return health.subprocess.CompletedProcess(args, 0, "v1\n", "")
                    return health.subprocess.CompletedProcess(args, 0 if proxy_available else 1, "", "")

                proxy = health._docker_socket_proxy(run, "controller")
                report = health.evaluate({**healthy_snapshot(), "docker_socket_proxy": proxy}, health.Thresholds())
                self.assertEqual(report["exit_code"], 0 if proxy_available else 2)
                self.assertIn(
                    ["docker", "exec", "controller", "/usr/local/bin/ci-fleet-controller", "--check-docker-socket-proxy"],
                    calls,
                )
                if not proxy_available:
                    self.assertIn("docker_socket_proxy", {check["id"] for check in report["checks"] if check["status"] == "critical"})

    def test_legacy_and_drained_controllers_do_not_require_a_proxy(self) -> None:
        calls = []

        def run(args):
            calls.append(args)
            return health.subprocess.CompletedProcess(args, 0, "<no value>\n", "")

        proxy = health._docker_socket_proxy(run, "legacy-controller")
        self.assertEqual(len(calls), 1)
        self.assertEqual(health.evaluate({**healthy_snapshot(), "docker_socket_proxy": proxy}, health.Thresholds())["exit_code"], 0)
        drained = healthy_snapshot()
        drained.update(desired_state="drained", effective_capacity={"min": 0, "max": 0}, docker_socket_proxy="unavailable")
        drained["controller"]["state"] = "exited"
        self.assertEqual(health.evaluate(drained, health.Thresholds())["exit_code"], 0)

    def test_disk_warning_and_critical_thresholds(self) -> None:
        warning = healthy_snapshot()
        warning["disks"]["docker"]["used_percent"] = 80
        report = health.evaluate(warning, health.Thresholds())
        self.assertEqual((report["status"], report["exit_code"]), ("warning", 1))
        self.assertIn("disk_docker", {check["id"] for check in report["checks"] if check["status"] == "warning"})

        critical = copy.deepcopy(warning)
        critical["disks"]["docker"]["used_percent"] = 90
        report = health.evaluate(critical, health.Thresholds())
        self.assertEqual((report["status"], report["exit_code"]), ("unhealthy", 2))
        self.assertIn("disk_docker", {check["id"] for check in report["checks"] if check["status"] == "critical"})

    def test_docker_network_headroom_reports_low_water_exhaustion_and_legacy_networks(self) -> None:
        healthy = health.evaluate({**healthy_snapshot(), "docker_network_headroom": {"configured": 16, "used": 2, "free": 14, "reserve": 1, "legacy": 0, "state": "healthy"}}, health.Thresholds())
        self.assertEqual(healthy["status"], "healthy")
        self.assertIn("docker_network_headroom", {check["id"] for check in healthy["checks"] if check["status"] == "ok"})

        warning = health.evaluate({**healthy_snapshot(), "docker_network_headroom": {"configured": 2, "used": 1, "free": 1, "reserve": 1, "legacy": 0, "state": "warning"}}, health.Thresholds())
        self.assertEqual((warning["status"], warning["exit_code"]), ("warning", 1))
        self.assertIn("docker_network_headroom", {check["id"] for check in warning["checks"] if check["status"] == "warning"})

        critical = health.evaluate({**healthy_snapshot(), "docker_network_headroom": {"configured": 1, "used": 1, "free": 0, "reserve": 1, "legacy": 0, "state": "critical"}}, health.Thresholds())
        self.assertEqual((critical["status"], critical["exit_code"]), ("unhealthy", 2))
        self.assertIn("docker_network_headroom", {check["id"] for check in critical["checks"] if check["status"] == "critical"})

        legacy = health.evaluate({**healthy_snapshot(), "docker_network_headroom": {"configured": 2, "used": 0, "free": 2, "reserve": 1, "legacy": 1, "state": "warning"}}, health.Thresholds())
        self.assertEqual(legacy["status"], "warning")
        self.assertIn("docker_network_legacy", {check["id"] for check in legacy["checks"] if check["status"] == "warning"})

    def test_default_bridge_health_verifies_effective_subnet_and_gateway(self) -> None:
        values = {**network_policy_values(), "CI_FLEET_DOCKER_DEFAULT_BRIDGE_CIDR": "192.0.2.1/28"}

        def inspect(gateway: str):
            config = {"Subnet": "192.0.2.0/28", "Gateway": gateway}
            return self.network_headroom({"bridge": [{"IPAM": {"Config": [config]}}]}, values)

        matched = inspect("192.0.2.1")
        self.assertEqual(matched["default_bridge"], "matched")
        mismatch = inspect("192.0.2.2")
        self.assertEqual((mismatch["default_bridge"], mismatch["state"]), ("mismatch", "critical"))
        report = health.evaluate({**healthy_snapshot(), "docker_network_headroom": mismatch}, health.Thresholds())
        self.assertIn("docker_default_bridge", {check["id"] for check in report["checks"] if check["status"] == "critical"})

    def test_empty_default_bridge_placeholder_is_unconfigured(self) -> None:
        values = {**network_policy_values(), "CI_FLEET_DOCKER_DEFAULT_BRIDGE_CIDR": ""}

        config = {"Subnet": "172.17.0.0/16", "Gateway": "172.17.0.1"}
        result = self.network_headroom({"bridge": [{"IPAM": {"Config": [config]}}]}, values)
        self.assertEqual(result["state"], "healthy")
        self.assertNotIn("default_bridge", result)

    def test_docker_network_headroom_collection_handles_inspection_failure(self) -> None:
        def run(args):
            if args[:2] == ["docker", "info"]:
                return health.subprocess.CompletedProcess(args, 0, "", "")
            return health.subprocess.CompletedProcess(args, 1, "", "")

        with tempfile.TemporaryDirectory() as directory:
            snapshot = health.collect_snapshot(network_policy_values(), root=Path(directory), run=run)
        self.assert_unavailable_network(snapshot["docker_network_headroom"])
        report = health.evaluate({**healthy_snapshot(), "docker_network_headroom": snapshot["docker_network_headroom"]}, health.Thresholds())
        self.assertEqual((report["status"], report["exit_code"]), ("unhealthy", 2))
        self.assertIn("docker_network_inspection", {check["id"] for check in report["checks"] if check["status"] == "critical"})

    def test_legacy_rendered_state_without_network_policy_remains_compatible(self) -> None:
        network = health._docker_network_headroom(lambda args: health.subprocess.CompletedProcess(args, 0, "", ""), {}, docker_ok=True)
        report = health.evaluate({**healthy_snapshot(), "docker_network_headroom": network}, health.Thresholds())
        self.assertEqual(network["state"], "not_configured")
        self.assertNotIn("docker_network_inspection", {check["id"] for check in report["checks"]})

    def test_legacy_status_report_omits_unconfigured_docker_network(self) -> None:
        for docker_ok in (True, False):
            with self.subTest(docker_ok=docker_ok):
                network = health._docker_network_headroom(
                    lambda args: health.subprocess.CompletedProcess(args, 0, "", ""), {}, docker_ok=docker_ok
                )
                snapshot = {**healthy_snapshot(), "docker_network_headroom": network}
                report = health.build_status_report(snapshot, health.evaluate(snapshot, health.Thresholds()), generated_at=1_000)
                self.assertEqual(network["state"], "not_configured")
                self.assertNotIn("network", report["docker"])

    def test_docker_unavailable_preserves_configured_network_policy_only_locally(self) -> None:
        network = health._docker_network_headroom(
            lambda args: health.subprocess.CompletedProcess(args, 0, "", ""),
            network_policy_values(),
            docker_ok=False,
        )
        self.assert_unavailable_network(network)

    def test_network_pool_parser_accepts_29_and_rejects_smaller_allocations(self) -> None:
        values = {
            "CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_0_BASE": "198.51.100.0/24",
        }
        values["CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_0_SIZE"] = "29"
        self.assertIsNotNone(health._parse_network_pool(values, 0))
        for size in (30, 31, 32):
            with self.subTest(size=size):
                values["CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_0_SIZE"] = str(size)
                self.assertIsNone(health._parse_network_pool(values, 0))

    def test_incomplete_network_policy_does_not_fabricate_an_aggregate(self) -> None:
        values = network_policy_values()
        values.pop("CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_0_SIZE")
        self.assertEqual(
            health._docker_network_headroom(lambda args: health.subprocess.CompletedProcess(args, 0, "", ""), values, docker_ok=True),
            {"state": "unavailable"},
        )

    def test_docker_network_headroom_collection_counts_legacy_networks(self) -> None:
        networks = {
            "managed": [{"IPAM": {"Config": [{"Subnet": "198.51.100.0/28"}]}}],
            "legacy": [{"IPAM": {"Config": [{"Subnet": "10.0.0.0/24"}]}}],
        }

        def run(args):
            if args[:2] == ["docker", "info"]:
                return health.subprocess.CompletedProcess(args, 0, "", "")
            if args[:3] == ["docker", "network", "ls"]:
                return health.subprocess.CompletedProcess(args, 0, "managed\nlegacy\n", "")
            if args[:3] == ["docker", "network", "inspect"]:
                return health.subprocess.CompletedProcess(args, 0, json.dumps(networks[args[-1]]), "")
            return health.subprocess.CompletedProcess(args, 0, "", "")

        with tempfile.TemporaryDirectory() as directory:
            snapshot = health.collect_snapshot(network_policy_values(), root=Path(directory), run=run)
        self.assertEqual(snapshot["docker_network_headroom"], {"configured": 16, "used": 1, "free": 15, "reserve": 1, "legacy": 1, "state": "warning"})
        report = health.evaluate({**healthy_snapshot(), "docker_network_headroom": snapshot["docker_network_headroom"]}, health.Thresholds())
        self.assertEqual(report["status"], "warning")
        external = health.build_status_report({**healthy_snapshot(), "docker_network_headroom": snapshot["docker_network_headroom"]}, report, generated_at=1_000)
        self.assertEqual(external["docker"]["network"], {"configured": 16, "used": 1, "free": 15, "legacy": 1})

    def network_headroom(self, networks, values=None):
        inspected = []

        def run(args):
            if args[:3] == ["docker", "network", "ls"]:
                output = "\n".join(networks) + "\n"
            else:
                self.assertEqual(args[:3], ["docker", "network", "inspect"])
                inspected.append(args[-1])
                output = json.dumps(networks[args[-1]])
            return health.subprocess.CompletedProcess(args, 0, output, "")

        result = health._docker_network_headroom(run, values or network_policy_values(), docker_ok=True)
        self.assertCountEqual(inspected, networks)
        return result

    def test_first_lkg_network_headroom_rejects_attached_or_uncertain_endpoints(self):
        values = dict(network_policy_values(), CI_FLEET_FIRST_LKG="1")
        for endpoints in ({}, None, {"b"*64: {"Name": "ci-runner-1"}}):
            with self.subTest(endpoints=endpoints):
                item = {"IPAM": {"Config": []}, "Containers": endpoints}
                result = self.network_headroom({"host": [item]}, values)
                self.assertEqual(result["state"], "healthy" if endpoints == {} else "unavailable")

    def test_builtin_addressless_networks_are_ignored_but_custom_ones_are_legacy(self) -> None:
        networks = {name: [{"IPAM": {"Config": []}}] for name in ("host", "none", "custom")}
        result = self.network_headroom(networks)
        self.assertEqual(result["legacy"], 1)

    def test_builtin_null_ipam_keeps_transactional_health_below_failure(self) -> None:
        networks = {
            "bridge": [{"IPAM": {"Config": [{"Subnet": "198.51.100.0/28"}]}}],
            "ci-fleet_default": [{"IPAM": {"Config": [{"Subnet": "172.18.0.0/16"}]}}],
            "host": [{"IPAM": {"Config": None}}],
            "none": [{"IPAM": {"Config": None}}],
        }

        network = self.network_headroom(networks)
        self.assertEqual(
            network,
            {"configured": 16, "used": 1, "free": 15, "reserve": 1, "legacy": 1, "state": "warning"},
        )
        report = health.evaluate({**healthy_snapshot(), "docker_network_headroom": network}, health.Thresholds())
        self.assertEqual((report["status"], report["exit_code"]), ("warning", 1))
        self.assertNotIn("docker_network_inspection", {check["id"] for check in report["checks"]})

    def test_custom_null_ipam_still_fails_closed(self) -> None:
        self.assert_unavailable_network(self.network_headroom({"custom": [{"IPAM": {"Config": None}}]}))

    def test_malformed_network_or_ipam_objects_fail_inspection(self) -> None:
        for entry in (None, {}, {"IPAM": None}, {"IPAM": []}, {"IPAM": "invalid"}):
            with self.subTest(entry=entry):
                self.assert_unavailable_network(self.network_headroom({"custom": [entry]}))

    def test_overlapping_builtin_bridge_consumes_allocation_without_legacy_warning(self) -> None:
        result = self.network_headroom({"bridge": [{"IPAM": {"Config": [{"Subnet": "198.51.100.0/28"}]}}]})
        self.assertEqual((result["used"], result["free"], result["legacy"], result["state"]), (1, 15, 0, "healthy"))

    def test_overlapping_builtin_bridge_warns_when_it_breaks_reviewed_capacity(self) -> None:
        values = network_policy_values()
        values.update({
            "CI_FLEET_CONFIGURED_MAX_RUNNERS": "1",
            "CI_FLEET_CONTROLLER_STATE": "active",
            "CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_0_BASE": "198.51.100.0/27",
            "CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_0_SIZE": "29",
            "CI_FLEET_DOCKER_NETWORKS_PER_RUNNER": "2",
        })
        result = self.network_headroom({"bridge": [{"IPAM": {"Config": [{"Subnet": "198.51.100.0/29"}]}}]}, values)
        self.assertEqual((result["configured"], result["used"], result["free"], result["legacy"], result["state"]), (4, 1, 3, 0, "warning"))

    def test_non_overlapping_builtin_bridge_is_not_legacy(self) -> None:
        result = self.network_headroom({"bridge": [{"IPAM": {"Config": [{"Subnet": "172.17.0.0/16"}]}}]})
        self.assertEqual((result["used"], result["legacy"], result["state"]), (0, 0, "healthy"))

    def test_similar_user_network_is_legacy(self) -> None:
        result = self.network_headroom({"bridge-copy": [{"IPAM": {"Config": [{"Subnet": "172.17.0.0/16"}]}}]})
        self.assertEqual((result["used"], result["legacy"], result["state"]), (0, 1, "warning"))

    def test_broader_network_consumes_all_allocation_slots(self) -> None:
        result = self.network_headroom({"broad": [{"IPAM": {"Config": [{"Subnet": "198.51.100.0/24"}]}}]})
        self.assertEqual((result["used"], result["free"], result["state"]), (16, 0, "critical"))

    def test_network_containing_pool_consumes_all_intersecting_slots(self) -> None:
        result = self.network_headroom({"inverse": [{"IPAM": {"Config": [{"Subnet": "198.51.100.0/23"}]}}]})
        self.assertEqual((result["used"], result["free"], result["state"]), (16, 0, "critical"))

    def test_large_pool_gap_counts_overlaps_without_materializing_slots(self) -> None:
        values = {
            "CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_COUNT": "1",
            "CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_0_BASE": "240.0.0.0/8",
            "CI_FLEET_DOCKER_DEFAULT_ADDRESS_POOL_0_SIZE": "29",
            "CI_FLEET_DOCKER_NETWORK_RESERVE_SUBNETS": "1",
        }
        networks = {
            "broad": [{"IPAM": {"Config": [{"Subnet": "240.0.0.0/8"}]}}],
            "duplicate": [{"IPAM": {"Config": [{"Subnet": "240.0.0.0/9"}]}}],
        }
        result = self.network_headroom(networks, values)
        self.assertEqual((result["configured"], result["used"], result["free"]), (1 << 21, 1 << 21, 0))

    def test_network_removed_during_inspection_is_skipped_after_refresh(self) -> None:
        listings = iter(("vanished\nmanaged\n", "managed\n"))
        def run(args):
            if args[:3] == ["docker", "network", "ls"]:
                return health.subprocess.CompletedProcess(args, 0, next(listings), "")
            if args[-1] == "vanished":
                return health.subprocess.CompletedProcess(args, 1, "", "not found")
            return health.subprocess.CompletedProcess(args, 0, json.dumps([{"IPAM": {"Config": [{"Subnet": "198.51.100.0/28"}]}}]), "")
        result = health._docker_network_headroom(run, network_policy_values(), docker_ok=True)
        self.assertEqual((result["used"], result["state"]), (1, "healthy"))

    def test_disappearing_network_retry_failure_preserves_only_policy_counts(self) -> None:
        listings = iter(((0, "vanished\n"), (1, "")))
        def run(args):
            if args[:3] == ["docker", "network", "ls"]:
                returncode, stdout = next(listings)
                return health.subprocess.CompletedProcess(args, returncode, stdout, "")
            return health.subprocess.CompletedProcess(args, 1, "", "not found")
        self.assert_unavailable_network(health._docker_network_headroom(run, network_policy_values(), docker_ok=True))

    def test_network_inspection_error_fails_closed_when_network_still_exists(self) -> None:
        def run(args):
            if args[:3] == ["docker", "network", "ls"]:
                return health.subprocess.CompletedProcess(args, 0, "broken\n", "")
            return health.subprocess.CompletedProcess(args, 1, "", "permission denied")
        self.assert_unavailable_network(health._docker_network_headroom(run, network_policy_values(), docker_ok=True))

    def test_ipv6_ipam_is_ignored_without_hiding_ipv4(self) -> None:
        networks = {
            "dual": [{"IPAM": {"Config": [{"Subnet": "2001:db8::/64"}, {"Subnet": "198.51.100.0/28"}]}}],
            "v6-only": [{"IPAM": {"Config": [{"Subnet": "2001:db8:1::/64"}]}}],
        }
        result = self.network_headroom(networks)
        self.assertEqual((result["used"], result["legacy"], result["state"]), (1, 0, "healthy"))

    def test_malformed_ipv4_ipam_fails_inspection(self) -> None:
        self.assert_unavailable_network(self.network_headroom({"broken": [{"IPAM": {"Config": [{"Subnet": "198.51.100.999/28"}]}}]}))

    def test_status_report_publishes_all_measured_network_states_without_addresses(self) -> None:
        for state in ("healthy", "warning", "critical"):
            with self.subTest(state=state):
                snapshot = {**healthy_snapshot(), "docker_network_headroom": {"configured": 16, "used": 2, "free": 14, "reserve": 1, "legacy": 1, "state": state, "subnet": "198.51.100.0/28"}}
                report = health.build_status_report(snapshot, health.evaluate(snapshot, health.Thresholds()), generated_at=1_000)
                self.assertEqual(report["docker"]["network"], {"configured": 16, "used": 2, "free": 14, "legacy": 1})
                self.assertNotIn("198.51.100", json.dumps(report))

    def test_health_contract_classifies_host_failures(self) -> None:
        cases = {
            "inode_root": (lambda s: s["disks"]["root"].update(inode_used_percent=90), "unhealthy"),
            "memory": (lambda s: s.update(memory_available_percent=8), "unhealthy"),
            "load": (lambda s: s.update(load_per_cpu=1.5), "unhealthy"),
            "swap": (lambda s: s.update(swap_used_percent=25), "warning"),
            "oom": (lambda s: s.update(recent_oom=True), "unhealthy"),
            "docker": (lambda s: s.update(docker_available=False), "unhealthy"),
            "controller": (lambda s: s["controller"].update(state="exited"), "unhealthy"),
            "restarts": (lambda s: s["controller"].update(restart_count=3), "warning"),
            "capacity": (lambda s: s.update(effective_capacity={"min": 0, "max": 0}), "unhealthy"),
            "managed_unhealthy": (lambda s: s["managed"].update(unhealthy=1), "unhealthy"),
            "stale_volume": (lambda s: s["stale"].update(volumes=1), "warning"),
            "drift": (lambda s: s["services"].update(drift="failed"), "unhealthy"),
            "timer_cleanup": (lambda s: s["timers"].update(cleanup="stale"), "warning"),
            "updates": (lambda s: s.update(failed_packages=True), "unhealthy"),
            "reboot": (lambda s: s.update(pending_reboot=True), "warning"),
            "clock": (lambda s: s.update(clock_synchronized=False), "warning"),
            "backup": (lambda s: s.update(backup="failed"), "warning"),
        }
        for check_id, (mutate, expected) in cases.items():
            with self.subTest(check_id=check_id):
                snapshot = healthy_snapshot()
                mutate(snapshot)
                report = health.evaluate(snapshot, health.Thresholds())
                self.assertEqual(report["status"], expected)
                self.assertIn(check_id, {check["id"] for check in report["checks"] if check["status"] != "ok"})

    def test_drained_host_is_maintenance_not_unhealthy(self) -> None:
        snapshot = healthy_snapshot()
        snapshot["desired_state"] = "drained"
        snapshot["controller"]["state"] = "missing"
        snapshot["effective_capacity"] = {"min": 0, "max": 0}
        report = health.evaluate(snapshot, health.Thresholds())
        self.assertEqual((report["status"], report["exit_code"]), ("maintenance", 0))

    def test_remote_reconciliation_failure_is_unhealthy(self) -> None:
        snapshot = healthy_snapshot()
        snapshot["reconciliation"] = {
            "status": "rolled_back",
            "desired_commit": "1" * 40,
            "applied_commit": "2" * 40,
            "health": "healthy",
        }
        report = health.evaluate(snapshot, health.Thresholds())
        self.assertEqual((report["status"], report["exit_code"]), ("unhealthy", 2))
        self.assertEqual(next(check for check in report["checks"] if check["id"] == "reconciliation")["status"], "critical")

        snapshot["reconciliation"] = {"status": "missing", "desired_commit": "", "applied_commit": "", "health": ""}
        report = health.evaluate(snapshot, health.Thresholds())
        self.assertEqual((report["status"], report["exit_code"]), ("warning", 1))

    def test_malformed_reconciliation_state_is_observable(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "state.json"
            path.write_text('{"status":[],"health":{},"desired_commit":[],"applied_commit":null}\n')
            reconciliation = health._reconcile_state(path)
            self.assertEqual(
                reconciliation,
                {"status": "invalid", "desired_commit": "invalid", "applied_commit": "invalid", "health": "invalid", "last_success_at": None},
            )
            snapshot = healthy_snapshot()
            snapshot["controller_id"] = "example-ci-01"
            snapshot["reconciliation"] = reconciliation
            snapshot["cpu"] = {"logical": 8, "used_percent": 10, "total_ticks": 123, "idle_ticks": 45}
            report = health.build_status_report(snapshot, health.evaluate(snapshot, health.Thresholds()), generated_at=1_000)
            self.assertEqual(report["configuration"], {"desired_commit": "", "applied_commit": ""})
            self.assertEqual(report["error"]["code"], "reconciliation_invalid")
            self.assertEqual(set(report["metrics"]["cpu"]), {"logical", "used_percent"})

    def test_capacity_history_is_resource_only_bounded_and_aggregated(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            history = Path(directory) / "capacity" / "samples.jsonl"
            snapshot = healthy_snapshot()
            snapshot.update({
                "cpu": {"logical": 8, "used_percent": 10, "total_ticks": 100, "idle_ticks": 40},
                "memory": {"total_bytes": 1000, "available_bytes": 600},
                "swap": {"total_bytes": 100, "used_bytes": 5},
                "runners": {"current": 1, "busy": 1, "maximum": 2},
                "secret": "must-not-be-recorded",
            })
            for value in snapshot["disks"].values():
                value.update(used_bytes=200, inode_used=20)
            runner_cpu = [12.5, 90.0]

            def run(args):
                output = "a" * 12 + "\n" if args[:3] == ["docker", "ps", "-q"] else f"{runner_cpu.pop(0)}%\t256MiB / 2GiB\n"
                return health.subprocess.CompletedProcess(args, 0, output, "")

            with patch.dict(os.environ, CI_FLEET_TESTING="1"):
                history.parent.mkdir(mode=0o700)
                history.write_text('{"timestamp":999999}\n' * health.CAPACITY_MAX_SAMPLES)
                history.chmod(0o600)
                self.assertTrue(health.record_capacity(history, snapshot, run=run, now=1_000_000))
                history_inode = history.stat().st_ino
                snapshot["cpu"].update(used_percent=20, total_ticks=200, idle_ticks=50)
                self.assertTrue(health.record_capacity(history, snapshot, run=run, now=1_000_030))
                self.assertLessEqual(len(history.read_text().splitlines()), health.CAPACITY_COMPACT_SAMPLES)
                self.assertEqual(history.stat().st_ino, history_inode)
                self.assertEqual(history.stat().st_mode & 0o777, 0o600)
                self.assertNotIn("must-not-be-recorded", history.read_text())
                report = health.capacity_report(history, now=1_000_030)
                pool = report["pools"]["example-ci-01"]
                self.assertEqual((pool["samples"], pool["runner_observations"]), (2, 2))
                self.assertEqual(pool["metrics"]["host_cpu_percent"], {"p50": 90.0, "p95": 90.0})
                self.assertEqual(pool["metrics"]["runner_cpu_percent"], {"p50": 12.5, "p95": 90.0})
                snapshot["runners"]["current"] = 0
                history_before_idle = history.read_bytes()
                self.assertFalse(health.record_capacity(history, snapshot, run=run, now=1_000_900))
                self.assertEqual(history.read_bytes(), history_before_idle)
                snapshot["runners"]["current"] = 1
                snapshot["cpu"].update(total_ticks=300, idle_ticks=70)
                runner_cpu.append(25.0)
                self.assertTrue(health.record_capacity(history, snapshot, run=run, now=1_000_930))
                self.assertEqual(json.loads(history.read_text().splitlines()[-1])["host"]["cpu_percent"], 80.0)

    def test_failed_cpu_probe_preserves_capacity_baseline_and_history(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "proc").mkdir()
            history = root / "capacity" / "samples.jsonl"
            snapshot = healthy_snapshot()
            snapshot["runners"] = {"current": 0}
            with patch.dict(os.environ, CI_FLEET_TESTING="1"):
                (root / "proc/stat").write_text("cpu  100 0 50 800 50 0 0 0\n")
                snapshot["cpu"] = health._cpu(root)
                health.record_capacity(history, snapshot, now=1_000_000)
                baseline = history.with_suffix(history.suffix + ".cpu")
                original = baseline.read_bytes()
                for contents in (None, "cpu bad\n", "cpu 0 0 0 0\n", "cpu -1 0 0 1\n"):
                    if contents is None:
                        (root / "proc/stat").unlink()
                    else:
                        (root / "proc/stat").write_text(contents)
                    snapshot["cpu"] = health._cpu(root)
                    snapshot["runners"]["current"] = 1
                    with self.assertRaisesRegex(ValueError, "current CPU counters are invalid"):
                        health.record_capacity(history, snapshot, now=1_000_030)
                    self.assertEqual(baseline.read_bytes(), original)
                    self.assertFalse(history.exists())
                (root / "proc/stat").write_text("cpu  150 0 50 850 50 0 0 0\n")
                cpu = health._cpu(root)
                prior = health._update_cpu_baseline(history, 1_000_060, cpu)
                self.assertEqual(prior["total_ticks"], 1000)
                self.assertEqual(cpu["total_ticks"], 1100)

    def test_capacity_prunes_inactive_history_and_ignores_incomplete_samples(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            history = Path(directory) / "capacity" / "samples.jsonl"
            missing = Path(directory) / "missing" / "samples.jsonl"
            self.assertEqual(health.capacity_report(missing, now=1_000_000)["pools"], {})
            self.assertFalse(missing.parent.exists())
            history.parent.mkdir(mode=0o700)
            valid = {
                "timestamp": 999_999, "pool": "example-ci-01",
                "host": {"memory_used_bytes": 1, "swap_used_bytes": 0, "disk_used_bytes": {"root": 1},
                         "inode_used": {"root": 1}, "cpu_total_ticks": 10, "cpu_idle_ticks": 5, "cpu_percent": 50.0},
                "runners": [{"cpu_percent": 1.0, "memory_used_bytes": 1, "memory_limit_bytes": 2}],
            }
            history.write_text(json.dumps({**valid, "timestamp": 1}) + "\n" + json.dumps(valid) + "\n")
            history.chmod(0o600)
            with patch.dict(os.environ, CI_FLEET_TESTING="1"):
                self.assertFalse(health.record_capacity(history, {"runners": {"current": 0}, "cpu": {"total_ticks": 20, "idle_ticks": 10}}, now=1_000_000))
                self.assertEqual(len(history.read_text().splitlines()), 1)
                incomplete = {**valid, "timestamp": 999_998, "host": dict(valid["host"])}
                incomplete.pop("runners")
                malformed_counters = {**valid, "timestamp": 999_997, "host": {**valid["host"], "cpu_total_ticks": "10"}}
                history.write_text(history.read_text() + json.dumps(incomplete) + "\n" + json.dumps(malformed_counters) + "\n")
                report = health.capacity_report(history, now=1_000_000)
                self.assertEqual(report["pools"]["example-ci-01"]["samples"], 1)
                self.assertFalse(health.record_capacity(history, {"runners": {"current": 0}, "cpu": {"total_ticks": 30, "idle_ticks": 15}}, now=1_000_030))
                self.assertEqual([json.loads(line) for line in history.read_text().splitlines()], [valid])
                redirected = Path(directory) / "redirected"
                redirected.mkdir(mode=0o700)
                other = Path(directory) / "other"
                other.mkdir(mode=0o700)
                redirected.rmdir()
                redirected.symlink_to(other, target_is_directory=True)
                with self.assertRaisesRegex(ValueError, "directory must be root-owned"):
                    health.record_capacity(redirected / "samples.jsonl", {"runners": {"current": 0}}, now=1_000_000)
                dangling_target = Path(directory) / "outside.jsonl"
                dangling = history.parent / "dangling.jsonl"
                dangling.symlink_to(dangling_target)
                with self.assertRaisesRegex(ValueError, "history must be root-owned"):
                    health.record_capacity(dangling, {"runners": {"current": 0}}, now=1_000_000)
                self.assertFalse(dangling_target.exists())

    def test_capacity_skips_successful_empty_runner_recheck(self) -> None:
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {"CI_FLEET_TESTING": "1"}):
            history = Path(directory) / "capacity" / "samples.jsonl"
            snapshot = healthy_snapshot()
            snapshot.update(cpu={"total_ticks": 100, "idle_ticks": 40},
                            memory={"total_bytes": 1000, "available_bytes": 600},
                            swap={"used_bytes": 0}, runners={"current": 1})
            for disk in snapshot["disks"].values():
                disk.update(used_bytes=1, inode_used=1)
            calls = []
            def run(args):
                calls.append(args)
                return health.subprocess.CompletedProcess(args, 0, "", "")
            self.assertFalse(health.record_capacity(history, snapshot, run=run, now=1_000_000))
            self.assertFalse(history.exists())
            self.assertEqual(len(calls), 1)
            self.assertEqual(calls[0][:3], ["docker", "ps", "-q"])
            with self.assertRaisesRegex(ValueError, "discovery failed"):
                health._runner_capacity(lambda args: health.subprocess.CompletedProcess(args, 1, "", ""), "example-ci-01")

    def test_capacity_rejects_unavailable_docker_filesystem(self) -> None:
        def run(args):
            return health.subprocess.CompletedProcess(args, 0, "/missing-docker-root" if args[1] == "info" else "", "")
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / "proc").mkdir()
            (Path(directory) / "proc/meminfo").write_text("MemTotal: 100 kB\nMemAvailable: 75 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n")
            with self.assertRaises(OSError):
                health.collect_capacity_snapshot({"CI_FLEET_INSTANCE": "example-ci-01"}, root=Path(directory), run=run)
            self.assertGreater(health._disk(str(Path(directory) / "missing"))["total_bytes"], 0)

    def test_capacity_rejects_invalid_memory_counters(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "proc").mkdir()
            path = root / "proc/meminfo"
            for contents in (None, "", "bad", "MemTotal: 100 kB\n", "MemTotal: 100 kB\nMemAvailable: 101 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n"):
                if contents is not None:
                    path.write_text(contents)
                with self.assertRaisesRegex(ValueError, "memory counters"):
                    health._memory_details(root, strict=True)
            path.write_text("MemTotal: 100 kB\nMemAvailable: 75 kB\nSwapTotal: 10 kB\nSwapFree: 5 kB\n")
            memory, swap = health._memory_details(root, strict=True)
            self.assertEqual(memory["available_bytes"], 75 * 1024)
            self.assertEqual(swap["used_bytes"], 5 * 1024)

    def test_capacity_rejects_redirected_ancestor_before_creation(self) -> None:
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {"CI_FLEET_TESTING": "1"}):
            root = Path(directory)
            outside = root / "outside"
            outside.mkdir()
            redirected = root / "state"
            redirected.symlink_to(outside, target_is_directory=True)
            with self.assertRaisesRegex(ValueError, "ancestor must not be a symlink"):
                health.record_capacity(redirected / "capacity/samples.jsonl", {}, now=1_000_000)
            self.assertFalse((outside / "capacity").exists())

    def test_capacity_cache_bounds_scans_and_keeps_future_history(self) -> None:
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {"CI_FLEET_TESTING": "1"}):
            history = Path(directory) / "capacity/samples.jsonl"
            snapshot = healthy_snapshot()
            snapshot.update(cpu={"total_ticks": 100, "idle_ticks": 40},
                            memory={"total_bytes": 1000, "available_bytes": 600},
                            swap={"used_bytes": 0}, runners={"current": 1})
            for disk in snapshot["disks"].values():
                disk.update(used_bytes=1, inode_used=1)
            def run(args):
                return health.subprocess.CompletedProcess(args, 0, "a" * 12 + "\n" if args[1] == "ps" else "10%\t1MiB / 2MiB\n", "")
            with patch.object(health, "_capacity_state", wraps=health._capacity_state) as scan:
                for timestamp in (1_000_000, 1_000_030, 1_000_060):
                    self.assertTrue(health.record_capacity(history, snapshot, run=run, now=timestamp, cached=True))
                self.assertEqual(scan.call_count, 1)
                # A changed file must be revalidated even within the cached interval.
                history.write_text(history.read_text() + '{"timestamp":1000060}\n[]\n')
                self.assertTrue(health.record_capacity(history, snapshot, run=run, now=1_000_090, cached=True))
                self.assertEqual(scan.call_count, 2)
                self.assertEqual(len(history.read_text().splitlines()), 4)
                snapshot["runners"]["current"] = 0
                self.assertFalse(health.record_capacity(history, snapshot, now=1_004_000, cached=True))
                self.assertEqual(scan.call_count, 3)
                self.assertFalse(health.record_capacity(history, snapshot, now=999_000, cached=True))
                self.assertEqual(len(history.read_text().splitlines()), 4)
                self.assertEqual(health.capacity_report(history, now=999_000)["pools"], {})
                self.assertFalse(health.record_capacity(history, snapshot, now=2_000_000, cached=True))
                self.assertEqual(history.read_text(), "")
                snapshot["runners"]["current"] = 1
                with patch.object(health, "CAPACITY_COMPACT_SAMPLES", 4), patch.object(health, "CAPACITY_MAX_SAMPLES", 3):
                    for timestamp in range(2_000_030, 2_000_271, 30):
                        self.assertTrue(health.record_capacity(history, snapshot, run=run, now=timestamp, cached=True))
                        self.assertLessEqual(len(history.read_text().splitlines()), 4)
                    rows = history.read_text().splitlines()
                    self.assertGreaterEqual(len(rows), 3)
                    history.write_text("\n".join([*rows, "bad", *rows]) + "\n")
                    with patch.object(Path, "read_text", side_effect=AssertionError("read the whole history")):
                        retained, dirty = health._capacity_state(history, 2_000_270)
                    self.assertTrue(dirty)
                    self.assertEqual(retained, [json.loads(row) for row in (rows * 2)[-4:]])

    def test_capacity_failure_survives_success_until_health_report(self) -> None:
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {"CI_FLEET_TESTING": "1", "CI_FLEET_ROOT_PREFIX": directory, "CI_FLEET_HEALTH_SUPPRESS_DELIVERY": "1"}):
            root = Path(directory)
            history = root / "var/lib/ci-fleet/capacity/samples.jsonl"
            args = health.argparse.Namespace(history=history, root=root)
            synchronized = health.subprocess.CompletedProcess([], 0, "yes", "")
            with patch.object(health, "_run", return_value=synchronized), patch.object(health, "collect_capacity_snapshot", side_effect=ValueError("probe failed")):
                with self.assertRaisesRegex(ValueError, "probe failed"):
                    health._capacity_sample(args)
            failure = history.parent / "failure.json"
            event = json.loads(failure.read_text())
            idle = {"cpu": {"total_ticks": 100, "idle_ticks": 40}, "runners": {"current": 0}}
            with patch.object(health, "_run", return_value=synchronized), patch.object(health, "collect_capacity_snapshot", return_value=idle):
                health._capacity_sample(args)
            self.assertEqual(json.loads(failure.read_text()), event)
            snapshot = healthy_snapshot()
            snapshot.update(capacity_failure=event)
            snapshot["services"]["capacity"] = "failed"
            local = health.argparse.Namespace(monitoring_config=root / "missing.env", output=root / "health.json", json=True)
            with patch.object(health, "collect_snapshot", return_value=snapshot), patch.object(health, "_write_report", side_effect=OSError("disk failed")):
                with self.assertRaises(OSError):
                    health._local(local)
            self.assertTrue(failure.exists())
            original_writer = health._write_report
            newer = {**event, "event": "newer-failure"}
            def write_with_new_failure(path, report):
                health._write_capacity_json(failure, newer)
                original_writer(path, report)
            with patch.object(health, "collect_snapshot", return_value=snapshot), patch.object(health, "_write_report", side_effect=write_with_new_failure):
                self.assertEqual(health._local(local), 2)
            self.assertEqual(json.loads(failure.read_text()), newer)
            snapshot["capacity_failure"] = newer
            with patch.object(health, "collect_snapshot", return_value=snapshot):
                self.assertEqual(health._local(local), 2)
            self.assertFalse(failure.exists())
            self.assertTrue(any(check["id"] == "capacity" and check.get("state") == "failed" for check in json.loads(local.output.read_text())["checks"]))

    def test_unsynchronized_capacity_sample_preserves_history(self) -> None:
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {"CI_FLEET_TESTING": "1"}):
            history = Path(directory) / "capacity/samples.jsonl"
            history.parent.mkdir(mode=0o700)
            history.write_text("preserved history\n")
            history.chmod(0o600)
            args = health.argparse.Namespace(history=history, root=Path(directory))
            with patch.object(health, "_run", return_value=health.subprocess.CompletedProcess([], 0, "no", "")), patch.object(health, "collect_capacity_snapshot") as collect:
                with self.assertRaisesRegex(ValueError, "synchronized clock"):
                    health._capacity_sample(args)
                collect.assert_not_called()
            self.assertEqual(history.read_text(), "preserved history\n")

    def test_capacity_surfaces_runner_stat_failures(self) -> None:
        snapshot = healthy_snapshot()
        snapshot.update({
            "cpu": {"logical": 8, "used_percent": 10, "total_ticks": 100, "idle_ticks": 40},
            "memory": {"total_bytes": 1000, "available_bytes": 600},
            "swap": {"total_bytes": 0, "used_bytes": 0},
            "runners": {"current": 1},
        })
        for value in snapshot["disks"].values():
            value.update(used_bytes=1, inode_used=1)
        def run(args):
            return health.subprocess.CompletedProcess(args, 0 if args[:3] == ["docker", "ps", "-q"] else 1,
                                                      "a" * 12 + "\n" if args[:3] == ["docker", "ps", "-q"] else "", "failed")
        with tempfile.TemporaryDirectory() as directory:
            history = Path(directory) / "capacity" / "samples.jsonl"
            history.parent.mkdir(mode=0o700)
            with patch.dict(os.environ, CI_FLEET_TESTING="1"):
                with self.assertRaisesRegex(ValueError, "stat collection failed"):
                    health.record_capacity(history, snapshot, run=run, now=1_000_000)

    def test_external_heartbeats_detect_missing_and_stale_active_hosts(self) -> None:
        controllers = {
            "fresh": {"state": "active", "lifecycle": "stable"},
            "stale": {"state": "active", "lifecycle": "stable"},
            "missing": {"state": "active", "lifecycle": "stable"},
            "drained": {"state": "drained", "lifecycle": "stable"},
            "retired": {"state": "disabled", "lifecycle": "retiring"},
        }
        records = {
            "fresh": {"controller": "fresh", "timestamp": 980, "status": "warning"},
            "stale": {"controller": "stale", "timestamp": 800, "status": "healthy"},
        }
        report = health.evaluate_heartbeats(controllers, records, now=1000, grace_seconds=60)
        states = {host["controller"]: host["status"] for host in report["hosts"]}
        self.assertEqual(states, {
            "fresh": "warning",
            "stale": "missing",
            "missing": "missing",
            "drained": "maintenance",
            "retired": "retired",
        })
        self.assertEqual((report["status"], report["exit_code"]), ("unhealthy", 2))
        warning = health.evaluate_heartbeats({"fresh": controllers["fresh"]}, {"fresh": records["fresh"]}, now=1000, grace_seconds=60)
        self.assertEqual((warning["status"], warning["exit_code"]), ("warning", 1))
        future = health.evaluate_heartbeats({"fresh": controllers["fresh"]}, {"fresh": {"controller": "fresh", "timestamp": 2000, "status": "healthy"}}, now=1000, grace_seconds=60)
        self.assertEqual((future["status"], future["hosts"][0]["status"]), ("unhealthy", "missing"))
        wrong = health.evaluate_heartbeats({"fresh": controllers["fresh"]}, {"fresh": {"controller": "other", "timestamp": 980, "status": "healthy"}}, now=1000, grace_seconds=60)
        self.assertEqual((wrong["status"], wrong["hosts"][0]["status"]), ("unhealthy", "missing"))

    def test_collector_detects_missed_hourly_cleanup(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "proc").mkdir()
            (root / "proc/meminfo").write_text("MemTotal: 100 kB\nMemAvailable: 75 kB\n")

            def run(args):
                output = "1s\n" if "--property=LastTriggerUSecMonotonic" in args else "success\n"
                return health.subprocess.CompletedProcess(args, 1 if args[0] == "docker" else 0, output, "")

            for age, expected in ((3900, "ok"), (7200, "ok"), (7201, "stale")):
                with self.subTest(age=age), patch.object(health.time, "clock_gettime", return_value=age + 1):
                    snapshot = health.collect_snapshot({"CI_FLEET_CONTROLLER_STATE": "disabled"}, root=root, run=run)
                    self.assertEqual(snapshot["timers"]["cleanup"], expected)
                    report = health.evaluate({**healthy_snapshot(), "timers": {"cleanup": snapshot["timers"]["cleanup"]}}, health.Thresholds())
                    self.assertEqual(report["exit_code"], 1 if expected == "stale" else 0)

    def test_collector_uses_sustained_metrics_and_all_service_units(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "proc/pressure").mkdir(parents=True)
            (root / "proc/meminfo").write_text(
                "MemTotal: 100 kB\nMemAvailable: 75 kB\nSwapTotal: 100 kB\nSwapFree: 50 kB\n"
            )
            pressure = root / "proc/pressure/memory"
            pressure.write_text("some avg10=0.00 avg60=0.05 avg300=0.20 total=1\n")
            def run(args):
                output = "yes\n" if args[0] == "timedatectl" else "failed\n" if args[:2] == ["systemctl", "show"] and args[2].endswith(".service") else "success\n" if args[0] == "systemctl" else ""
                return health.subprocess.CompletedProcess(args, 1 if args[:2] == ["docker", "info"] else 0, output, "")

            original_load, original_cpus = health.os.getloadavg, health.os.cpu_count
            health.os.getloadavg, health.os.cpu_count = lambda: (1.0, 2.0, 6.0), lambda: 2
            try:
                snapshot = health.collect_snapshot(
                    {"CI_FLEET_INSTANCE": "example", "CI_FLEET_CONTROLLER_STATE": "disabled", "CI_FLEET_HEALTH_BOOTSTRAP": "1"},
                    root=root,
                    run=run,
                )
                self.assertEqual((snapshot["load_per_cpu"], snapshot["swap_used_percent"]), (3.0, 50))
                self.assertEqual(set(snapshot["services"]), {"cleanup", "drift"})
                self.assertEqual(set(snapshot["timers"]), {"health", "cleanup", "drift"})
                (root / "etc/systemd/system").mkdir(parents=True)
                (root / "etc/systemd/system/ci-fleet-capacity.timer").write_text("fixture\n")
                (root / "var/lib/ci-fleet/reconcile").mkdir(parents=True)
                (root / "var/lib/ci-fleet/reconcile/state.json").write_text('{"status":"rolled_back","desired_commit":"","applied_commit":"","health":"healthy"}\n')
                remote = health.collect_snapshot(
                    {
                        "CI_FLEET_CONTROLLER_STATE": "disabled",
                        "CI_FLEET_CONFIG_REPOSITORY": "example/config",
                        "CI_FLEET_HEALTH_BOOTSTRAP": "1",
                    },
                    root=root,
                    run=run,
                )
                self.assertEqual(set(remote["services"]), {"capacity", "cleanup", "drift", "reconcile"})
                self.assertEqual(set(remote["services"].values()), {"ok"})
                self.assertEqual(set(remote["timers"]), {"health", "capacity", "cleanup", "drift", "reconcile"})
                self.assertEqual(remote["reconciliation"]["status"], "bootstrap")
                (root / "etc").mkdir(exist_ok=True)
                (root / "etc/debian_version").write_text("13\n")
                debian = health.collect_snapshot({"CI_FLEET_CONTROLLER_STATE": "disabled", "CI_FLEET_HEALTH_BOOTSTRAP": "1"}, root=root, run=run)
                self.assertIn("updates", debian["services"])
                self.assertIn("updates", debian["timers"])
                pressure.write_text("some avg10=0.00 avg60=0.00 avg300=0.00 total=1\n")
                self.assertEqual(health.collect_snapshot({"CI_FLEET_CONTROLLER_STATE": "disabled", "CI_FLEET_HEALTH_BOOTSTRAP": "1"}, root=root, run=run)["swap_used_percent"], 0)
                pressure.unlink()
                self.assertEqual(health.collect_snapshot({"CI_FLEET_CONTROLLER_STATE": "disabled", "CI_FLEET_HEALTH_BOOTSTRAP": "1"}, root=root, run=run)["swap_used_percent"], 50)
            finally:
                health.os.getloadavg, health.os.cpu_count = original_load, original_cpus

    def test_collector_builds_status_metrics_and_uses_controller_runner_state(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "proc").mkdir()
            (root / "proc/stat").write_text("cpu  100 0 50 800 50 0 0 0 40 10\nbtime 900\n")
            (root / "proc/meminfo").write_text("MemTotal: 1024 kB\nMemAvailable: 768 kB\nSwapTotal: 512 kB\nSwapFree: 384 kB\n")
            generated_at = [int(health.time.time())]
            proxy_available = [True]

            def run(args):
                if args[-1] == "--check-docker-socket-proxy":
                    return health.subprocess.CompletedProcess(args, 0 if proxy_available[0] else 1, "", "")
                if args[:3] == ["docker", "exec", "controller"]:
                    return health.subprocess.CompletedProcess(args, 0, json.dumps({
                        "controller": "example-ci-01", "software_version": "1" * 40,
                        "current": 2, "busy": 1, "maximum": 6, "generated_at": generated_at[0],
                    }), "")
                if args[:2] == ["docker", "info"]:
                    return health.subprocess.CompletedProcess(args, 0, "", "")
                if args[:2] == ["docker", "inspect"]:
                    outputs = {"{{.State.Status}}": "running\n", "{{.State.OOMKilled}}": "false\n", "{{.RestartCount}}": "0\n", "{{range .Config.Env}}{{println .}}{{end}}": "CI_FLEET_MIN_RUNNERS=0\nCI_FLEET_MAX_RUNNERS=6\n"}
                    if "network-cleanup-lock" in args[3]:
                        return health.subprocess.CompletedProcess(args, 0, "v1\n", "")
                    return health.subprocess.CompletedProcess(args, 0, outputs.get(args[3], ""), "")
                if args[:2] == ["systemctl", "is-enabled"] and args[-1] in {"ssh.service", "ssh.socket", "sshd.service"}:
                    return health.subprocess.CompletedProcess(args, 1, "disabled\n", "")
                if args[:2] == ["systemctl", "is-active"] and args[-1] in {"ssh.service", "ssh.socket", "sshd.service"}:
                    return health.subprocess.CompletedProcess(args, 3, "inactive\n", "")
                return health.subprocess.CompletedProcess(args, 0, "success\n", "")

            snapshot = health.collect_snapshot({
                "CI_FLEET_INSTANCE": "example-ci-01", "CI_FLEET_CONTROLLER_CONTAINER": "controller",
                "CI_FLEET_MAX_RUNNERS": "6", "CI_FLEET_HEALTH_BOOTSTRAP": "1",
            }, root=root, run=run)
            self.assertEqual(snapshot["runners"], {"current": 2, "busy": 1, "maximum": 6})
            self.assertEqual(snapshot["software_version"], "1" * 40)
            self.assertEqual(snapshot["docker_socket_proxy"], "healthy")
            proxy_available[0] = False
            unavailable = health.collect_snapshot({
                "CI_FLEET_INSTANCE": "example-ci-01", "CI_FLEET_CONTROLLER_CONTAINER": "controller", "CI_FLEET_MAX_RUNNERS": "6",
            }, root=root, run=run)
            self.assertTrue(unavailable["controller_status_valid"])
            self.assertEqual(unavailable["docker_socket_proxy"], "unavailable")
            self.assertEqual(snapshot["boot_time"], 900)
            self.assertEqual(snapshot["ssh"], "disabled")
            self.assertEqual(snapshot["memory"], {"total_bytes": 1048576, "available_bytes": 786432})
            self.assertEqual(snapshot["swap"], {"total_bytes": 524288, "used_bytes": 131072})
            self.assertAlmostEqual(snapshot["cpu"]["used_percent"], 20.0)
            generated_at[0] -= 121
            result = run(["docker", "exec", "controller", "cat", "/run/ci-fleet/status.json"])
            self.assertEqual(health._controller_status(result, "example-ci-01", 6), ({"current": 0, "busy": 0, "maximum": 6}, "unknown", False))
            stale = health.collect_snapshot({
                "CI_FLEET_INSTANCE": "example-ci-01", "CI_FLEET_CONTROLLER_CONTAINER": "controller",
                "CI_FLEET_MAX_RUNNERS": "6", "CI_FLEET_HEALTH_BOOTSTRAP": "1",
            }, root=root, run=run)
            self.assertFalse(stale["controller_status_valid"])
            stale_report = health.evaluate(stale, health.Thresholds())
            self.assertEqual(next(check for check in stale_report["checks"] if check["id"] == "controller_status")["status"], "warning")
            outbound = health.build_status_report(stale, stale_report, generated_at=int(health.time.time()))
            self.assertEqual(outbound["error"]["code"], "health_controller_status")

    def test_threshold_overrides_validate_ordering(self) -> None:
        self.assertAlmostEqual(health._timespan_seconds("3d 1h 41min 40.5s"), 265300.5)
        self.assertAlmostEqual(health._timespan_seconds("1y 2month 3w 4d 5h 6min 7.5s"), 365.25 * 86400 + 2 * 365.25 * 86400 / 12 + 3 * 7 * 86400 + 4 * 86400 + 5 * 3600 + 6 * 60 + 7.5)
        thresholds = health.thresholds_from({"CI_FLEET_HEALTH_DISK_WARN_PERCENT": "70", "CI_FLEET_HEALTH_DISK_CRITICAL_PERCENT": "85"})
        self.assertEqual((thresholds.disk_warn_percent, thresholds.disk_critical_percent), (70, 85))
        with self.assertRaisesRegex(ValueError, "disk thresholds"):
            health.thresholds_from({"CI_FLEET_HEALTH_DISK_WARN_PERCENT": "90", "CI_FLEET_HEALTH_DISK_CRITICAL_PERCENT": "80"})
        for level in ("WARN", "CRITICAL"):
            for value in ("NaN", "inf", "-inf", "1e999"):
                with self.subTest(level=level, value=value), self.assertRaisesRegex(ValueError, "invalid health threshold"):
                    health.thresholds_from({f"CI_FLEET_HEALTH_LOAD_{level}_PER_CPU": value})

    def test_human_output_is_redacted(self) -> None:
        report = health.evaluate(healthy_snapshot(), health.Thresholds())
        report["private_token"] = "SHOULD_NOT_PRINT"
        output = health.render_human(report)
        self.assertIn("HEALTHY controller=example-ci-01", output)
        self.assertNotIn("SHOULD_NOT_PRINT", output)
        snapshot = healthy_snapshot()
        snapshot["stale"].update(images=None, volumes=1)
        output = health.render_human(health.evaluate(snapshot, health.Thresholds())).splitlines()
        self.assertIn("WARNING stale_image unavailable", output)
        self.assertIn("WARNING stale_volume", output)
        self.assertEqual(health._send_status({"CI_FLEET_HEALTH_STATUS_URL": "http://unsafe.invalid"}, {"controller": {"id": "example"}}), 1)

    def test_probe_failures_are_results_and_missing_units_fail(self) -> None:
        for error in (FileNotFoundError(), health.subprocess.TimeoutExpired(["probe"], 30)):
            original = health.subprocess.run
            health.subprocess.run = lambda *args, **kwargs: (_ for _ in ()).throw(error)
            try:
                self.assertNotEqual(health._run(["probe"]).returncode, 0)
            finally:
                health.subprocess.run = original

        def missing(args):
            return health.subprocess.CompletedProcess(args, 1, "", "")

        self.assertEqual(health._unit_state(missing, "missing.service"), "failed")

    def test_controller_runtime_directory_is_writable_by_nonroot_process(self) -> None:
        dockerfile = (ROOT / "controller/Dockerfile").read_text()
        self.assertIn("install -d -o 65532 -g 65532 /run/ci-fleet", dockerfile)
        self.assertIn("USER 65532:65532", dockerfile)

    def test_status_report_contract_redaction_and_disabled_ssh(self) -> None:
        snapshot = healthy_snapshot()
        snapshot.update({
            "software_version": "1" * 40,
            "boot_time": 900,
            "ssh": "disabled",
            "cpu": {"logical": 8, "used_percent": 25.0, "total_ticks": 0, "idle_ticks": 0},
            "memory": {"total_bytes": 1024, "available_bytes": 768},
            "swap": {"total_bytes": 512, "used_bytes": 0},
            "load": {"one": 0.1, "five": 0.2, "fifteen": 0.3},
            "runners": {"current": 1, "busy": 1, "maximum": 6},
            "reconciliation": {
                "status": "failed", "desired_commit": "2" * 40, "applied_commit": "3" * 40,
                "health": "unhealthy", "last_success_at": 950,
                "message": "token=SUPER_SECRET https://private.invalid/path",
            },
        })
        snapshot["controller"]["state"] = "dead"
        for disk in snapshot["disks"].values():
            disk.update(total_bytes=4096, used_bytes=1024, inode_total=1000, inode_used=100)
        report = health.build_status_report(snapshot, health.evaluate(snapshot, health.Thresholds()), generated_at=1_000)
        self.assertEqual(report["schema_version"], 1)
        self.assertEqual(report["controller"]["ssh"], "disabled")
        self.assertEqual(report["configuration"], {"desired_commit": "2" * 40, "applied_commit": "3" * 40})
        self.assertEqual(report["runners"], {"current": 1, "busy": 1, "maximum": 6})
        self.assertEqual(report["process"]["state"], "unknown")
        self.assertEqual(report["error"], {"code": "reconciliation_failed", "message": "reconciliation failed"})
        priority = copy.deepcopy(snapshot)
        priority["reconciliation"]["status"] = "converged"
        priority["controller_status_valid"] = True
        prioritized = health.build_status_report(priority, {"checks": [
            {"id": "early_warning", "status": "warning"},
            {"id": "later_failure", "status": "critical"},
        ]}, generated_at=1_000)
        self.assertEqual(prioritized["error"]["code"], "health_later_failure")
        snapshot["reconciliation"]["last_success_at"] = 1_001
        future_success = health.build_status_report(snapshot, health.evaluate(snapshot, health.Thresholds()), generated_at=1_000)
        self.assertIsNone(future_success["reconciliation"]["last_success_at"])
        snapshot.update({"desired_state": "disabled", "controller_status_valid": False})
        snapshot["controller"]["state"] = "exited"
        snapshot["reconciliation"].update({"status": "converged", "last_success_at": 900})
        maintenance = health.build_status_report(snapshot, health.evaluate(snapshot, health.Thresholds()), generated_at=1_000)
        self.assertNotEqual(maintenance["error"]["code"], "health_controller_status")
        encoded = json.dumps(report)
        self.assertNotIn("SUPER_SECRET", encoded)
        self.assertNotIn("private.invalid", encoded)

    def test_ssh_state_requires_service_and_socket_to_be_disabled(self) -> None:
        def disabled(args):
            if args[:2] == ["systemctl", "is-enabled"]:
                return health.subprocess.CompletedProcess(args, 1, "disabled\n", "")
            if args[:2] == ["systemctl", "is-active"]:
                return health.subprocess.CompletedProcess(args, 3, "inactive\n", "")
            return health.subprocess.CompletedProcess(args, 1, "", "")

        self.assertEqual(health._ssh_state(disabled), "disabled")

        def socket_enabled(args):
            active = args[-1] == "ssh.socket"
            return health.subprocess.CompletedProcess(args, 0 if active else 1, "active\n" if active else "inactive\n", "")

        self.assertEqual(health._ssh_state(socket_enabled), "enabled")

        def sshd_enabled(args):
            active = args[-1] == "sshd.service"
            return health.subprocess.CompletedProcess(args, 0 if active else 1, "active\n" if active else "not-found\n", "")

        self.assertEqual(health._ssh_state(sshd_enabled), "enabled")
        self.assertEqual(health._ssh_state(lambda args: health.subprocess.CompletedProcess(args, 127, "", "")), "unknown")

    def test_legacy_configuration_failure_remains_critical(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "health.json"
            with (
                patch.dict(os.environ, clear=True),
                patch.object(health, "collect_snapshot", return_value=healthy_snapshot()),
                patch.object(health, "_send_heartbeat", return_value=2),
            ):
                result = health._local(health.argparse.Namespace(
                    monitoring_config=Path(directory) / "missing.env", output=output, json=True,
                ))
                report = json.loads(output.read_text())
                self.assertEqual((result, report["status"]), (2, "unhealthy"))
                self.assertEqual(report["checks"][-1], {"id": "status_delivery", "status": "critical"})

    def test_rejected_status_key_never_sends_a_request(self):
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, CI_FLEET_TESTING="1"):
            key = Path(directory) / "key"
            values = {"CI_FLEET_HEALTH_STATUS_URL": "https://status.example.invalid/v1/status",
                      "CI_FLEET_HEALTH_STATUS_KEY_FILE": str(key)}
            for size, mode in ((31, 0o600), (129, 0o600), (64, 0o640), (64, 0o700)):
                with self.subTest(size=size, mode=mode):
                    key.write_bytes(b"x" * size)
                    key.chmod(mode)
                    self.assertEqual(health._send_status(values, {"controller": {"id": "example-ci-01"}},
                                                         now=1000, opener=lambda *_a, **_kw: self.fail("sent")), 1)

    def test_status_delivery_is_signed_and_outage_is_non_disruptive(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            key = Path(directory) / "status.key"
            key.write_text("controller-key-32-bytes-long-0001\n")
            key.chmod(0o600)
            values = {
                "CI_FLEET_HEALTH_STATUS_URL": "https://status.example.invalid/v1/status",
                "CI_FLEET_HEALTH_STATUS_KEY_FILE": str(key),
            }
            report = {"controller": {"id": "example-ci-01"}, "generated_at": 1_000}
            captured = {}

            class Response:
                status = 202
                def __enter__(self): return self
                def __exit__(self, *_): return None

            def opener(request, timeout):
                captured.update(url=request.full_url, headers=dict(request.header_items()), body=request.data, timeout=timeout)
                return Response()

            with patch.dict(os.environ, CI_FLEET_TESTING="1"):
                self.assertEqual(health._send_status(values, report, now=1_000, nonce="a" * 32, opener=opener), 0)
                self.assertIn("CI-Fleet-HMAC-SHA256", captured["headers"]["Authorization"])
                expected = health.sign_headers("example-ci-01", captured["body"], key.read_bytes(), timestamp=1_000, nonce="a" * 32)
                self.assertEqual(captured["headers"]["Authorization"], expected["Authorization"])
                original = copy.deepcopy(report)
                self.assertEqual(health._send_status(values, report, now=1_000, nonce="b" * 32, opener=lambda *_args, **_kwargs: (_ for _ in ()).throw(OSError())), 1)
                self.assertEqual(health._send_status(values, report, now=1_000, nonce="c" * 32, opener=lambda *_args, **_kwargs: (_ for _ in ()).throw(health.http.client.BadStatusLine("bad"))), 1)
                self.assertEqual(report, original)
                for url in (
                    "http://status.example.invalid/v1/status",
                    "https:///v1/status",
                    "https://status.example.invalid/v1/status/",
                    "https://user@status.example.invalid/v1/status",
                    "https://:fixture@status.example.invalid/v1/status",
                    "https://status.example.invalid/v1/status?debug=1",
                    "https://status.example.invalid/v1/status#fragment",
                    "https://[bad/v1/status",
                    "https://status.example.invalid:bad/v1/status",
                ):
                    with self.subTest(url=url):
                        rejected = Mock(return_value=Response())
                        invalid = {**values, "CI_FLEET_HEALTH_STATUS_URL": url}
                        self.assertEqual(health._send_status(invalid, report, opener=rejected), 1)
                        rejected.assert_not_called()
                legacy = {"CI_FLEET_HEALTH_HEARTBEAT_URL": "https://legacy.invalid"}
                self.assertEqual(health._send_status(legacy, report), 0)
                self.assertEqual(health._send_heartbeat(legacy, report, opener=opener), 0)
                self.assertIsNone(health._NoRedirect().redirect_request(None, None, 302, None, {}, None))
                values["CI_FLEET_CONFIG_REF"] = "a" * 40
                args = health.argparse.Namespace(monitoring_config=Path(directory) / "unused",
                                                 output=Path(directory) / "health.json", json=False)
                with patch.dict(os.environ, {}, clear=True), patch.object(health, "collect_snapshot", return_value=healthy_snapshot()), \
                        patch.object(health, "load_monitoring_config", return_value=values), \
                        patch.object(health, "_send_status", return_value=0) as send:
                    self.assertEqual(health._local(args), 0)
                    send.assert_called_once()
                local = json.loads(args.output.read_text())
                self.assertEqual(local["status_reporting"]["state"], "delivered")
                self.assertEqual(local["status_reporting"]["config_commit"], "a" * 40)
                self.assertGreaterEqual(local["status_reporting"]["observed_at"], local["timestamp"])

    def test_required_status_reporting_fails_closed_without_host_local_values(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "health.json"
            monitoring = Path(directory) / "monitoring.env"
            monitoring.write_text("CI_FLEET_HEALTH_SUPPRESS_DELIVERY=1\n")
            monitoring.chmod(0o600)
            with (
                patch.dict(os.environ, clear=True, CI_FLEET_STATUS_REPORTING_REQUIRED="1", CI_FLEET_TESTING="1"),
                patch.object(health, "collect_snapshot", return_value=healthy_snapshot()),
            ):
                result = health._local(health.argparse.Namespace(
                    monitoring_config=monitoring, output=output, json=True,
                ))
                report = json.loads(output.read_text())
                self.assertEqual(result, 1)
                self.assertEqual(report["checks"][-1], {"id": "status_delivery", "status": "warning"})
                self.assertEqual(report["status_reporting"]["state"], "failed")
                self.assertGreaterEqual(report["status_reporting"]["observed_at"], report["timestamp"])

    def test_required_status_reporting_redacts_invalid_host_local_config(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "health.json"
            monitoring = Path(directory) / "monitoring.env"
            with (
                patch.dict(os.environ, clear=True, CI_FLEET_STATUS_REPORTING_REQUIRED="1", CI_FLEET_TESTING="1"),
                patch.object(health, "collect_snapshot", return_value=healthy_snapshot()),
            ):
                for contents, mode in (
                    ("not-an-env-line\n", 0o600),
                    ("CI_FLEET_HEALTH_STATUS_URL=https://example.invalid/v1/status\n", 0o644),
                    ("CI_FLEET_HEALTH_DISK_WARN_PERCENT=abc\n", 0o600),
                ):
                    monitoring.write_text(contents)
                    monitoring.chmod(mode)
                    result = health._local(health.argparse.Namespace(
                        monitoring_config=monitoring, output=output, json=True,
                    ))
                    report = json.loads(output.read_text())
                    self.assertEqual(result, 1)
                    self.assertEqual(report["checks"][-1], {"id": "status_delivery", "status": "warning"})
                    self.assertNotIn("example.invalid", output.read_text())

    def test_failed_resource_probes_do_not_report_empty_inventory(self) -> None:
        managed = {"managed_unhealthy", "managed_inactive"}
        cleanup = {"stale_container", "stale_network", "stale_volume"}
        stale = cleanup | {"stale_image", "stale_build_cache"}
        cases = (
            ("", False, set()),
            ("info", False, managed | stale),
            ("ps", False, managed),
            ("malformed", False, managed),
            ("cleanup.sh", False, cleanup),
            ("cleanup.sh", True, cleanup | {"stale_image"}),
            ("images", False, {"stale_image"}),
            ("buildx", False, {"stale_build_cache"}),
        )
        with tempfile.TemporaryDirectory() as directory, patch.object(os, "getloadavg", return_value=(0, 0, 0)), \
                patch.object(health, "_disk", return_value=healthy_snapshot()["disks"]["root"]):
            root = Path(directory)
            (root / "proc").mkdir()
            (root / "proc/meminfo").write_text("MemTotal: 100 kB\nMemAvailable: 75 kB\n")
            for failure, retention, unavailable in cases:
                with self.subTest(failure=failure, retention=retention):
                    def run(args):
                        probe = args[1] if args[0] == "docker" else Path(args[0]).name
                        if probe == failure:
                            return health.subprocess.CompletedProcess(args, 1, "private partial result", "")
                        output = "yes" if probe == "timedatectl" else ""
                        if probe == "ps" and failure == "malformed":
                            output = '{"State":"running","Status":"Up"}\nprivate partial result'
                        return health.subprocess.CompletedProcess(args, 0, output, "")

                    values = {"CI_FLEET_CONTROLLER_STATE": "disabled", "CI_FLEET_HEALTH_BOOTSTRAP": "1"}
                    if retention:
                        values["CI_FLEET_DOCKER_STORAGE_RETENTION"] = "exclusive-fleet-daemon-v1"
                    observed = health.collect_snapshot(values, root=root, run=run)
                    report = health.evaluate(observed, health.Thresholds())
                    checks = {row["id"]: row for row in report["checks"]}
                    for name in managed | stale:
                        if name in unavailable:
                            self.assertEqual(checks[name], {"id": name, "status": "warning", "state": "unavailable"})
                        else:
                            self.assertEqual(checks[name]["status"], "ok")
                    self.assertEqual(report["exit_code"], 2 if failure == "info" else int(bool(failure)))
                    external = health.build_status_report(observed, report, generated_at=1_000)
                    StatusReceiver.validate_report(external, observed["controller_id"])
                    if failure and failure != "info":
                        self.assertIn(external["error"]["code"], {f"health_{name}_unavailable" for name in unavailable})
                    self.assertNotIn("private partial result", json.dumps([report, external]))

    def test_partial_inventory_keeps_confirmed_container_failures_critical(self) -> None:
        for state, status in (("running", "Up (unhealthy)"), ("restarting", "Restarting")):
            row = json.dumps({"State": state, "Status": status})
            partial = {"State": state} if state == "restarting" else {"Status": status}
            for code, output in ((0, "malformed\n" + row), (0, row + "\nnull"), (1, row), (0, json.dumps(partial))):
                with self.subTest(state=state, code=code, output=output):
                    snapshot = healthy_snapshot()
                    snapshot["managed"] = health._managed_resources(
                        lambda args: health.subprocess.CompletedProcess(args, code, output, ""), docker_ok=True)
                    report = health.evaluate(snapshot, health.Thresholds())
                    check = next(c for c in report["checks"] if c["id"] == "managed_unhealthy")
                    self.assertEqual(report["exit_code"], 2)
                    self.assertEqual(check, {"id": "managed_unhealthy", "status": "critical", "state": "unavailable"})

    def test_inventory_timeout_keeps_confirmed_failure_without_publishing_partial_counts(self):
        timeout = health.subprocess.TimeoutExpired(["docker", "ps"], 30, output=b'{"State":"restarting","Status":"Restarting"}\n{')
        with patch.object(health.subprocess, "run", side_effect=timeout):
            managed = health._managed_resources(health._run, docker_ok=True)
        self.assertTrue(managed.get("confirmed_failure"))
        self.assertIsNone(managed["restarting"])

    def test_expired_active_resources_and_stopped_capacity_are_observable(self) -> None:
        cleanup = "KEEP container runner state=running expired=1 (routine cleanup never removes active containers)\nWOULD_REMOVE volume old expired=1\n"
        run = lambda args: health.subprocess.CompletedProcess(args, 0, cleanup, "")
        self.assertEqual(health._stale_resources(run, "example"), {"containers": 1, "networks": 0, "volumes": 1, "images": 0})

        def stopped(args):
            outputs = {
                "{{.State.Status}}": "exited\n",
                "{{.State.OOMKilled}}": "false\n",
                "{{.RestartCount}}": "0\n",
                "{{range .Config.Env}}{{println .}}{{end}}": "CI_FLEET_MIN_RUNNERS=1\nCI_FLEET_MAX_RUNNERS=2\n",
            }
            return health.subprocess.CompletedProcess(args, 0, outputs.get(args[3], ""), "")

        controller, capacity = health._container(stopped, "controller")
        self.assertEqual((controller["state"], capacity), ("exited", {"min": 0, "max": 0}))

    def test_retention_eligible_tagged_images_warn_below_disk_warning_threshold(self) -> None:
        for eligible in (False, True):
            with self.subTest(eligible=eligible):
                output = "KEEP image protected installed-or-checkpoint-release\nKEEP image recent recent-or-unknown-age\n"
                if eligible:
                    output += "ELIGIBLE image old-tagged eligible\n"
                run = lambda args: health.subprocess.CompletedProcess(args, 0, output, "")
                snapshot = healthy_snapshot()
                snapshot["disks"]["docker"]["used_percent"] = 75
                snapshot["stale"] = health._stale_resources(run, "example")
                self.assertEqual(snapshot["stale"]["images"], int(eligible))
                report = health.evaluate(snapshot, health.Thresholds())
                self.assertEqual(report["status"], "warning" if eligible else "healthy")

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "proc").mkdir()
            (root / "proc/meminfo").write_text("MemTotal: 100 kB\nMemAvailable: 75 kB\n")
            def run(args):
                output = "ELIGIBLE image tagged eligible\n" if args[0].endswith("cleanup.sh") else ""
                if args[:3] == ["docker", "images", "-q"]:
                    output = "dangling-one\ndangling-two\n"
                return health.subprocess.CompletedProcess(args, 0, output, "")
            for admitted, expected in ((False, 2), (True, 1)):
                values = {"CI_FLEET_CONTROLLER_STATE": "disabled"}
                if admitted:
                    values["CI_FLEET_DOCKER_STORAGE_RETENTION"] = "exclusive-fleet-daemon-v1"
                self.assertEqual(health.collect_snapshot(values, root=root, run=run)["stale"]["images"], expected)

if __name__ == "__main__":
    unittest.main()
