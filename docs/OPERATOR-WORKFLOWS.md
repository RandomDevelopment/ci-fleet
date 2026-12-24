# Operator workflows

Choose the role and task first. Review the linked prerequisites before changing
GitHub access, writing credentials or starting services. Each live operation
requires authorization for that target.

## Choose an outcome

| Task | Where it changes state | Guide and stop condition |
| --- | --- | --- |
| Run the first managed CI job | GitHub, private configuration and an isolated worker | Follow the [worker quickstart](QUICKSTART.md). Keep the new group empty until the dispatch-only proof is ready and no matching jobs are queued. |
| Set up the controller identity | Target worker and GitHub organization | Choose [manual setup](GITHUB-APP-SETUP.md#manual-provisioning) for the first job. [Automated bootstrap](GITHUB-APP-SETUP.md#bootstrap-on-the-target-host) can authorize the listed projects on group creation. It requires owner approval. [Issue #27](https://github.com/RandomDevelopment/ci-fleet/issues/27) tracks live verification. |
| Add a worker or location | Private configuration and the new worker | [Add a host](ADDING-A-HOST.md) using a reviewed engine and configuration. Verify its recovery procedure first. |
| Connect an application | Application repository, private configuration and GitHub | [Add a project](ADDING-A-PROJECT.md) and [validate both CI paths](MIGRATING-EXISTING-CI.md) before cutover. Leave worker hosts unchanged. |
| Upgrade or roll back a controller | Management workstation, private configuration and worker | Start with the [installed template baseline](https://github.com/RandomDevelopment/ci-fleet-config-template/blob/main/docs/UPDATING.md#start-from-your-baseline), then follow the [controller lifecycle](DESIRED-STATE.md#check-upgrade-roll-back-and-remove). Verify compatibility before changing either pin. |
| Run a persistent or expiring preview | Dedicated tester | Follow the [first test environment](TESTER-HOST.md#first-test-environment) with test-only access. [Issue #23](https://github.com/RandomDevelopment/ci-fleet/issues/23) tracks prepared-host acceptance. |
| Deploy to staging | Dedicated deployer | Use the [staging quickstart](STAGING-QUICKSTART.md) and [deployer runbook](DEPLOYER-HOST.md). Stop without separate approval for the target, artifact and rollback exercise. |
| Deploy to production | None | Stop. Production deployment is disabled. |

For isolated prototype evaluation, the [live pilot](LIVE-PILOT.md) records
the manual steps and rollback procedure. Use the worker quickstart above for
managed installations.

## Roles must remain separate

| Role | Purpose | May hold | Must never hold or do |
| --- | --- | --- | --- |
| CI worker/controller | Run short ordinary-CI jobs in disposable runner containers | Narrow runner-registration identity and generic host state | Deployment credentials, production authority, project runtimes on the host, or untrusted public-PR jobs |
| Tester | Keep an isolated deployed candidate available for integration or browser testing | Test-only credentials and disposable test data | Production credentials, production data, ordinary runner jobs, or production promotion |
| Deployment host | Apply an explicitly approved immutable artifact through application-owned deployment logic | Environment-specific deployment identity | Ordinary runner jobs, source builds for promotion, or another environment's credentials |
| Application project | Define its test image, task plan, and thin Actions workflow | Project code and project-scoped CI secrets | Fleet controller credentials, host inventory, or host-specific capacity |
| Private configuration repository | Declare reviewed pools, controllers, capacity, and required secret names | Secret-free logical desired state | Secret values, host addresses, project runtime code, or unreviewed engine refs |

A Linux machine must not combine the worker, tester, and deployer roles. Runner containers share a Docker daemon security boundary with their host; container separation does not make credentials on that host safe from a host-privileged job.

## Where each step happens

| Surface | Operator action | Mutates state? |
| --- | --- | --- |
| GitHub web UI | Create/install the GitHub App, create the restricted runner group, review configuration changes, authorize a repository, dispatch the proof job | Yes |
| Management workstation | Prepare and validate secret-free desired state, open configuration/application pull requests, record immutable commit IDs | Yes when committed or pushed |
| Private configuration repository | Review runner pools, logical controllers, capacity, repository allowlists, lifecycle, and engine pins | Yes when merged |
| Application repository | Add the project-owned test image, task plan, CI entrypoint, and thin workflow | Yes when merged |
| Linux worker host | Place host-local identity files, run the installer, and verify cleanup/health | Yes for lifecycle operations; `--check` is read-only |
| Hypervisor or hosting control plane | Provision the isolated Linux machine, network, storage, and recovery boundary | Yes, but outside this repository; stop and hand off to its authorized operator |

Never put credentials, private host details, or real infrastructure inventory in this public repository or in secret-free desired state.

## Current one-command worker lifecycle

Prerequisites and credential placement are deliberate stopping points, not work hidden inside the installer. Complete the [quickstart](QUICKSTART.md) through reviewed configuration and host-local identity setup first.

Runs on: the prepared Linux worker host. Mutates state: **yes** (`--install`).

```bash
sudo ./scripts/install-worker-controller.sh --install --config-repo example-org/example-fleet-config --ref 1111111111111111111111111111111111111111 --controller example-ci-01
```

Runs on: the Linux worker host. Mutates state: **no** (`--check`).

```bash
sudo ./scripts/install-worker-controller.sh --check --config-repo example-org/example-fleet-config --ref 1111111111111111111111111111111111111111 --controller example-ci-01
```

The same script owns `--adopt`, `--upgrade`, `--rollback`, and `--uninstall`. Read the mode-specific prerequisites, stop conditions, expected report, and rollback behavior in [desired-state lifecycle](DESIRED-STATE.md) before using a mutating mode.

## End-to-end worker checklist

### Before mutation

- [ ] The role is an ordinary-CI worker only; no tester, deployer, production, or unrelated workload shares the host.
- [ ] The engine ref is a reviewed full commit reachable from the public default branch.
- [ ] The desired-state ref is a reviewed merge commit from the private configuration repository.
- [ ] The configuration validates strictly and contains fictional/public-safe data only where examples are involved.
- [ ] Host-local credentials exist with the ownership and mode required by the runbook; no credential value appears in Git or command arguments.
- [ ] GitHub App installation, runner-group restriction, and the controlled-first-job queue condition are proven.
- [ ] The operator has an explicit host recovery or replacement boundary.

### After mutation

- [ ] Installer result is successful and records the intended controller, engine ref, and lifecycle state.
- [ ] `--check` reports `CHECK_OK` against the same immutable inputs.
- [ ] The controlled proof job uses read-only permissions and the expected shared routing label.
- [ ] The job is attributed to the intended scale set/controller.
- [ ] No ephemeral runner container or job-owned Docker resource remains.
- [ ] A fresh health evaluation succeeds and the controller returns to its configured idle state.
- [ ] Existing project CI remains enabled until parallel validation and rollback gates are complete.

If any item cannot be proven, stop without broadening permissions or improvising another role's installer.

## Final report template

Store this report in the operator's approved private record, never in a public issue when it would reveal infrastructure or repository inventory.

```text
Operation:
Role:
Result: SUCCESS | STOPPED | FAILED
Engine commit:
Configuration commit:
Controller or logical target:
Installer mode:
Validation performed:
GitHub-side evidence:
Cleanup and health evidence:
Rollback or replacement point:
Warnings:
Next safe action:
```

The report records identifiers and outcomes, not credential values, tokens, private keys, addresses, or internal host details.

## Troubleshooting stops

| Symptom | Check | Safe next action |
| --- | --- | --- |
| Job remains queued | Exact attempt, complete `runs-on` expression, live runner-group policy, and current listener and workload evidence | Follow the [queued job comparison](RUNNER-GROUP-ADMISSION.md#compare-an-older-queue-entry-with-a-fresh-probe). |
| Installer cannot read private configuration | Credential visibility for the root-run installer and scheduled drift service | Provide the documented narrow read path; do not copy a repository-writing token onto the worker. |
| Health service looks inactive | It is a timer-driven oneshot, so stale `systemctl status` is not a fresh evaluation | Start the health service explicitly, then run installer `--check` as documented in the quickstart. |
| Host is not clean after a job | Fleet ownership labels scoped to the runner/job, not global Docker state | Stop onboarding, preserve evidence, and use scoped cleanup only; never run global prune. |
| The target already runs a different role | Host inventory and the role requirements above | Stop and select a dedicated host. Preserve the existing services. |

For detailed errors and recovery commands, use the runbook linked from the selected outcome rather than reconstructing the workflow from this summary.


## Portable managed-image preparation

Follow [managed images](MANAGED-IMAGES.md) for runtime-source scalar semantics,
producer evidence, protected warm proof and exact-ID recovery. Keep the existing
Docker backend and capacity. Stage matching pending capability evidence before
selection. Established image-free fleets first integrate any missing observed
incumbent evidence, then target pending records, with fleet state unchanged in
both preparatory commits. Preserve those records through manager staging and image
introduction. For manual adoption, confirm that trusted complete incumbent source
and exact original objects remain available. A candidate with a different revision
cannot substitute its Compose or identity semantics for recovery. Preserve captured
historical source paths for maintenance. Missing or untrusted source/proof requires
controlled preparation or reviewed recovery before retrying. Obtain independent
native classic/containerd evidence before host activation. Do not repair drift by
editing rendered runtime IDs or replacing historical image catalogs.
