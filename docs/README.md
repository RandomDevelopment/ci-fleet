# Documentation

Use this index to find ci-fleet concepts, requirements, examples, and step-by-step procedures. Repository Markdown is the authoritative documentation and is versioned with the implementation it describes.

## Start here

Operators can start with the task below. Agents use the [task-routing checklist](../AGENTS.md#route-the-task) to check scope and authority before following the same guides.

| I want to… | Read |
| --- | --- |
| Run my first CI job | [First fleet job quickstart](QUICKSTART.md) |
| Prepare my first staging deploy | [First staging deployment quickstart](STAGING-QUICKSTART.md) for separately authorized staging |
| Upgrade an existing fleet | [Template upgrade guide by installed baseline](https://github.com/RandomDevelopment/ci-fleet-config-template/blob/main/docs/UPDATING.md#start-from-your-baseline) and [controller upgrade and rollback](DESIRED-STATE.md#check-upgrade-roll-back-and-remove) |
| Choose a host role and complete or safely stop an operator workflow | [Operator workflows](OPERATOR-WORKFLOWS.md) |
| Understand the whole system | [Architecture](ARCHITECTURE.md) |
| Understand how ephemeral runners are created | [Runner controller design](CONTROLLER-DESIGN.md) |
| Decide whether it fits my infrastructure | [Architecture](ARCHITECTURE.md) and the root [README](../README.md) |
| Try the experimental implementation safely | [Live pilot runbook](LIVE-PILOT.md) |
| Add another Docker host, VM, computer, or VPS | [Adding a host](ADDING-A-HOST.md) |
| Install an isolated deployed-application test host | [Test-environment host](TESTER-HOST.md) |
| Manage controller configuration from Git | [Git-authored controller desired state](DESIRED-STATE.md) |
| Create the controller GitHub App identity | [GitHub App setup](GITHUB-APP-SETUP.md) |
| Add a private project to the shared runner pool | [Adding a project](ADDING-A-PROJECT.md) |
| Convert an existing GitHub Actions workflow | [Migrating existing CI](MIGRATING-EXISTING-CI.md) |
| Make a project compliant | [Project CI standard](PROJECT-STANDARD.md) and [compliance checklist](COMPLIANCE-CHECKLIST.md) |
| Split tests across parallel workers | [Project CI standard](PROJECT-STANDARD.md) and the [parallel workflow example](../examples/workflows/parallel-ci.yml.example) |
| Configure automatic updates and cleanup | [Host maintenance](HOST-MAINTENANCE.md) and [reproducible managed images](MANAGED-IMAGES.md) |
| Install or operate a dedicated deployment host | [Deployer host installation](DEPLOYER-HOST.md) |
| Monitor hosts and detect missed reports | [Fleet health monitoring](HEALTH-MONITORING.md), [local capacity telemetry](CAPACITY-TELEMETRY.md), and [authenticated status reporting](STATUS-REPORTING.md) |
| Inspect the worker UI and its evidence and access boundaries | [Read-only worker views](WORKER-VIEWS.md), [endpoint observation design](ENDPOINT-UI-DESIGN.md) |
| Inspect test environments, expiry, and interrupted tester activation | [Tester observation](TESTER-HOST.md#optional-tester-observation) |
| Handle GitHub App, workflow, or deployment secrets | [Secrets model](SECRETS.md) and [security policy](../SECURITY.md) |
| Review accepted implementation scope | [Design decisions](DESIGN-DECISIONS.md) |
| Run private CI or deployment for a public project | [Public projects, private delivery, and private configuration](PUBLIC-PRIVATE-CONFIGURATION.md) |
| Review current priorities | [Roadmap](ROADMAP.md) |

The public configuration template has its own [first-install README](https://github.com/RandomDevelopment/ci-fleet-config-template#install-your-first-ci-controller) and versioned upgrade guide. See the [template navigation update](https://github.com/RandomDevelopment/ci-fleet-config-template/pull/56).

## Concepts

| Term | Meaning |
| --- | --- |
| Fleet host | A generic Linux machine, VM, or VPS running Docker and a controller. It contains no project runtime. |
| Controller | Host-side service that watches GitHub demand and creates or removes ephemeral runners. |
| Ephemeral runner | A disposable GitHub Actions runner container that accepts one job and is destroyed. |
| Project test container | The project-owned Docker image containing its Node, PHP, Python, database, or other test environment. |
| Runner group | GitHub organization policy that controls which repositories may use a runner pool. |
| Scale set | One controller's uniquely named runner capacity advertised to GitHub. |
| Shared routing label | The stable `runs-on` capability used by compatible projects, regardless of which physical host accepts the job. |
| Test shard | One bounded slice of a larger test suite, designed to run independently and usually finish within five minutes. |
| Private delivery configuration | Repository allowlists, logical controllers, capacity budgets, environment policy, and required secret names kept in a private but secret-free repository. |
| Desired state | A reviewed schema-v3 declaration of runner pools and logical controllers stored in a private, secret-free Git repository. |
| Deployer host | A dedicated non-runner Linux host that applies exact-head approved immutable artifacts through application-owned deployment logic. |

## Design and boundaries

- [System architecture](ARCHITECTURE.md)
- [Runner controller design](CONTROLLER-DESIGN.md)
- [Accepted design decisions](DESIGN-DECISIONS.md)
- [Endpoint observation UI design and acceptance](ENDPOINT-UI-DESIGN.md)
- [Worker snapshot foundation and evidence limits](ENDPOINT-SNAPSHOTS.md)
- [Public projects, private delivery, and private configuration](PUBLIC-PRIVATE-CONFIGURATION.md)
- [Secrets model](SECRETS.md)
- [Security policy](../SECURITY.md)

## Standards and contracts

These pages are normative for compatible projects and hosts:

- [Project CI standard](PROJECT-STANDARD.md)
- [Migration procedure](MIGRATING-EXISTING-CI.md)
- [Compliance checklist](COMPLIANCE-CHECKLIST.md)
- [Host maintenance standard](HOST-MAINTENANCE.md)
- [Fleet health monitoring](HEALTH-MONITORING.md)
- [Authenticated controller status reporting](STATUS-REPORTING.md)
- [Status receiver deployment](STATUS-RECEIVER-DEPLOYMENT.md)
- [Read-only fleet overview](FLEET-OVERVIEW.md)
- [Git-authored controller desired state](DESIRED-STATE.md)
- [Secrets model](SECRETS.md)
- [Security policy](../SECURITY.md)

## Operator how-tos

- [Choose a role and outcome, then complete or safely stop the workflow](OPERATOR-WORKFLOWS.md)
- [Run the live pilot](LIVE-PILOT.md)
- [Add a host](ADDING-A-HOST.md)
- [Install, adopt, check, upgrade, roll back, or remove a controller](DESIRED-STATE.md)
- [Install, check, repair, upgrade, drain, roll back, or remove a deployer](DEPLOYER-HOST.md)
- [Add a project](ADDING-A-PROJECT.md)
- [Deploy the current experimental prototype](DEPLOYMENT-PROTOTYPE.md)
- [Maintain, drain, clean, update, and reboot hosts](HOST-MAINTENANCE.md)
- [Use the public configuration-repository scaffold](../templates/config-repository/README.md)

The schema-v3 worker-controller installer is implemented as `scripts/install-worker-controller.sh`. Its accepted scope is isolated ordinary-CI fleet hosts under reviewed desired state; use the [desired-state guide](DESIRED-STATE.md), pin both configuration and engine commits, and retain the manual pilot runbook for each host's isolated first-job proof.

## Project integration examples

- [Read-only experimental workflow](../examples/workflows/experimental-smoke.yml.example)
- [Private-repository live pilot](../examples/workflows/live-pilot.yml.example)
- [Parallel five-minute job matrix](../examples/workflows/parallel-ci.yml.example)
- [Project task plan](../examples/project/scripts/ci/plan.json)
- [Standard project CI entrypoint](../examples/project/scripts/ci/run.sh)
- [Project test Dockerfile](../examples/project/Dockerfile.test)
- [Isolated Docker Compose configuration](../examples/project/compose.ci.yaml)

Examples use fictional values and are starting points. Pin reviewed actions and images before production use.

## Documentation rules

- Mandatory instructions live in this repository.
- Implementation changes update affected documentation in the same pull request.
- Real secrets, hostnames, internal addresses, and private repository inventories never appear in public examples.
- The GitHub Wiki is not an independent source of operational truth.
- A future generated documentation site may improve browsing, but repository Markdown remains its source.
