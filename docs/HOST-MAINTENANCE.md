# Host maintenance standard

An existing apt-cacher-ng server can optionally cache runner and image-build package downloads. See [APT cache setup, removal, and troubleshooting](APT-CACHE.md). Support is disabled by default and leaves operator-managed host APT settings unchanged.

Fleet hosts are generic Docker infrastructure. They must receive operating-system security fixes automatically, report health, and clean expired fleet resources and empty job networks in their configured Docker address pools. Admitted hosts also reclaim disposable image and default-builder cache storage.

## Policy

- Enable the distribution's unattended **security** upgrades.
- Do not automatically replace controller, runner, Docker major-version, kernel, or project images without repository validation.
- Schedule reboots only after draining the controller.
- Run health checks every five minutes.
- Run scoped cleanup hourly, with up to five minutes of jitter.
- Compare installed state with its pinned Git configuration every fifteen minutes.
- Never schedule `docker system prune`.
- Alert before Docker storage reaches 80%; treat 90% as critical.

## Debian host setup

Install and enable Debian's supported security update mechanism:

```bash
sudo apt-get update
sudo apt-get install -y unattended-upgrades apt-listchanges
sudo dpkg-reconfigure -plow unattended-upgrades
sudo unattended-upgrade --dry-run --debug
```

Review `/etc/apt/apt.conf.d/50unattended-upgrades` and confirm only the intended Debian security origins are enabled. Keep automatic reboot disabled; a generic CI host may still be executing a job when a package requests reboot.

## Fleet timers

Check the installed timers against the [unit tests](../scripts/test_health.py).
The worker uses separate schedules for [health](HEALTH-MONITORING.md),
[capacity](CAPACITY-TELEMETRY.md), cleanup, drift and reconciliation.
Drift compares installed state with the pinned commit. Reconciliation can
apply a newly approved configuration.

Test health and drift first. Preview cleanup with the same protected
environment as the applying service.

```bash
sudo systemctl start ci-fleet-health.service
sudo systemctl start ci-fleet-drift.service
sudo journalctl -u ci-fleet-health.service --since today
sudo journalctl -u ci-fleet-drift.service --since today
sudo systemd-run --wait --pipe --collect \
  --property=User=root \
  --property=EnvironmentFile=/etc/ci-fleet/ci-fleet.env \
  --property=WorkingDirectory=/opt/ci-fleet/current \
  /opt/ci-fleet/current/scripts/cleanup.sh
```

This transient service runs a dry-run with the same root-owned rendered
environment and working directory as the applying cleanup service. After
reviewing its candidates, run `sudo systemctl start ci-fleet-cleanup.service`.

## Docker storage retention

Storage removal is disabled unless reviewed schema-v3 controller policy contains:

```json
{"docker_storage_retention": {"exclusive_fleet_daemon": true}}
```

First activate an engine advertising `docker_storage_retention`, then introduce
this field in a separate reviewed configuration change. The renderer rejects
unsupported engines and renders `CI_FLEET_DOCKER_STORAGE_RETENTION=exclusive-fleet-daemon-v1`.
Do not edit the rendered environment to enable cleanup. The example configuration
leaves this admission absent.

Admission asserts that the entire daemon's project images and default-builder
cache belong to disposable ordinary CI. It requires an isolated fleet daemon,
the current credential-free socket proxy, and no independent Docker writers.
Inventory existing storage before admitting a host. Unknown or persistent images
must be removed from this daemon or explicitly marked
`io.randomdevelopment.ci-fleet.retention=keep`. A project/name prefix or Docker's
reclaimable estimate does not establish this admission. Shared application
daemons, persistent workload images, remote builders, and asynchronous
orchestrators do not qualify. Custom Buildx builder volumes remain outside this
policy.

The hourly service starts reclamation at 70% Docker filesystem use and
targets 65%. Protected and recent data can exceed that target. Size the host
for at least seven days of image and cache growth. Image age measures
creation time. Cache and image estimates can count the same layers twice.

