# Configuration review before host changes

The opt-in configuration approval gate checks GitHub evidence from the trusted
installed engine before applying desired state. It is separate from production
release approval and requires no private branch-protection feature or paid plan.
Main can still receive a direct push; an enabled host refuses to apply it.

## Trust boundary

A separately authorized operator provisions two root-owned regular files with
mode `0600` outside the candidate repository:

- `/etc/ci-fleet/config-review-policy.json`, following the
  [fictional example](../host/config-review-policy.json.example).
- `/etc/ci-fleet/config-review-required`, containing exactly `1` and a newline.

Require root-owned ancestors without group or other writes. Either file activates verification.
Keep the marker during policy changes. A compromised root or trusted engine
can bypass the gate. Review the numeric repository, reviewer and workflow
identities independently of the proposed configuration.

The existing host-side App needs read-only Contents and Pull requests
permissions on the configuration repository. Policies requiring hosted results
also need read-only Actions permission. It receives no approval or write
authority. Long-lived credentials remain on the controller, outside ordinary CI.
Tokens travel to the verifier through stdin, never command arguments, policy,
or logs. Errors do not print API responses, policy values, or credentials.

## Acceptance rule

Reconcile the PR with its final base and repeat review after retargeting.
Preserve approval and validation evidence for every integration since
the installed baseline. A merge-ref run alone cannot prove the applied
commit. See the [verifier](../scripts/verify_config_approval.py) and
[acceptance tests](../scripts/test_config_approval.py).

### Optional Codex clean reviews

By default only formal reviews grant approval. To use Codex as the independent
reviewer, an operator can add `"codex_reviewer_ids": [202]` to the root-owned
policy. Here `202` is fictional; independently verify the actual bot's numeric
GitHub ID. Each ID must also appear in `reviewer_ids`. Omitting the field or
using an empty list preserves formal-only review behavior. Engines and managers
must advertise `configuration_codex_reviews` to parse this field, including an
empty list. Install the reviewed supporting engine and manager before provisioning
it. With the field present, candidate and checkpoint-manager capability checks
reject older formal-only engines before mutation or rollback restoration. Verify
compatible checkpoints and last-known-good recovery before activating the opt-in.
Remove the field before a separately authorized downgrade to a formal-only engine.

The verifier accepts the shorter integration help text only on a version 1
receipt. A later collapsed activity summary must show a completed review
and include matching version 1 state with no findings or security review.
Both the receipt and the summary must resolve to the current PR head.
A summary alone cannot approve. Older verifiers may reject these formats
even when they advertise `configuration_codex_reviews`.

If the [verifier](../scripts/verify_config_approval.py) cannot establish
a current independent decision, keep the running controller and recovery
baseline. Obtain a fresh qualifying review. Never copy a bot receipt.

## Staged adoption and recovery

Implementation review does not activate a host. First integrate and validate the
public engine, then stage and promote its reviewed immutable SHA in the private
adopter under that adopter's existing capability-rollout rules. A separately
authorized operator must verify the installed manager supports
`configuration_approval_gate`, grant only the additional read permissions,
select independent reviewer IDs and the required workflow/jobs, review the
installed recovery baseline, and provision the files above. Do not enable the
gate while an older manager is installed.

An enabled installer rejects selection of an engine without that capability.
Rollback may restore the already installed root-owned recovery baseline without
depending on GitHub availability, but rejects a checkpoint with an older manager
that would remove enforcement. Review the baseline and compatible checkpoint
before activation; historical host state is not retroactively attested by this
gate. A first installation's absent-manager checkpoint is not an approved way to
remove enforcement. Recovery to an incompatible checkpoint requires a separately
authorized root-operator procedure, not an automatic downgrade.

Remote health-failure recovery uses an inherited-lock installer upgrade marked
`--restore-last-known-good`. It accepts only the exact repository, commit, and
controller in the trusted root-owned mode-`0600` LKG record. This recovery does
not require forward ancestry or historical hosted approvals, and still rejects
an engine without approval capability. Candidate policy cannot create this
record. Before activation, review this baseline as well as the checkpoint.
An enabled forward install requires an existing trusted installed-state baseline;
provision the gate after bootstrap, not before a first installation.

Revoked evidence blocks further convergence. Check the running controller
separately. Verify real permissions, review identity and unattended rejection
on an authorized host before relying on this gate.

### First record before enrollment

The [manager](../scripts/remote-reconcile.sh) supports a separate
`--record-first-lkg OPERATION` check for a new, drained amd64 controller
with one configured slot and zero effective capacity. It needs an
independently provisioned authority. This repository supplies no authority
or permission to run it. An absent policy never proves non-enrollment.

