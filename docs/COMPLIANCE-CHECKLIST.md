# Project cutover checklist

Keep the existing required path until you have evidence from the adopting
project for each item. Passing the fleet's example tests alone is insufficient.

## Project contract

- [ ] [Check both groups and ordinary workflows](PROJECT-STANDARD.md#check-ordinary-workflows-and-task-plans).
      Confirm all tests run and shard selection is reproducible.
- [ ] Both local aggregates and every direct shard run in the same project
      containers without host runtimes.
- [ ] Simultaneous runs, attempts, tasks and shards have separate resources
      and caches. Check the [isolation contract](PROJECT-STANDARD.md#docker-isolation-and-cleanup).
- [ ] Inspect containers, networks, volumes and workspaces after success,
      forced failure, cancellation, timeout and a repeat run. Confirm cleanup
      leaves concurrent work intact and recovers abandoned resources.

## Access

- [ ] Verify that runners and jobs receive no [controller credentials](SECRETS.md#controller-credentials).
- [ ] Verify effective permissions and runner access on untrusted revisions.
      Check that inputs cannot select privileged groups. Inspect named test
      secrets for leaks in logs, artifacts, caches and images. Forks get no secrets.
- [ ] Verify separate routing and credentials for deployment, publication,
      repository changes and internal access.

## Migration proof

- [ ] Run the [manual check](../examples/workflows/experimental-smoke.yml.example)
      in the authorized project. [Compare both runs](MIGRATING-EXISTING-CI.md#step-7-parallel-validation) on identical commits.
      Resolve differences in results and artifacts.
- [ ] Record test-minutes, wall time, shard durations, disk usage and other resource use.
      Verify the five-minute ceiling under realistic load.
- [ ] Test rollback and retain the previous runners through the observation period.

Engine and configuration checks have their own [cutover gates](LOCAL-VALIDATION.md#cutover-gates).
