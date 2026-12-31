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