The trust owner must pin the manager and installer, verify the initial
installation and stage the exact configuration and its parent in a trusted
local Git checkout at `/var/lib/ci-fleet/first-lkg-source`. Keep the checkout,
executables, host files, daemon and admission controls protected through
readback. Close upstream assignments and competing writers independently.
Use the default paths and a clean environment without `CI_FLEET_*` overrides.

The [recorder](../scripts/first_lkg.py) holds both installation locks.
It exchanges one JSON object on stdin and stdout with the root-owned
`/etc/ci-fleet/first-lkg-authority` executable at each step. Success requires
exit zero and an exact response. The authority must keep its enrollment,
generation and spent-operation history outside the host rollback domain.

1. On `consume`, verify the unused operation, controller, repository,
   commit, tree, installed state and environment SHA-256 digests against
   the approved installation. Verify continuous exclusion and positive
   non-enrollment. Allow one first record per installation generation,
   even if local evidence disappears. Durably spend the decision before
   returning the request with the installation ID, positive generation,
   `enrollment` set to `never-enrolled` and integer Unix expiry `expires_at`.
   The only allowed warning disposition is
   `{"missing reconciliation record":"verified absent"}`
   for a verified absent record. Otherwise require empty dispositions.
2. On `confirm`, recheck the same decision, enrollment and exclusions after
   the locked installer `--check`, full health, inventory and image checks.
   Require a successful check for every service and timer, including
   capacity and the scheduled health service. The installer, health
   probe, cleanup dry run, any storage inventory and final Docker listing
   must agree on absence or the same full container ID and stopped state.
   A stopped controller must have the expected name, Compose project
   and controller service. Check its image ID and reviewed-image label
   against the controller runtime ID and configuration digest. When
   Compose reports an image ID or container number, require the controller
   runtime ID and number 1. If Docker supplies `ImageManifestDescriptor`,
   compare its digest, media type and byte size with the selected
   platform manifest in the protected controller binding. Require
   Linux amd64. Check this in every inventory, including storage
   accounting. An index can have a different ID from its selected
   manifest. Docker may omit the descriptor. Stop if it supplies one
   for a classic binding, which has no manifest to verify.

   Inspect the environment as a JSON array by full container ID.
   Require one complete entry
   each for the installed instance and configuration ref. A newline
   inside a value cannot introduce a second entry. Reject duplicate
   fleet variables. Compare supplied configuration fields with the
   drained render, including role, pool, repository, image digests
   and configured and effective limits. Use the runtime ID for the
   runner image, the container secret path for the key and Compose
   defaults for optional proxy and network settings. A display name
   without a rendered controller tag cannot establish image identity.
   The controller image can carry the same `managed=true` label as a
   runner. Exclude only that verified stopped controller from the
   inactive count during this check. The managed listing and cleanup
   inventories must agree on its identity, controller labels and state.
   Reject duplicate JSON fields before comparing either inventory.
   Require the managed controller's OCI revision to match the installed
   engine and its network cleanup protocol to be `v2` in both views.
   Reject Compose one-off containers and fleet labels outside the
   controller image and service, including runner ownership and lifetime
   labels. Check any reported revision even without
   the managed label. Docker can display an image name. Use the
   cleanup API's `ImageID` for the runtime comparison and reject any
   conflicting full ID in either listing. Reject a status inconsistent
   with the stopped state, runner labels, duplicates and extra containers.
   Stop if the status command succeeds inside the controller, even if
   it returns no output.
   A failed inspection can indicate absence only with exit 1, empty
   output and independent confirmation. Reject any other
   container, including an unexpired or stopped runner. Check protected
   networks too. A stopped controller may retain a network reference
   under its full container ID. Inspect every network by its unique
   full ID. Require an empty attachment map and compare the filtered
   container IDs with any network names and IDs reported by the
   controller inventories. Reject a nonempty endpoint ID, address or
   gateway even when the network reports no attachments. The dry run
   skips job lookups for this operation.
   Reject unresolved transactions, unavailable measurements, duplicate
   memory counters, invalid block or inode counts and timed-out audits.
   Require successful Debian package and update checks. Timers must
   report active and enabled with fresh triggers within this boot.
   Measure the daemon's verified data directory, including
   a custom path. Require the same daemon identity before and after
   health collection. Docker usage must stay below 80 percent even if
   monitoring thresholds are higher. Preserve any capacity failure record.
   Echo the decision with the observed health and `drift` set to `CHECK_OK`.
3. On `complete`, independently verify and retain the file identity, digest,
   creation time, health and terminal outcome. Echo the completion request.
   The protected LKG contains only `config_repository`, `config_ref`,
   `controller` and integer `saved_at`. The authority retains the tree.

