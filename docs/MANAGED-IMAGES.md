# Reproducible managed images

Managed controller and runner images have two independent pins. The engine
checkout fixes build instructions and module hashes. Reviewed desired state maps
that full engine commit and architecture to scalar `sha256:...` values.

The selected runtime source declares their meaning through
`portable_managed_image_ids` in `engine-capabilities.json`. With that capability,
each scalar is the SHA-256 of the original image config bytes, called C here.
Without it, each scalar remains an exact opaque local Docker image ID. A newer
manager does not reinterpret an older engine's values. Digest syntax, API version
and backend names never choose policy semantics. Keep historical entries and
checkpoint IDs unchanged.

## Portable content verification

For portable sources, the root installer proves both roles before publishing
any tag, installing runtime environment, draining or activating a controller.
It inspects a candidate tag once, obtains immutable full Docker ID R, and exports
by full R without a platform filter. Classic R equals C. A containerd R can be an
original manifest or singleton index whose selected manifest binds C. The export's
`index.json` is a generated wrapper. Its hash is not the original root identity.
The verifier hashes original config bytes and authenticates the original
R-to-manifest-to-C descriptor chain, source revision and exact Linux architecture.
Inspect JSON serialization and config-ID lookups are not content proof.

Use a single runnable platform per role. The
[identity tests](../tests/test_managed_image_identity.py) cover descriptor
chains, tar boundaries, corrupt layers and incomplete responses.
This verification does not replay the root filesystem.

`CI_FLEET_CONTROLLER_IMAGE_DIGEST` and `CI_FLEET_RUNNER_IMAGE_DIGEST` retain C.
The installer derives `CI_FLEET_CONTROLLER_RUNTIME_IMAGE_ID` and
`CI_FLEET_RUNNER_RUNTIME_IMAGE_ID` only after both roles pass. These are rendered
fields, never host configuration inputs. Canonical tags, Compose controller and
proxy startup, controller runner inspection and runner creation use R. Reviewed
labels retain C. The controller receives no root proof, store socket or new secret.
It checks that R resolves exactly with its own source revision and Linux platform.

Versioned `managed_image_bindings` in protected `install-state.json` binds the
engine, architecture, role, C/R/manifest, daemon ID, store and software identity.
It retains authenticated small original descriptor bytes, config hash and approved
source/platform metadata. It saves no raw config or image Env. Checkpoints copy
that metadata with their original environment and raw tag/live image maps.
Warm checks rehash retained descriptors and inspect exact R without exporting
layers. They may reuse the same proof for a separately approved configuration
commit selecting identical content. Candidate fields and metadata are hydrated
before exact environment/state comparisons.

Missing, untrusted or stale proof fails read-only checks and defers storage
removal. Controlled `--upgrade` preparation can create fresh proof before mutation.
Daemon/store/software changes require reproof. A restart alone does not if all
bound identities and immutable objects remain unchanged. Warm proof trusts the
daemon's content-addressed store. It cannot detect hostile root/store replacement
that copies all bound identities.

Preparation captures the incumbent checkpoint before required builds.
Opaque runtime sources validate candidate Compose before checkpoint capture.
Portable sources validate Compose after both image bindings pass, following any
required builds under checkpoint coverage. Neither source drains or publishes
canonical tags after failed Compose validation. Builds use
private temporary tags. Both roles must pass before publication; post-build host
checks and drain still precede canonical tags. Matching verified objects are
reused despite tag drift. Failed preparation preserves incumbent runtime and tags.
Activation publishes environment and binding metadata inside the existing recovery
transaction before runtime health checks. Independent file renames are not a
crash-atomic pair; interrupted or mismatched state fails subsequent checks and
requires checkpoint recovery. Completion markers still follow complete checkpoint
capture.

The [build helper](../scripts/build-managed-images.sh) removes its Buildx builder
and checks that it is gone. A successful installer handoff retains the two staged
tags in its manifest. Otherwise the helper checks for each staged tag and removes
it if present. An unavailable inventory, failed removal or remaining resource
causes the helper to report incomplete cleanup and exit with an error.

The installer tracks the manifest before starting the helper. If a signal
interrupts the handoff, the exit handler still checks the two staged tags.
Both must match the expected image names and share a build UUID. The installer
removes a tag only if it still points to the verified local image ID. Incomplete
cleanup produces a warning and preserves the transaction's exit status.

## Recovery and retained images

