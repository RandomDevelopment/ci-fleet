# Runner controller design

## Purpose

The controller turns GitHub job demand into disposable Dockerized GitHub Actions runners. It lets trusted private repositories share idle capacity without installing project runtimes directly on fleet hosts.

A persistent runner service per VM fragments capacity and retains job state. This controller instead creates one runner for one job and destroys it afterward.

## How it works

```mermaid
flowchart TD
  A[GitHub App private key] -->|read-only mounted secret| C[Controller]
  G[GitHub job queue] --> C
  C -->|short-lived registration| R[Ephemeral runner]
  C -->|create, observe, log, destroy| R
  R -->|Docker socket| D[Host Docker Engine]
  D --> P[Project-owned test containers]
  P -. no fleet credential .-> X[No controller credential access]
```

The [scale-set tests](../controller/scale_set_test.go) cover creating,
resuming and refusing mismatched sets. [Recovery tests](../controller/recovery_test.go)
cover startup with surviving runners. Treat a surviving runner as busy
until completion or exit. Keep the instance and scale-set identity stable
through recovery.

The [listener tests](../controller/messages_test.go) cover replay and
cancellation. When [disk admission](DISK-ADMISSION.md) blocks new work,
the controller must still process completions. The
[unassigned cancellation cases](../controller/unassigned_completion_test.go)
distinguish cancellation before assignment from a contradictory event.

For repeated `job completed for unknown runner ""` exits, compare the installed
engine's handler with the reviewed source before changing code or restarting.
An older handler without the unassigned-cancellation guard cannot distinguish
that documented event from a contradictory blank completion. If its logs omit
the job, assignment, request and workflow run identifiers, the upstream
event remains unclassified. After a supported engine rollout, retain those
diagnostics, verify representative jobs
start and complete, and verify runner cleanup and later reconciliation. Fixture
success and a running listener alone do not establish operational recovery.

## Security boundary

Docker socket access is host-root-equivalent. This pool is therefore limited to trusted repositories and trusted workflow revisions. Containers provide repeatability and cleanup; they do not make hostile workflow code safe.

The GitHub App private key exists only as a file-mounted controller secret. A runner receives only its short-lived registration configuration. Project secrets remain in GitHub repository or environment settings and are supplied only to jobs that explicitly require them.

## Choosing a runner model

ci-fleet is optimized for organizations that already operate Linux and Docker hosts, trust the repositories using the pool, and want idle capacity shared across projects. Other runner models may fit different requirements.

| Runner model | Good fit | Important tradeoff |
| --- | --- | --- |
| Persistent self-hosted runner | A small setup with one trusted repository and minimal orchestration | Workspaces and process state can survive between jobs, and idle capacity stays tied to that runner |
| Repository-specific runners sharing one host | Projects that require distinct GitHub registration or routing | Multiple services may compete for the same CPU, memory, disk, ports, and Docker daemon |
| Ephemeral Docker runners with ci-fleet | Multiple trusted repositories sharing Linux or Docker capacity across one or many locations | Runners are disposable, but jobs sharing a Docker daemon remain inside one host security boundary |
| Actions Runner Controller on Kubernetes | Organizations that already operate Kubernetes and want Kubernetes-native scaling | Requires a Kubernetes control plane and its associated operations |
| Disposable VM per job | Higher-isolation or higher-risk workloads | Stronger separation costs more startup time, storage, and provisioning infrastructure |
| GitHub-hosted runners | Teams that prefer managed capacity and do not require self-hosted resources or networks | Provides less control over hardware, locality, caching, and private infrastructure access |

Review [module pins](../controller/go.mod) and the [builder](../controller/Dockerfile)
together. Verify an updated build on an isolated host before rollout.

## Operations and rollback

Hosts must be treated as disposable infrastructure, patched automatically, monitored for disk pressure, and restricted to trusted jobs.

To roll back an experimental controller:

1. stop new capacity;
2. confirm no managed job is active;
3. stop the controller;
4. run scoped cleanup for that fleet instance;
5. verify that host's scale set is absent from GitHub;
6. restore the last reviewed image and configuration if needed.

Existing project-specific CI remains available until migration validation is complete.
