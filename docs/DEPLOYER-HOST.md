# Deployer host installation and operation

This runbook installs the generic ci-fleet deployer runtime on a dedicated Linux host. It does not deploy an application by itself. Application repositories retain their own deployment logic through the narrow adapter contract below.

For a first authorized rollout and rollback exercise, use the [staging quickstart](STAGING-QUICKSTART.md).

A deployer is a separate trust boundary. It must never register as an ordinary GitHub Actions runner, accept pull-request jobs, share a Docker daemon with CI workers, or run on the ordinary controller host. Staging and production require different hosts or equally isolated security boundaries, identities, credential scopes, state, approval evidence, and target policy.

## Capability and security model

The runtime accepts only a full source commit, an image reference ending in `@sha256:<64 lowercase hex>`, exact matching approval evidence, explicit environment and target identities, a protected credential reference, and checkpoint evidence. It never follows `latest`, a branch, a moving tag, or an implicit production default.

GitHub-native Environment protection is optional, not assumed. In particular, do not assume a private repository on GitHub Free has protected Environments, Environment secrets, branch protection, or rulesets. Use one of these fail-closed approval providers:

- `manual-exact-head`: a protected host-local evidence file records an approval outside the secret store;
- `external-exact-head`: an external policy system writes the same bounded evidence contract;
- `github-environment`: accepted only with separate host-local capability evidence proving exact-head Environment protection was verified for this installation.

A secret store proves only that a credential exists. It is not approval evidence. Every provider still binds the environment, target, source commit, artifact digest, approving identity, policy identity, approval ID, and UTC time.

Production remains separately gated during the controlled-migration phase. Installing a policy with `ENVIRONMENT=production` requires `PRODUCTION_AUTHORIZATION_EVIDENCE_PATH` to name an additional protected exact-target, exact-head, exact-artifact authorization record. The runtime still rejects production deployment and cleanup, and the installer rejects production rollback under the current accepted scope. Authorization evidence does not enable those operations. The field is rejected outside production.

Core systemd services remain trusted root orchestrators. Application adapters run in transient DynamicUser services with no capabilities, private network and devices, and a read-only filesystem. They receive a constrained Docker broker socket, never the backend socket. The broker requires a dedicated rootless daemon and checks the socket peer's host identity. The daemon account must have no sudo authority, privileged socket ACL, or access to protected recovery files. Core also rejects workloads, custom networks and volumes on a separate default host daemon. Operators must prove those prerequisites on the prepared host. Moving an existing rootful application into this rootless contract requires separately authorized application migration; the installer does not move it automatically.

