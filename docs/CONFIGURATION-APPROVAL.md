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

Their parent directories must be root-owned and must not allow group or other
writes. Symlinks, malformed files, unsupported fields, and unsafe permissions are
rejected. Either path's presence requires verification; a remaining marker makes
a missing policy fail closed. With neither path present, existing installations
retain their previous behavior. Candidate Git-authored policy cannot opt out.
Neither file is rendered into runner configuration or included in checkpoints.
Rollback and uninstall preserve both. Only a trusted root operator can remove
the gate; it does not defend against a compromised host root or trusted engine.

The policy pins the configuration repository's numeric GitHub ID, a simple
branch name such as `main`, allowed reviewer numeric IDs and validation evidence
requirements. Version 1 pins the workflow ID and required job names. Version 2
pins signed local evidence and can additionally require hosted results. These are trust anchors, not application
allowlists or host inventory. Account renames do not substitute a different
reviewer identity. The verifier checks the requested repository against its
numeric ID and default branch, and checks the local Git tree against GitHub.

The existing host-side App needs read-only Contents and Pull requests
permissions on the configuration repository. Policies requiring hosted results
also need read-only Actions permission. It receives no approval or write
authority. Long-lived credentials remain on the controller, outside ordinary CI.
Tokens travel to the verifier through stdin, never command arguments, policy,
or logs. Errors do not print API responses, policy values, or credentials.

## Acceptance rule

Reconcile the PR with its final base and repeat review after retargeting.
The [verifier](../scripts/verify_config_approval.py) checks every integration
since the installed baseline, up to twenty commits per verification. Keep
the reviewed tree, independent approval and validation evidence available
for each commit. A successful merge-ref run cannot prove the applied commit.

The [acceptance tests](../scripts/test_config_approval.py) cover direct pushes,
squash and merge ancestry, stale or conflicting decisions, and the exact
workflow run and job attempts. Use the [signed result](#signed-local-validation)
for policy version 2.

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

A pinned bot's unedited clean receipt must refer to the full current head
after any retargeting. An activity dashboard alone cannot approve a change.
Check for later requests, edits, deletions, unresolved threads and outstanding
change requests. If the verifier rejects an unfamiliar response, obtain a
fresh qualifying review. Never copy a receipt between accounts.

The [verifier](../scripts/verify_config_approval.py) defines the accepted formats.
The [approval tests](../scripts/test_config_approval.py) cover receipt versions,
dashboard state, superseding activity, incomplete history and ambiguous commits.
If GitHub cannot provide sufficient evidence, keep the running controller and
last-known-good state in place.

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

The verifier runs from the existing trusted engine before candidate engine code
or host convergence. Root-owned policy-action metadata carries the approved
configuration SHA/tree to resume, which checks the evidence again. A local pinned
checkout still requires the actual GitHub configuration identity and matching
commit/tree. Unchanged commits and check-only/no-op runs also verify evidence.
Revoked or unavailable evidence prevents further convergence; this gate does not
automatically stop a controller already running an accepted configuration.

Deterministic tests cover review/check rejection, tree identity, API failures,
pagination, policy permissions, direct installer modes, remote reconciliation,
resume, and rollback. Real permissions, reviewer provisioning, systemd execution,
and unattended bypass rejection require separately authorized live verification.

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

Any change to the policy invalidates previous evidence. Obtain a fresh full
result for the integrated revision under the new policy. The
[signing and verification tests](../scripts/test_local_validation.py) cover
the reviewed history, identity, time bounds, stage coverage and log hashes.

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

After that independent verification, the trusted operator can sign on the
separate signing machine using the reviewed helper:

```bash
python3 /trusted/ci-fleet/scripts/attest_local_validation.py \
  --policy /etc/ci-fleet/config-review-policy.json \
  --result /verified/config-run --key /protected/local-validation.key \
  --reviewed-head REVIEWED_HEAD_SHA --pull-request 42 \
  --output /verified/APPLIED_SHA.json
```

The signing machine needs a protected copy of the policy and activation marker.
Check the source, tree, base, metadata and tools against the independently
observed run. Use the matching private key and positive PR number. Signing
does not extend the result's lifetime. Keep the report, each log and the
encoded envelope within the verifier's 1 MiB limit per file.

Provision `APPLIED_SHA.json` and the stage logs as root-owned regular files with
mode `0600` under the fixed policy directory. Put the logs at
`APPLIED_SHA.logs/CHECK_NAME.log`. Parent directories must be root-owned and
not group- or other-writable. Symlinks, hard-linked files, unsafe permissions,
invalid JSON, missing logs and changed log digests reject acceptance. Each file
has a 1 MiB limit. Keep larger diagnostic archives separately; reduce noisy
output deliberately rather than truncating accepted logs after signing.
Neither evidence nor keys belong in Git or runner configuration. The verifier
uses bounded protected reads, invokes OpenSSL without a shell and never prints
API bodies or evidence contents.

GitHub remains required for repository identity, commits, PR association,
ancestry comparisons, independent reviews, base-change history and optional
Codex evidence. App token issuance and Git fetch also remain GitHub dependencies.
Version 2 removes the Actions API dependency only when hosted fields are absent.
GitHub review/API outages still reject new application. Trusted last-known-good
recovery uses the existing protected recovery record and needs neither Actions
nor a newly signed local result. It preserves the policy and credentials.

See [local validation and cutover](LOCAL-VALIDATION.md) for execution commands,
coverage, merge/squash evidence, remaining template work and migration gates.
