# Disk pressure: observation and evidence gaps

The original [#166](https://github.com/RandomDevelopment/ci-fleet/issues/166)
proposal used engine `a56fad2c47bf6b3f80e839af69615a2b42fc1461`.
Use [disk admission](DISK-ADMISSION.md) for current behavior.

## Reuse the existing evidence

Check the [local admission decision](DISK-ADMISSION.md#local-status) for
each filesystem. Use the measurement time, even if publication is recent.
Count shared filesystems once. Check [capacity history](CAPACITY-TELEMETRY.md)
for observed load. It cannot tell you how much disk a new job can use.

[Worker snapshots](ENDPOINT-SNAPSHOTS.md#snapshot-version-1) and
[outbound reports](STATUS-REPORTING.md) have separate readers. Review
version compatibility and redaction before extending either. Keep the
observer independent of Docker and private stores.

## Cleanup is independent evidence

Follow [host maintenance](HOST-MAINTENANCE.md#docker-storage-retention), not an
observation-driven deletion rule. Suppressed admission does not prove an idle
host. Idle runners and running, restarting or paused uncoordinated leftovers can
still prevent applying maintenance. Existing installer/proxy locks, workload
checks, uncertainty and current/checkpoint image protections remain authoritative.

Distinguish these outcomes only when evidence supports them; they are not mutually
exclusive:

- **Deferred:** maintenance could not begin or continue, or the pass left its
  headroom target unmet. Preserve the reported reason: missing permission,
  protected resources and pass limits are distinct. A successful command or unit
  exit can coexist with deferred work or insufficient headroom.
- **Command completed:** a removal/prune request returned successfully. It may
  have reclaimed nothing. Text saying `REMOVE`, object counts, cache eligibility,
  Docker reclaimable estimates and timer enablement do not establish freed bytes.
- **Measured headroom change:** comparable before/after filesystem observations
  establish a net available-byte change over a stated interval. Concurrent writes
  or other cleanup prevent attributing that delta solely to one command. Rounded
  percentages can hide both small changes and continuing pressure.
- **Admission recovery:** fresh controller evidence satisfies its own recovery
  conditions. This is separate from cleanup completion, the installer's unchanged
  below-80% gate, a later applying scheduled pass, and successful reconciliation.

The existing report is text, not a new telemetry API. Do not parse it into a
fabricated structured receipt or expose raw logs. Durable sanitized outcome
publication remains a follow-up under
[#120](https://github.com/RandomDevelopment/ci-fleet/issues/120); scheduled live
retention acceptance remains [#111](https://github.com/RandomDevelopment/ci-fleet/issues/111).

## Bounded investigation of consumer stalls

[#139](https://github.com/RandomDevelopment/ci-fleet/issues/139) records build copy,
cached-layer/metadata and image-removal stalls, plus a fake-subprocess timeout.
The records also include brief I/O pressure samples and manual disk recovery;
none establishes a storage-capacity cause. A healthy proxy ping or shared-lock
count alone does not establish mutation progress or a deadlock.

A read-only evidence refresh on 2026-11-09 confirmed the consumer
[plan at tested head `04df04cf55e8640dfd99a7d3cbb84991ff6a075e`](https://github.com/RandomDevelopment/asic-testbench/blob/04df04cf55e8640dfd99a7d3cbb84991ff6a075e/scripts/ci/plan.json)
declares shard counts totaling 23; this was a sum of the pinned plan, not execution
of its expansion tool or evaluation of the consumer's current head. The GitHub
jobs API for
[run 38795110132, attempt 4](https://github.com/RandomDevelopment/asic-testbench/actions/runs/38795110132/attempts/4)
confirmed all 23 task steps succeeded and their artifact uploads failed. The
quota explanation is retained issue evidence, not inferred from those step
conclusions. The run artifact listing now returns no artifacts, so archived raw
payloads were not revalidated. Earlier timings remain attributed to the issue's
retained report, not new host measurements. No host was contacted or workload run.

For a separately authorized disposable reproduction, retain the exact source,
engine/image/tool versions and existing 23-shard plan. Compare supported cold and
warm-cache cases without global pruning, a consumer concurrency cap, capacity
changes or timeout relaxation. Record queue delay separately from checkout,
build phases, assertions, canonical cleanup and fallback cleanup. Preserve the
five-minute job ceiling and the consumer's recorded 225-second payload,
35-second fallback cleanup and two five-second termination graces. A warm rerun
or passing assertions without timely canonical completion is not acceptance.

Use existing anonymous capacity samples first; pair them with bounded,
timestamped diagnostic measurements only through separately authorized access:

| Hypothesis, not diagnosis | Evidence needed to distinguish it |
| --- | --- |
| CPU scheduling/throttling | Host interval CPU, load/CPU pressure and relevant cgroup throttling; the fake-subprocess regression is a useful non-Docker control |
| Memory pressure | Available memory, swap, memory pressure and OOM evidence aligned with the task interval |
| Space/inode exhaustion | Actual capacity/available bytes and inodes for each relevant filesystem role, with admission measurement age |
| I/O or filesystem latency | I/O pressure, bounded device latency/queue observations and phase timings; free capacity alone cannot exclude latency |
| Cache/metadata work | Cold/warm provenance, bounded Docker query/build/removal latency, image-store mode/version and context size; image record counts are not byte accounting |
| Maintenance/proxy/contention | Authorized activity timeline and request progress under the existing gates; ping success or lock counts alone cannot identify stuck requests |

Stop at the unchanged workload/diagnostic deadlines and retain missing evidence
as missing. Complete exact-head results, cleanup and applicable migration proof
remain necessary. Do not publish private paths, device inventories, addresses,
job logs or raw command output in this repository, or join anonymous telemetry to
job identities. As of 2026-11-09, no accessible exclusively allocated execution
machine was confirmed for this work; full exact-source `local_validate.py`
acceptance and live reproduction were blocked, not waived.

## Follow-up boundaries

Existing [#50](https://github.com/RandomDevelopment/ci-fleet/issues/50) history can
inform growth, but cannot alone justify a numeric absolute reserve or resume
threshold. See [capacity evidence limits](CAPACITY-TELEMETRY.md#disk-pressure-evidence-limits).
[#118](https://github.com/RandomDevelopment/ci-fleet/issues/118) owns a reviewed
snapshot extension; [#121](https://github.com/RandomDevelopment/ci-fleet/issues/121)
owns eventual read-only presentation. Neither is implemented by this note.

[Template #49](https://github.com/RandomDevelopment/ci-fleet-config-template/issues/49)
tracks pending adoption guidance for the #166 producer and its observation/versioning
gaps. Update that record with the final reviewed and actual merged engine identities
when available; tracking does not establish implementation or acceptance. Existing
[template #44](https://github.com/RandomDevelopment/ci-fleet-config-template/issues/44)
tracks cleanup/recovery guidance; do not duplicate it or confuse issue tracking
with a published template release, adopter promotion or live-host acceptance.