Core writes and fsyncs policy, request, installed/LKG and deployed snapshot recovery copies beneath `/var/lib/ci-fleet-deployer/.adapter-recovery` before dispatch. The adapter and rootless daemon cannot read or write this root-owned mode-0700 store. Core also persists an outstanding adapter guard. It retires the completed journal after the corresponding guard is retired. Failed or uncertain mutations retain their protected records for operator recovery. SIGKILL, power loss, failed application mutations, or uncertain Docker responses retain the guard and block deployment, maintenance and drain pending operator recovery. Service termination alone cannot retire the guard; the protected broker journal must also prove completion. Read-only health and validation can retire a completed failed probe. Legacy guards without that journal require operator reconciliation. Local tests verify the modeled containment and recovery contract; host-local authority and application compatibility remain separate adoption work. See [the containment decision](DESIGN-DECISIONS.md#deployer-adapter-authority-and-recovery).

## Supported host and prerequisites

The installer supports Debian 12/13 and Ubuntu 22.04/24.04 with systemd. It checks a dedicated rootless Docker Engine at the canonical local `DOCKER_SOCKET`, synchronized time, disk capacity, DNS, HTTPS reachability, and Compose v2 when `REQUIRE_COMPOSE=1`. The configured network host is supplied to curl over standard input so a private endpoint is not placed in the process argument list.

It rejects:

- ordinary ci-fleet controller state or runner units, including the capacity sampler service and timer;
- any unrelated running or stopped Docker container;
- any unrelated custom Docker network or volume;
- unsafe owners, modes, symlinks, traversal, malformed configuration, or ambiguous identities.

Role admission checks installed unit paths, systemd unit-file inventory and all loaded units, including vendor, runtime and transient units. Controller, tester, status-receiver and ordinary runner units block installation, upgrade, repair, check, resume, drain, rollback and managed uninstall, plus runtime operations. Mutating modes repeat role admission under the shared role lock before adapter or journal recovery. An unavailable unit inventory fails admission. Emergency drain still works during a Docker outage, but cannot bypass mixed-role systemd state. Controller and status-receiver admission also reject deployer units from these inventories and block admission if a query fails.

`--check` makes no persistent configuration or application change. It takes the existing operation lock and runs health in a bounded transient service, with a temporary protected adapter guard that successful completion removes. An interrupted check can retain that guard and require serialized recovery. It creates a transient DynamicUser service and protected recovery records, but no persistent user, release, service/timer, image, container, registration, or GitHub state. Every operating mode, including `--check`, requires root to access protected policy, credentials and recovery state and create the transient unit.

## Filesystem contract

| Path | Owner/mode | Purpose | Uninstall |
| --- | --- | --- | --- |
| `/etc/ci-fleet-deployer/` | root `0700` | host-local policy boundary | retained |
| `/etc/ci-fleet-deployer/deployer.conf` | root `0600` | bounded non-secret policy and references | retained |
| `/etc/ci-fleet-deployer/adapters/` | root `0700` | application-owned adapter | retained |
| `/etc/ci-fleet-deployer/credentials/` | root `0700` | credential files | retained |
| `/etc/ci-fleet-deployer/evidence/` | root `0700` | approval/capability/checkpoint evidence | retained |
| `/opt/ci-fleet-deployer/releases/<commit>/` | root `0755` | immutable core runtime release | retained |
| `/opt/ci-fleet-deployer/current` | root symlink | atomically selected core release | removed |
| `/var/lib/ci-fleet-deployer/` | root `0700` | active policy, request, drain, transaction, LKG state | retained except transient drain/active state |
| `/var/lib/ci-fleet-deployer/.adapter-recovery/` | root `0700` | durable dispatch and recovery records | retained |
| `/var/lib/ci-fleet-deployer-container-credentials/` | root `0711`, entries root/daemon group `0710`, files `0440` | stable read-only application bind sources | retained |
| `/var/lock/ci-fleet-deployer/` | root `0700` | flock serialization boundary | retained |
| `/var/log/ci-fleet-deployer/` | root `0700` | secret-free audit log | retained |
| `/etc/systemd/system/ci-fleet-deployer*` | root `0644` | deploy, health, cleanup, and drain units/timers | removed |

Releases, last-known-good state, audit records, configuration, credentials, and evidence are retained deliberately. Their retention or destruction is a separate operator decision.

## Application adapter contract

The adapter source is an application-owned root-only executable under `/etc/ci-fleet-deployer/adapters`. Its SHA-256 is pinned in `deployer.conf`. Core invokes exactly one positional operation:

```text
adapter validate
adapter health
adapter cleanup
adapter deploy
adapter rollback
```

`validate` must be non-mutating and must prove that the candidate policy is usable before core changes the active release. `health` returns zero only when the deployer and application-owned contract are healthy. `cleanup` may remove only resources carrying the application's exact deployer ownership identity; it must never run global prune or touch unrelated resources. `deploy` reads the active policy and request paths from the documented environment variables and owns application-specific staging, rollout, health, and rollback. `rollback` restores application state compatible with the recorded last-known-good core policy.

Every Docker resource must carry four labels from the active policy: `io.randomdevelopment.ci-fleet.role=deployer`, `io.randomdevelopment.ci-fleet.identity=<DEPLOYER_IDENTITY>`, `io.randomdevelopment.ci-fleet.environment=<ENVIRONMENT>` and `io.randomdevelopment.ci-fleet.target=<TARGET_ID>`. Names begin with `ci-fleet-deploy-<DEPLOYER_IDENTITY>-`. Host-role isolation rejects any unlabelled or differently labelled workload as unrelated, so unlabelled adapter resources break subsequent health, cleanup, deployment, and installer operations.

Operations have no interactive input. Zero means success; nonzero means failure. Budget adapter work against the [installer deadlines](../scripts/test_deployer_adapter.py) and [service timeouts](../scripts/test-deployer-units.sh). The adapter must avoid child processes that outlive those bounds, redact logs, and never print credential contents, authorization headers, cookies, private endpoints, or secret-manager responses. Core validates immutable identifiers and approval evidence; it cannot validate application-specific correctness.

The Docker API permits only the approved digest-pinned artifact, scoped internal bridge networks, local named volumes without driver options, and containers with positive limits capped at 2 GiB memory, two CPUs and 256 PIDs, private cgroups/namespaces, `--cap-drop ALL`, `--read-only` and `--security-opt no-new-privileges`. The opt-in Chromium profile below is the only custom seccomp capability. The broker rejects public Docker binds and accepts explicit IPv4 loopback bindings above port 1023 for compatibility. Use the [Unix socket ingress contract](#host-local-http-ingress) for a host-local HTTP route. Build, exec, archive access, global pruning, arbitrary binds and alternate network attachments are rejected. Every image-declared volume destination must use a pre-created scoped labelled volume, so Docker cannot create anonymous volumes during container creation. The broker drops adapter-supplied registry authentication headers. Pulls use anonymous registry access; private artifacts must be preloaded by a separately authorized operator process. Adapters must use this contract rather than unrestricted Compose or host administration. Validation and health can only read; cleanup can only inspect and delete scoped resources.

### Host-local HTTP ingress

On Docker 26.1.5 and 29.4.2 a container on an internal bridge can pass its
in-container HTTP check while the host loopback connection is refused.
`HostConfig.PortBindings` lists the requested binding on both versions.
`NetworkSettings.Ports` is empty on 26.1.5 and lists the exposed port with a
null binding on 29.4.2. Use a host-local reverse proxy with a
pathname Unix socket upstream on a scoped named volume. Keep the workload on
its internal bridge and omit Docker port publishing. [Moby 26.1.5 source](https://github.com/moby/moby/blob/v26.1.5/libnetwork/endpoint.go#L609-L614)

1. Provision one dedicated, labelled local volume with no driver options for
   the exclusive HTTP service. Give only that service a writable mount at a
   fixed path such as `/run/ingress`. In the approved image, give the empty
   mount directory mode `0755` and ownership by the service's numeric UID
   and GID. Docker can copy the image directory's ownership and mode to the
   empty volume on first use. Use the same non-root UID, GID, volume and
   socket path in the candidate and the last-known-good artifact. The
   application serves HTTP on `/run/ingress/http.sock` and declares a Docker
   health check that makes an HTTP request through that socket. Keep
   credentials and application data in their own storage.
2. On the host, the authorized operator verifies the volume name, ownership
   labels, local driver, empty options and canonical `Mountpoint` with
   `docker volume inspect` against the dedicated daemon. Match the path to
   `<data-root>/volumes/<scoped-volume>/_data` under the operator-approved
   Docker data root. Verify ownership and mode after Docker initializes the
   volume. Read the actual rootless daemon's `uid_map` and `gid_map` under
   `/proc/<pid>/`. In the matching row, the host ID is the outside start
   plus the container ID's offset from the inside start. Keep ownership
   inside that mapping and configure it through the image and daemon.
   The original `Mountpoint` must sit below a protected ancestor such as a
   daemon-owned mode-`0700` directory with no access ACLs outside the
   workload's mounts.
   Verify that the proxy worker and an unrelated host account cannot
   traverse the original path. The proxy needs search and socket access
   through the separate mount below. A mode-`0666` socket relies on both
   host paths having these protections.
3. The operator exposes only that volume directory to the proxy through a
   private, read-only bind mount with `nosymfollow`. Use the mount helper
   below. It opens each source directory without following symlinks and
   binds the open directory, so a path swap cannot redirect the privileged
   mount. The kernel also rejects symlinks at the socket filename during
   proxy requests. Keep the target ancestors root-owned and outside the
   workload's control. Give search access on the route directory to only
   the dedicated unprivileged proxy group. Keep the proxy worker outside
   the daemon group and away from deployer credentials and the data root.
   Make the route private before attaching the volume so the initial bind
   cannot propagate to another mount namespace.
   Start the proxy only after the verified mount succeeds. Apply that
   ordering on boot and stop the proxy before unmounting or replacing the
   volume. If setup is interrupted, keep the proxy stopped and unmount
   the incomplete route before retrying.

Example host mount for a fictional target. Set `volume_dir` to the verified
volume `Mountpoint` and use the actual proxy worker's group in place of
`example-proxy`. Run from the reviewed ci-fleet checkout as root with the
proxy stopped and any incomplete upstream mount removed.

```bash
route=/run/ci-fleet-ingress/example-staging
install -d -o root -g example-proxy -m 0710 "$route" &&
mkdir -p -m 0755 "$route/upstream" &&
propagation=$(findmnt -n -o PROPAGATION --target "$route") &&
if [ "$propagation" != private ]; then
    mount --bind "$route" "$route" &&
    mount --make-private "$route"
fi &&
python3 -I scripts/deployer_ingress_mount.py "$volume_dir" "$route/upstream" &&
findmnt --mountpoint "$route/upstream" --output TARGET,SOURCE,VFS-OPTIONS,PROPAGATION
```

Set the host proxy upstream to the mounted socket and use a loopback listener
for the host-local route. Other local processes can reach a loopback TCP
listener. Apply proxy or application authentication if those callers lack
authorization. For example, in an nginx `http` block:

```nginx
upstream example_staging {
    server unix:/run/ci-fleet-ingress/example-staging/upstream/http.sock;
}
server {
    listen 127.0.0.1:18080;
    location / {
        proxy_pass http://example_staging;
    }
}
```

During deployment, the adapter must stop the incumbent and verify it exited.
If the incumbent has a restart policy, remove the stopped container through
the broker while retaining the socket volume. A stopped container with no
restart policy may be retained. Only then may the candidate remove the stale
socket entry or bind at the same path.
Configure [verified-stop rollback](#install-check-repair-upgrade-drain-and-rollback)
for the socket owner so core verifies the incumbent's exit before dispatching
the retained adapter. Expect the upstream to be unavailable during the stop
and start. Connect to the pathname again for new requests.
Keep the mounted volume through deployment, rollback and ordinary adapter
cleanup. During retirement, stop the route and unmount before removing the
volume. Unmount the route directory too if setup used a self-bind.

The adapter checks the Docker health status through the broker. The host
operator checks the separate ingress path with a request through the proxy's
loopback listener. Before staging cutover, exercise both checks before and
after verified-stop rollback on the intended dedicated rootless deployer.
Verify the response identifies the expected artifact and the proxy works with
its intended UID and group. Confirm that the proxy cannot reach the stopped
service, follow a symlink out of the volume or bypass the mount through the
original path. Check that the workload retains its internal bridge with no
published ports. Record the daemon, kernel, proxy and reviewed
revisions with the redacted results. The disposable Docker fixture below
covers the routing and rollback contract. Dedicated rootless deployer
acceptance for this ingress path remains open in
[#194](https://github.com/RandomDevelopment/ci-fleet/issues/194).

### Pinned Chromium seccomp profile

The default Docker seccomp policy remains unchanged when an adapter sends only
`no-new-privileges`. An adapter may explicitly select `chromium-v1` by loading
the reviewed [profile](../deploy/seccomp/chromium-v1.json) and supplying exactly:

```python
profile = json.loads(profile_path.read_text())
security_options = ["no-new-privileges", "seccomp=" + json.dumps(profile)]
```

Supply the inline profile unchanged with `no-new-privileges` and an explicit
non-root user in the request or approved image. The
[adapter tests](../scripts/test_deployer_adapter.py) exercise profile
validation, inherited image users and forbidden options.

Review named users in the approved image and verify the actual runtime
UID; a username declaration alone does not attest the image's passwd contents.
The profile permits Chromium's user-namespace sandbox operations while retaining
the profile's default deny action and the broker's other containment limits.
Chromium must remain non-root and launch with its sandbox enabled. Actual browser
execution must pass on the intended kernel/rootless Docker combination; accepting
a profile does not prove kernel or AppArmor compatibility. See the
[security decision and risks](DESIGN-DECISIONS.md#opt-in-pinned-chromium-profile-for-the-deployment-broker).

Core supplies `CI_FLEET_DEPLOYER_CONFIG` and optional `CI_FLEET_DEPLOYER_REQUEST` as private credential copies. `CREDENTIAL_REF` in that config names the adapter-readable application credential. To bind it into a container, use `CI_FLEET_DEPLOYER_CONTAINER_CREDENTIAL` as the source and a read-only destination below `/run/secrets/`. Core materializes a durable copy under `/var/lib/ci-fleet-deployer-container-credentials`, keyed by target, daemon identity and credential contents. Credential stores and bind sources reject access/default ACLs so inherited entries cannot grant another principal secret access. The directory and file remain root-owned; only the dedicated daemon group can traverse the entry and read its mode-0440 credential. Containers with a non-root image user can add numeric group zero in the rootless namespace. These sources survive adapter completion and reboot. Rotation creates a new immutable source and preserves earlier sources for existing containers and rollback. Before consuming approval, deployment validates credential references from both the deployed snapshot and retained last-known-good policy. Retain their protected credential files while either policy needs them. Uninstall retains them. An operator may retire a source only after proving no container or retained recovery point references it. External providers must materialize the approved credential into the protected host-local file before invocation; direct external-provider access is unsupported by the private-network sandbox.

Rollback must be atomic from the adapter's perspective: nonzero restores the pre-call application state; zero means rollback health is already verified. For rollback only, core exports `CI_FLEET_DEPLOYER_ROLLBACK_COMMIT`. The adapter atomically writes this private runtime file as its final successful step. After a zero adapter exit, the executor submits the outcome through the broker. For exclusive services, core saves this outcome in its protected journal and publishes the rollback commit only after it verifies Docker readiness. A nonzero or signal exit with a runtime marker is ambiguous and retains recovery state. The broker authenticates outcome publication by the socket peer PID against the transient unit's current main executor PID. The executor disables process dumping before launching the adapter, preventing same-UID access to its private descriptors and memory. The adapter never receives the installer journal path or direct write authority. Core stages the last-known-good core before dispatch and finalizes a committed rollback from the retained transaction after interruption.

## Prepare host-local files

All commands in this section run on the dedicated deployer host and change host-local state. They do not contact GitHub or deploy an application.

```bash
sudo install -d -o root -g root -m 0700 \
  /etc/ci-fleet-deployer \
  /etc/ci-fleet-deployer/adapters \
  /etc/ci-fleet-deployer/credentials \
  /etc/ci-fleet-deployer/evidence
adapter_sha=$(sha256sum ./application-adapter | cut -d' ' -f1)
sudo install -o root -g root -m 0700 ./application-adapter \
  "/etc/ci-fleet-deployer/adapters/application-adapter.$adapter_sha"
sudo install -o root -g root -m 0600 /dev/null \
  /etc/ci-fleet-deployer/credentials/application.credential
sudoedit /etc/ci-fleet-deployer/credentials/application.credential
```

`sudoedit` writes the credential without displaying it. Do not use a secret value in a command argument, shell history, environment variable, fixture, or log. An external secret manager may provision this protected regular file before dispatch. Core accepts only the approved file provider for contained adapter execution.

Create checkpoint evidence only after an operator or approved external backup adapter has produced a recoverable checkpoint. Core cannot see or operate a hypervisor and does not claim to verify one. This example records evidence, not a secret:

```bash
sudo install -o root -g root -m 0600 /dev/null \
  /etc/ci-fleet-deployer/evidence/checkpoint.conf
sudoedit /etc/ci-fleet-deployer/evidence/checkpoint.conf
```

Use 1 to 128 characters for `CHECKPOINT_ID`. Start with an ASCII letter or
digit. The remaining characters may also include `.`, `_`, `:`, `@`, `/` and
`-`. The installer, runtime and observer use the approval ledger's format.

```text
SCHEMA_VERSION=1
ENVIRONMENT=staging
TARGET_ID=example-staging
CHECKPOINT_ID=checkpoint-20260808-1
RECORDED_AT=2026-08-08T19:55:00Z
```

Create independent exact-head approval evidence:

```bash
sudo install -o root -g root -m 0600 /dev/null \
  /etc/ci-fleet-deployer/evidence/approval.conf
sudoedit /etc/ci-fleet-deployer/evidence/approval.conf
```

Fictional manual/external evidence:

```text
SCHEMA_VERSION=1
ENVIRONMENT=staging
TARGET_ID=example-staging
SOURCE_COMMIT=1111111111111111111111111111111111111111
ARTIFACT_IMAGE=registry.example.invalid/example/app@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
APPROVAL_IDENTITY=example-reviewer
POLICY_IDENTITY=example-staging-policy-v1
APPROVAL_ID=approval-20260808-1
APPROVED_AT=2026-08-08T20:00:00Z
```

For `github-environment`, also create mode-`0600` capability evidence. This file must be produced by an authorized capability check; copying the fictional text is not proof:

```text
SCHEMA_VERSION=1
ENVIRONMENT=staging
TARGET_ID=example-staging
ENVIRONMENT_PROTECTION=verified
EXACT_HEAD=1111111111111111111111111111111111111111
CAPABILITY_ID=example-capability-check
CHECKED_AT=2026-08-08T20:00:00Z
```

The `ENVIRONMENT` and `TARGET_ID` bind the evidence to one installation; capability evidence produced for a different installation is rejected even when the source commit matches.

For production, a separate authorized process must also create evidence such as:

```text
SCHEMA_VERSION=1
ENVIRONMENT=production
TARGET_ID=example-production
SOURCE_COMMIT=1111111111111111111111111111111111111111
ARTIFACT_IMAGE=registry.example.invalid/example/app@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
AUTHORIZED_BY=example-production-authorizer
GATE_ID=production-gate-20260808-1
AUTHORIZED_AT=2026-08-08T20:00:00Z
```

Production deployment is currently disabled: `docs/DESIGN-DECISIONS.md` keeps production deployment paths separately gated, and the runtime rejects every production request until an accepted decision enables them. The evidence above documents the intended record shape only; it does not lift the gate. See the [proposed production automation decision](DESIGN-DECISIONS.md#proposed-opt-in-automatic-production-deployment-from-verified-releases).

Create the bounded configuration. Values cannot contain shell expressions; the installer parses `KEY=VALUE` without sourcing it. Unknown, duplicate, empty, malformed, or missing keys fail closed.

```bash
core_ref=$(git rev-parse HEAD)
adapter_sha=$(sha256sum ./application-adapter | cut -d' ' -f1)
adapter_path=/etc/ci-fleet-deployer/adapters/application-adapter.$adapter_sha
sudo install -o root -g root -m 0600 /dev/null \
  /etc/ci-fleet-deployer/deployer.conf
{
  printf 'SCHEMA_VERSION=1\n'
  printf 'CORE_REF=%s\n' "$core_ref"
  printf 'ENVIRONMENT=staging\n'
  printf 'TARGET_ID=example-staging\n'
  printf 'DEPLOYER_IDENTITY=staging-deployer-01\n'
  printf 'DOCKER_SOCKET=/run/ci-fleet-deployer-engine/docker.sock\n'
  printf 'ADAPTER_PATH=%s\n' "$adapter_path"
  printf 'ADAPTER_SHA256=%s\n' "$adapter_sha"
  printf 'CREDENTIAL_PROVIDER=file\n'
  printf 'CREDENTIAL_REF=/etc/ci-fleet-deployer/credentials/application.credential\n'
  printf 'CREDENTIAL_SCOPE=staging\n'
  printf 'APPROVAL_PROVIDER=manual-exact-head\n'
  printf 'APPROVAL_EVIDENCE_PATH=/etc/ci-fleet-deployer/evidence/approval.conf\n'
  printf 'CHECKPOINT_EVIDENCE_PATH=/etc/ci-fleet-deployer/evidence/checkpoint.conf\n'
  printf 'SOURCE_COMMIT=1111111111111111111111111111111111111111\n'
  printf 'ARTIFACT_IMAGE=registry.example.invalid/example/app@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n'
  printf 'NETWORK_HOST=registry.example.invalid\n'
  printf 'MIN_DISK_GIB=10\n'
  printf 'REQUIRE_COMPOSE=1\n'
} | sudo tee /etc/ci-fleet-deployer/deployer.conf >/dev/null
sudo chmod 0600 /etc/ci-fleet-deployer/deployer.conf
```

Optional host-local keys enable verified pre-replacement shutdown during `--rollback` for singleton workloads such as schedulers:

```text
ROLLBACK_EXCLUSIVE_SERVICES=scheduler
ROLLBACK_STOP_TIMEOUT_SECONDS=120
ROLLBACK_STOP_SIGNAL=SIGTERM
```

`ROLLBACK_EXCLUSIVE_SERVICES` is a comma-separated list of 1 to 32 unique service identifiers (`^[a-z0-9][a-z0-9._-]{0,63}$`), where `ci-fleet-deploy-<DEPLOYER_IDENTITY>-<service>` is at most 128 characters. `ROLLBACK_STOP_TIMEOUT_SECONDS` is optional (`1` to `600`, default `120`), and the product of exclusive service count across active and last-known-good policies and timeout cannot exceed `1800` seconds. `ROLLBACK_STOP_SIGNAL` is optional (`SIGTERM`, `SIGINT`, `SIGQUIT`, `SIGHUP`, `SIGUSR1`, `SIGUSR2`, or `SIGWINCH`); `SIGKILL` is forbidden in policy. When `ROLLBACK_STOP_SIGNAL` is omitted, rollback reads the container's `StopSignal` if it is in the graceful allowlist, defaults to `SIGTERM` if empty, and rejects `SIGKILL` or unknown signals before signaling. An explicit active timeout or signal takes precedence over the retained value. If neither policy specifies a value, core uses the default described above. Upgrade and deploy validate the combined stop policy before changing the rollback point. Both timeout and signal keys require `ROLLBACK_EXCLUSIVE_SERVICES`.

Core resolves each service only within the target's four ownership labels (`role=deployer`, `identity`, `environment`, `target`). A container matches `<service>` when its `io.randomdevelopment.ci-fleet.service` label equals `<service>`, or when that label is absent and its container name equals `ci-fleet-deploy-<DEPLOYER_IDENTITY>-<service>`. Multiple active or restartable matches, conflicting labels, or paused containers fail closed before signaling. Core allows retained containers that have exited with restart disabled. Sibling non-exclusive containers and persistent volumes remain untouched.

Core commits supporting these keys reject unknown policy keys on older revisions. Upgrade to a supporting `CORE_REF` before adding `ROLLBACK_*` fields to `deployer.conf`, and keep both the active release and the retained last-known-good `CORE_REF` on supporting commits; `--rollback` blocks if a last-known-good policy declaring `ROLLBACK_*` points at an older core release without support.

For an external secret manager, provision the protected credential file before invocation, keep `CREDENTIAL_PROVIDER=file`, and set `CREDENTIAL_REF` to its canonical path. For GitHub Environment approval, use `APPROVAL_PROVIDER=github-environment` and add `APPROVAL_CAPABILITY_EVIDENCE_PATH=/etc/ci-fleet-deployer/evidence/github-capability.conf`. Production additionally requires `PRODUCTION_AUTHORIZATION_EVIDENCE_PATH=/etc/ci-fleet-deployer/evidence/production-authorization.conf`.

## Install, check, repair, upgrade, drain, and rollback

These commands run from a clean checkout at the exact `CORE_REF` on the dedicated deployer host.

Fresh install changes the host:

```bash
sudo ./scripts/install-deployer.sh \
  --install --config /etc/ci-fleet-deployer/deployer.conf
```

Installer `--check` requires authorization to start a transient health service. On success it leaves the application and active configuration intact. If interrupted, it can leave a protected adapter guard. [Failure recovery](#failure-recovery)

```bash
sudo ./scripts/install-deployer.sh \
  --check --config /etc/ci-fleet-deployer/deployer.conf
```

Repair owned drift without selecting a different environment or target; changes the host only when drift exists:

```bash
sudo ./scripts/install-deployer.sh \
  --repair --config /etc/ci-fleet-deployer/deployer.conf
```

Upgrade after updating the exact core/source/artifact/approval/checkpoint fields; changes the host transactionally. Adapter bytes are immutable too: install changed bytes at a new digest-suffixed path, update `ADAPTER_PATH` and `ADAPTER_SHA256` together, and retain the old path while any deployed or last-known-good policy names it. Never overwrite the adapter at its existing path; pre-convergence verification intentionally requires those old bytes so rollback remains executable.

```bash
sudo ./scripts/install-deployer.sh \
  --upgrade --config /etc/ci-fleet-deployer/deployer.conf
```

The adapter candidate passes `validate` before activation. Core stages a complete commit-pinned release, atomically switches it, writes active policy/state with mode `0600`, and derives last-known-good from the atomically published deployed policy/state snapshot rather than an undeployed candidate. A failed candidate does not replace the current release or remove drain state.

Drain before reboot or maintenance; changes drain state and refuses while a deployment is active:

```bash
sudo ./scripts/install-deployer.sh \
  --drain --config /etc/ci-fleet-deployer/deployer.conf
sudo systemctl start ci-fleet-deployer-drain.service
```

After maintenance, explicitly resume through the same serialized installer boundary. This removes the managed drain marker only after full installed-state convergence, role isolation, and active-policy health pass; it is idempotent:

```bash
sudo ./scripts/install-deployer.sh \
  --resume --config /etc/ci-fleet-deployer/deployer.conf
```

Rollback changes the active core/application state but deliberately does not overwrite or depend on the operator-owned candidate evidence or registry preflight; it uses the retained last-known-good policy and local adapter. It refuses while a deployment is active. When `ROLLBACK_EXCLUSIVE_SERVICES` is configured on the active or last-known-good policy, `--rollback` stops each declared singleton before invoking `adapter rollback`. It sets `RestartPolicy=no`, sends the configured graceful signal without silent `SIGKILL`, and waits until Docker confirms the container has exited (`Running=false`, `Restarting=false`, `Paused=false`, `Pid=0`, `RestartPolicy=no`). During the adapter run, the broker prevents creating or starting overlapping exclusive containers, blocks starting containers with unapproved images, and requires one running replacement for each service declared by the last-known-good policy. Unchanged non-exclusive containers may keep their existing image. Containers started by the rollback must use the approved artifact. Core verifies the replacement’s Docker image ID. A configured Docker health check must report `healthy` before commit. The broker serializes Docker mutations and rejects further writes after the executor publishes the rollback outcome. Core waits up to 30 seconds for a starting health check and retains the successful adapter outcome if readiness is unverified. Once core records that the Docker broker finished processing requests, retry `--rollback` after checking Docker health to verify the existing workload without dispatching the adapter again. If broker completion is unverified, core blocks for operator recovery. If commit publication is interrupted or its directory sync exceeds the readiness deadline, recovery verifies Docker readiness again before accepting the commit. Core persists the pending-marker removal before discarding the adapter unit reference. Before retiring the committed rollback journal, core runs read-only `adapter health` and writes the rolled-back artifact, exclusive services, escalation state, and elapsed stop duration to `/var/log/ci-fleet-deployer/audit.log`. A failed or interrupted post-commit health check retains the journal so recovery can rerun the read-only probe. Core writes one successful audit entry per rollback transaction and publishes the deployed snapshot after application health passes.

```bash
sudo ./scripts/install-deployer.sh \
  --rollback --config /etc/ci-fleet-deployer/deployer.conf
```

If graceful shutdown times out or exit cannot be verified after a stop begins, core reports the environment, target, service, container ID, and reason, logs `result=stop_failed` to `audit.log`, leaves `install-state.json`, `active-policy.conf`, and the `current` symlink at their pre-rollback state, and retains the rollback transaction. Subsequent checks, upgrades, repairs, drains, resumes, and runtime operations block while exit is unverified or a stopped service awaits its replacement. The per-service timeout includes disabling restart and requesting the graceful stop. A timely observation of the same active container can establish an escalation-eligible timeout. A late Docker reply or uncertain I/O leaves exit unverified and does not authorize SIGKILL. Wait for the workload to exit and rerun `--rollback`, or explicitly authorize `SIGKILL` escalation after timeout (which audits `result=stop_escalated escalation=sigkill` before signaling and still verifies exit within 30 seconds):

```bash
sudo ./scripts/install-deployer.sh \
  --rollback --force-stop-timeout --config /etc/ci-fleet-deployer/deployer.conf
```

The report's next action is `restore-host-policy-evidence-then-check`. Restore the prior reviewed `deployer.conf`, exact-head approval evidence, and checkpoint evidence through the protected operator process that created them. Keep secret values out of the shell. Then run the authorized check, which starts a transient health service. If interrupted, follow the [adapter guard recovery guidance](#failure-recovery).

```bash
sudo ./scripts/install-deployer.sh \
  --check --config /etc/ci-fleet-deployer/deployer.conf
```

A cross-environment or cross-target in-place upgrade is rejected. Build a separately isolated host with its own identity and credential scope instead.

## Submit an approved deployment

See the [application deployment path](ARCHITECTURE.md#application-deployment-path)
for the steps from a tested commit to a running application and the trust
boundaries between them.

Place one root-owned mode-`0600` request at `/var/lib/ci-fleet-deployer/request.conf`. It uses the same exact-head approval fields shown above. No secret values belong in the request. Before invoking the adapter, runtime revalidates host-role isolation and all protected approval, capability, checkpoint, and production evidence, then permanently consumes the stable `APPROVAL_ID`; changing the approval time, approver, policy, or other request fields cannot reuse it. Failed attempts require a new approval ID. The durable replay ledger lives at `/var/log/ci-fleet-deployer/consumed-requests`, outside application state cleanup. New markers use `approval-` followed by the SHA-256 of the approval ID. Runtime retains stable markers from either ledger location. Legacy markers that hash the entire request cannot establish which approval IDs were consumed, so runtime preserves them and refuses deployment pending operator reconciliation from trusted evidence or checkpoint recovery. Never delete a replay ledger to bypass that refusal. Recovery restores every consumed marker, including earlier attempts. After success it restores protected active core state, records the deployed policy as the application-compatible rollback point, and durably moves the request to `last-request.conf` before writing the success audit record.

Then run on the deployer host; this changes the application target through its adapter:

```bash
sudo systemctl start ci-fleet-deployer.service
sudo systemctl status --no-pager ci-fleet-deployer.service
```

Runtime operations and installer `--check` use the same flock. Deploy writes a mode-`0600` active-operation marker and removes it on completion. The protected adapter guard is retired only after successful durable core/application publication. A failed contained deployment retains the guard for operator reconciliation. While the adapter runs, `systemd-inhibit` blocks shutdown and sleep. Upgrade, rollback, drain, and uninstall refuse while that marker belongs to a live or bounded recent process. A root-owned stale marker older than the fixed one-hour recovery bound is removed only by a serialized mutating installer run. Unsafe or malformed stale state fails closed.

Health runs every five minutes and cleanup daily. Their root services keep managed state and logs read-only except the protected adapter recovery store. They use protected temporary policy copies. Cleanup refuses while drained and is delegated to the application adapter because only application-owned code knows its exact resources. Core itself issues no Docker delete or prune command.

## Verification and reports

Verify unit definitions and state without reading protected content:

```bash
sudo systemd-analyze verify /etc/systemd/system/ci-fleet-deployer*.service \
  /etc/systemd/system/ci-fleet-deployer*.timer
sudo systemctl is-enabled ci-fleet-deployer-health.timer ci-fleet-deployer-cleanup.timer
sudo systemctl is-active ci-fleet-deployer-health.timer ci-fleet-deployer-cleanup.timer
sudo stat -c '%U:%G %a %n' \
  /etc/ci-fleet-deployer \
  /var/lib/ci-fleet-deployer \
  /var/lock/ci-fleet-deployer \
  /var/log/ci-fleet-deployer
```

Every installer exit emits one stable secret-free report. Example:

```text
REPORT action=install result=CHANGED environment=staging target=example-staging version=2222222222222222222222222222222222222222 digest=sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa health=healthy changed=yes rollback_available=no next=run-check
```

`result` is one of `CHANGED`, `NO_CHANGE`, `BLOCKED`, or `FAILED`. `BLOCKED` means an operator prerequisite or safety gate must be resolved. `FAILED` means attempted candidate work failed. The report includes identifiers, never credential contents.

`rollback_available=yes` means the installer verified the completed request,
the retained release and policy, the adapter digest and the credential
reference. The retained state, policy, adapter and credential file must each
have exactly one hard link and be at most 1 MiB. Deployment checks these
limits before consuming approval. The installer also checks that the active
and retained stop policies work together and that the retained core supports
its stop settings. Rollback repeats these checks and verifies live host and
workload conditions before running the adapter.

## Failure recovery

Approval consumption first publishes a protected durable `pending-consumption.json` record with the request identities and audit offset. Core then makes the replay marker and consumption audit durable before retiring the pending record or dispatching the adapter. Recovery repairs a missing marker or partial audit append without duplicating the entry. Read-only runtime operations refuse pending consumption. A new deploy or a mutating installer run reconciles it under the deployer lock after role admission. Rollback checks Docker isolation using the retained policy before it recovers pending consumption. Fresh snapshot creation records and syncs its recovery name before allocating or publishing the snapshot.

A rollback transaction that retains an adapter-unit record also requires the durable adapter journal to prove completed, non-uncertain execution before core restoration or finalization. The contained executor confirms either a committed rollback or a normal application failure through the broker. Success without a commit marker, signal termination before commitment, or lost outcome confirmation leaves the journal in flight. Completed rollback records bind that outcome to the protected commit marker; older records without outcome confirmation require operator reconciliation. This check still applies after reboot removes the volatile operation guard. Missing or in-flight journals, Docker uncertainty and failed commit-marker publication retain the transaction for operator recovery; an inactive transient unit alone is insufficient.

Installer transaction recovery runs before standalone volatile-guard recovery. After verifying the completed adapter record, it durably retires both dispatch guards and their shared adapter journal while the transaction's commit marker still exists, then restores or finalizes core state. A same-boot retry cannot delete the completion evidence before discovering the transaction that references it.


New installer journals live in `/opt/ci-fleet-deployer/.installer-transactions`, outside adapter-accessible paths. They retain the incumbent core, deployed snapshot, pending/completed requests, drain marker, consumed-approval ledger, and audit history. Candidate health preserves that incumbent snapshot even when health succeeds. Recovery also recognizes older journals under `/var/lib/ci-fleet-deployer`. A legacy journal without an operation kind and with a rollback marker requires operator recovery. Restore the checkpoint or establish the journal's actual operation from trusted evidence before classifying it. Core cannot infer that operation from the marker alone. Mixed-role host state blocks adapter and journal recovery before either can mutate managed state. Retain the journal and resolve the host-role conflict through the reviewed operator recovery procedure. Runtime refuses work until an interrupted installer journal is recovered. Only a rollback transaction can honor an application rollback commit marker.

1. Do not delete the lock, state, or current release blindly.
2. Confirm whether `/var/lib/ci-fleet-deployer/active-operation` names a live process.
3. If live, wait or follow the application adapter's documented bounded recovery. Never interrupt an unknown deployment to force an upgrade.
4. If the installer reports safe stale state, rerun the same mutating command; it removes only a protected stale marker and current-core staging directory while holding the lock.
5. If candidate validation or activation failed, run `--check`; the previous active release remains selected.
6. If application health failed after an authorized deployment, run `--rollback`, then `--check`.
7. If machine recovery is required, use the checkpoint named in the protected evidence or rebuild the isolated host from reviewed inputs. Core does not operate the hypervisor.

## Uninstall

Uninstall changes the host, drains first by refusing any active deployment, disables timers, removes only ci-fleet deployer units and the current activation pointer, and is idempotent:

```bash
sudo ./scripts/install-deployer.sh \
  --uninstall --config /etc/ci-fleet-deployer/deployer.conf
```

It retains configuration, credential references and files, evidence, immutable releases, audit log, and last-known-good state. Review retention policy and destroy those items separately only after access revocation and audit requirements are satisfied. It never unregisters a runner, modifies GitHub, deletes an application repository, or removes unrelated Docker resources.

## Optional read-only management view

The deployer observer follows the [endpoint observation access policy](ENDPOINT-UI-DESIGN.md#access-on-port-80).
Enable it on a dedicated deployer only after separate host authorization and
approval of the HTTPS gateway. Authorize operators who may see this host's
logical target and immutable source and digest identities. The gateway strips
client authentication and identity headers and supplies a separate backend
read bearer to the observer on `127.0.0.1:80`. Browser sessions stay on HTTPS.
The bearer gives observation access only. Exact deployment approval and
[independent Git configuration review](CONFIGURATION-APPROVAL.md) keep their own evidence.

Use the root-owned mode-`0700` directory `/etc/ci-fleet-deployer/observer`
with two root-owned mode-`0600` regular files:

| File | Contents |
| --- | --- |
| `gateway.json` | `{"operator_access":"authenticated-authorized-https","upstream":"loopback-backend-bearer","client_authentication_headers":"stripped"}` |
| `backend-bearer` | A dedicated 43-character unpadded base64url bearer generated from 32 random bytes, with no final newline |

From the exact reviewed checkout matching the installed deployer revision,
use the separately authorized observer installer mode:

```bash
ref=$(git rev-parse HEAD)
sudo ./scripts/install-deployer.sh --enable-observer --ref "$ref"
```

The mode uses the deployer operation and host-role admission locks.
It installs only managed observer files and units. If port 80 is busy,
socket startup fails before the installer enables it at boot. Inspect the
existing listener through its owning runbook. The installer leaves it running.
The observer and existing application ingress use their own listeners.
An interrupted or failed enablement can leave its package, export directory, or
unit links in place. If socket startup succeeded before another step failed,
the observer may also be listening. The installer reports `changed=yes` and
`next=retry-or-disable-observer` when the attempt changes managed state. Retry
with the same reviewed checkout or run `--disable-observer` before uninstalling.
Reserve the `ci-fleet-deployer-web` user and group name for this observer. The
socket checks for collisions at startup. A separate prerequisite checks the
name again before each web activation, bypasses the local `nscd` cache, and
rejects an existing dynamic lease. Systemd allocates the observer identity and
supplies the bearer only after the prerequisite succeeds. After a web process
failure, the socket can activate a fresh service on a new connection.

Through the gateway, use `/` for the view and `/api/v1/deployer` for its read
response. A separate publisher samples protected evidence every 30 seconds
and atomically writes `/var/lib/ci-fleet-deployer-observer/exports/endpoint.json`.
The web service receives that export and the observer bearer. It runs independently
of Docker and the deployer services. It cannot access deployment credentials,
adapter execution, the rootless Docker socket, broker control, or recovery journals.
Only the publisher reads protected deployment records. It runs no application,
adapter, or recovery command. There are no browser action controls.

- The selected runtime revision matches the installed policy and core pointer
  only after the publisher checks the local release manifest and its files.
  An interrupted transaction or a changed release makes the selection unverified.
- Requested and approved identities come from different records. The publisher
  checks their full artifact references and exports only source commits and
  digests. Approval and checkpoint ages use the timestamps in their evidence.
  Matching evidence does not establish replay eligibility, checkpoint
  recoverability, or permission to deploy.
- The deployed record requires matching completion evidence and a validated
  deployed snapshot. The install-seeded rollback baseline can appear separately
  when deployment completion is unconfirmed. A newer unresolved attempt or
  an incomplete audit record leaves deployment evidence unconfirmed. The
  last-known-good view checks a retained policy pair and release. It labels
  the candidate's identity and original installation time. Credential and
  adapter availability, current health and rollback readiness require
  independent verification.
- An active operation or interrupted installer can leave evidence unknown.
  The publisher reports observed guards, drain and fixed transaction phases.
  An ended service, an exclusive-service stop journal or a rollback commit marker
  alone cannot establish finalization. Keep every guard for the existing
  [failure recovery](#failure-recovery) procedure.
- The publisher observes the operation lock without taking it. Two agreeing
  reads and stable protected-state metadata are required to publish a current
  observation. A concurrent change or an unavailable lock leaves evidence unknown.
- The view marks an export stale after two minutes and labels its details as
  historical. A missing or invalid export gives an unavailable view. Service
  state is a separate systemd observation. A manager outage makes it unknown
  without changing application or recovery state.

Disable observation before uninstalling the deployer, before rolling back to a
core without the observer lifecycle, or before replacing the observer package.
Use the checkout that installed the observer:

```bash
sudo ./scripts/install-deployer.sh --disable-observer
```

This removes the observer units, package and export. The operator-owned gateway
policy and bearer remain for explicit disposition. For rotation, stop the
observer socket and web service, replace the protected bearer, restart the
socket and update the gateway copy. A temporary observation outage is acceptable.

Repository tests use synthetic records and isolated fixtures. Prepared-host
acceptance remains separate. Verify gateway authentication and bypass resistance,
the real systemd sandbox and reboot, port conflict handling, Docker and service
outages, and observation through interrupted operations on the separately
authorized deployer. Production deployment, cleanup and rollback remain restricted.

## Repository-only validation

The deterministic test uses an explicit alternate-root test mode and mocked Docker/systemd/network commands. It never changes the test machine's Docker daemon, systemd, GitHub state, or a deployment target:

```bash
scripts/test-install-deployer.sh
```

## Repository verification and project migration

The owner removed prepared-host end-to-end testing as a merge requirement for PR #69 on 2026-10-13. The core implementation may merge after local tests, required CI on the exact head, and current-head review pass. Issue #22 remains open; repository verification does not claim host deployment or application acceptance.

Run the local deployer checks from the reviewed checkout:

```bash
bash scripts/test-install-deployer.sh
python3 scripts/test_deployer_adapter.py
bash scripts/test-deployer-units.sh
```

The lifecycle suite includes replay-ledger regressions and uses an isolated alternate root with mocked Docker, systemd and network commands. The adapter tests exercise the broker's adversarial validation and protected recovery contracts. Unit tests validate systemd definitions and boot-time operation-lock preparation. Run shell syntax, ShellCheck, documentation-link and committed-secret validation too. Required hosted CI retains container and full repository verification; no required check is removed by this decision.

Full local validation records the real Docker ingress case in the
`container-build-and-cleanup` log. To isolate that case on a disposable Linux
Docker host, run:

```bash
sudo unshare --mount --propagation private python3 scripts/test_deployer_ingress.py
```

Track adoption in [MMPriceFeed migration](https://github.com/RandomDevelopment/mmrss/issues/126), [TF2 Recommendation Engine migration](https://github.com/RandomDevelopment/TF2-Recommendation-Engine/issues/373), and [configuration-template adoption](https://github.com/RandomDevelopment/ci-fleet-config-template/issues/26). Application implementation PRs may use local disposable tests and required CI/review without waiting for a prepared-host end-to-end exercise. Keep existing deployment paths available until separately authorized cutover and rollback decisions are complete. The template's current logical inventory does not become executable deployment authority merely because the core merges.

Before host work, an operator separately authorizes the isolated staging host, target, reviewed adapter, credential/artifact provisioning, checkpoint creation/restoration and permitted deployment or failure exercises. Keep host inventory, credentials and detailed infrastructure evidence outside public Git. Production deployment, cleanup and rollback remain separately gated.

For an authorized rollout, adapt these checks to the application's actual requirements:

- Verify supported OS, rootless Docker, time/disk/network prerequisites and absence of ordinary-CI or unrelated host authority. Check the daemon account/group, socket ancestry, permissions and ACLs; neither daemon nor adapter may access protected recovery files or privileged sockets.
- Pin the core commit, adapter digest, application source commit and artifact digest. Provision target-only credentials and independent exact-source/exact-artifact approval evidence. Missing, mismatched and replayed approvals must fail closed.
- Establish a recoverable checkpoint and the operator's restoration procedure. Verify application data compatibility, credential persistence across restart/reboot/rotation and the retained rollback path.
- Install, rerun unchanged and check through real systemd. Inspect service/timer state and application health. Exercise drain/resume, failure/interruption recovery and scoped cleanup according to the authorized rollout plan.
- When retiring an installation, verify repeated uninstall removes activation while retaining operator-owned configuration, credentials, releases, rollback records and audits as documented.

These are operational adoption checks, not an end-to-end merge gate for PR #69. Local tests do not establish application adapter correctness, credential scope, host checkpoint recoverability or deployed application health. Record the tested commits/digests, results and any remaining uncertainty in the adopter's issue; publish only redacted reports and attestations.

Drain requires an existing managed deployer installation. All runtime operations
reject evidence of another host role, including a worker observer store,
unit files or loaded units. The deployer's own observer can stay enabled.
Runtime drain skips Docker inventory so a daemon outage or resource drift
cannot prevent draining. Resume and deployment still require full workload
admission. A committed application rollback restores and verifies its pinned
core pointer and systemd units before retiring the recovery journal. The
runtime verifies the inherited operation lock when it changes to the active
revision.

Scoped cleanup may delete an old approved artifact by its full digest reference through `DELETE /images/<reference>`. Core records authorized pulls in a protected target ledger. It refuses deletion of the current, deployed or last-known-good artifact, forbids force and parent pruning, and relies on Docker to refuse images still referenced by any container. Successful deletion retires the ledger entry. Unrelated images and global prune remain unavailable.
