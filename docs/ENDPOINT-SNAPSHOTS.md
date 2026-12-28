# Worker snapshots

This is the read-only worker snapshot contract for [#118](https://github.com/RandomDevelopment/ci-fleet/issues/118) under the accepted [endpoint UI design](ENDPOINT-UI-DESIGN.md). The repository provides one privileged publication command and an authenticated file reader used by the [worker views](WORKER-VIEWS.md). Packaging, service activation, and live-host acceptance remain in #122. Bootstrap still uses its temporary authenticated callback. Reconciliation captures the desired engine only after existing validation and the opt-in independent configuration-approval check.

## Producer and consumer interfaces

The privileged publication entrypoint requires an already prepared export tree and an existing observer group:

```bash
sudo python3 scripts/endpoint_snapshot.py \
  --controller example-ci-01 \
  --observer-group ci-fleet-observer
```

Supply the backend bearer through the approved credential mechanism.
Keep publication failures isolated from CI and reconciliation.

## Snapshot version 1

The [source definitions and validator](../scripts/endpoint_snapshot.py)
specify the envelope, field allowlists, identity checks and freshness windows.
The [snapshot tests](../scripts/test_endpoint_snapshot.py) exercise producer
and reader compatibility, malformed fields, retention and clock changes.
See the [source adapters](../scripts/endpoint_snapshot_sources.py) for
provenance and the [worker views](WORKER-VIEWS.md) for interpretation.

Upgrade readers before extending the published source set. An older producer
can omit new evidence. Keep unsupported or missing observations distinct from
a measured zero. A failed read may leave a last success with its original
timestamp. Compare it with the verified installation before relying on it.
A rendered policy that disagrees with the installed controller
state, scale set, runner limit or capacity budget invalidates the previous
configuration observation and its timestamps.

A running process cannot establish listener readiness. Check the last
successful poll. Key presence cannot establish authentication or owner
confirmation. Keep credential contents, raw health details and individual
capacity samples out of the export.

Compare applied policy, running revision, selected release and verified image
bindings separately. If the controller status read fails, health can substitute
zero runner counts and a configured revision. Failed managed and stale resource
checks omit their counts. Treat missing evidence as unknown.

The failure projection records blocked and unknown disk-admission decisions
when demand calls for additional runners. It does not export disk measurements
or thresholds. Counts or health severity cannot substitute for the admission
decision. The
[disk-pressure observation note](DISK-PRESSURE-OBSERVATION.md) records the
current-source evidence limits and non-normative proposal for #166/#118/#120.
Snapshot v1's listener poll evidence does not describe disk admission.

## Durable failure evidence

A reboot can lose events that never reached the persistent export. Check
the original occurrence time. A repeated observation does not refresh it.
A cleanup deferral can follow completed operations in the same pass.
A successful systemd unit result alone cannot establish convergence.

The [source tests](../scripts/test_endpoint_snapshot_sources.py) cover
identity changes, unavailable Docker data and stale observations.
Check [worker diagnostics](WORKER-VIEWS.md#diagnose-a-worker-failure) and the
protected transaction record before declaring recovery.

## Protected publication

The base `/var/lib/ci-fleet-observer` and its `exports` child must already be root-owned with the dedicated observer GID and mode `0750`. The existing private `/var/lib/ci-fleet` and `/etc/ci-fleet` trees keep their permissions.

Keep the export directory dedicated to `endpoint.json` and `jobs.json`.
Never serve the temporary files or change permissions to bypass a rejection.
See the [store](../scripts/endpoint_snapshot_store.py) and its
[filesystem tests](../scripts/test_endpoint_snapshot_store.py) for locking,
size limits, ownership, ACLs, interrupted publication and atomic replacement.

## Worker job history

The [controller history tests](../controller/job_history_test.go) cover
retention and event loss. The [publication tests](../scripts/test_endpoint_jobs.py)
cover the bounded job projection and its relationship to the endpoint export.

Treat an unclean shutdown, dropped observations or an incomplete generation
as a gap in coverage. Local observation time can differ from the event time.
An opaque scale-set job ID cannot identify an Actions REST job by itself.

Use the separate [runner-group and job observer](RUNNER-GROUP-ADMISSION.md)
for live GitHub policy and exact-attempt REST evidence. Snapshot convergence,
listener demand, and worker job activity each retain their own scope and time.

A directly observed running job can be current even when overall coverage
is unknown. Check pending changes, omitted active jobs, listener freshness
and the export generation before concluding that a worker is idle.

## Verification

```bash
python3 scripts/test_endpoint_snapshot.py
python3 scripts/test_endpoint_snapshot_sources.py
python3 scripts/test_endpoint_snapshot_store.py
python3 scripts/test_endpoint_jobs.py
(cd controller && go test -v -run 'TestJob(History|Observer)')
```

The job fixtures report allocated and logical bytes and elapsed write times in the test output. The focused tests cover source identity, timestamp provenance, missing or invalid evidence, redaction, unknown and stale states, authentication before file access, protected permissions and paths, interrupted publication, and bounded subprocess and file reads. The repository's [full validation](LOCAL-VALIDATION.md) records test durations and stage logs. Private-directory provisioning, the controller mount, publisher activation, and live runner and reconciliation continuity during observation failures require #122 acceptance on an approved host.
