# Local validation

Issue [#135](https://github.com/RandomDevelopment/ci-fleet/issues/135) introduces
a complete local entry point and an opt-in signed configuration-evidence path.
They run without GitHub Actions, `gh`, an Actions event, or an Actions API call.
The established required-check policy remains in place until
the parity and rollback gates below pass. The engine hosted adapter calls the
complete local entry point and retains its independent main-policy guards. This implementation does not claim
that host adoption or the standalone template migration has occurred.

Follow the [operator walkthrough](LOCAL-VALIDATION-RUNBOOK.md) for machine setup,
commit selection, complete runs, separate signer bootstrap, evidence provisioning,
acceptance checks and recovery. It keeps host activation and policy cutover
separate from repository validation.

## Tools and execution boundary

Use a disposable Debian 13 or Ubuntu 24.04 Linux execution machine. Engine
fixtures require root, `runuser`, mounted `/proc` and `/dev/shm`, Bash, Git with complete history,
Python 3.11 or later, PyYAML, ShellCheck, OpenSSL with Ed25519 support,
coreutils, util-linux, curl, jq, systemd 255 or newer and cgroup v2.
The system systemd manager must be PID 1 on the execution machine. Both engine profiles
check for jq before running stages because the installer fixtures require it.
The full engine run also requires Docker Engine with access to its local Unix
socket, Compose v2, and the exact Buildx client version pinned in the validation
policy revision's `runner/Dockerfile`. The tool preflight rejects a different
version before validation stages run. The engine workflow installs the
checksum-verified package system-wide on GitHub-hosted runners. Self-hosted
runners must supply the pinned version. The direct reference pair and managed
rebuilds use that client with the pinned BuildKit v0.35.2 backend.
The harness records tool versions. Missing tools, skipped tests and interrupted
checks fail the run. Do not use an active fleet, application or signing host.
Verify the machine's role before using `--disposable-host`. The
[executor](../scripts/local_validation_executor.py) can miss a nonstandard
installation.

Configuration runs need the same prepared Linux/systemd worker, Bash, Git,
Python 3.11 or later, ShellCheck and OpenSSL. The trusted launcher requires root;
configuration stages execute as the locked, unprivileged `ci-fleet-validation`
account without Docker, manager-bus or cgroup-control access. This is an explicit
execution-host prerequisite, replacing the previous arbitrary unprivileged-Linux
supervisor. There is no alternate process-tracking backend. macOS and Windows
operators use a disposable Linux VM or a remote prepared execution worker.

After selecting the trusted engine checkout, prepare each fresh worker once:

```bash
sudo python3 -I /trusted/ci-fleet/scripts/local_validation_executor.py \
  --prepare --disposable-host
```

Keep the worker disposable. The embedded configuration checks cover only
the core contract. Run the standalone template and private adopter suites
separately for their own policy, updater, compatibility and release checks.

Populate complete repository history and tags before running. Policy is an
independently reviewed engine commit, not a merge base chosen by the candidate.
For trusted acceptance, run the orchestrator itself from that trusted checkout.
Use a credential-free execution environment. Allow network access for
uncached Git, image and package downloads. Local fixtures cannot prove
deployment on a prepared host.

## Complete engine command

Replace all uppercase values with full available commit SHAs or local paths.
Choose the PR's exact head and final base. Use a new output directory outside
every Git worktree and repository, including source, policy and the executing
validator checkout. The harness resolves symlinks and checks Git locations
without inherited Git overrides. An unsafe or indeterminate location fails
before creating directories, reports or logs, or executing candidates.
Run as root only on the disposable execution machine.

```bash
sudo python3 /trusted/ci-fleet/scripts/local_validate.py \
  --repository /work/ci-fleet \
  --source SOURCE_SHA --base BASE_SHA \
  --policy POLICY_SHA --main MAIN_SHA \
  --pr-title 'ci: replace hosted validation with local testing' \
  --disposable-host --timeout 10800 --output /results/unique-run
```

The default profile is `full`. `--profile quick` omits container builds and
cleanup end-to-end checks and explicitly records that expected skip. A quick
success is never full evidence. The engine's lower-level `scripts/validate.sh`
remains useful for development, but it omits workflow policy and other checks.
It cannot claim complete validation by itself.

For a root commit or an initial push with no prior integrated state, either
repository kind accepts `--base 0000000000000000000000000000000000000000`.
Preserve that exact initial-push value even when imported history has parents.
Do not substitute the source or its parent. All other commit identities must
name real full commit SHAs. The report retains the zero base and records
`prior_integrated_state: false`. Commit policy runs without a range base, and
secret scanning covers every commit reachable from the source and original
reviewed head. A real base retains its ancestry and range checks.

For a new release add `--tag v0.2.0 --tag-created`. Never pass `--tag-created`
for a tag update. A release validates conventional messages and committed blobs
back through the previous stable release, or all history for an initial release.
Stable tags must be reachable from the explicitly supplied main commit;
prereleases must be branch-local. The tag validator also enforces the version
bump. Keep release review and production approval separate from these tests.

Use committed inputs. The [launcher](../scripts/local_validate.py) creates
fresh checkouts for each stage and checks them against the verified source
and policy. See [validation tests](../scripts/test_local_validation.py) for
ancestry, release tags, mutation detection and environment isolation.
The [pinned scanner](../scripts/scan_committed_secrets.py) checks the entire
proposed history, including material removed before the final commit.

These checks prevent persistent substitution between stages. They do not
sandbox candidate code with root or Docker access, detect a file changed and
restored within one stage, or protect the orchestrator and system tools from a
hostile root process. Source programs require independent review and supervised
execution on the disposable machine. Keep the signing authority elsewhere.

Each stage has a log, timestamps, result and SHA-256 log digest in `result.json`.
The report records commit, tree, base, main, suite, profile, policy revision,
metadata, tool versions and expected skips. Preserve the entire output directory
outside Git. A changed source, base, title, tag or policy requires a new run.
Nonzero exit means failure or incomplete execution; no report also means
incomplete execution. Never infer success from the last visible test line.

### Timeout diagnostics

Use the stage log to pair command `BEGIN` and `END` records or the
`VALIDATION_TEST` start and finish events. A tester `CASE` identifies
the next group. See the [diagnostics tests](../scripts/test_validation_diagnostics.py)
for the event format and exit handling.

After interruption, an unmatched BEGIN or test begin identifies unfinished work.
A process-group kill may prevent an END record entirely; do not invent a status
or treat its absence as proof of deadlock. Correlate the last CASE with the
systemd stage result and completed test durations. Existing cleanup still removes
fixture scratch trees; the retained log does not contain a live stack snapshot.

The command plan, task scheduler and shell helper come from the pinned policy;
case markers and Python timing come from the selected source. To obtain all
records, a future run needs independently reviewed source and policy revisions
containing the respective instrumentation. An older pinned policy will not gain
new command markers merely because the candidate changed.

### Task logs, concurrency and matching-result reuse

Use `tasks/result.json` to locate the full log for each fixture group.
Review the [task registry](../scripts/validation_tasks.py) and
[resource limits](../scripts/validation_resources.py) before increasing
concurrency. Keep host-changing fixtures exclusive.

After investigating a failure and verifying task cleanup, a caller can repeat
the same complete command with a new `--output` and
`--resume-from /protected/path/to/previous-result`. Only passed fixture groups
with matching source, base, policy, reviewed head, main, profile, title, tag,
tool versions, machine and boot are reusable. Receipts and logs must be owned
by the caller, under non-writable protected ancestors, with matching hashes.
Writable, substituted or skipped-test evidence fails. Mismatched inputs run
again. Reused groups remain explicitly marked `reused`; this never retries a
failed group automatically. All other stages run again, and full acceptance
still requires every planned group and stage to pass with verified cleanup.
Never reuse a result after unexplained checkout mutation or forced cleanup.

For focused diagnosis, run `python3 scripts/validation_tasks.py --task NAME
--output /protected/path/to/task-result` on the isolated execution machine.
This selects a fixture group only and is incomplete acceptance evidence.

Inspect `apt-cache-commands.log` for image and package timings. Check the
[stage plan](../scripts/local_validate.py) to see which comparisons ran.
The complete command allows 10,800 seconds per stage. Leave time for
systemd to stop the whole control group after a timeout.

Use the installed executor matching `--policy`. Set `--executor-revision`
only for an independently selected configuration baseline. The
[executor tests](../scripts/test_local_validation_executor.py) cover revision
checks, completion receipts and service cleanup. Missing receipts, forced
termination and incomplete cleanup invalidate a run.

If the launcher is killed, PID 1 still enforces the stage deadline, but the run
has no accepted completion report. A lost worker invalidates an unfinished run;
rebuild and rerun against the same pinned inputs. Unkillable kernel tasks,
manager failure or uncertain cleanup require discarding the execution worker.
Systemd does not contain hostile root or clean external Docker-daemon resources.
Privileged engine fixtures still require independent review and disposable-VM
execution. Use run-scoped Docker cleanup and never global Docker prune. Failed
final daemon queries or removals fail the container stage; build cache can remain
on the disposable daemon.

Keep one result directory per run. Export that directory once through an
authenticated operator channel to durable storage outside the worker. Verify
`result.json` and every recorded log digest at the destination before destroying
the worker. Review and signing use that same bundle. GitHub artifact uploads and
an additional storage service are not required. An incomplete transfer cannot
satisfy the signer because its report or required log hashes are missing.

## Hosted result artifacts

The existing engine workflow's `validate` job exports the entire
`$RUNNER_TEMP/local-validation/` output directory on success or failure as
`local-validation-RUN_ID-RUN_ATTEMPT`. Download it from the workflow run's
Artifacts section within seven days. The upload includes hidden files and fails
when output is missing. The preceding step makes only that result directory
readable by the runner account. Workflow permissions and trusted checks remain
unchanged. The job uses the [infrastructure timeout documented below](#coverage-and-hosted-adapter).

Retain `result.json` and every recorded log and verify their hashes after download
before disposing of the worker. Artifact archives do not preserve protected Unix
ownership and modes; restore those protections through the existing operator
procedure before treating a downloaded bundle as protected local evidence.
An artifact upload is unsigned developer evidence. It does not replace required
checks, independent review, signing or native/host acceptance. Early admission
refusal may produce no output. Cancellation, job timeout or a lost worker can
prevent export, and missing reports/logs remain incomplete validation. Local
runs still use the operator export procedure above and need no GitHub artifact.

## Configuration repositories

Use the same trusted engine orchestrator with a separate source repository:

```bash
sudo python3 /trusted/ci-fleet/scripts/local_validate.py \
  --kind configuration --repository /work/private-config \
  --source APPLIED_SHA --reviewed-head REVIEWED_HEAD_SHA \
  --base FIRST_PARENT_SHA --main APPLIED_SHA \
  --policy-repository /trusted/ci-fleet --policy REVIEWED_ENGINE_SHA \
  --output /results/config-run
```

Use an independently reviewed [validation policy](../scripts/validate-configuration.sh).
For initialized adopters, run strict validation against the actual predecessor
and its rollout evidence.

A merged or squash commit must obtain its own full configuration result with
its first parent as base and `--reviewed-head` naming the original reviewed head.
The trees must match. Commit policy and secret scanning cover both histories,
including a secret removed before a squash. Reviewed-head results alone do not authorize the new
commit, even when its tree matches. Every integrated commit after the installed
baseline needs its own result and review evidence. Reconcile and repeat review
when a base change changes the proposed tree.

With the zero-base sentinel, transition validation uses empty prior controllers
and no prior rollout or approval evidence. A root or initial-push configuration
cannot supply its own prior capability or activation evidence to bypass staging.
A developer report with a zero base does not authorize an ordinary applied
commit. Host verification still requires that commit's real first-parent base
and the existing signed-evidence checks.

## Coverage and hosted adapter

For the checks in each profile, see the [stage plan](../scripts/local_validate.py),
[engine checks](../scripts/validate.sh) and [template checks](../scripts/validate-template.sh)
at the pinned policy revision.

Keep the retired workflow disabled. The [hosted workflow](../.github/workflows/build.yml)
can start immediately and defaults to `ubuntu-latest`. Before publishing
a runner change, set and verify `CI_FLEET_VALIDATION_RUNNER` with a unique
label for the approved disposable worker. Run only reviewed source on a
self-hosted worker. Pause validation if no approved worker is available.
Check the workflow ID, revision, base and actual job assignment. Reject old
queued work. Use one-job runners and remove registrations afterward.
See the [budget decision](DESIGN-DECISIONS.md#engine-integration-validation-budget).

Hosted PR jobs run the proposed suite. For independent acceptance, pin
the reviewed suite outside the candidate checkout. Use the
[template workflow](../templates/config-repository/.github/workflows/validate.yml)
only after reviewing its validator revision and runner policy.

The optional job never emits the old `validate` check context, including when
disabled. A skipped optional job must not satisfy a required `validate` check.
Keep existing protections until a deliberate reviewed migration reconciles
that required context. Enabling the convenience job does not add a required
check or a host requirement. Disabling the variable, removing the workflow,
Actions outages and quota blocks must leave local execution complete.

## Cutover gates

1. Retain a full exact-identity engine run on a disposable Docker host with
   Actions unavailable, plus successful complete configuration-consumer runs.
   Retain inspectable reports and logs and compare them with existing coverage.
2. Finish template #32, including its standalone-only tests and optional workflow.
   Publish a template release only through its existing reviewed release gate.
3. Stage an engine, executing manager and checkpoint manager advertising
   `configuration_local_validation`. Exercise candidate rejection, rollback and
   last-known-good recovery with Actions unavailable. Provision local approval
   policy only after compatible recovery is verified.
4. Deliberately reconcile required checks and auto-merge under engine issue
   [#114](https://github.com/RandomDevelopment/ci-fleet/issues/114). An Actions
   check cannot require an unavailable optional workflow. Preserve independent
   review and unrelated protection. Do not permanently waive a failed check.
5. Adopt the template and private configuration changes separately. Record the
   cutoff, baseline, evidence signing authority, policy and tested rollback or
   reinstall procedure. Restore the previous reviewed policy and workflow only
   through an authorized migration if cutover fails.

No billing, repository setting, credential, release, private engine pin or live
host change follows automatically from repository implementation.
