# Worker snapshots

Use the [worker views](WORKER-VIEWS.md) to read the local export.
Verify publication and uninterrupted CI on an authorized host.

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

See the [validator](../scripts/endpoint_snapshot.py) for allowed fields
and [source adapters](../scripts/endpoint_snapshot_sources.py) for provenance.

Upgrade readers before extending the published source set. An older producer
can omit new evidence. Keep unsupported or missing observations distinct from
a measured zero. A failed read may leave a last success with its original
timestamp. Compare it with the verified installation before relying on it.

A running process cannot establish listener readiness. Check the last
successful poll. Key presence cannot establish authentication or owner
confirmation. Keep credential contents, raw health details and individual
capacity samples out of the export.

Compare applied policy, running revision, selected release and verified image
bindings separately. If the controller status read fails, health can substitute
zero runner counts and a configured revision. Failed managed and stale resource
checks omit their counts. Treat missing evidence as unknown.

Use [local disk status](DISK-ADMISSION.md#local-status) for measurements.

## Durable failure evidence

A reboot can lose events that never reached the persistent export. Check
the original occurrence time. A repeated observation does not refresh it.
A cleanup deferral can follow completed operations in the same pass.
A successful systemd unit result alone cannot establish convergence.

Check [worker diagnostics](WORKER-VIEWS.md#diagnose-a-worker-failure) and the
protected transaction record before declaring recovery.

## Protected publication

The base `/var/lib/ci-fleet-observer` and its `exports` child must already be root-owned with the dedicated observer GID and mode `0750`. The existing private `/var/lib/ci-fleet` and `/etc/ci-fleet` trees keep their permissions.

Keep the export directory dedicated to `endpoint.json` and `jobs.json`.
Never serve the temporary files or change permissions to bypass a rejection.

## Worker job history

Treat an unclean shutdown, dropped observations or an incomplete generation
as a gap in coverage. Local observation time can differ from the event time.
An opaque scale-set job ID cannot identify an Actions REST job by itself.

Use the separate [runner-group and job observer](RUNNER-GROUP-ADMISSION.md)
for live GitHub policy and exact-attempt REST evidence. Snapshot convergence,
listener demand, and worker job activity each retain their own scope and time.

A directly observed running job can be current even when overall coverage
is unknown. Check pending changes, omitted active jobs, listener freshness
and the export generation before concluding that a worker is idle.
