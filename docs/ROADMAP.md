# Roadmap

## Initial CI migrations

Both original projects switched automatic validation to ci-fleet. The
2026-12-31 review confirmed the routing on both default branches. The
fleet planner accepted both projects' Fast and Full task plans.

[Issue #279](https://github.com/RandomDevelopment/ci-fleet/issues/279) tracks
the remaining review. Job budgets, separation of privileged work and
tested CI rollback still need evidence before sign-off. Close the issue
when reviewers accept both projects' [cutover checklists](COMPLIANCE-CHECKLIST.md),
including the parallel results on matching commits. Record the decision
here and keep the detailed evidence in each adopting repository.

## Verified milestones

- On 2026-07-15, the [isolated pilot](https://github.com/RandomDevelopment/ci-fleet/issues/7#issuecomment-4985471318)
  ran one read-only job. The controller destroyed the runner, left no job
  resources behind and kept existing project runners in place.
- On 2026-07-22, the [controller design decision](DESIGN-DECISIONS.md#managed-controller-desired-state-after-the-isolated-proof)
  established reviewed schema-v3 configuration for managing isolated CI workers.
- On 2026-07-29, operators [confirmed six concurrent runners and scale-down to zero](https://github.com/RandomDevelopment/ci-fleet/issues/30#issuecomment-5120355319).
  They also verified [automatic reconciliation, rollback and recovery after a restart](https://github.com/RandomDevelopment/ci-fleet/issues/53#issuecomment-5120354767).
  Each host still needs its own capacity assessment.

## Adopting the fleet

- For each [project migration](MIGRATING-EXISTING-CI.md), check runner access
  and separate privileged jobs. Keep existing CI until reviewers accept the
  parallel results, rollback and cutover. Retain the old runners through the
  observation period. Retirement needs separate approval.
- Get separate approval for each [new host](ADDING-A-HOST.md) or
  [capacity increase](CAPACITY-PROMOTION.md). Verify isolation, resource
  limits, cleanup, draining and recovery on the target host.

## Separate decisions

- [Engine and configuration validation](LOCAL-VALIDATION.md#cutover-gates)
  retain their required checks until reviewers accept coverage and recovery
  and approve the switch under [#135](https://github.com/RandomDevelopment/ci-fleet/issues/135)
  and [#114](https://github.com/RandomDevelopment/ci-fleet/issues/114).
- The [tester installer](TESTER-HOST.md#first-test-environment) is available.
  [#23](https://github.com/RandomDevelopment/ci-fleet/issues/23) needs
  [verification on a prepared host](TESTER-HOST.md#external-acceptance-gate).
- The [deployer](DEPLOYER-HOST.md) supports [authorized staging deployments](STAGING-QUICKSTART.md).
  [#22](https://github.com/RandomDevelopment/ci-fleet/issues/22) tracks
  application adoption and operational verification. Tester and deployer
  roles need dedicated hosts, separate credentials and tested rollback.
- Production deployment, cleanup and rollback remain disabled.
  [Production automation](DESIGN-DECISIONS.md#proposed-opt-in-automatic-production-deployment-from-verified-releases)
  is a proposal under [#222](https://github.com/RandomDevelopment/ci-fleet/issues/222).
  Production requires migration evidence and separate approval.
