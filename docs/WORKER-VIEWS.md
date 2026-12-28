# Read-only worker views

The ordinary-CI worker UI reads the protected `endpoint.json` and `jobs.json`
exports described in the [worker snapshot contract](ENDPOINT-SNAPSHOTS.md).
The [endpoint UI design](ENDPOINT-UI-DESIGN.md) defines the access and
isolation boundary. The managed worker installer can enable the packaged
observer after capability rollout and gateway preparation.

## What the views show

- **Overview.** Applied lifecycle and policy, busy and current runners,
  configured and reviewed limits, reported problems, and observation times.
  The effective configuration can record an intentional drain or disablement.
  Snapshot v1 has no live admission decision or gate reason for maintenance,
  disk, network reserve, authentication, or inspection. Check results and
  spare runner slots cannot establish readiness.
- **Jobs.** Filter retained observations by repository, recorded state, and
  result. Running activity depends on fresh publisher and listener evidence
  for the matching export. Pending publisher gaps have their own evidence
  time. Exported gaps and omitted records remain visible. Clock uncertainty
  leaves terminal results available with their original evidence. Elapsed
  time identifies the local start and whether the finish came from the source
  or a local completion observation. A runner exit can mark a job only when
  the current authenticated listener session recorded a single verified
  assignment to the watched runner. An unmatched exit stays runner-only.
  GitHub run links use the validated owner, repository, and workflow run ID.
