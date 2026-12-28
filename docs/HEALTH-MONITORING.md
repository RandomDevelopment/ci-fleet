# Fleet health monitoring

Every managed controller runs a redacted local health check every five minutes. An external monitor must also detect a host that cannot report because it is offline.

## Local check

```bash
sudo /opt/ci-fleet/manager/current/scripts/healthcheck.sh
sudo /opt/ci-fleet/manager/current/scripts/healthcheck.sh --json
sudo cat /var/lib/ci-fleet/health/latest.json
```

Exit codes are `0` for healthy or intentional maintenance, `1` for warning, and `2` for unhealthy. The JSON schema is versioned and the latest result is replaced atomically. It contains controller identity, desired lifecycle state, status, timestamp, and redacted check results only.

See the [health evaluator](../scripts/health.py) for the current checks
and the [health tests](../scripts/test_health.py) for expected outcomes.

If Docker inventory, cleanup preview, image listing or Buildx inspection
fails, the affected resource checks report a warning with
`state: unavailable` and omit the counts. A successful empty inventory
reports zero. A Docker outage or a confirmed unhealthy or restarting
container remains critical even when the inventory is incomplete. If the signed status report
selects an unavailable count as its error, the code ends in `_unavailable`.

Missing portable managed-image proof blocks cleanup accounting. Health and
cleanup cannot repair that proof. Installed drift reports
`managed_image_bindings` when candidate hydration cannot reuse protected proof.
Use separately authorized installer preparation for fresh proof, then rerun the
checks. Health success alone does not establish image content or native acceptance.
See [managed image verification](MANAGED-IMAGES.md).

It reports but never prunes, restarts, or repairs resources. Project source, logs, environment values, tokens, and private keys are never included.

Local health covers the reported host and controller checks. Installer
`CHECK_OK` and reconciliation `converged` cover their local desired/applied
boundary. Verify live GitHub admission separately with the
[runner-group observer](RUNNER-GROUP-ADMISSION.md). Use successful listener
polls, capacity and job records separately when diagnosing progress.