Check the [retention rules](../scripts/cleanup_storage.py) and
[protection tests](../scripts/test_cleanup_storage.py) before investigating
a deferral. Preserve checkpoints and historical images. If proof is stale
or missing, use controlled [image recovery](MANAGED-IMAGES.md#recovery-and-retained-images).

On an admitted daemon, the documented dry-run reports each image/cache record
and its retention reason, expired resource candidates, uncertain volume
ownership, and disk thresholds.
`ELIGIBLE` means a resource qualifies if applying maintenance reaches it before
the headroom or pass limit. It does not promise Engine will reclaim that record
or its reported size. A dry-run changes no resources or coordination markers.
Without storage admission, cleanup reports that retention is disabled and skips
image/cache accounting. Container diagnostics use a separate inventory that
includes inactive containers.

Use disk-backed space for Docker uploads. Check the
[proxy tests](../controller/docker_socket_proxy_spool_test.go) for upload
limits and [maintenance cases](../scripts/test_cleanup_networks.py) for
coordination with active clients. A failure in storage accounting can follow
a completed network pass. Inspect each outcome independently.

An interrupted removal can block further mutations until the next boot.
Preserve uncertainty markers. Follow the [reboot procedure](#reboot-procedure)
before rebooting. A time or count limit can leave work for the next pass.

The service reports measured filesystem use rounded up to whole percentages after
applying. `COMPLETE default-builder cache prune` means the command succeeded, not
that any cache was removed or filesystem bytes were reclaimed. The engine may
retain all eligible cache to satisfy its reserve or shared references. Image
removal lines likewise do not measure reclaimed bytes. For authorized acceptance,
record Docker-filesystem used and available bytes immediately before and after
the applying pass, accounting for unrelated filesystem activity. Docker's
human-readable reclaimed-space output (not forwarded by this service) and
image/cache estimates are not a net filesystem measurement. Unchanged percentages
can hide a byte-level change. Without byte measurements, reclamation is unknown,
not zero; positive reclaimed bytes alone do not prove sufficient headroom.
Command completion, measured reclamation and the maintenance target are separate
facts. `COMPLETE` can coexist with `DEFER storage headroom-insufficient` after a
successful command, including one that reclaimed nothing. A budget deferral can
also follow earlier removals. Do not read `DEFER` alone as proof that nothing ran.
If protected or recent resources prevent reaching 65%, the service reports
insufficient headroom and retains them. The next timer can continue a count-limited
pass. This policy
cannot guarantee headroom when protected storage or seven days of workload
growth exceed disk capacity. Measure growth and increase capacity or reduce
the admitted workload rather than bypassing the upgrade gate.

## Workload leftovers and activation proof

Cleanup reports Compose workload containers even when they lack fleet expiry
labels. It reads these labels for optional GitHub diagnostics:

- `io.randomdevelopment.ci-fleet.repository`, the full repository identity;
- `io.randomdevelopment.ci-fleet.run-id`;
- `io.randomdevelopment.ci-fleet.run-attempt`.

The host queries the exact run attempt with its short-lived App installation
token. This requires existing App access to read Actions runs. No permission
change is performed automatically. Lookup is bounded to 20 distinct attempts
and five seconds, including token acquisition, leaving time for health's Docker
inventory checks. Missing labels, unavailable credentials, API errors, and exhausted
lookup budgets produce an unknown status. The report contains container IDs and
status, never credentials. Compose names and age do not infer repository/run
ownership. A completed attempt produces `terminal-run-leftover`, including
successful, failed, cancelled, and timed-out attempts.

This diagnostic does not authorize removal of those workloads. Existing inactive
fleet-owned resources still require their explicit managed/instance/expiry
contract. Unlabelled volumes remain intact. Running leftovers continue to defer
maintenance. Stopping new job admission can let already admitted work finish
naturally, but does not prove the daemon becomes idle. Preexisting runnable
leftovers and still-running idle runners can prevent that window indefinitely;
pressure or a terminal workflow does not authorize their retirement.
Any later host teardown that stops workloads must independently
verify repository, run attempt, task, shard, and resource ownership through a
concurrency-safe lifecycle contract. A forged label or terminal run alone is
insufficient.

Inert validation includes real Docker fixtures after success, failure, client
cancellation, and an elapsed task timeout with no project teardown. The fixture
checks the client and container exit codes before cleanup. Host cleanup must
remove only those expired inactive fixtures and leave no container, network, or
volume residue. Unit coverage separately checks age, rollback protection, pass
limits, uncertain requests, and reported terminal attempts.

Before treating an admitted host as verified, retain a sanitized dry-run and
an applying service journal, measure actual headroom afterward, wait for the next
scheduled pass, and verify that later reconciliation passes the existing disk
gate. Prove running and unknown-owned leftovers survive. If the host is already
above 80%, its installed engine cannot bootstrap this feature through an upgrade
that fails admission. Any initial scoped recovery requires separate operator
authorization. Repository validation does not apply policy or delete live
resources.

## Network reclamation

Use the [managed dry-run](#fleet-timers) to review the rendered address pools.
An empty network in those pools can be removed after ten minutes even without
fleet labels. Keep persistent networks out of those pools. Outside them,
explicit instance and expiry labels still matter.

The [cleanup tests](../scripts/test_cleanup_networks.py) cover the creation
grace period, subnet boundaries, protected networks, stopped containers and
attachment races. The [proxy tests](../controller/docker_socket_proxy_test.go)
cover the shared maintenance lock. Route every ordinary job through the proxy.

For HTTP 413 on `/build`, reduce the context with `.dockerignore`. Allow up to
2 GiB of temporary space for the [two concurrent uploads](../controller/docker_socket_proxy_build_test.go).

An active installer, an unknown workload or an unresolved Docker request can
defer cleanup. Inspect the protected `inflight/<boot-id>/` and
`removals/<boot-id>/` directories under `/run/lock/ci-fleet/`.
Restarting a container cannot resolve an uncertain operation. Never delete
current-boot markers. On an authorized host reboot the new boot ID lets
cleanup distinguish earlier requests.

This coordination applies to an isolated ordinary Docker/Compose fleet. It
does not make direct host-root Docker requests outside the proxy atomic.
Cleanup defers on an active or unknown Swarm state because Swarm can create
tasks asynchronously after an API response. Do not use this reclamation policy
on a daemon with independent API writers or other asynchronous orchestrators.
The direct runner uses the shared directory and `DOCKER_HOST` so it can reconnect
after the proxy rebinds its socket. `/var/run/docker.sock` remains available for
explicit-path clients. Such clients and nested socket-file mounts can retain an
old inode across a proxy restart, which can interrupt their job. Controller-only
restarts leave the independent proxy running.

Repeated endpoint conflicts defer the affected network. Investigate persistent
errors in the cleanup service and check the [controller admission signal](HEALTH-MONITORING.md).

## Reboot procedure

1. Merge and apply a reviewed desired-state change setting the controller to `drained`, or otherwise pause the controller and wait for zero managed runners.
2. Confirm no managed runner container is active.
3. Apply updates and reboot.
4. Confirm Docker, disk, time synchronization, DNS, and outbound GitHub connectivity.
5. Run `scripts/install-worker-controller.sh --check` against the installed configuration commit.
6. Apply a reviewed `active` desired-state commit and confirm `MIN=0` produces no idle container.

## Dependency maintenance

Dependabot proposes updates for GitHub Actions, Go modules, and both Dockerfiles. Those pull requests must pass inert validation and be reviewed before merge. This preserves unattended host security patching without silently changing the runner control plane.

The [Dependabot verifier](../scripts/verify_dependabot_patch.py) covers only
routine upload-artifact patch updates. Merge remains manual.

Activation follows the existing [required-check cutover](https://github.com/RandomDevelopment/ci-fleet/issues/114).
Before requesting native auto-merge, enforce a trusted eligibility check at
merge time so a writer's later push cannot merge using the previous head's
eligibility. GitHub offers native auto-merge only while a pull request has a
merge requirement pending. A passing full validation check can leave the pull
request ready for manual merge when it is the sole requirement.

Review [runner and Buildx updates](../.github/workflows/update-actions-runner.yml)
against the [managed image evidence](MANAGED-IMAGES.md). A matching version
in another PR still needs independent checksum review. Use the
[upgrade procedure](DESIRED-STATE.md#check-upgrade-roll-back-and-remove)
to change the installed engine.