Image-free bootstrap recovery uses that host's protected captured old IDs. It
does not substitute another host's image catalog. An image-enforced host cannot
enter image-free staging by removing fields. Bootstrap LKG recovery still requires
a complete protected checkpoint matching repository, configuration ref and
controller. Formats 2/3 and unversioned checkpoints retain their original raw tag,
live-image and absence distinctions. Portable checkpoint creation authenticates original metadata and environment before copying.
It reuses warm proof, or performs controlled fresh proof of the same captured R
into the new checkpoint when stale. It never repairs incumbent state during
capture. Portable restoration requires its protected proof and exact retained
runtime and raw rollback objects before drain. Missing
portable objects require a controlled verified offline import and reproof or
separately authorized reinstall. Restoration does not rewrite a checkpoint to a
different runtime root.

Manual opaque adoption requires a complete trusted source for the incumbent's own
engine revision. Source selection checks the installed runtime, that revision's
canonical release, and retained manager source context. A portable candidate is
never a recovery or drain source for a different opaque incumbent. Historical
in-place sources are preserved as canonical pinned source before installing a
candidate beneath them. Checkpoints retain the selected `release-target`.
Preflight, drain and restoration use that source's Compose and image semantics,
so an opaque environment needs no invented portable runtime fields or proof.
A missing, mismatched or unsafe compatible source refuses before drain. Establish
trusted source through controlled preparation or use reviewed reinstall recovery;
retained image objects alone do not supply executable recovery source.

Storage protection reads a checkpoint's authenticated `release-target` when
present, including historical manager source locations. It does not require a
never-installed canonical release for that checkpoint. Current source lookup also
supports protected historical runtime context. Pointer paths, ownership,
permissions, source revision and capability declarations must agree. Portable
sources still require protected bindings; absent raw tags stay absent and opaque
IDs remain exact. Unavailable or untrusted source/proof defers removal.

Old opaque-ID reconstruction still requires the checkpoint release's
`reproducible_managed_images` capability and its own build helper and tool pins.
It completes before drain and is attempted at most once. Pre-enforcement images
have mutable inputs and must never be rebuilt as an alleged match. Lost legacy
objects fail with `ROLLBACK_IMAGE_REINSTALL_REQUIRED`. Retained objects are
retagged without Buildx. Unversioned checkpoints require matching existing tags;
they do not retag or rebuild. Captured raw tag and live IDs remain exact identities for preflight. Inherited
installed restoration later republishes reviewed tags, so it does not guarantee
every final raw tag mapping or absence. Fresh no-install restoration and deferred
prior controller-tag restoration retain their specific exact-ID checks.

