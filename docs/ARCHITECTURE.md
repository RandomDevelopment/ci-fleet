# Architecture

Choose a host boundary by trust. Each job can control its Docker daemon
and the other jobs on it. Separate deployment, release and repository
writes by group, host and network.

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

## Responsibility boundaries

The fleet owns the controller, runner images, capacity and host maintenance.
Projects own their test containers, fixtures, cleanup and release workflows.
Private [desired state](DESIRED-STATE.md) records logical policy. Keep
credentials, machine addresses, storage and backup identifiers outside Git.

## Target runner lifecycle

Use a shared label for interchangeable hosts. Keep project state in the
[project repository](PROJECT-STANDARD.md) and long-lived credentials
out of [one-job runners](CONTROLLER-DESIGN.md).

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

Keep the App key on the [controller](../scripts/test_validation_images.py).
Use separate publishing and deployment credentials. See the
[secrets model](SECRETS.md) and [deployer runbook](DEPLOYER-HOST.md).

## Cleanup layers

Cancellation can interrupt project cleanup. Leave resources identifiable by
owner and age. Keep persistent networks outside the [reclamation pools](HOST-MAINTENANCE.md#network-reclamation).

## Update layers

Drain before reboot. Roll out pinned engines in stages and keep a tested
rollback. Refresh project runtimes in project images independently of the
generic runner.

## Endpoint observation

Authorize [observer access](ENDPOINT-UI-DESIGN.md#access-on-port-80)
separately. Inspect [worker evidence](WORKER-VIEWS.md) through the gateway.