When network inspection fails or Docker returns a malformed IPAM object,
treat usage as unknown. The
[headroom check](../controller/network_headroom_test.go) blocks new
runners while existing jobs continue. Inspect the reserve and remaining
subnets before raising capacity. The [maintenance policy](HOST-MAINTENANCE.md#network-reclamation)
also covers empty, unlabeled networks inside managed pools.

## Disk admission

Use the controller's local [disk admission status](DISK-ADMISSION.md#local-status)
to see why it has stopped accepting work. The capacity timer measures the
workspace, Docker storage, and upload spool while the controller is idle or
busy. The admission thresholds are fixed in the engine. The health warning
thresholds below still control host alerts.

## Threshold overrides and hooks

Defaults are intentionally conservative: disk and inode warning/critical at 80/90%, available memory warning/critical at 15/8%, sustained swap use under five-minute memory pressure warning/critical at 25/50%, per-CPU fifteen-minute load warning/critical at 1.0/1.5, and controller restart warning at 3.

Load limits must be finite and nonnegative. Set the warning limit below the
critical limit. Put optional overrides in `/etc/ci-fleet/monitoring.env`,
owned by root with mode `0600`.

```text
CI_FLEET_HEALTH_DISK_WARN_PERCENT=80
CI_FLEET_HEALTH_DISK_CRITICAL_PERCENT=90
CI_FLEET_HEALTH_INODE_WARN_PERCENT=80
CI_FLEET_HEALTH_INODE_CRITICAL_PERCENT=90
CI_FLEET_HEALTH_MEMORY_WARN_AVAILABLE_PERCENT=15
CI_FLEET_HEALTH_MEMORY_CRITICAL_AVAILABLE_PERCENT=8
CI_FLEET_HEALTH_SWAP_WARN_PERCENT=25
CI_FLEET_HEALTH_SWAP_CRITICAL_PERCENT=50
CI_FLEET_HEALTH_LOAD_WARN_PER_CPU=1.0
CI_FLEET_HEALTH_LOAD_CRITICAL_PER_CPU=1.5
CI_FLEET_HEALTH_RESTART_WARN_COUNT=3
CI_FLEET_HEALTH_BACKUP_CHECK=/usr/local/sbin/ci-fleet-backup-check
CI_FLEET_HEALTH_STATUS_URL=https://status.example.invalid/v1/status
CI_FLEET_HEALTH_STATUS_KEY_FILE=/etc/ci-fleet/secrets/status-reporting.key
```

The backup hook must be an absolute, executable, root-owned file that is not group- or world-writable. Its output is discarded; only its exit status is reported. Status delivery requires HTTPS and a unique 32-128 byte root-owned key file with mode `0600`. The installer never creates, prints, commits, or removes host-local monitoring credentials, so rollback preserves them. Delivery failures are warnings and never block runners or reconciliation.

See [authenticated controller status reporting](STATUS-REPORTING.md) for the v1 schema, request authentication, receiver, retention, API, and threat model.

## External missed-report detection

The authenticated receiver stores each controller's `generated_at` and returns it through the read-only API. An external monitor compares the latest report with reviewed desired controller inventory and treats an active controller with no report inside the grace period as unhealthy. Drained or disabled lifecycle state remains a desired-state decision, not something an absent controller can assert.

The legacy file-based `health.py heartbeats` evaluator remains available for existing integrations, but new deployments should consume the authenticated API described in [STATUS-REPORTING.md](STATUS-REPORTING.md). During upgrade, a configured legacy heartbeat continues until `CI_FLEET_HEALTH_STATUS_URL` is present; provision and verify the authenticated receiver before removing the legacy settings.

## Evaluate reliability offline

Use [reliability.py](../scripts/reliability.py) for one reviewed worker and
one ordinary CI route at a time. The report evaluates saved observations.
It has no scheduler, delivery hook, repair action or GitHub client. Existing
health timers, signed status reports and receiver settings stay unchanged.

### Worker collection

Host access and periodic collection require separate authorization. On an
approved worker, run the following command from a trusted engine checkout
with the privileges needed to read protected local files and Docker.

```bash
python3 -B scripts/reliability.py worker --controller example-ci-01
```

Keep the output private. The collector reads installation and rendered
settings, the last health report, boot time, controller status, cleanup
diagnostics and Docker metadata. It counts terminal `listener: ` lines in
the current container's last ten minutes of stderr. Raw log text stays on
the host. Each Docker read has a five-second limit and a 64 KiB output cap.
Unavailable or oversized logs leave the count unknown. Rotation, driver
retention and container replacement can hide older failures. Verify stderr
capture and retention before relying on the count.

The command reads the existing health file without starting the health
service. It requires synchronized clock evidence and health at most six
minutes old. It can still count failures while a controller is restarting.
Cleanup records depend on the [worker observer](WORKER-VIEWS.md) and a
recorded event. An absent record leaves cleanup unknown. Do not enable
the observer solely to clear an unknown result.

### Operator collection and replay

Use an approved private collector with synchronized time. Sample about once
a minute and retain at least twelve minutes. Keep the worker, workflow
route and approved configuration fixed within each history. Protect the
history like the private [admission reports](RUNNER-GROUP-ADMISSION.md).
The collector supplies a JSON object with a `samples` array in increasing
time order, up to 2 MiB total. Each entry has the following fields.

| Field | Value |
| --- | --- |
| `observed_at` | UTC epoch seconds when the collector assembled this sample |
| `worker` | Private worker command output, or null if unavailable |
| `admission` | Saved `observe_admission.py admission` report for the reviewed pool and group, less than five minutes old |
| `jobs` | Array of `observe_admission.py job` reports for exact run attempts on this route, including assignments observed since the previous sample |
| `coverage` | Use `complete` only after an unfiltered group read and complete enumeration of the monitored attempts and assignments. Use `filtered` or `unknown` otherwise |
| `routing_verified` | Set true only after verifying each workflow at its source commit, the exact single capability label, group eligibility, prerequisites and approval gates |
| `pending_without_jobs` | Optional distinct count of pending workflow attempts without job records |

For example, with separately authorized inputs, assemble one entry using
the original reports. Leave the sample incomplete until coverage and routing
have been verified. Append each entry to the private history under the
collector's lock and replace the history atomically.

```bash
jq -n --slurpfile worker worker.json --slurpfile policy admission.json \
  --slurpfile jobs jobs.jsonl \
  '{observed_at: (now | floor), worker: $worker[0], admission: $policy[0],
    jobs: $jobs, coverage: "unknown", routing_verified: false}'
```

The collector owns workflow discovery and these two attestations. Never
substitute listener demand, a queue from another pool, or pending workflows
for eligible jobs. Preserve failed reads and gaps. Use an empty array only
when the observed job set was empty. The attempt observer reports
`only_expected_label` for a single exact label. A label alone cannot prove
that a workflow can use the group.

Run the evaluator on the operator machine with the reviewed commit already
present locally. It requires no observation token.

```bash
python3 -B scripts/reliability.py report \
  --config-repo /path/to/reviewed-config \
  --commit 1111111111111111111111111111111111111111 \
  --pool example-pool --group-id 17 --label docker-ci \
  --controller example-ci-01 --history /path/to/private/history.json
```

### Interpret and deliver the result

The report lists controlled alert codes, suggested actions and aggregate
measurements. Exit 1 means at least one alert. Exit 2 means invalid or
incomplete evidence without an alert. Exit 0 means no alert with all
monitored signals available. Inspect `unknown` even when an alert fired.
Missing data never confirms recovery.

Use the [evaluator](../scripts/reliability.py) for alert thresholds and
[admission tests](../scripts/test_observe_admission.py) for timing cases.
Compare restarts within one container generation. Spare capacity alone
cannot prove GitHub offered a job. A queue stall needs continuous evidence
of an eligible, unassigned job and available capacity on the same route.
Inspect gaps, stale samples and changes of revision before acting.
Check [maintenance guards](HOST-MAINTENANCE.md) for a cleanup deferral.
An isolated deferral may be intentional.

After separate approval, have the external monitor deduplicate by private
target and alert code, route only the aggregate report to the approved
destination, and track missed or incomplete samples separately. Test delivery,
recovery and suppression during maintenance with synthetic records first.
Keep worker access, GitHub read credentials and delivery credentials separate.
A warning authorizes no retry, cleanup, restart or capacity change.

## Operations

- **Disk/inodes:** inspect fleet-labelled resources and run `scripts/cleanup.sh` in report mode first. Never use global Docker prune.
- **Docker/controller:** drain if possible, inspect Docker and controller journals, then apply only reviewed desired state.
- **Drift/timer failure:** run the named service manually and `install-worker-controller.sh --check`; repair by applying the reviewed pinned configuration, not by editing rendered files.
- **Memory/OOM/load:** let active jobs drain, inspect kernel evidence, and adjust reviewed infrastructure capacity or runner resources.
- **Updates/reboot:** drain before rebooting; verify all timers and the health result afterward.
- **Missed heartbeat:** verify the receiver first, then use the provider console or out-of-band access. Inbound SSH is not required.
- **Add/replace:** enroll the logical controller through reviewed private desired state, configure its host-local heartbeat credential, and verify a fresh external record before relying on it.
- **Retire:** set lifecycle/state through reviewed desired state first. Delete no host, runner, or production resource without separate authorization.