Use protected image proof and exact-object checks to verify retained images.
The [health check](HEALTH-MONITORING.md#local-check) warns and omits the
affected counts when its cleanup command fails. Health success alone cannot establish
usable image proof or native acceptance.

## Native acceptance remains separate

Initial protocol limits are 128 KiB reads, 1 MiB per metadata/config object,
8 MiB retained metadata, 4096 members, 8 GiB per role, JSON depth 32 and 1 MiB final
zero padding. The local transport uses API 1.52 and a 180-second overall pair
budget. Docker may prepare an export until that shared deadline before sending
its first byte. Connections, metadata responses and gaps after an export starts
retain 30-second inactivity limits. Starting the second role never resets the
pair deadline. These are bounds, not measured native capacity.
Cold export transfers every layer and classic Docker may need temporary disk.
Measure both-role duration and peak disk on supervised disposable classic and
containerd workers, with empty and populated stores. Prove native export ending,
import, actual container IDs, source/platform, tag races, cache invalidation,
cleanup and every recovery format before host acceptance. No backend migration,
host resize, SDK upgrade or containerd socket access is required by this protocol.

## Reviewed upstream inputs

Base-image and runner selections updated on 2026-10-12 from official upstream endpoints. The signed Debian snapshots were reviewed on 2026-10-12. Docker package pins retain their 2026-08-16 review:

The Go build image was updated to 1.27.2 on 2026-10-13.

The Go build image was updated to 1.27.3 on 2026-10-30. This patch fixes
`crypto/x509` security issues. The reviewed registry manifest includes Linux
amd64 and arm64. The controller's module requires 1.27.3 for `actions/scaleset`
0.5.0.

The [controller build](../controller/Dockerfile) uses the local Go toolchain.
Update the builder before raising the module requirement beyond it.

The Go 1.27.3 Bookworm build-image digest was refreshed on 2026-11-10. Docker
Hub manifest and config bytes match their digests for Linux amd64 and arm64;
both configs still declare `GOLANG_VERSION=1.27.3`.

Runner Buildx 0.32.1 package hashes were checked against the official Docker
package index on 2026-10-15 for amd64 and arm64. The existing Docker CLI and
Compose selections are unchanged.

| Input | Immutable selection | Evidence |
| --- | --- | --- |
| Runner and controller Debian 13.7 slim, reviewed 2026-11-10 | `sha256:a72b4433de1cf7d6bae0c4cee74d0547f58601a643b3375f070c51600d63b6b2` | Docker Hub index, Linux amd64/arm64 manifests and config bytes match their digests; base configs were created 2026-11-04. Registry metadata alone does not establish package compatibility, specific CVE fixes or native acceptance |
| Runner Debian 13.8 slim, reviewed 2026-12-05 | `sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0` | Docker Hub index bytes match the pinned digest and list Linux amd64 and arm64 |
| Runner Debian 13.7 slim, reviewed 2026-11-05 | `sha256:f6b08b09a05725f9431502d3b5714f5c4576e82c1a84fa1debe0c24a7e0c3ec4` | Docker Hub index, Linux amd64/arm64 manifests and config bytes match their digests; base configs were created 2026-10-27. Registry metadata alone does not establish package compatibility or specific CVE fixes |
| Runner Debian 13.7 slim, reviewed 2026-10-30 | `sha256:62bd423aeee912639ca8ee681c2b762cb3e25137e0a92b20be455898a9f034ad` | Docker Hub manifest bytes match the digest and include Linux amd64 and arm64; base configs were created 2026-10-20; retained historical review |
| Controller Debian 13.8 slim, reviewed 2026-12-05 | `sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0` | Docker Hub index bytes match the pinned digest and list Linux amd64 and arm64 |
| Controller Debian 13.7 slim, reviewed 2026-11-05 | `sha256:f6b08b09a05725f9431502d3b5714f5c4576e82c1a84fa1debe0c24a7e0c3ec4` | Docker Hub manifest bytes match the digest and include Linux amd64 and arm64; base configs were created 2026-10-27 |
| Controller Debian 13.7 slim, reviewed 2026-10-30 | `sha256:62bd423aeee912639ca8ee681c2b762cb3e25137e0a92b20be455898a9f034ad` | Docker Hub manifest bytes match the digest and include Linux amd64 and arm64; base configs were created 2026-10-20 |
| Debian 13.7 slim, reviewed 2026-10-12 for both images | `sha256:a29215f6a35e51e22adffa17f89e9d2ef06214e64a2bad10d765c46aea49f11f` | Docker Hub registry manifest for `library/debian:13.7-slim`; retained historical review |
| Go 1.27.5 Bookworm controller build image, reviewed 2026-12-14 | `sha256:d4287285014a0f2664e06158c254c19ac707abbdc2120e66cf6a5b6b6d29ed8f` | Docker Hub index bytes match the pinned digest and list Linux amd64 and arm64 |
| Go 1.27.4 Bookworm controller build image, reviewed 2026-12-05 | `sha256:ce59b41415e2524ae99926fe1f37ce48ba8c194dcbd2a56a65436cdcefa2bd34` | Docker Hub index bytes match the pinned digest and list Linux amd64 and arm64 |
| Go 1.27.3 Bookworm build image, reviewed 2026-11-10 | `sha256:d9b6a1beb9474adc2a1ce842573639b44b2a0dd49b6669f51d3821baf9ec37c9` | Docker Hub manifest and config digests verified for Linux amd64 and arm64; both declare Go 1.27.3 |
| Go 1.27.3 Bookworm build image, reviewed 2026-10-30 | `sha256:972b4110ba0f47539a975c31e52c64765e1ff19f2d74469ae4a595c6676e80a5` | Docker Hub registry manifest for `library/golang:1.27.3-bookworm`; [upstream patch notes](https://go.dev/doc/devel/release#go1.27.3); retained historical review |
| Debian packages | signed snapshot `20261012T000000Z` | `snapshot.debian.org/archive/debian/20261012T000000Z/dists/trixie/InRelease` |
| Dockerfile frontend 1.29.0, reviewed 2026-12-15 | `sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183` | Docker Hub index digest verified for Linux amd64 and arm64 |
| Build timestamps | `SOURCE_DATE_EPOCH=1786752000` | BuildKit reproducible-build timestamp input declared in every stage |
| Docker CLI 29.10.2 amd64 / arm64 | exact package version and SHA-256 `30db99b3dd3b948e9c18749307fdcaf55724c26f5b7a6a7a029dc0eb1ec95f67` / `3e06b164e51ed3cb233f21de5a875f99b9222cb872198c6a0cd70860d224bb1b` | official Docker Debian `trixie` package index |
| Compose plugin 5.8.1 amd64 / arm64 | exact package version and SHA-256 `94ba7becf78e18a02ce29f1d6d33a9baef0b71de040865130c5a37202387cf31` / `9a1f6fa6c63624a88f0e4eee40ed727e9e31de934e98462f4ece68b37ab4f016` | official Docker Debian `trixie` package index |
| Runner Buildx plugin `0.39.1-1~debian.13~trixie` amd64 / arm64 | SHA-256 `23ce9f5e567db2c482c4d62d9e3816d6adc27776b1459905ecfef89bbee52008` / `bb17bfd58460c201fd37cf3db51f05934d29397b120e380c076be41457d48522` | signed Docker Debian `trixie` stable indexes and checksum-verified package downloads on 2026-11-23 |
| Runner Buildx plugin 0.32.1 amd64 / arm64 | exact package version and SHA-256 `c50835adb10d6e9fc16c877d37a7a651b0ef2bac165be3ec52f8f05666cbccc8` / `a9ebb845ba8c2a67a815329bba341e31596c1c1f02d49ffb5670d0222253154e` | official Docker Debian `trixie` package index, retained historical review |
| Actions Runner 2.339.0 | architecture-specific archive hashes in `runner/Dockerfile` | official GitHub Actions Runner release |
| Controller modules | versions plus checksums in `controller/go.mod` and `controller/go.sum` | Go checksum-verified module inputs |

The Dockerfiles fail closed if an upstream artifact no longer matches. Updating any pin requires a reviewed source change and new managed image IDs.

## Staged desired-state rollout

Older schema-v3 engines reject `managed_images` as an unknown top-level key. Upgrade without deadlocking reconciliation:

1. For an established image-free fleet, first integrate missing incumbent active
   evidence in an evidence-only commit with `fleet.json` unchanged. It must describe
   the already observed runtime and exact source capabilities, even when every flag
   is false. Source review alone cannot establish activation. Retain existing
   records unchanged. In a later evidence-only commit, add matching target pending
   records, again keeping the entire fleet and existing evidence unchanged.
   Review and merge the actual target engine before image production. Stage its
   capability records in `next-engine-rollout-evidence.json` while the incumbent
   engine and active evidence remain unchanged. Include the runtime source's
   `portable_managed_image_ids: true` declaration in its reviewed record.
2. For an existing managed image-free host, change only controller engine refs
   in a later integrated staging commit. Keep incumbent runtime evidence and the
   pending records unchanged. Apply the approved staging ref with the reviewed
   candidate installer. It installs the manager and leaves runtime unchanged.
   Every controller needs an explicit incumbent runtime capability record before
   staging, even when all capability flags are false and optional blocks are absent.
   Empty active evidence cannot identify the runtime after its manager pin changes.
   Image-enforced hosts skip this image-free stage.
3. After manager staging, introduce reviewed image policy while retaining every
   other fleet setting and both evidence files. Only this step activates the
   portable runtime. After verified runtime activation, promote matching pending
   evidence unchanged in an evidence-only commit and remove the empty sidecar.
4. For ordinary image-enforced engine upgrades, select the engine and promote its
   matching previously integrated pending record unchanged, then remove its pending
   record. Never stage and select a record in the same commit.

Installer and reconciler validation use the selected commit's immediate first
parent. Missing history, changed pending records, early evidence promotion,
image-field removal, unrelated bootstrap edits and no-change image-free staging
fail. Evidence preparation permits additions to established active/pending maps,
with all prior records and the entire fleet unchanged. Before manager selection,
it also permits canceling or replacing unused pending records in an evidence-only
commit. The complete fleet and active evidence must remain unchanged, and every
controller needs an explicit active record matching its selected engine.
Validate against the actual immediate predecessor. Remove the pending sidecar
when canceling its last record. A replacement still needs normal target-capability
review and must be integrated before selection. This exception cannot change
active evidence, repair a manager/runtime mismatch, introduce images, or combine
retargeting with selection. The trusted validator and executing manager must
support this route independently of the unchanged incumbent runtime pin.
Candidate-local validation cannot override an older trusted policy.
A true no-op, same-commit
preparation and selection, or fresh image-free installation remains invalid. A suite base chosen elsewhere does not replace this predecessor. The
protected exact installed-ref drift exception and protected bootstrap LKG recovery
remain separate; neither admits a new image-free installation. Keep approval,
compatible-manager recovery and runtime verification gates in force.

## Record image IDs for an engine commit

On each authorized, disposable Linux builder, start from a trusted checkout of
the discovery command. Fetch the complete public `ci-fleet` history and refresh
`origin/main` before the run. Set `ENGINE` to the reviewed full commit SHA and
`ARCHITECTURE` to the native `amd64` or `arm64` platform. Choose a fresh output
path under a private, operator-controlled directory outside Git.

```bash
python3 -I scripts/discover_managed_images.py \
  --repository /work/ci-fleet --engine "$ENGINE" \
  --architecture "$ARCHITECTURE" --output "$EVIDENCE/discovery"
```

The command checks ancestry against the fetched `origin/main`, then builds
from a clean temporary checkout of the selected revision. Each of two builds
uses a fresh builder, the selected engine’s BuildKit digest and build epoch,
and unique staging tags. It checks the backend version and removes its own
tags and builders. A malformed capability declaration stops discovery before
either build. A missing declaration or a disabled portable capability selects
the legacy comparison of full Docker IDs.

For portable images, discovery checks Docker API 1.52 before building. It
verifies the original configuration bytes from each full-ID export and
compares `config_digest` across builds. The two runtime IDs may differ.
`report.json` records the source, tree, tools, comparison method, both rounds
and SHA-256 checksums for `runner.tar` and `controller.tar`. The archives
contain the second build’s original streams. Keep the entire output private,
including the builder details, logs and any failed attempt.

Only review `images` after a successful exit and `status` of `passed`.
This developer evidence grants no installation or rollout authority. The
caller controls opt-in, verifies the installed tool artifacts, retains the
trusted command revision and decides who may read the evidence.

Discovery requires the exact Docker Buildx version in the selected engine's
`runner/Dockerfile`. Engines that predate the runner package pins must have
the historical v0.32.1 check in `scripts/build-managed-images.sh`. Incomplete
or conflicting pins fail before builder creation. Read-only checks, manager staging,
maintenance that reuses matching images, uninstall and retained-image rollback
do not require that plugin. Rollback that must rebuild requires the version
pinned by the engine being rebuilt. Host tool installation or upgrade remains
separately authorized.

For a single portable image, `managed_image_identity.py describe` uses a
discovery export on containerd to find C, then a second full-R export to
verify C. Host `prepare` always requires reviewed C and uses one cold export
per role. Never substitute backend R for portable C.

After both roles match across builds on each supported architecture, review
the proposed identities together in one private desired-state entry.

```json
{
  "managed_images": {
    "FULL_ENGINE_COMMIT": {
      "amd64": {
        "controller": "sha256:REVIEWED_AMD64_CONTROLLER_CONFIG_DIGEST",
        "runner": "sha256:REVIEWED_AMD64_RUNNER_CONFIG_DIGEST"
      },
      "arm64": {
        "controller": "sha256:REVIEWED_ARM64_CONTROLLER_CONFIG_DIGEST",
        "runner": "sha256:REVIEWED_ARM64_RUNNER_CONFIG_DIGEST"
      }
    }
  }
}
```

The checked-in template uses conspicuous `111...` / `222...` non-production fixture IDs only so validation and mocked tests are runnable; replace them during initialization. The repository-only marathon does not run a Docker daemon or invent production IDs, so live private configuration remains an external evidence gate.

## Standalone template follow-up

[Template issue #43](https://github.com/RandomDevelopment/ci-fleet-config-template/issues/43)
tracks matching active/pending evidence validation, caller flags, scalar
descriptions, initializer help, capability evidence, policy tests and
adoption/recovery guidance. Preserve historical release records and fixture
identities. Cover first installation without optional policy or active evidence,
observed runtime activation, separate evidence integration and later network
policy. Image-free manager staging requires explicit incumbent records and
evidence-only preparation before selection. Adoption, recovery and maintenance
need retained compatible historical source.

Stage `portable_managed_image_ids` against the reviewed merged engine and retain
old catalogs. Run the standalone template's complete policy, compatibility,
initializer, updater, release and exact-source/base checks, including ordinary
upgrades, image-free bootstrap and final evidence-only promotion. Engine support,
standalone implementation, publication and host acceptance remain separate gates.
