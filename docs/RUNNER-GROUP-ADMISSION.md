# Runner-group admission and queued jobs

Use the read-only observer from a trusted engine checkout on an operator machine.
It runs independently of the controller, installer and reconciliation timer.
It issues GitHub REST GET requests and never uses controller credentials, the
Docker socket, or a scale-set session. Keep the approved private configuration
and credentials on the operator's authorized machine.

## Compare an approved pool with GitHub

Use the already reviewed configuration commit, pool name, and numeric group ID
from the approved organization enrollment record. Confirm that these inputs
describe the pool the consumer is meant to use. The observer reads
`fleet.json` from that exact commit in the local configuration repository.
It requires Python 3.11 or newer, curl 8.4 or newer, and the required Git
objects already present locally. The observer disables Git fetch protocols.

Supply an already authorized, short-lived GitHub credential through
`CI_FLEET_OBSERVATION_TOKEN` from the operator's protected credential mechanism.
Runner-group reads require GitHub's **Self-hosted runners** organization
permission at **read** and visibility over the entire group's repository
selection. A credential whose reads are known to be filtered cannot establish
an exact match. Use a separate observer credential with the required read scope,
outside normal job workflows, and keep shell tracing disabled. See
[GitHub's runner-group endpoints](https://docs.github.com/en/rest/actions/self-hosted-runner-groups).

```bash
python3 -B scripts/observe_admission.py admission \
  --config-repo /path/to/reviewed-config \
  --commit 1111111111111111111111111111111111111111 \
  --pool example-pool --group-id 17
```

The observer requires the reviewed organization's own non-default group with the
expected ID and name. It checks selected visibility, disabled public-repository
access, and exact membership of the nonempty schema-v3 allowlist. It compares
GitHub repository names case-insensitively and reports missing and extra counts
separately. Schema v3 and the managed bootstrap expect unrestricted workflow
access inside the selected repository boundary. Any live selected-workflow
restriction is a mismatch. The observer never expands the allowlist to compensate
for a mismatch.

The JSON report records the configuration commit and logical target, the
observation start time in UTC epoch seconds, the source, and controlled reason
codes. The command exits zero for `match` and one for the other outcomes.

| Status | Meaning |
| --- | --- |
| `match` | The complete scoped API read agreed with the selected pool. |
| `mismatch` | The read proved policy drift or an identity mismatch. Membership counts appear only when the selected set was fully read. |
| `stale` | A previously available observation reached five minutes of age. |
| `unavailable` | The observer could not verify the policy. Examples include missing permission, rate limiting, an API error, incomplete pagination, interrupted policy read, mismatched saved-report identity or a future observation timestamp. |

Keep output in the approved private diagnostics record. With a trusted saved
report, rerun the same command with `--report /path/to/saved-report.json` to
check its age and identity without GitHub access. A failed fresh read is
`unavailable`; keep earlier observations as history with their original times.
GitHub pagination provides no atomic snapshot across pages, so repeat the
complete read after any known policy change. A match verifies group policy at
the observation time. Consumer workflow state and job progress have their own
evidence.

## Compare an older queue entry with a fresh probe

Read the older job from its exact attempt. Once separately authorized, use one
fresh harmless ordinary-CI job in the same consumer via an existing workflow.
Use the same reviewed routing requirements and workflow eligibility when possible.
Record the workflow path/ref, source commit, exact `runs-on` expression, run ID,
attempt, and job ID for both. Describe differences before comparing them.
Record Actions or workflow disablement, unmet prerequisites and approval gates
separately if they apply. This command only reads an existing job.

```bash
python3 -B scripts/observe_admission.py job \
  --repository example-org/example-app --label docker-ci \
  --run 31 --attempt 2 --job-id 41 --group-id 17
```

Use a credential with **Actions** repository permission at **read** for the
specific consumer or canary repository.
[GitHub's attempt jobs endpoint](https://docs.github.com/en/rest/actions/workflow-jobs#list-jobs-for-a-workflow-run-attempt)
provides the job record. The command matches the run and job IDs and verifies
the attempt through the attempt-specific route and any returned attempt number.
It records whether the expected label is present. The additional
`only_expected_label` field is true when the expected label is the sole
label. The [offline reliability report](HEALTH-MONITORING.md#evaluate-reliability-offline)
uses this distinction for single-label routes. Review the full workflow
routing separately. It exports a runner ID and start time only for a job with
the expected group and a recorded runner assignment. A terminal GitHub
conclusion alone can describe a skipped or cancelled job. If GitHub omits the
creation time, keep queue age unknown.

Capture the following evidence with its own source timestamp. Use the existing
[authenticated worker views](WORKER-VIEWS.md) where configured.

| Observation | What to record |
| --- | --- |
| GitHub queue | Run, attempt and job ID, source commit, creation time, status, and whether GitHub assigned a runner. An older queued, unassigned job says nothing about whether the listener was offered that job. |
| Listener | Last successful poll time and the intended scale-set identity. Record the listener's observed available demand and assigned jobs at `demand.observed_at`. These are session statistics. |
| Runner capacity | Controller timestamp, current, busy and effective maximum. Record `maximum - current` when the counts are consistent as unused slots under the limit. Confirm the applicable local admission checks before treating slots as usable. Zero ephemeral runners can be normal when idle. |
| Running jobs and progress | Count running records only with verified current activity and complete pagination for one export. With gaps or omitted records, mark the full running count unknown and report only individually verified starts and completions. Keep source job times and the listener's local observation times distinct. |
| Probe and independent canary | Keep each repository, run attempt, job ID, runner-group assignment, verified runner association, start, completion and outcome in its own record. A canary can prove that its own job path worked while admission for a consumer differs. |

To associate a GitHub job with a particular worker, require a unique record in
that worker's verified scale-set history with the same repository, run ID and
runner ID, and compatible event times. The worker's opaque job ID is different
from the REST job ID. Keep the association unknown when the IDs, freshness or
event coverage cannot substantiate it. An empty runner inventory by itself
supplies no evidence that the controller is offline.

Fresh starts or completions alongside an old unassigned entry show that the
fleet processed other work. When the old and fresh job have comparable paths,
report the difference as evidence about those attempts and preserve the old
entry's unknown cause. Use separately reviewed evidence to select and authorize
any retry, and record the resulting attempt and completion. An old queue entry
alone cannot justify a restart, mass rerun, capacity change, or admission repair.
Any remediation requires a separate approved operation with a narrowly scoped
credential and fresh readback. Runner-group provisioning has its own
[bootstrap procedure](GITHUB-APP-SETUP.md).

Share only approved fields for the audience, such as the observation status,
controlled reasons, aggregate counts, and timestamps. Keep private consumer and
controller identifiers in the approved private record. Exclude credentials,
rendered environments, addresses, and raw GitHub or host logs.