The decision must remain valid through the final readback. The recorder
checks both locks, gate absence, installed state and environment again.
It reopens both publications and checks file identity, bytes, single-link
mode 0600 and mode 0700 on their directories. Stop after readback.
The operation never upgrades or repairs the controller.
A failure can leave a durable record, even a local success receipt.
Require both a successful process exit and independent confirmation.
Treat a receipt without its LKG, or conflicting reconciliation evidence,
as a stop. Preserve it, keep admission closed and investigate. Never
overwrite it or replay a decision.

### Checking an installation that predates enrollment

Before enabling approval, independently verify the installed state and
the complete recovery checkpoint. For each approved pre-enrollment record,
pin the SHA-256 of the exact `install-state.json` bytes as a key and its
verified Git tree ID as the value in a JSON object at
`/etc/ci-fleet/config-review-baselines.json`. Protect this single-link file
like the policy. The installer and remote reconciler require both gate
files when these pins exist. Keep pins outside checkpoints. Remove an
entry when its record can no longer be restored.

The remote reconciler checks the installed approval fields or exact
pre-enrollment pin under the installer lock before requesting a token.
This applies even when the default branch has advanced. If the fetched
commit matches the installation, its Git tree must also match the
installed or pinned tree. A rejected baseline stops the timer before
repair and preserves the installation, LKG and pending health record.
Valid metadata still permits ordinary drift repair after approval.

The [installer](../scripts/install-worker-controller.sh) verifies approval
before comparing state. It can compare a pinned record with no gate fields
against the approved tree without rewriting the installation or checkpoint.
Before draining the incumbent, gated rollback verifies the checkpoint
state and environment, including the protected digest-to-tree binding
for a pre-enrollment state. For a gated checkpoint it requires complete
gate fields and a cleared recovery flag. This local check relies on the
trust owner's verified tree pins and protected checkpoint contents.
Partial fields, changed pins and all other metadata drift fail the check.
A gated LKG reinstall retains its recovery flag for resume and clears it
when publishing installed state. Every later check requires ordinary
approval, including after either restore.

For an active controller, the runtime check compares the configuration
ref in the container with the rendered ref. A missing ref passes only
when the verified runtime release's Compose file omits
`CI_FLEET_CONFIG_REF`. A different or duplicate ref always fails.

## Signed local validation

The [operator walkthrough](LOCAL-VALIDATION-RUNBOOK.md) covers prerequisite setup,
key/policy bootstrap, independently verified transfer, signing, protected evidence
installation and read-only host acceptance checks.

Policy version 1 retains its hosted-workflow requirement. Policy version 2
requires signed full local validation and omits Actions calls when both
`workflow_id` and `required_jobs` are absent. Adding both fields makes hosted
success an explicit additional operator requirement. An optional convenience
workflow alone never adds this requirement. Use the
[local policy example](../host/config-review-policy-local.json.example) only
after replacing every fictional identity, revision and the public test key.
The example key is a published test vector and must never authorize a host.

Version 2 requires `configuration_local_validation` on the executing engine,
candidate engine and checkpoint manager. Existing capability checks enforce
this before activation and rollback restoration. Stage compatible managers,
verify recovery, then provision the root-owned policy in a separate authorized
host change. Policy and marker ownership rules remain unchanged. Downgrade
requires a deliberate compatible policy migration, never ignoring an unknown
policy or silently falling back to hosted results.

After a policy change, obtain a fresh full result for the integrated revision.

The signer is a separately trusted operator authority. The signature attests
that this authority independently verified execution of the pinned full suite
with the recorded inputs and logs. It is not hardware attestation. The signer
must obtain results through its own supervised execution or an authenticated
execution channel outside candidate control. A candidate upload, success file,
PR comment or an unverified copy of a report is insufficient. The signing helper
checks report structure and log hashes; it cannot establish how an arbitrary
uploaded report was produced. Never expose it as a blind upload-signing service.

Keep the private signing key on a separate trusted machine or isolated signing
service. Never place it in a checkout, workflow, test environment, Docker host,
container or ordinary job. Docker access is host-root-equivalent. A second Unix
user on the execution machine does not protect the signer. Use a fresh disposable
execution machine without controller credentials, then independently verify and
transfer its results through the authorized operator channel.

Follow the [signing and provisioning steps](LOCAL-VALIDATION-RUNBOOK.md).
Preserve the exact report and logs you verified. Keep larger diagnostic
archives separately. Never truncate a signed log.

GitHub remains required for repository identity, commits, PR association,
ancestry comparisons, independent reviews, base-change history and optional
Codex evidence. App token issuance and Git fetch also remain GitHub dependencies.
Version 2 removes the Actions API dependency only when hosted fields are absent.
GitHub review/API outages still reject new application. Trusted last-known-good
recovery uses the existing protected recovery record and needs neither Actions
nor a newly signed local result. It preserves the policy and credentials.

See [local validation and cutover](LOCAL-VALIDATION.md) for execution commands,
coverage, merge/squash evidence, remaining template work and migration gates.
