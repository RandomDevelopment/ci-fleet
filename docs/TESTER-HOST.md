# Test-environment host

The installer is available for separately authorized testing. [Prepared-host acceptance](#external-acceptance-gate) remains open.

This role runs persistent or expiring deployed application test environments. It is deliberately separate from ephemeral CI workers and production deployers. It cannot register ordinary CI runners or promote production releases.

## First test environment

Run the commands in this guide on a dedicated Debian 12 or newer tester with
systemd. Stop if the host shares a Docker daemon with CI, has production
access or lacks an approved recovery procedure. Use a clean checkout at the
reviewed full commit. The installer needs root, Git, ShellCheck, `python3-yaml`,
the local default Docker context and socket, `runc`, and a system-wide Compose
v2 plugin with JSON rendering and `--wait-timeout`. Configure explicit Docker
address pools and keep Docker storage below 80% usage.

Before installation, verify that the reviewed Docker Engine build includes
the [loopback publishing fix](https://docs.docker.com/engine/network/port-publishing/)
from 28.0.0. Hosts using `firewalld` also need the
[reload fix in 28.3.3](https://docs.docker.com/engine/release-notes/28/#2833).
Record the installed version and any vendor backports. Stop if you cannot
verify the fixes. The installer does not check the Engine patch level.

1. Check the [isolation rules](#boundary) and [prepare the protected files](#prepare-host-local-configuration).
2. [Install and check the service](#fresh-install-or-repair). This enables
   maintenance. It does not start an application from a new definition.
3. [Start and inspect one environment](#environment-lifecycle). Verify its
   image digest, loopback route, expiration and [network isolation](#external-acceptance-gate)
   before handing it to a tester.

## Boundary

A tester host accepts only:

- a reviewed `ci-fleet` source commit for the tester service;
- root-owned host configuration and environment declarations;
- application images addressed by an immutable `sha256` digest;
- environment secrets stored below that environment's fixed host-local secret directory.

It rejects mutable images, public port binds, host bind mounts, external/unscoped Docker resources, custom volume drivers/options, privileged containers, added capabilities, host or shared namespaces, Docker API access, global container names, and credentials outside the environment secret boundary. Compose environment variables, env files, and configs are forbidden credential channels; use only fixed mode-`0600` Compose secrets. Every service must define positive CPU, memory, and PID limits, use a finite memory-plus-swap limit, remain OOM-killable, be read-only, set `cap_drop: [ALL]`, set `no-new-privileges=true`, and explicitly set `cgroup: private`. Health checks require the live cgroup namespace to remain private and revalidate the protected secret directory and files. The validated rendered Compose model is copied into protected runtime state before activation, so partial starts remain tracked and later cleanup does not depend on a mutable or deleted source definition. Test identity, networks, storage, routes, domains, data, and credentials must have no production authority. Host/network isolation is an external acceptance gate, not something this repository-only change can prove.

Compose source validation requires Debian's `python3-yaml` package. It decodes YAML keys before Compose runs and rejects external file loaders, including `include`, `extends`, `label_file`, and `env_file`. Escaped, tagged, anchored, and aliased keys follow the same rule. Duplicate and complex mapping keys are unsupported.

Compose may render memory and swap byte limits as JSON numbers or decimal strings. The runtime stores both as numeric byte limits before activation and live inspection; malformed or unlimited values still fail policy validation. Repeated convergence compares decoded models so a change in JSON formatting alone does not require a reset.

Health checks compare live volume names, drivers, network attachments, resource limits, and OOM settings with the protected model. A running service without a Docker healthcheck is allowed; an unhealthy Docker healthcheck still fails validation. Health checks also attempt a TCP connection to the declared loopback route with a five-second timeout. DNS and HTTPS probes bypass inherited proxies. Unmanaged systemd drop-ins and markers for another host role prevent activation.

The worker observer store (`/var/lib/ci-fleet-observer`) or any worker
observer unit (`ci-fleet-observer*`) blocks installation, convergence and
health checks. Check both the unit files and the units loaded by systemd.
Scoped removal and expiration cleanup leave worker observer files intact.

Compose provider executables, init containers, model-runner dependencies, and anonymous or undeclared volume mounts are unsupported. Override every image-declared `VOLUME` target with a declared project mount; otherwise post-activation inspection rejects its anonymous mount and retains the environment for scoped removal. Networks must keep IPv4 enabled; IPv6 networks and allocations are unsupported. Service-level `tmpfs` is unsupported; declare tmpfs mounts through `volumes` with `type: tmpfs`.

Runtime commands use a fresh empty Docker client configuration, so inherited client proxies, credential helpers, and registry credentials are unavailable. Images must be pullable without those credentials or already available to the daemon.

Removal keeps the protected state until the project has no remaining containers, networks, or volumes. Installation and checks verify systemd's effective fragment and drop-in paths before accepting the maintenance units. Admission and health also reject foreign roles reported by systemd's loaded-unit and unit-file inventories. Higher-priority files or symlinks named `ci-fleet-tester-lock.conf` in `/etc/tmpfiles.d`, `/run/tmpfiles.d`, or `/usr/local/lib/tmpfiles.d` are forbidden. Uninstall stops both maintenance services after disabling their timers and before removing the runtime.

The host's root administrators and Docker daemon are trusted. Health checks verify the isolation settings listed above; they do not attest process arguments, environment variables, or healthcheck definitions after an administrator recreates a container outside this runtime. Review image defaults and use the protected definitions for application changes. Restrict Docker administration to authorized operators.

## Prepare host-local configuration

On a fresh tester, create the protected directories and empty configuration
as root. **Skip this block on repair or upgrade.** Replacing an existing
`/etc/ci-fleet-tester/tester.env` would erase the host settings. Keep these
files out of Git.

```bash
sudo install -d -m 0700 \
  /etc/ci-fleet-tester \
  /etc/ci-fleet-tester/environments \
  /etc/ci-fleet-tester/definitions \
  /etc/ci-fleet-tester/secrets
sudo install -m 0600 /dev/null /etc/ci-fleet-tester/tester.env
```

Set the following values in `tester.env` after replacing the fictional probe host.

```text
CI_FLEET_TESTER_DEFAULT_TTL_SECONDS=86400
CI_FLEET_TESTER_MAX_ENVIRONMENTS=20
CI_FLEET_TESTER_DISK_WARN_PERCENT=80
CI_FLEET_TESTER_NETWORK_PROBE_HOST=tester-probe.invalid
CI_FLEET_TESTER_HTTPS_PROBE_URL=https://tester-probe.invalid/health
CI_FLEET_TESTER_ISOLATION_ACK=test-only-no-production-authority
```

Use the same test-only hostname for DNS and HTTPS. The HTTPS probe sends a
HEAD request without credentials and ignores curl's default configuration
and inherited proxies. Verify the host has no production identity or network
authority before setting the isolation acknowledgement.

For environment `example-preview`, create root-owned mode-`0600` `/etc/ci-fleet-tester/environments/example-preview.env`:

```text
CI_FLEET_TESTER_PROJECT=example-project
CI_FLEET_TESTER_OWNER=example-owner
CI_FLEET_TESTER_COMPOSE_FILE=/etc/ci-fleet-tester/definitions/example-preview.yaml
CI_FLEET_TESTER_EXPIRES_AT=REVIEWED_FUTURE_UNIX_TIME
CI_FLEET_TESTER_ROUTE_SERVICE=web
CI_FLEET_TESTER_ROUTE_PORT=18080
```

Set the expiration to a future Unix timestamp within seven days. Put this
example in the root-owned mode-`0644` file named by `CI_FLEET_TESTER_COMPOSE_FILE`.
Replace the image with an approved digest for a service that listens on port
8080 and can run with a read-only filesystem. Keep credentials out of this file.

```yaml
services:
  web:
    image: registry.example/example/app@sha256:REVIEWED_64_HEX_DIGEST
    ports:
      - "127.0.0.1:18080:8080"
    read_only: true
    cap_drop: [ALL]
    security_opt: ["no-new-privileges:true"]
    cgroup: private
    cpus: 0.5
    mem_limit: 128m
    memswap_limit: 256m
    pids_limit: 128
    logging:
      driver: local
      options:
        max-size: "10m"
        max-file: "3"
        compress: "true"
```

Publish exactly one TCP route on loopback at the declared port. Let Compose
name networks and volumes under `ci-fleet-test-<environment>_`. Every service
must use the `local` logging driver with the exact options shown above. Health
checks verify these limits and the `runc` runtime. Update existing definitions
before upgrading.

If credentials are required, create `/etc/ci-fleet-tester/secrets/example-preview` as root-owned mode `0700`, put only test-scope regular files there as root-owned mode `0600`, and reference them through Compose `secrets.file`. Symlinks, external secrets, production credentials, environment-variable secret transport, and files outside that exact directory are unsupported.

## Fresh install or repair

From the reviewed checkout, verify that HEAD matches the approved commit.
Installation writes the service release and enables health and expiration
timers. Its maintenance probes can remove expired environments.

```bash
ref=$(git rev-parse 'HEAD^{commit}')
sudo ./scripts/install-tester.sh --install \
  --config /etc/ci-fleet-tester/tester.env \
  --ref "$ref"
```

Expect `INSTALL_OK` with the reviewed `source_revision`. A second install with
unchanged files and healthy timers should report `changed=false`. Run the
following check separately. It probes the host and active environments and
can update observer health records. Require `CHECK_OK source_revision=` with
the same revision before continuing.

```bash
sudo ./scripts/install-tester.sh --check --config /etc/ci-fleet-tester/tester.env
```

## Environment lifecycle

With approval to start the test application, converge the environment. The
runtime validates the resolved model, saves a protected copy and starts the
project. Expect `CONVERGED`. Inspection reads the deployed state and probes
the route without changing the environment.

```bash
sudo /opt/ci-fleet-tester/tester-runtime --converge --environment example-preview
sudo /opt/ci-fleet-tester/tester-runtime --inspect --environment example-preview
```

Require `STATUS=running` in the output. Compare `IMAGE_DIGESTS`, `ROUTE_PORT`
and `EXPIRES_AT` with the approved inputs. `SOURCE_REVISION` identifies the
tester code used at convergence. Health checks compare both requested and
published Docker bindings with the saved model, then probe the loopback port.
An image may expose additional ports without publishing them. If the route
is missing or another binding appears, stop and check the container's actual
port mappings before retrying. A TCP connection alone cannot identify the app.

**Reset and removal delete disposable data.** Choose one operation only
when authorized. Reset removes this project's containers and volumes and
recreates the environment from the approved definition. Changing the deployed
Compose model requires reset.

```bash
sudo /opt/ci-fleet-tester/tester-runtime --reset --environment example-preview
```

To retire the environment, remove only its recorded Compose project and volumes.

```bash
sudo /opt/ci-fleet-tester/tester-runtime --remove --environment example-preview
```

`ci-fleet-tester-health.timer` checks every five minutes. `ci-fleet-tester-cleanup.timer` checks expiration every fifteen minutes. Each cleanup pass has five minutes to remove expired environments. The next pass retries any remaining expired environments.

Removal succeeds only after the runtime verifies that the project resources,
protected state file and deployed Compose model are gone. If either file
remains, cleanup fails and records no success for that environment.
If an interruption leaves just one file, preserve it for recovery. Verify the
original pair before retrying. Cleanup cannot infer ownership from a lone file.
Reset and expiry delete disposable data. Back up reviewed definitions and
fixture sources separately. The service never backs up credentials or
disposable volumes.

## Upgrade, validation, and rollback

Run the upgrade from the reviewed candidate checkout. It replaces the active
service release and runs the maintenance probes. Repeat the [installation
check](#fresh-install-or-repair) against the candidate revision after success.

```bash
ref=$(git rev-parse 'HEAD^{commit}')
sudo ./scripts/install-tester.sh --upgrade --config /etc/ci-fleet-tester/tester.env --ref "$ref"
```

The installer records the previous release in a protected journal before it
switches releases. If activation fails, verify that the previous release was
restored. An outstanding journal blocks checks and reset. Preserve the journal
and retry the installer or use an authorized rollback, even on the first
upgrade before a last-known-good file exists.
Rollback changes the tester release without resetting the application or
changing its image digest. Maintenance can still remove expired environments.
Verify `ROLLBACK_OK` and check the restored revision.

```bash
sudo ./scripts/install-tester.sh --rollback --config /etc/ci-fleet-tester/tester.env
```

## Optional tester observation

The [endpoint observation design](ENDPOINT-UI-DESIGN.md#access-on-port-80) applies to the tester management view. The tester still uses its reviewed, protected host-local policy. Observation is disabled until an operator enables it on a dedicated tester host. Repository tests cover the view. Prepared-host acceptance remains a separate step in [#124](https://github.com/RandomDevelopment/ci-fleet/issues/124).

Before enablement, provision the approved HTTPS gateway and a separate backend read bearer. Authorize only operators permitted to read every test environment on this host. The gateway strips client authentication and identity headers and injects its own backend bearer. Keep the gateway's browser session on HTTPS. Under the root-owned mode-`0700` directory `/etc/ci-fleet-tester/observer`, provision these root-owned mode-`0600` files:

- `backend-bearer` holds the 43 ASCII characters of a base64url-encoded 32-byte random value, with padding omitted and no trailing newline. Keep the gateway's copy in its own credential store.
- `gateway.json` records the operator-approved gateway configuration. Its exact values are shown below.

```json
{
  "operator_access": "authenticated-authorized-https",
  "upstream": "loopback-backend-bearer",
  "client_authentication_headers": "stripped"
}
```

From the checkout matching the reviewed active tester revision, enable observation:

```bash
ref=$(git rev-parse 'HEAD^{commit}')
sudo ./scripts/install-tester.sh --enable-observer --ref "$ref"
```

The installer uses the tester lifecycle, runtime and role-admission locks. The socket binds only to `127.0.0.1:80`. A conflicting listener causes enablement to fail. Keep the existing listener and retry after the port becomes available. This command does not start the tester health or cleanup services. Approved application loopback routes and their ingress stay in the existing tester policy. The installer creates neither an HTTPS gateway nor a public listener.

The `ci-fleet-tester-observer` group must have no members. Enablement fails
if `getent passwd` fails or lists any account with this primary group.

Use the HTTPS gateway to read the management view at `/` and its versioned read response at `/api/v1/tester`. Every request requires the backend bearer. The unprivileged web service receives an inherited management socket and reads an allowlisted snapshot from `/var/lib/ci-fleet-tester-observer/exports/endpoint.json`. It cannot access Docker, test-environment secret files, protected tester journals, or tester runtime commands. Interactive application access and all lifecycle commands stay with their existing operators.

The snapshot includes environment and project IDs, reviewed image digests, the recorded tester revision and time, expiry, and the approved loopback route class. The tester's active service revision is a separate field. The accepted environment state supplies no application source commit, so that field stays unknown. TCP reachability is the result of the tester's existing loopback probe. It cannot attest the external gateway or a domain. Compose contents, owner names, port numbers, route addresses, domains, and raw errors stay private.

The publisher reads the existing health and cleanup evidence without starting maintenance. Health and reachability carry the probe time. They become stale after 15 minutes and stay unknown when evidence is missing, mismatched, or from a previous Docker service run. A snapshot older than two minutes is stale. Invalid inventories are incomplete or unavailable. A pending activation or rollback journal leaves the active tester revision and current environment health unknown while preserving the tracked declarations. An expiry timestamp can pass while the environment still exists. The newest cleanup receipt reports success only after the existing scoped teardown verifies the resources are gone and removes the tracked state. A timer's result reports that maintenance run and cannot prove removal of a particular environment.

Disable observation before removing the tester role or replacing the observer with a different reviewed source. Core tester upgrades and rollback can proceed with observation installed. The observer keeps its boot-time lock rule through a core rollback. It continues to show records it can verify, with missing evidence marked unknown if the active tester release predates those records.

```bash
sudo ./scripts/install-tester.sh --disable-observer
```

Disabling removes the observer units, export, and observation receipts. The operator-owned gateway policy and backend bearer remain for explicit disposition. For backend bearer rotation, stop the observer socket and web service, replace the protected bearer, restart the socket and update the gateway's copy. A temporary observation outage is acceptable. Use the existing lifecycle command for any separately authorized environment changes.

## Removal

Remove every environment explicitly, verify no state remains, then uninstall:

```bash
sudo ./scripts/install-tester.sh --uninstall --config /etc/ci-fleet-tester/tester.env
```

Scoped environment removal and expiration cleanup remain available during foreign-role drift, missing or malformed global configuration, and missing definitions or secrets directories. They verify protected state and operate only on the recorded Compose projects.

Uninstall fails while any managed environment exists. It removes only tester units and immutable service releases. Host configuration, definitions, and secrets remain for explicit operator disposition; the script never guesses which credential may be deleted.

## External acceptance gate

[Issue #23](https://github.com/RandomDevelopment/ci-fleet/issues/23) tracks
acceptance on a separately authorized, isolated Debian Docker host. Record
the reviewed revisions and the results of a fresh install, unchanged second
install, application convergence, health checks, scoped reset, expiry cleanup,
upgrade, failed-upgrade restoration, rollback and removal. Use only test
identities, networks, storage, domains and data.

Verify that the application responds on the tester's loopback port. From an
authorized test peer on the same layer-2 network, confirm that the published
port is unreachable on the tester's non-loopback addresses. Stop if a peer
can connect or isolation is unverified. A failed connection alone can miss
the older Docker loopback exposure. Always [verify the Engine fixes](#first-test-environment)
before starting an application.
