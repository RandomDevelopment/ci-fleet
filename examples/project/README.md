# Project Contract Example

These files demonstrate the required shape of a project-owned Docker test environment. They are not intended to be copied without review.

## Adapting a project

Copy the files into your project. Review the runtime and service image pins, list the
application files to copy in [Dockerfile.test](Dockerfile.test), and replace
the fictional database credentials with CI-only values. Keep `scripts/ci/run.sh` executable.

Implement `scripts/test-<task>.sh` for each [planned task](scripts/ci/plan.json)
or delegate to existing tests. The [adapter](scripts/ci/run.sh) passes the
shard index and total. Run both aggregates and the lint shard locally before
trying the [manual workflow](../workflows/experimental-smoke.yml.example).
Use the [cutover checklist](../../docs/COMPLIANCE-CHECKLIST.md) for migration.

## Existing Dockerized projects

Do not rewrite established orchestration merely to match the example. Add the standard `scripts/ci/run.sh` adapter and delegate to the existing tested Docker suite.

## Projects using host runtimes

Move dependency installation, compilation, tests, and smoke validation into `Dockerfile.test`. The shared runner must not need the project's language runtime.
