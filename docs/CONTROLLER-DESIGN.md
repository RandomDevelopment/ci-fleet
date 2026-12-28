# Runner controller design

## Purpose

Use disposable runners to share capacity across trusted projects. The
[Docker daemon](ARCHITECTURE.md) remains a shared security boundary.

## How it works

Keep the instance and scale-set identity stable through recovery. Treat
surviving runners as busy until completion or exit. See the
[recovery tests](../controller/recovery_test.go) and
[unassigned completion cases](../controller/unassigned_completion_test.go).

For repeated `job completed for unknown runner ""` exits, compare the installed
engine's handler with the reviewed source before changing code or restarting.
An older handler without the unassigned-cancellation guard cannot distinguish
that documented event from a contradictory blank completion. If its logs omit
the job, assignment, request and workflow run identifiers, the upstream
event remains unclassified. After a supported engine rollout, retain those
diagnostics, verify representative jobs
start and complete, and verify runner cleanup and later reconciliation. Fixture
success and a running listener alone do not establish operational recovery.

## Choosing a runner model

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

To roll back an experimental controller:

1. stop new capacity;
2. confirm no managed job is active;
3. stop the controller;
4. run scoped cleanup for that fleet instance;
5. verify that host's scale set is absent from GitHub;
6. restore the last reviewed image and configuration if needed.
