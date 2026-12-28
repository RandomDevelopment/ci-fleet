# Architecture

A shared label lets GitHub route trusted projects to any compatible host.
Add a site without editing projects. Authorize projects in the runner group
without changing hosts. Keep deployment, release and repository writes on
separate groups, hosts and networks.

## System topology

```mermaid
flowchart TD
    A["GitHub Actions"] --> B["Organization runner group"]
    B --> C["Fleet controller"]
    C --> D["Docker host"]
    C --> E["Additional host"]
    D --> F["One-job runner"]
    E --> G["One-job runner"]
    F --> H["Project containers"]
    G --> H
```

A host may run multiple runners when resource measurements and project isolation permit it. Runners sharing a Docker daemon share one security boundary.

## Responsibility boundaries

```mermaid
flowchart LR
    A["ci-fleet"] --> B["Runner lifecycle"]
    C["Project repo"] --> D["Test environment"]
    E["Private Git config"] --> F["Routing and capacity desired state"]
    G["Host-local config"] --> H["Credentials and rendered runtime state"]
```

The fleet owns the controller, runner images, capacity and host maintenance.
Projects own their test containers, fixtures, cleanup and release workflows.
Private [desired state](DESIRED-STATE.md) records logical policy. Keep
credentials, machine addresses, storage and backup identifiers outside Git.

## Target runner lifecycle

The [controller](CONTROLLER-DESIGN.md) converts scale-set demand into
one-job runners. A job gets a short-lived registration and the Docker
proxy. It can control the host. Grant access only to repositories and
revisions trusted for that entire daemon.

## Application deployment path

An operator starts deployment by submitting an approved request on the target
host and starting the deployer service. A GitHub merge or passing CI run leaves
that step pending. The current path requires a separately authorized staging
target, including for previews. Production rollout is disabled.

```mermaid
flowchart TD
    source["GitHub app repo (example-app)<br/>Full source commit SHA"]
    ci["Ordinary CI (read-only)<br/>App tests on ephemeral runners<br/>managed by the fleet engine"]
    release["Separate release runner<br/>App workflow builds the commit<br/>and publishes the image"]
    image["Registry<br/>Immutable image digest"]
    approval["Independent exact-target approval<br/>Binds environment, target, commit and image digest"]
    operator["Operator submits the request<br/>and starts the deployer service"]
    template["Public config template<br/>Schema and fictional examples"]
    inventory["Private logical config<br/>Reviewed inventory and policy intent"]

    source --> ci
    ci -->|Tested commit| release
    release --> image --> approval --> operator
    template --> inventory
    inventory -.->|Informs target selection| operator

    subgraph target["Dedicated staging host (example-staging)"]
        deployer["Host-local ci-fleet deployer<br/>Checks request, approval<br/>and checkpoint evidence"]
        adapter["Pinned, app-owned adapter<br/>Contained service with<br/>a target-scoped credential"]
        containers["Running app containers<br/>Approved image on<br/>dedicated rootless Docker"]
        deployer --> adapter
        adapter -->|Constrained Docker broker| containers
    end

    operator --> target
```

The controller's GitHub App key stays outside all job containers. Release
publishing credentials stay in the release workflow. The private config records
logical targets and required secret names. The deployer reads protected policy,
credentials, and evidence on the target host. Its host and Docker daemon are
dedicated to deployment. See the
[secrets model](SECRETS.md) and [deployer runbook](DEPLOYER-HOST.md).

## Cleanup layers

A project can lose its cleanup trap to cancellation or host failure.
Keep resources identifiable by owner and age. The controller removes the
runner. The [host maintenance policy](HOST-MAINTENANCE.md#network-reclamation)
covers abandoned resources and coordinates with the Docker proxy.
A shared host with persistent networks in the job pools would violate
that policy. [Disk admission](DISK-ADMISSION.md) can stop new work while
cleanup continues.

## Update layers

Drain before reboot. Roll out pinned engines in stages and keep a tested
rollback. Refresh project runtimes in project images independently of the
generic runner.

## Endpoint observation

The [endpoint observation UI design](ENDPOINT-UI-DESIGN.md) defines an optional host service on loopback port 80, authenticated through an independently provisioned HTTPS gateway. The [read-only worker views](WORKER-VIEWS.md) read protected exports independently of Docker. Host installation, listener activation, and gateway integration are tracked in #122.

## Project adoption

All projects must follow the [Project CI Standard](PROJECT-STANDARD.md). Existing workflows must use the staged process in [Migrating Existing CI](MIGRATING-EXISTING-CI.md). Operators use [How to add a fleet host](ADDING-A-HOST.md) and [How to add a project](ADDING-A-PROJECT.md) without introducing project-specific host state.