- **Health.** The five-minute health report supplies check outcomes, including
  subnet headroom, OOM evidence, controller restarts, and timer checks. It does
  not supply numeric values for those checks. For a managed or stale resource
  warning, check the [local report](HEALTH-MONITORING.md#local-check) to
  distinguish a failed inventory from a measured count. Anonymous seven-day capacity
  percentiles cover the exported CPU, memory, swap, disk, and inode metrics.
  The latest included sample has its own timestamp. Capacity samples run
  every 30 seconds while runners are active and pause at idle.
- **Configuration.** Compare desired and applied commits and engine revisions,
  manager and runtime selections, the running controller, resource limits,
  and routing. The desired-engine observation records validation of the
  approved configuration. Individual review records are unavailable.
  Local image binding verification has its own time and revision.
- **Enrollment.** Installation, credential presence, successful
  authentication, scale-set match, listener polling, signed reporting, and
  owner confirmation each have separate evidence. A GitHub App owner must
  confirm visibility. The export has no durable confirmation of that step.

During a controller or Docker outage an available observer can still serve
the views. A retained value shows its original time and last-success status.
An unavailable or invalid export leaves the relevant view navigable with
unknown observations. A missing metric does not show as zero or passed.

## Diagnose a worker failure

Open **Worker diagnostics** in Health or Configuration. Expand a code for
the component, transaction phase when known, occurrence times, evidence
timestamp, freshness, recovery, and runbook. First and last occurrence refer
to the retained observations for a code across the worker. They do not delimit
an outage. A recent publisher timestamp cannot make an old failure current.
An empty or unavailable source leaves recovery unknown.

In Configuration, compare the applied configuration and engine with the
selected runtime, the manager selection, the controller process's report,
and the image revision on the actual container. Docker can inspect a
restarting container when the controller cannot publish status. Its image
revision comes from the observed immutable image ID's metadata and does not
verify reviewed image content. The installed engine and local image
verification are separate evidence. Review the
[managed image guide](MANAGED-IMAGES.md) and its
[rebuild input constraints](https://github.com/RandomDevelopment/ci-fleet/issues/36).

A staged manager selection can leave the applied runtime at its earlier
revision. If a candidate requires a socket proxy and the manager did not
start it, the controller may restart with a Docker connection failure.
A Docker connection failure alone leaves the daemon or proxy cause unverified.
Use the [manager transition procedure](DESIRED-STATE.md#check-upgrade-roll-back-and-remove)
and compare the actual image, controller state and proxy evidence before
using a checkpoint. Docker observes the required proxy independently of
controller process status. See the [dependency failure record](https://github.com/RandomDevelopment/ci-fleet/issues/113).

A pre-transaction rejection records its known reason. A verified rollback,
an unverified rollback, and a missing outcome remain distinct. A trusted
unverified rollback can still be reported when the applied revision is
unknown. The timer can remain active and systemd can show `success` for a
retryable exit. Read the attempt state and transaction outcome for
reconciliation evidence. An
interrupted attempt can retain an in-progress state. The next automatic
same-commit attempt checks health before it reports convergence or promotes
the applied revision to last-known-good. A fetch failure preserves the
pending health check. A rejected drift repair preserves any health check
that was already pending and remains eligible for retry. Network reserve,
exhaustion, inspection failure, deferred cleanup and uncertainty after a
Docker request have separate codes. Use the
[maintenance runbook](HOST-MAINTENANCE.md) to verify the relevant guards.
Observations give no authority to delete resources.

### Share a diagnostic export

In **Preview diagnostic export**, review the exact JSON and select
**Download preview JSON**. The authenticated JSON endpoint returns the latest
projection. Both use this field list.

| Scope | Fields |
| --- | --- |
| Document | `schema_version`, `published_at`, `publisher_freshness`, `clock_state`, `observations`, `evidence` |
| Each observation | `code`, `component`, `summary`, `runbook`, `phase`, `first_observed_at`, `last_observed_at`, `evidence_at`, `freshness`, `recovery` |
| Each evidence group | `availability`, `freshness`, `evidence_at` |
| Reconciliation and systemd | `reconciliation.state`, `transaction.outcome`, `systemd.unit_result`, `systemd.timer_state` |
| Revisions | `applied.config_revision`, `applied.engine_revision`, `selected_runtime.revision`, `manager.revision`, `controller_runtime.state`, `controller_runtime.revision`, `controller_runtime.proxy_state` |

The evidence object also lists availability for `controller_failures`,
`cleanup_failures`, and `host_failures`. The export includes one observation
per retained failure code and a fixed number of reconciliation and revision
observations. It excludes credentials, environment values, private URLs,
source files, command lines, resource names, job identities, and logs.
Controller logs can include forwarded runner output. The observer gives no
access to those logs.


## Repository interface

`scripts/endpoint_ui.py` takes a validated `SnapshotReader` through
`WorkerObserver(reader)`. `ObserverServer(listener, observer)` owns an
already listening IPv4 loopback socket. The installed launcher takes that
socket from systemd. The observer reads only the existing export reader
and its bundled static assets. It does not use Docker, host probes, or
private job history.

The authenticated routes support `GET` and `HEAD`.

| Route | Response |
| --- | --- |
| `/`, `/jobs`, `/health`, `/configuration`, `/enrollment` | Worker HTML views |
| `/worker.css`, `/worker.js` | Bundled styles and polling script |
| `/api/v1/endpoint` | Snapshot v1 with derived freshness |
| `/api/v1/capacity` | Capacity evidence from the same snapshot |
| `/api/v1/diagnostics` | Bounded shareable diagnostics with `schema_version: 1` |
| `/api/v1/jobs` | Retained job history, its liveness and coverage, and up to 50 matching records |

The endpoint, capacity, and job read APIs include `read_schema_version: 1`. Job routes accept
`repository` as a case-insensitive substring of the owner and repository,
`state` as the recorded state, `result` as the recorded result, and
`cursor` from the prior page. A cursor expires when its validated export
changes, its anchor falls out of retention, or the observer restarts. A
`409` prompts the client to reload the first page. Missing or invalid
exports return `503` from the affected API. If the export directory disappears,
the Jobs page reports unavailable history and the API stops serving cached jobs.

Every request requires the backend bearer. The server caps connections at
16 and authenticated handlers at four. It allows one request per
connection, caps headers at 16 KiB with a five-second receive deadline,
and caps responses at 1 MiB with a 30-second write deadline. Responses have
no cross-origin access and use `Cache-Control: no-store`. The browser
refreshes an active view every 15 seconds, backs off to at most two minutes
when data or transport is unavailable, and pauses while hidden. The page
explains when focus pauses refresh. It resumes when focus leaves, subject
to a five-second minimum between requests and the failure backoff. Browser
polling uses the published files at their existing producer cadences.

## Enable and check the observer

Follow the [schema-v3 rollout sequence](DESIRED-STATE.md#schema-v3). After
verifying the selected runtime, include `endpoint_observation_ui: true`
in its integrated capability evidence. In a later reviewed commit, add
this block to the controller in `fleet.json`.

```json
{
  "endpoint_ui": {
    "enabled": true,
    "access_file": "/etc/ci-fleet/observer/access.json"
  }
}
```

Before applying that commit, arrange an independently approved HTTPS
gateway for fleet operators. It must authorize access to all metadata on
the endpoint, strip incoming authentication and identity headers, and
inject its separate backend bearer on every request to `127.0.0.1:80`.
It must keep the bearer out of responses and logs. Gateway provisioning
and configuration belong to the gateway operator.

Have the authorized credential process prepare `/etc/ci-fleet/observer`
with root ownership, mode `0700`, and no ACLs. Provision the backend
bearer as described in [Secrets](SECRETS.md#endpoint-observer-access).
Use root-owned mode-`0600` files with no ACLs for the bearer and both JSON
files. `access.json` contains these fixed references.

```json
{
  "backend_credential_file": "/etc/ci-fleet/observer/backend-bearer",
  "gateway_evidence_file": "/etc/ci-fleet/observer/gateway.json"
}
```

Record these assertions in `gateway.json` only after verifying the approved
gateway. Keep gateway configuration and the evidence supporting the assertions
under the gateway's own access controls.

```json
{
  "operator_access": "authenticated-authorized-https",
  "upstream": "loopback-backend-bearer",
  "client_authentication_headers": "stripped"
}
```

Use the normal worker [`--upgrade` and `--check` commands](DESIRED-STATE.md#check-upgrade-roll-back-and-remove)
with the reviewed configuration commit. An unsafe or missing access file,
unexpected unit, or occupied port blocks preparation before controller
activation. The installer leaves an incumbent listener in place. Once CI
converges, the installer enables `ci-fleet-observer.socket` and
`ci-fleet-observer-publish.timer`. Before every bind, including on reboot,
the socket checks committed desired state and the protected access files.
That check works during a Docker outage. The snapshot publisher runs separately
from the browser-facing process. Only the controller mounts the private
job-history directory. The browser-facing process gets the allowlisted
exports and its systemd credential.

If the installer reports `OBSERVER_RECONCILIATION_PENDING`, the controller
transaction has finished and the observer needs repair. Check the two
units with `systemctl status ci-fleet-observer.socket ci-fleet-observer-publish.timer`.
Check `ci-fleet-observer.service` and `ci-fleet-observer-publish.service`
for service failures. Run `--upgrade` again with the same reviewed commit
to finish observer reconciliation. A repeat apply can repair the observer
without restarting a matching controller. The installer requires Docker.
During a Docker outage, use the gateway and compare the timestamps under
[What the views show](#what-the-views-show).

To rotate the bearer, replace the protected observer file through the
authorized credential process and restart `ci-fleet-observer.service` with
the observer socket active. Then update the gateway's copy. Requests with
the old bearer fail after the observer restarts. A temporary observation
outage during rotation is expected.

Remove the entire `endpoint_ui` block in a reviewed commit and apply it
before selecting an older engine that lacks the capability. Committed
disablement and uninstall stop the listener and publisher and remove the
observer's exports and private history. Access files, credentials and
controller recovery checkpoints remain. If observer removal fails during
uninstall, fix the reported problem and run `--uninstall` again. The
installer retains controller identity until it can finish cleanup.
Rolling back to an enabled
configuration starts observation again with an empty history if the
previous disablement removed it. Revoking credentials is a separate step.

The [Docker daemon](ARCHITECTURE.md#responsibility-boundaries) remains a
shared trust boundary. Jobs with host-root-equivalent Docker access can
bypass host permissions.

## Verification

Run `python3 scripts/test_endpoint_ui.py` for protected temporary export
and HTTP integration tests. The `endpoint-ui` group in
[local validation](LOCAL-VALIDATION.md) records test durations and output.
The controller installer fixture covers enabled and disabled lifecycle,
retry, rollback, and removal. Live gateway and outage acceptance and
production activation remain in [#122](https://github.com/RandomDevelopment/ci-fleet/issues/122).
