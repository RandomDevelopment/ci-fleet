# Endpoint observation UI

This ADR records the accepted design for [issue #117](https://github.com/RandomDevelopment/ci-fleet/issues/117). The [worker snapshot contract](ENDPOINT-SNAPSHOTS.md) records the producers and their evidence. The [worker views](WORKER-VIEWS.md) cover packaging, gateway prerequisites, and installation. Live acceptance remains in #122.

## Acceptance record

[PR #126](https://github.com/RandomDevelopment/ci-fleet/pull/126) is the durable acceptance record. The design is proposed while that PR is open and becomes accepted when the reviewed PR merges into `main`. Closing it without a merge leaves the design unaccepted. Its merge commit identifies the accepted design revision. Later changes require their own reviewed PRs. Design acceptance does not authorize installation, credentials, or network access.

## Decision and scope

Provide one optional, persistent observation UI per endpoint. Deliver the ordinary-CI worker first. It shows active work, health, enrollment evidence, approved configuration, and reasons the endpoint cannot accept more work. Keep worker, tester, deployer, and status-receiver roles separate.

Use an unprivileged host service independent of Docker. A privileged producer exports approved observations into a dedicated directory; the observer reads only those exports. The browser-facing service receives no Docker socket, GitHub App key, controller token, deployment credential, shell, or arbitrary host-file access.

```mermaid
flowchart LR
    S["Existing controller events and host evidence"] --> P["Privileged allowlist export"]
    P --> O["Unprivileged observer on loopback port 80"]
    G["HTTPS gateway authenticates operators"] -->|"Separate backend read credential"| O
    B["Operator browser"] -->|HTTPS| G
```

Observation does not edit configuration, enroll a host, approve a change, cancel a job, drain, reset, deploy, repair, prune, or retire recovery guards. Those actions need separate reviewed contracts. Git-authored worker desired state, protected role policy, and existing approval gates remain authoritative.

The UI must remain available during controller restart, scale-to-zero, runner destruction, and Docker daemon failure. It may display stale or unavailable observations during those failures. A stopped host, failed host filesystem, or lost network requires the independent fleet monitor. Observer failure must not alter runner handling, cleanup, reconciliation, or existing resource-admission gates.

## Access on port 80

The initial observer binds only `127.0.0.1:80`. Systemd socket activation supplies the listener to the unprivileged service; the service needs no root identity or bind capability. Never replace an existing listener to claim the port.

An independently provisioned HTTPS gateway authenticates operators and authorizes access to all operational metadata on that endpoint. Reuse the installation's approved identity provider. The gateway forwards to the loopback observer on the same host. A gateway elsewhere requires an already approved encrypted transport terminating on that host; this design adds no remote bind or tunnel service.

Follow the [observer credential procedure](SECRETS.md#endpoint-observer-access).
The gateway strips client-supplied authentication and identity headers before
it injects the backend bearer. Keep gateway provisioning and access auditing
independent of the host. The [service checks](../scripts/test_health.py) cover
the listener, the credential mount and process isolation on all three roles.

The browser receives no backend bearer, signing material, or receiver token. Its session remains at the HTTPS gateway. Do not put credentials in URLs, assets, browser storage, or unprotected HTTP. Limit initial access to fleet operators already authorized to see every repository and job on that endpoint; per-project sharing is separate work.

The worker installer does not enable SSH, create firewall rules, install a gateway, or expose remote ingress. [Bootstrap's authenticated temporary callback](DESIGN-DECISIONS.md#authenticate-the-bootstrap-callback-through-ssh) remains separate. A management-interface bind, direct browser login on HTTP port 80, or different tunnel authorization model requires a new accepted decision and proof of bypass resistance.

## Local exports and read API

Use the [protected export store](ENDPOINT-SNAPSHOTS.md#protected-publication).
Measure publication overhead on the target filesystem. Keep job metadata out
of the controller status file. The [publisher tests](../scripts/test_endpoint_jobs.py)
cover the durable cooldown on failed writes and restarts.

The [HTTP tests](../scripts/test_endpoint_ui.py) check authenticated read-only
routes, connection limits, deadlines, response sizes, pagination, diagnostic
redaction and safe rendering. Restart pagination when the export changes.
Keep access logs at the gateway. Never include credentials, query strings or
job contents in endpoint logs.

## Snapshot version 1

Use the [published snapshot contract](ENDPOINT-SNAPSHOTS.md#snapshot-version-1)
and [field allowlists](../scripts/endpoint_snapshot.py) when extending a view.

The current `health/latest.json` stores redacted check results, not every raw probe measurement. Controller status publishes identity, version, counts, and time. Some existing health helpers substitute zero counts or capacity after failed reads, and may substitute a configured engine revision for an unavailable running revision. The new export must retain probe validity and provenance rather than treating those fallbacks as verified measurements. An unsupported producer supplies unknown evidence until its implementation exists.

An installed credential proves presence only. A running process proves process state only. Listener readiness, GitHub authentication, scale-set identity, image content, and applied configuration require their own evidence. A matching image label does not prove a reviewed image ID. A staged manager upgrade does not prove runtime activation. GitHub App visibility remains an owner confirmation because the API does not attest it.

Do not export raw desired-state files, rendered environments, protected trust policy, private endpoints, host inventory, proxy/`NO_PROXY` values, secret paths, arbitrary exception text, or reconciliation's free-text message. Maintenance and APT-cache settings may expose approved configured/absent/invalid state only. Reports and logs are not automatic redaction sources.

## Freshness and failure interpretation

Use Unix-second observation times from trusted producers. File modification time, export publication time, and browser refresh time do not refresh evidence. Reject invalid or implausibly future source timestamps and display clock uncertainty when the host clock is unsynchronized or moves backward.

The [reader](../scripts/endpoint_snapshot.py) computes freshness.
[Readback tests](../scripts/test_endpoint_snapshot.py) cover stale,
retained and clock-uncertain evidence.

Thresholds label observations; they do not modify existing health thresholds, timers, or reporting rates. Browser polling is no faster than every five seconds, stops when the view is hidden, and backs off after failure.

Keep intentional drain, blocked admission, process failure, stale evidence, and unknown readiness distinct. Show controlled reasons for network reserve, missing inspection, maintenance, or other gates only when an authoritative producer supplies them. A successful systemd invocation does not prove successful reconciliation. Missing transaction evidence cannot prove that nothing changed or that rollback succeeded.

Publisher and listener liveness are separate. The existing controller status heartbeat does not prove that the job-event listener is healthy. The small endpoint export carries the publisher's last successful check, the event source's own last successful liveness observation, availability, coverage-gap evidence, and the exact job-export generation it describes. The observer accepts that evidence only when the generation matches the validated job export. Job exports change only when records or coverage change, and full job snapshots publish at most once per 60 seconds. Coalesce intervening updates. Lightweight liveness and coverage evidence still publish every 30 seconds without rewriting history. At the 4 MiB job-export cap this bounds full-snapshot writes to 5.625 GiB per day; disablement/removal clears exports immediately rather than waiting for that interval. Neither a quiet healthy listener nor idle work needs a new job event to prove liveness. If either source is unavailable or stale, retained running observations lose their claim of current activity and display stale/unknown activity, with their original event times. Never invent completion, cancellation, or a result from source loss. Verified historical terminal results remain historical.

## Job history version 1

Treat a pending change, lost event or unclean restart as incomplete coverage.
Keep historical results visible with their observation times. Neither a
healthy heartbeat nor a later sample can prove what happened in a gap.

Use the [worker job history contract](ENDPOINT-SNAPSHOTS.md#worker-job-history),
[controller cases](../controller/job_history_test.go) and
[projection tests](../scripts/test_endpoint_jobs.py). When observation cannot
keep up, record the gap and let job processing continue. Do not infer a
terminal result from a runner exit or a REST job ID from a scale-set ID.

Optional repository Actions-read enrichment requires a separate credential/access decision. The initial view uses listener metadata and GitHub run links without broadening the controller App's repository access.

## Capacity, diagnostics, and central reporting

Reuse the [anonymous local capacity history](CAPACITY-TELEMETRY.md) and its weekly aggregate. Keep its existing eight-day retention and record bounds. Export bounded chart/aggregate results through the privileged producer, without granting the observer access to the private history or correlating anonymous runner samples to jobs.

[Issue #120](https://github.com/RandomDevelopment/ci-fleet/issues/120) presents controlled diagnostics. It consumes trusted rejection phase and sanitized reason from [#110](https://github.com/RandomDevelopment/ci-fleet/issues/110). Distinguish rejection before a transaction, verified rollback, uncertain interruption, and unverified rollback. Preserve outstanding-operation guards and maintenance uncertainty. A diagnostic download contains only the displayed allowlist, includes a preview, and stays within the response limit above. Full job and controller log access is separate work.

The [fleet overview](FLEET-OVERVIEW.md) consumes the separately deployed authenticated receiver and reviewed expected inventory. Preserve outbound-only reporting, signed status-report v1, reporting rate, redaction, and retention. It receives no local job history or capacity samples. Its backend read token stays server-side.

The current receiver read API returns report payloads and their generation times. It does not expose database receipt time. Receipt-age display requires a separately versioned authenticated read-response extension without changing the signed report payload. Worker-local monitoring does not depend on receiver activation.

## Optional policy and compatibility

The `endpoint_observation_ui` engine capability supports an optional per-controller `endpoint_ui` declaration with `enabled: true` and the fixed access reference `/etc/ci-fleet/observer/access.json`. Absence means disabled. That access file contains only protected references to the backend credential and approved gateway provisioning evidence. Real gateway endpoints, addresses, credentials, and identity-provider settings remain host-local or externally managed. A host-local access file cannot enable observation by itself.

Follow the staged [desired-state capability rollout](DESIRED-STATE.md#schema-v3): first integrate matching target-engine pending evidence while UI policy is absent. In a later image-enforced selection commit, promote that record unchanged into active evidence, then verify the runtime before enabling UI policy using prior-state evidence. Image-free bootstrap retains incumbent active and pending evidence through manager staging and image introduction before its separate evidence-only promotion. Preserve [independent configuration review](CONFIGURATION-APPROVAL.md). Prepare gateway/access credentials out of band before enablement. No listener starts with missing, unsafe, or unverified access configuration.

The installer validates policy, exports, access files, port ownership, and role admission before activation. It uses existing installation and role locks and preserves interrupted transactions and checkpoints. Committed disablement, uninstall, or downgrade to an unsupported engine removes the observer listener, exports, and the whole fleet-owned private observation store, including job history, event spools, indexes, journals, and temporary files. Do not leave private metadata behind after its retention sweeper stops. Existing role recovery records and operator-owned access policy/credentials stay retained for explicit disposition. A failed transition preserves the incumbent observer, bounded history, and CI state for rollback. Remove UI policy before selecting an engine that cannot validate it.

Version local exports and read responses independently. Unsupported contracts fail closed for observation while ordinary CI continues under its existing gates. A supporting observer cannot read a newer or malformed export by guessing field meanings. Preserve legacy behavior when UI policy is absent. Observer resource exhaustion must fail independently; host-wide resource failure may still affect CI.

## Role follow-ups and delivery gates

| Work | Dependency and boundary |
| --- | --- |
| [#118 snapshots](https://github.com/RandomDevelopment/ci-fleet/issues/118) and [#119 history](https://github.com/RandomDevelopment/ci-fleet/issues/119) | Implement the approved local contracts, with source validity and bounded independent failure |
| [#120 diagnostics](https://github.com/RandomDevelopment/ci-fleet/issues/120) and [#121 worker UI](https://github.com/RandomDevelopment/ci-fleet/issues/121) | Consume the contracts; missing upstream failure evidence stays unknown |
| [#122 packaging](https://github.com/RandomDevelopment/ci-fleet/issues/122) | Build on the accepted [worker desired-state lifecycle](DESIRED-STATE.md). At the review introducing this ADR, #69/#76 proposed additional role-admission changes and #74 proposed reviewed-image changes; none was an accepted dependency. Check their current state, coordinate overlap, and incorporate those contracts only after acceptance; preserve existing CI and separately authorized host proof |
| [#123 fleet console](https://github.com/RandomDevelopment/ci-fleet/issues/123) | Follow [#66 receiver deployment](https://github.com/RandomDevelopment/ci-fleet/issues/66), with no inbound worker polling |
| [#124 tester](https://github.com/RandomDevelopment/ci-fleet/issues/124) | The [tester observer](TESTER-HOST.md#optional-tester-observation) uses protected host-local policy and a separate tester snapshot. Prepared-host acceptance remains separate |
| [#125 deployer](https://github.com/RandomDevelopment/ci-fleet/issues/125) | [Dedicated deployer view](DEPLOYER-HOST.md#optional-read-only-management-view) for target, approval, deployment records, guards and recovery. Prepared-host acceptance remains separate. |

The worker design and implementation need not wait for tester/deployer prepared-host acceptance. UI follow-ups add no acceptance gate to existing issues or active PRs. Shared presentation does not impose worker Git-policy semantics on protected tester/deployer configuration.

Before packaging is called operational, verify unauthorized/direct requests, forged headers, credential rotation, safe text/link rendering, port conflicts, stale and malformed evidence, observer overload/storage limits, Docker outage, install/upgrade/interruption/rollback/uninstall, and disabled behavior. Retain required current-head CI, meaningful static/configuration/secret and image checks, isolated job/cleanup proof, read-only ordinary-CI permissions, credential-boundary proof, measured shard durations, and five-minute timeouts. Existing project CI and rollback remain available.

Risks remain explicit. Trusted job code with Docker access is host-root-equivalent and can bypass host permissions; the observer cannot attest that host against hostile jobs. The HTTPS gateway can reveal all metadata its operators may read. Local history disappears with a disposable host unless a separate approved retention system exists. Revisit this decision before admitting untrusted jobs, sharing job metadata per project, adding remote binds/actions/raw logs, or treating observations as independent security attestations.

## Sources

- [Current fleet architecture](ARCHITECTURE.md), [secrets model](SECRETS.md), [host enrollment](ADDING-A-HOST.md), and [project boundaries](PROJECT-STANDARD.md).
- [Health monitoring](HEALTH-MONITORING.md), [capacity telemetry](CAPACITY-TELEMETRY.md), and [authenticated status reporting](STATUS-REPORTING.md).
- [Pinned scale-set metadata](https://github.com/actions/scaleset/blob/v0.5.0/types.go) and [GitHub workflow jobs API](https://docs.github.com/en/rest/actions/workflow-jobs).
- [GitHub ephemeral runner guidance](https://docs.github.com/en/actions/reference/runners/self-hosted-runners) and [Docker socket access limits](https://dozzle.dev/guide/authentication).
