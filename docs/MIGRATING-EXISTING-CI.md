# Migrating Existing CI

Keep the current required workflow until the project passes the
[cutover checklist](COMPLIANCE-CHECKLIST.md).

## Step 1: Inventory without changes

Record:

- triggers;
- runner labels;
- permissions;
- secrets by name;
- runtime dependencies;
- commands and expected artifacts;
- Docker resources;
- ports, volumes, and caches;
- cleanup behavior;
- release and deployment side effects;
- rollback behavior.

The original workflow remains authoritative during this step.

Verify organization runner administration and runner-group access, including fork
workflow access to secrets and write tokens. Before migration, verify each host's
security updates, firewall and network policy, [draining and monitoring](HOST-MAINTENANCE.md)
and [disk admission and recovery limits](DISK-ADMISSION.md#limits-and-recovery).
Verify the [recovery plan](ADDING-A-HOST.md#3-record-recovery-and-network-readiness),
including a backup for a recoverable host or a rebuild procedure for a
disposable one.

## Step 2: Classify every job

| Class | Examples | Target |
| --- | --- | --- |
| Read-only validation | build, lint, unit tests, smoke tests | Shared CI pool |
| Integration validation | migrations and disposable databases | Shared CI pool after isolation |
| Repository mutation | create PR, update schema, push deployable ref | Separate privileged pool |
| Deployment | SSH, production Compose, migrations | Separate deployment pool |
| Internal infrastructure | management-network access | Restricted internal pool |

Do not move a whole workflow merely because one job is read-only. Split mixed workflows so each job receives only the permissions and runner access it requires.

## Steps 3 to 5. Prepare the project

Move the project's runtime and test dependencies into its image. Implement
the [project contract](PROJECT-STANDARD.md) and verify both aggregates and
all direct shards locally. Compare runtime measurements and test simultaneous
shards before sharing a host.

## Step 6. Add an opt-in experimental workflow

Keep required CI running. Adapt the [experimental workflow](../examples/workflows/experimental-smoke.yml.example)
to a harmless shard that already passes locally. Confirm the selected label
reaches only the approved experimental group. Dispatch manually on a reviewed
revision in the trusted private repository.

## Step 7: Parallel validation

Save both complete Actions jobs exports for each successful pair.
Combine pages in `jobs` and retain the original `total_count`.
Run the [comparison](../.github/actions/plan/compare.py) with the
project plan from the same revision.

```bash
python3 .github/actions/plan/compare.py /project/scripts/ci/plan.json old.json parallel.json
```

Compare the reported job minutes and execution span with queue time, worker
load and resource growth. Review artifacts and failures separately. Check
for leftover resources after success, cancellation and forced failure.
Keep the old path until you can explain every difference.

## Step 8: Cut over read-only checks

Before changing required checks, get approval for the target repository.
Reviewers must accept the parallel results, the completed
[cutover checklist](COMPLIANCE-CHECKLIST.md), the rollback test and the
cutover plan.

1. Add the shared workflow as a required check alongside the existing one.
2. Keep both checks required until reviewers accept the successful runs
   and approve cutover. Then remove the old check from required status.
3. Keep the old workflow and runner available for rollback throughout the
   observation period.
4. After that period, get separate approval before retiring project-specific
   validation runners.

## Step 9: Migrate privileged jobs separately

Repository mutation and deployment are separate projects. They require their own:

- permissions;
- runner group;
- network boundary;
- secrets;
- approval rules;
- rollback procedure.

Successful migration of read-only CI does not authorize moving privileged jobs.

## Rollback rule

Every migration pull request MUST state exactly how to restore the previous workflow and runner selection. Until retirement, rollback should require changing only workflow routing, not rebuilding a host.

Engine and configuration validation follow their own
[cutover gates](LOCAL-VALIDATION.md#cutover-gates).
