# Project cutover checklist

Keep the existing required path until you have evidence from the adopting
project for each item. Passing the fleet's example tests alone is insufficient.

## Project contract

- [ ] The [planner](../.github/actions/plan/plan.py) accepts both groups.
      The matrix covers every ordinary test, with deterministic shards.
- [ ] Both local aggregates and every direct shard run in the same project
      containers without host runtimes.
- [ ] Simultaneous runs, attempts, tasks and shards have separate resources
      and caches. Check the [isolation contract](PROJECT-STANDARD.md#docker-isolation-and-cleanup).
- [ ] Inspect containers, networks, volumes and workspaces after success,
      forced failure, cancellation, timeout and a repeat run. Confirm cleanup
      leaves concurrent work intact and recovers abandoned resources.

## Access

- [ ] Verify the effective read-only token and runner-group access. Test
      untrusted revisions and ensure inputs cannot select privileged groups.
- [ ] Confirm only named test secrets reach authorized jobs. Inspect logs,
      artifacts, caches and images for leaks. Forks receive no secrets.
- [ ] Verify separate routing and credentials for deployment, publication,
      repository changes and internal access.

## Migration proof

- [ ] Run the [manual check](../examples/workflows/experimental-smoke.yml.example)
      in the authorized project. [Compare both runs](MIGRATING-EXISTING-CI.md#step-7-parallel-validation) on identical commits.
      Resolve differences in results and artifacts.
- [ ] Record test-minutes, wall time, shard durations and resource use.
      Verify the five-minute ceiling under realistic load.
- [ ] Test rollback and retain the previous runners through the observation period.

Engine and configuration checks have their own [cutover gates](LOCAL-VALIDATION.md#cutover-gates).
