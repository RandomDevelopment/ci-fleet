# Project CI standard

## Required repository interface

A participating project supplies a [task plan](../examples/project/scripts/ci/plan.json)
and an executable [adapter](../examples/project/scripts/ci/run.sh).
Document how to run both local aggregates and a representative shard.

```bash
./scripts/ci/run.sh fast
./scripts/ci/run.sh full
./scripts/ci/run.sh unit --shard 1/4
```

Use the [schema](../examples/project/scripts/ci/plan.schema.json) in your editor.
Check the plan with the [planner](../.github/actions/plan/plan.py) before
dispatch. The [tests](../.github/actions/plan/test_plan.py) compare both sample
aggregates with the expanded matrix. Adapt the same checks to your project.
Keep existing test scripts behind the adapter when they already do the work.
Every task must run in `full`, including those in `fast`. The planner checks
the 256-job limit across all shards before expanding either group.

## Five-minute scheduling objective

Target five minutes of wall time when workers are available. Reserve at least
one minute per job for checkout, startup and reporting. Balance shards by
measured duration. Split, optimize or move indivisible work that exceeds
the budget. The same revision and shard must select the same tests.

## Infrastructure-owned capacity

Submit every independent shard as in the [parallel workflow](../examples/workflows/parallel-ci.yml.example).
The pool determines how many run at once. Document any independent limit,
such as a vendor quota or a single-writer fixture. Workflow concurrency can
cancel obsolete runs.

## Check ordinary workflows and task plans

From the project root, use an independently reviewed ci-fleet checkout
with Python 3 and PyYAML. Replace `/trusted/ci-fleet` with its path.
Pass each ordinary workflow to the [job checker](../scripts/check_project_workflow.py),
including any local reusable workflows it calls. Run the
[plan parser](../.github/actions/plan/plan.py) separately for each group.

```bash
python3 -I /trusted/ci-fleet/scripts/check_project_workflow.py .github/workflows/ci.yml
python3 -I /trusted/ci-fleet/.github/actions/plan/plan.py --plan scripts/ci/plan.json --group fast
python3 -I /trusted/ci-fleet/.github/actions/plan/plan.py --plan scripts/ci/plan.json --group full
```

The job checker enforces a literal timeout of 1 to 5 minutes on jobs that
run steps. Keep the full five minutes on task-matrix jobs. Use literal ASCII
names for workflow fields, job IDs, job fields and strategy fields. The
checker rejects duplicate names even when their case differs. It also
rejects `strategy.max-parallel`. A matrix value can still come from the planner.

Job-level `uses` accepts a local path such as `./.github/workflows/test.yml`
or an external workflow pinned to a full, nonzero lowercase commit SHA.
The checker reads only the supplied files. Review called workflows, step
action pins, permissions, runner selection and project-specific task budgets
separately. Keep hosted exceptions and privileged jobs under separate policy.

## Host independence

Use the same pinned project containers and scripts locally and in CI.
Assume only Linux, Git, Bash, Docker Engine, Compose and the Actions runner.
Projects own runtimes, dependencies, services, fixtures and migrations.
Keep project logic off the fleet host.

## Docker isolation and cleanup

Follow the [Compose example](../examples/project/compose.ci.yaml) and
[adapter](../examples/project/scripts/ci/run.sh). Isolate each repository,
run, attempt, task and shard. Do not use fixed container names, fixed host ports, host
networking, host-root mounts or unrelated host paths. Use internal service
DNS. Scope caches by repository and purpose.

Register cleanup before creating resources. Remove only that shard's resources,
including disposable volumes. Hard cancellation can bypass traps, so leave
resources identifiable by owner and age. Where Compose identity is insufficient,
add repository and run labels. See [host cleanup](HOST-MAINTENANCE.md#workload-leftovers-and-activation-proof)
for diagnostic labels and the evidence needed to stop a workload.

## Workflow permissions

Use [read-only workflow settings](../scripts/test_workflow_tag_validation.py).
Review which revisions can reach the runner group. Treat pull requests as
untrusted until repository policy establishes otherwise. Forks get no write
token or secrets. Pass only named test secrets when necessary. Keep values
out of images, caches, logs and artifacts.

Use separate groups and hosts for publication, repository changes, deployment
and internal access. Project inputs must never select privileged groups.
Before replacing required CI, follow the [migration steps](MIGRATING-EXISTING-CI.md)
and complete the [cutover checklist](COMPLIANCE-CHECKLIST.md).
