# Endpoint observation UI

[PR #126](https://github.com/RandomDevelopment/ci-fleet/pull/126) records
the decision to keep observation available when Docker or the controller
stops. A privileged publisher writes a restricted export. The unprivileged
reader can show stale evidence without access to Docker. Keep management
actions and raw logs outside this service.

## Access on port 80

Provision an independent HTTPS gateway before enabling the loopback
[listener](../host/systemd/ci-fleet-observer.socket). Run the gateway
on the observer host or use a separately approved encrypted connection
that terminates there. Leave any existing listener in place. Authorize only
operators who may read all endpoint metadata. Keep browser sessions and
access logs at the gateway. Follow the [credential procedure](SECRETS.md#endpoint-observer-access).
Never put credentials in URLs, logs or browser responses. Bootstrap's
[temporary callback](GITHUB-APP-SETUP.md) has a separate trust boundary.

## Local exports and read API

Use the [snapshot contract](ENDPOINT-SNAPSHOTS.md) to interpret freshness
and job history. Check the [HTTP tests](../scripts/test_endpoint_ui.py)
and [publisher tests](../scripts/test_endpoint_jobs.py) before extending
a view. Version exports and read responses independently. Keep unknown
observations distinct from measured zeros. Measure publication overhead
and storage growth on the target filesystem.

Review repository Actions access separately before adding job metadata.
Keep the [fleet overview](FLEET-OVERVIEW.md) on the receiver side. It
can show signed generation time. Measuring receipt age would require
a receiver API change.

## Role follow-ups and delivery gates

Use the [worker rollout](WORKER-VIEWS.md#enable-and-check-the-observer),
[tester](TESTER-HOST.md#optional-tester-observation) or
[deployer](DEPLOYER-HOST.md#optional-read-only-management-view) procedure
for the selected role. Each needs its own prepared-host acceptance.

Verify gateway denial and header stripping, rotation, port conflicts,
safe rendering, stale exports, overload and Docker outages. Exercise
interrupted upgrades, rollback and disablement. Check CI continuity
and removal of private history when its retention service stops.
Revoke operator-owned credentials separately.

A trusted job with Docker access can control this host. Treat observations
as local evidence. Revisit the design before admitting untrusted jobs,
granting project-specific access, exposing remote listeners or retaining
history after host removal.

## Sources

- [Current fleet architecture](ARCHITECTURE.md), [secrets model](SECRETS.md), [host enrollment](ADDING-A-HOST.md), and [project boundaries](PROJECT-STANDARD.md).
- [Health monitoring](HEALTH-MONITORING.md), [capacity telemetry](CAPACITY-TELEMETRY.md), and [authenticated status reporting](STATUS-REPORTING.md).
- [Pinned scale-set metadata](https://github.com/actions/scaleset/blob/v0.5.0/types.go) and [GitHub workflow jobs API](https://docs.github.com/en/rest/actions/workflow-jobs).
- [GitHub ephemeral runner guidance](https://docs.github.com/en/actions/reference/runners/self-hosted-runners) and [Docker socket access limits](https://dozzle.dev/guide/authentication).
