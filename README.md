# ci-fleet

ci-fleet runs GitHub Actions for trusted private repositories on your own Linux
Docker hosts. Each job gets a fresh runner. Projects supply their own test
containers, so a Python project and a PHP project can share a host without
installing either runtime on it.

**[Run your first job](docs/QUICKSTART.md)** · [All guides](docs/README.md) · [Troubleshooting](docs/TROUBLESHOOTING.md)

> **Trust boundary**
>
> A job with Docker socket access can take control of the host. All runners
> on one daemon share that risk. Keep untrusted pull requests, release
> credentials and deployments off ordinary CI workers.

## How it works

1. A GitHub runner group limits access to selected private repositories.
   Workflows request a shared label such as `docker-ci`, so adding a host
   requires no workflow changes.
2. A controller with available capacity starts a one-job runner. The runner
   checks out the project and runs a task from its [test plan](examples/project/scripts/ci/plan.json).
3. The [project entrypoint](examples/project/scripts/ci/run.sh) removes the
   resources for that run, task and shard. The controller removes the runner.

The [parallel workflow example](examples/workflows/parallel-ci.yml.example)
shows how to split a suite into independent jobs. Each ordinary task has a
five-minute timeout. Budget up to four minutes for tests and leave the rest
for checkout, container startup and reporting.

## Operator guides

For a first worker, use a dedicated Debian 12 or newer host with Docker Engine
and Compose v2. You'll need a GitHub organization, a GitHub App and a runner
group restricted to selected private repositories.

| Task | Guide |
| --- | --- |
| Set up a controller identity | [GitHub App setup](docs/GITHUB-APP-SETUP.md) |
| Connect a repository to an existing fleet | [Add a project](docs/ADDING-A-PROJECT.md) and [project CI standard](docs/PROJECT-STANDARD.md) |
| Add capacity at another location | [Add a host](docs/ADDING-A-HOST.md) |
| Upgrade or roll back a controller | [Identify your installed baseline](https://github.com/RandomDevelopment/ci-fleet-config-template/blob/main/docs/UPDATING.md#start-from-your-baseline) and [follow the controller procedure](docs/DESIRED-STATE.md#check-upgrade-roll-back-and-remove) |
| Run a test environment on a dedicated host | [Tester host](docs/TESTER-HOST.md) |
| Verify an authorized staging deployment and rollback | [First staging deployment](docs/STAGING-QUICKSTART.md) |

See [operator workflows](docs/OPERATOR-WORKFLOWS.md) for role boundaries,
prerequisites and stop conditions. Agents start with the [task checklist](AGENTS.md#route-the-task).

## Project status

ci-fleet is in **controlled migration**. The [one-job pilot](https://github.com/RandomDevelopment/ci-fleet/issues/7)
passed on 2026-07-15. Managed CI workers use [reviewed schema-v3 configuration](docs/DESIRED-STATE.md)
to select the engine revision, routing and capacity.

Keep existing CI running until both paths pass [parallel validation](docs/MIGRATING-EXISTING-CI.md),
the project meets the [compliance checklist](docs/COMPLIANCE-CHECKLIST.md)
and you have tested rollback. Tester and deployer hosts require separate
authorization and verification. Production deployment is disabled.
See the [design decisions](docs/DESIGN-DECISIONS.md) and [roadmap](docs/ROADMAP.md).

## Contributing

Read the [contributor guide](docs/CONTRIBUTING.md) and [local validation runbook](docs/LOCAL-VALIDATION-RUNBOOK.md).
Follow the [security policy](SECURITY.md) to report a vulnerability.

Keep credentials, host addresses and service endpoints out of Git and public
issues. The only address exception is in private fleet policy, where reviewed
Docker `default_address_pools[].base` CIDRs and the optional `default_bridge_cidr`
define network capacity.

Original work is in the public domain under [the Unlicense](LICENSE).
[Third-party notices](THIRD_PARTY_NOTICES.md) cover bundled components.
