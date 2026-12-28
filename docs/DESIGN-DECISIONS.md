# Accepted design decisions

## Portable managed-image config identity

[Portable managed images](MANAGED-IMAGES.md) let hosts with different stores
verify the same config digest. Retain local recovery IDs. Measure native
compatibility, transfer time and temporary disk use before activation.

## Optional host-local APT cache

Keep [APT caching](APT-CACHE.md) optional and host-local. Jobs can read
the endpoint, so admit only trusted pools. Leave host APT and cache-server
administration with the operator.

## Opt-in pinned Chromium profile for the deployment broker

The owner approved this repository capability on 2026-10-14 under [issue #130](https://github.com/RandomDevelopment/ci-fleet/issues/130).
It becomes available only after this implementation passes exact-head review and
CI and merges. The decision does not authorize host installation or production
activation.

Review the [broker profile](DEPLOYER-HOST.md#pinned-chromium-seccomp-profile)
before opting in.

The reviewed profile derives from Playwright's Apache-2.0 Docker profile with
`chroot` allowed for Chromium's sandbox. It permits `clone`, `setns` and `unshare`
for user namespaces. This exposes more namespace-related kernel operations than
the default Docker profile. Rootless Docker, private namespaces, no-new-privileges,
cap-drop ALL, read-only root, scoped resources and network restrictions remain
mandatory; they do not eliminate kernel vulnerabilities in those added calls.
Keep Chromium's own sandbox enabled and verify actual execution in the adopter's
disposable image checks before enabling the capability in an application adapter.

There is no project-specific allowlist or host routing change. Each profile
revision requires a separately reviewed digest and a new immutable core revision.
Remove or narrow this capability when supported Chromium versions no longer need
these additional calls, or when an equally functional profile with fewer permitted
operations has passed the same review and real browser verification.

## Host-local HTTP ingress for deployers

The [deployer runbook](DEPLOYER-HOST.md#host-local-http-ingress) defines HTTP
over a pathname Unix socket on a target-scoped volume. The operator exposes
the volume only to an unprivileged host proxy through a read-only mount with
`nosymfollow`. The workload keeps its internal bridge. Docker loopback
publication can be ineffective on that bridge, and enabling a second network
would change workload isolation. The volume design uses the existing broker
permissions. Workload-controlled symlinks must fail at the mount boundary
before the proxy can open a different host socket.

The candidate and retained artifact use the same socket pathname and volume.
Verified-stop rollback allows the retained artifact to claim the pathname after
the incumbent exits. The proxy sees an outage during the stop and start.
Stop the proxy and unmount the volume to remove the route. The disposable
Docker proof covers the repository contract. Staging cutover requires separate
acceptance on the intended dedicated rootless deployer. [Issue #194](https://github.com/RandomDevelopment/ci-fleet/issues/194)

The [endpoint observation UI ADR](ENDPOINT-UI-DESIGN.md) was accepted when PR #126 merged. It records port-80 access, local data contracts, retention, outage behavior, and a conditional management-access exception to the outbound-only worker model. The [worker views](WORKER-VIEWS.md) consume the protected exports. The schema and host activation are tracked in #122.

## Managed controller desired state after the isolated proof

**Status:** accepted on 2026-07-22 for isolated CI fleet hosts.

The isolated one-job proof required by [Issue #7](https://github.com/RandomDevelopment/ci-fleet/issues/7) passed on 2026-07-15. It proved the organization-owned App boundary, selected private runner group, `MIN=0` / `MAX=1` controller, read-only job permissions, one-job ephemeral runner lifecycle, scoped cleanup, zero final job residue, controller health, and preservation of existing project runners.

[Issue #32](https://github.com/RandomDevelopment/ci-fleet/issues/32) and its reviewed implementation in PR #33 accept schema-v3 Git-authored controller desired state as the next migration phase. The managed installer may install, adopt, check, upgrade, roll back, or uninstall an isolated **ordinary-CI controller** only from:

- a merged, publicly reachable `RandomDevelopment/ci-fleet` engine commit;
- a merged, secret-free private configuration commit;
- host-local root-owned credentials and identity; and
- a recoverable checkpoint with the documented health, drain, drift, and rollback gates.

This decision does not authorize application production deployment, privileged delivery on ordinary-CI runners, unreviewed capacity increases, public-repository runner access, unrestricted Docker cleanup, legacy-runner retirement, or VM deletion. Those remain separately gated by repository policy and operator approval.

## Reclaim empty networks inside reviewed Docker address pools

The cleanup contract in [Issue #81](https://github.com/RandomDevelopment/ci-fleet/issues/81)
requires an amendment. Ownership and expiry labels alone cannot recover address
capacity occupied by abandoned, unlabeled project Compose networks.

The [network tests](../scripts/test_cleanup_networks.py) define eligible
networks. See [host maintenance](HOST-MAINTENANCE.md#network-reclamation)
before enabling pool-based reclamation.

This policy assumes configured pools on an isolated fleet daemon contain
disposable job networks. An empty, intentionally reusable network inside a pool
can also be removed unless it belongs to the controller. Put persistent
infrastructure outside those job pools. Revisit this rule before allowing a
shared daemon whose persistent networks cannot satisfy that boundary. This
amendment changes neither pool capacity nor timer frequency, and it authorizes
no host deployment or cleanup during repository development.

The proxy cannot coordinate direct host-root clients or asynchronous
orchestrators. Keep those off a shared CI daemon.

## Admit disposable Docker storage retention

[Issue #111](https://github.com/RandomDevelopment/ci-fleet/issues/111) adds an
opt-in storage admission in reviewed schema-v3 controller desired state.
`docker_storage_retention.exclusive_fleet_daemon: true` declares ownership of
disposable images and the default builder cache across an isolated ordinary-CI
daemon. It permits age-bounded image removal and unused default-builder cache
reclamation under the installer and proxy maintenance locks. It does not admit
shared application daemons or authorize deletion by project/name prefix.

Protected or recent storage can still exceed capacity. Measure growth and
verify disk headroom before admitting cleanup.

Workload diagnostics report terminal CI attempts without stopping their
containers. Future run-based removal requires independently verified task/shard
ownership and a concurrent lifecycle contract. Review this admission before
introducing another daemon owner or builder driver. Remove the admission before
sharing a daemon. The complete retention, uncertainty, bootstrap, and live proof
contract is in [host maintenance](HOST-MAINTENANCE.md#docker-storage-retention).
No host activation or live removal is authorized by repository implementation.

## Independent review of configuration candidates

The opt-in trust boundary prepared under [issue #108](https://github.com/RandomDevelopment/ci-fleet/issues/108)
keeps review/check requirements in root-owned policy separate from candidate
Git-authored configuration. It is an explicit exception to the host-file rule:
numeric repository, workflow, and reviewer trust anchors belong outside the
repository whose changes they accept. They are not application allowlists,
capacity policy, credentials, or infrastructure inventory. See
[the acceptance and recovery contract](CONFIGURATION-APPROVAL.md).

The [approval policy](CONFIGURATION-APPROVAL.md) lets an operator accept
review receipts from a pinned independent bot. Reviewers can err or lose
control of an account. Trust also depends on the installed engine and host
root. Review the recovery baseline before enabling the gate.

## Project name

**Status:** accepted on 2026-08-16; retain `ci-fleet`.

`ci-fleet` names the mature shared subsystem: a portable fleet of ephemeral CI workers. Tester hosts and production deployers are deliberately separate roles, credentials, services, and trust boundaries; naming the repository after all three would suggest an integration the architecture forbids. A rename would also invalidate or migrate pinned action references, image and Compose identities, environment variables, private configuration, App and runner-group names, installed hosts, links, clones, and operator procedures before either additional role is production-ready. That churn has no current operating benefit.

The evaluated alternatives were `delivery-fleet`, `build-test-deploy-fleet`, and `software-delivery-fleet`. All three were available in the `RandomDevelopment` GitHub namespace on 2026-08-16. GitHub name search found no exact `build-test-deploy-fleet` or `software-delivery-fleet` repository; `delivery-fleet` is used by unrelated logistics projects and is ambiguous. The current name remains shorter, searchable, integration-neutral, and accurate for the repository's implemented production boundary.

Reconsider only after tester and deployer roles are implemented, independently proven, and operators demonstrably need one public umbrella identity. If that happens, write a new ADR first and stage the migration: reserve the name; inventory every public and private consumer; preserve GitHub redirects and compatibility aliases; update docs, badges, action references, module/package paths, images, labels, Compose projects, environment variables, configuration templates, Apps, runner groups, scale sets, installed hosts, scripts, and prompts; canary new references while old references remain valid; then deprecate in a documented release window. Roll back by restoring the old canonical name and aliases before removing any compatibility path. No repository, image, App, runner group, host, or external consumer is renamed by this decision.

## Proposed opt-in automatic production deployment from verified releases

**Status: Proposed** for [issue #222](https://github.com/RandomDevelopment/ci-fleet/issues/222).
Merging this proposal does not accept it or authorize a rollout. Today an
[operator submits the request](ARCHITECTURE.md#application-deployment-path).
The runtime still rejects production deployment and cleanup, and the installer
rejects production rollback even with exact production authorization evidence.

### Who can authorize a release

Keep automation off by default. Each target needs reviewed configuration and
separate authorization to enable it. A merge, passing CI run, tag or registry
push alone never grants deployment authority. Preserve manual exact-head
approval and keep staging and production identities, credentials, hosts or
equivalent isolation boundaries, policies and state separate.

1. Ordinary CI validates the exact GitHub commit with read-only access. It
   receives no publishing or production credentials.
2. An isolated release worker builds from that validated commit, tests the
   exact image it publishes and attests its provenance. Its registry write
   access covers only the approved namespace. It has no production credentials
   or production network administration rights.
3. An independent production policy verifier checks the repository's allowed
   targets and current `main` head. Every required check must pass for that
   full source SHA under a validator identity trusted by target policy. The
   verifier checks the publisher identity against the same policy and verifies
   provenance binding the repository, SHA and platform to the
   tested OCI manifest or index digest. The Git SHA identifies source. The
   digest identifies the artifact. A mutable tag proves neither.

Neither the requesting CI identity nor the publisher can approve production.
Do not assume protected GitHub Environments, Environment secrets, branch
protection or rulesets. Keep the [capability evidence requirement](DEPLOYER-HOST.md#capability-and-security-model)
for GitHub Environment approval.

### What the host accepts

The verifier signs a canonical, versioned request and approval record covering
the operation, environment, target, repository, source SHA, digest-qualified
image, platform, policy identity and revision, issuer, UTC approval time,
stable unique `APPROVAL_ID` and increasing per-target sequence. Publish it
atomically so an interrupted write leaves the previous complete record intact.
The host verifies the signature over all fields using the target's trusted
issuer keys. Reject incomplete, malformed or tampered records and unknown versions.

Immediately before forward activation, core holds the deployer lock and
confirms with the verifier that the approval is current for the target and
the SHA still equals the repository's `main` head. Reject stale or superseded
requests even after missed polls.
A new forward SHA must descend from the last successfully activated forward
SHA. Track that SHA separately from the highest admitted sequence. Persist
both across restarts and never rewind either on rollback.
Reject lower or conflicting sequences and ignore identical deliveries.

The verifier supplies separate signed production authorization for the exact
target, SHA and digest under the reviewed opt-in. Under the same lock, core
verifies both records and the checkpoint. It stages matching installed policy,
state, evidence and the [root-owned request](DEPLOYER-HOST.md#submit-an-approved-deployment)
in one protected transaction. Map the issuer to `APPROVAL_IDENTITY` and keep
extra signed fields outside the version 1 request file. A request alone
cannot rewrite target policy.

Before adapter dispatch, durably record the sequence and consume the approval
ID in `/var/log/ci-fleet-deployer/consumed-requests`. Never reuse an ID. A
failed attempt requires a fresh approval and higher sequence. After checkpoint
restore, reconcile both ordering values and all consumed IDs against trusted
evidence outside the checkpoint before resuming. Block deployment on missing
or invalid evidence, policy mismatch, a wrong image or loss of protected state.

### Registry and host boundaries

Review the registry endpoint, image repository or namespace, allowed
identities, platform, credential provider or reference and TLS trust per
target. Use the same OCI contract for GHCR initially and for self-hosted CNCF
Distribution or Harbor. Core pulls or preloads private images with read-only
credentials. It verifies the approved digest and platform, including the
selected manifest under an index, before switching. Keep registry credentials
out of the adapter and application. Preserve the broker's rejection of registry
authentication headers. Never bypass TLS verification. Retain active, pending
and last-known-good artifacts through cleanup.

A host-local systemd timer starts a oneshot service to poll for approved
requests over outbound connections only. Configure cadence (about two minutes
for small apps), jitter, timeouts and backoff per target. Serialize with
installation, cleanup, deployment and rollback. Honor holds, drains and
[protected recovery guards](DEPLOYER-HOST.md#failure-recovery). Keep the
[pinned adapter](#deployer-adapter-authority-and-recovery) operations
(`validate`, `health`, `deploy`, `rollback`, `cleanup`) and rootless broker
restrictions. CI-initiated SSH or webhooks would add inbound deployment
authority. Building on the target would bypass verification of the tested
artifact. The target needs neither a source checkout nor a build.

### Failure, rollback and removal

Leave a healthy incumbent running on preflight failure, including a registry
outage or denied pull. For a new approval matching the healthy active
release, record the sequence and consume the ID without redeploying. Report
an unhealthy match for operator recovery without replaying the request.
Verify readiness and record the running SHA and digest after cutover.

Verify that exclusive services have stopped before replacement in either
direction. After a failed activation, core may restore the exact last-known-good
artifact and state within the authorized transaction only if application and
database versions are compatible. Protected records must prove adapter exit,
broker completion and the resulting application state. Any retained recovery guard,
uncertain outcome, incompatible migration or failed rollback blocks further
automatic operations. Preserve the checkpoint and guard for operator recovery.

An operator can explicitly authorize emergency rollback to an exact retained
release with a fresh approval ID and higher sequence. Never rewind ordering
or reuse the old approval.

A compromised verifier could authorize a bad release. On loss of trust or
unsafe recovery, disable polling and revoke the opt-in first. Hold and drain
the target when recovery guards permit. Preserve the ledger and recovery
evidence. Reconcile application and core state before resuming the manual
path under its existing gates.

### Decisions for Nick and evidence required

Nick must explicitly accept these decisions before any gate changes.

- Per-target opt-in and the separation of validation, publishing and
  independent exact-head approval.
- The signed record, forward-only ordering and authorized rollback exception.
- Core-owned OCI retrieval and outbound host polling under existing containment
  and recovery rules.

After acceptance, split [#222](https://github.com/RandomDevelopment/ci-fleet/issues/222)
into small reviews in this order. Change runtime and installer gates and
template schema or policy only after acceptance and tests of the contract.

1. Isolate release builds and publishing.
2. Verify registry portability and credential isolation.
3. Implement the request record and independent verifier.
4. Add host reconciliation and its timer.
5. Update configuration-template and private configuration guidance.
6. On isolated staging, exercise private GHCR and a disposable authenticated
   self-hosted OCI registry over TLS. Prove healthy no-op and upgrade, rejection
   of failed checks, wrong targets, digests and replays, interruption recovery,
   credential isolation, outage survival, verified rollback and scoped retention.
7. Obtain separate authorization for live-host validation and record per-app
   acceptance for Nickfost.net, MegaMinerLanding and TF2 Recommendation Engine.
   Keep each current deployment path until its own acceptance and rollback drill.

## Deployer adapter authority and recovery

Status: stronger containment selected for issue #22 and PR #69. On 2026-10-13 the owner replaced the prepared-host end-to-end merge gate with local repository verification, required current-head CI and review. No host activation is authorized.

See the [adapter contract](DEPLOYER-HOST.md#application-adapter-contract)
and [broker tests](../scripts/test_deployer_adapter.py).

The core implementation may merge after local deployer lifecycle, replay-ledger, adversarial adapter and unit tests pass, required CI passes on the exact head, and actionable code findings are verified and resolved. Prepared-host end-to-end testing is not a prerequisite for that merge. This decision applies only to the deployer implementation; it does not remove ordinary-CI migration or production approval requirements.

Residual risks include unverified host-local permissions and administrative grants, adapter errors within the approved application target, rootless daemon or kernel vulnerabilities, host administrator bypass, and credential misuse within its approved scope. Local tests model the containment and recovery contracts; they do not prove those host properties. Track application adapters, compatibility decisions and operational rollout separately in [MMPriceFeed migration](https://github.com/RandomDevelopment/mmrss/issues/126), [TF2 Recommendation Engine migration](https://github.com/RandomDevelopment/TF2-Recommendation-Engine/issues/373), and [configuration-template adoption](https://github.com/RandomDevelopment/ci-fleet-config-template/issues/26). Resolve the containment code threads only after repository verification, while explicitly recording that real-host proof remains unclaimed.

Operators still authorize host preparation, credentials, checkpoints and activation separately. Each adopter must reconcile its actual host identity, runtime/state/network requirements and recovery procedure before cutover. The outstanding operational uncertainty is retired through that adopter's authorized rollout evidence, not by merging the core or template implementation. Production remains separately gated.

## Authenticate the bootstrap callback through SSH

The GitHub bootstrap portal uses an operator-owned Unix socket and an
authenticated SSH local forward. A plain loopback listener would let other
target-host users read its nonce and consume its one-shot callback. The nonce
now remains in a root-private file and the socket permits only the explicitly
trusted operator UID. Registration URLs and printed socket paths contain no
authentication value. Temporary portal directories disappear when bootstrap
exits. No target-host TCP listener or firewall rule is needed.

The management device and its SSH account remain trusted. A forward on a shared
device exposes the portal to that device's other users. This choice requires an
SSH client with Unix-socket forwarding and one extra terminal session, including
when the management device is a phone. Root-console users must select the
trusted SSH account's UID. Live phone acceptance remains tracked in issue #27.
Replace this transport only after an equally authenticated portal has proved
nonce confidentiality, one-shot behavior, and cleanup without credential
transport through chat or process arguments.

## Confirm App visibility in GitHub's owner UI

GitHub's documented [`GET /app` response](https://docs.github.com/en/rest/apps/apps#get-the-authenticated-app)
has no App visibility field. Bootstrap requests `public: false` in the manifest
and requires the owner to confirm **Only on this account** before creation or
installation. It verifies the API-supported ownership, permission, and selected
repository fields and rejects an explicitly public response if GitHub reports
one. Missing visibility is never described as machine-verified private status.

An owner can broaden App distribution in GitHub outside this workflow. That
could permit installations in additional accounts and expand the effect of a
leaked private key. Live setup and periodic owner checks must retain private
distribution. Issue #27 includes live acceptance of this requirement. Replace
this manual check when GitHub exposes a supported, authoritative visibility
field that bootstrap can verify without browser credentials.

## Image-enforcement bootstrap

A controller without reviewed managed image IDs may temporarily select a new manager while keeping its existing runtime and rendered environment. This exception is limited to fieldless engine-ref-only staging and introduction of image policy with identical controller settings. Runtime capability evidence must remain identical to the previous integrated evidence during these commits. The next ordinary revision must attest the newly activated runtime.

The incumbent manager must not activate the new runtime before reviewed IDs exist. The candidate Compose file requires those IDs, so an incumbent reconciliation attempt fails before drain or build. An operator must separately authorize the bootstrap, pause reconciliation before publishing staging, and invoke the reviewed candidate installer. Staging reconciles mandatory maintenance timers without replacing the runtime. Reverting staging may repoint the manager to the retained runtime revision.

Legacy checkpoint image IDs do not make their mutable build inputs reproducible. Retain these image objects or verified offline exports during bootstrap. Missing legacy objects block rollback and require separately authorized import or reinstall; reconstruction is limited to releases declaring reproducible managed-image support.

The remaining risks are incorrect operator sequencing and inaccurate host evidence. Issue #36 retains the operational bootstrap, repeated-build and private image-ID proof. Remove this transitional exception after participating hosts have adopted image enforcement and the retained pre-enforcement rollback paths are retired through reviewed policy.

## Local engine and configuration validation

Status: implementation proposed under issue #135. Operational cutover pending.

The [complete local suite](LOCAL-VALIDATION.md) removes Actions scheduling from
test execution. Policy-v2 [signed local evidence](CONFIGURATION-APPROVAL.md#signed-local-validation)
can replace Actions results while retaining independent GitHub review and
ancestry checks. An independently trusted signer attests supervised execution;
this is not hardware attestation or an automatic candidate-upload signing path.
Signing authority must remain outside the Docker execution boundary.

Existing root-owned policies and required-check settings retain their behavior.
Full isolated Docker proof, compatible manager/checkpoint recovery, template
adoption and reviewed policy cutover remain required. No host, credential,
branch-protection, auto-merge, engine promotion or production change is authorized
by this implementation.

## Engine integration validation budget

Status: accepted in merged PR #136.

PR #136 raised the read-only hosted engine integration job ceiling to 45 minutes. Repository
regressions measured about 24 minutes before image acceptance; optional APT cache
acceptance adds clean reference and cache-enabled managed builds, measured at
roughly five minutes together. Registry download delays exhausted the former
30-minute budget after the complete cache acceptance test had passed.

This budget retains every required check and bounds the aggregate engine suite.
Ordinary fleet task jobs keep their five-minute hard timeout. Longer feedback
and additional hosted runner time are the tradeoffs. Reduce this ceiling after
optimization or independent validation jobs demonstrate reliable completion
with full coverage under a shorter limit.

PR #157 extends the complete infrastructure job to 240 minutes with 10,800-second
stage limits after the full fixture corpus exceeded 7,200 seconds on a four-CPU
disposable worker. Convention and ordinary task jobs retain five-minute limits.
See the [current validation budgets and runner policy](LOCAL-VALIDATION.md#coverage-and-hosted-adapter).

## System-manager execution for local validation

Issue [#135](https://github.com/RandomDevelopment/ci-fleet/issues/135) uses one
shared systemd executor for complete engine, standalone-template and private
adopter validation. The owner selected this simplification on 2026-10-17.
Implementation availability requires reviewed merge and disposable-host proof.

Use the [systemd executor](../scripts/local_validation_executor.py) to
control the lifetime of each stage and its descendants.

The portability cost is explicit worker preparation instead of arbitrary
unprivileged Linux execution. The worker may be temporary and stores no unique
fleet state or signing authority. Export its complete result bundle before
destruction; interrupted runs fail closed. Root/Docker engine fixtures remain
host-root-equivalent and require a disposable machine, independent review and
scoped external-resource cleanup. Cgroups do not sandbox hostile root.

Keep this prerequisite until an equally small alternative provides the same
verified lifetime and trust guarantees on the supported hosts. This decision
changes no ordinary application Actions scheduling, fleet capacity, runtime pin,
credential, required check or installed acceptance policy.
