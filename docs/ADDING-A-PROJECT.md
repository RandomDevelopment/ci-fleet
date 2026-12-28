# How to add a project

Use this runbook to authorize a trusted private project to consume an existing ci-fleet.

Authorize the repository through its workflow, private fleet policy and
GitHub runner group. Leave the hosts and runner images unchanged.

## 1. Confirm the trust boundary

Each project can control the shared Docker host. Admit only trusted private
repositories and revisions. Use separate groups and hosts for release,
repository writes, deployment and internal management.

## 2. Verify selected repository access

Managed schema-v3 pools require selected repository access. Keep GitHub's
public-repository access override disabled. Add each project once to the
reviewed runner-group allowlist through a separately authorized GitHub policy
change. Hosts and containers do not take part in this change.

Use the reviewed private fleet configuration as the source of intended access.
Require a fresh [read-only runner-group comparison](RUNNER-GROUP-ADMISSION.md)
for the selected pool before reporting consumer readiness.

## 3. Add private fleet policy

In the organization-owned private configuration repository:

- declare the repository;
- select the shared validation pool and routing label;
- keep public-repository access false;
- declare required secret names without values;
- keep deployment and release pools separate;
- validate the configuration before merge.

Never store credentials, private keys, tokens, real environment files, or host inventories in configuration.

## 4. Implement the project contract

Implement the [project contract](PROJECT-STANDARD.md). Existing projects
follow the [migration steps](MIGRATING-EXISTING-CI.md). Projects may opt
into [APT cache integration](APT-CACHE.md#project-build-examples). Verify
local builds also work without a cache.

## 5. Add the read-only workflow

Start with the [manual example](../examples/workflows/experimental-smoke.yml.example).
After it passes, adapt the [parallel example](../examples/workflows/parallel-ci.yml.example)
to the shared label. Pin the planner action to a reviewed engine commit.
Review all triggers before authorizing a new workflow.

## 6. Prove the migration

Collect [cutover evidence](COMPLIANCE-CHECKLIST.md) in the adopting repository.
Keep the existing required checks until that evidence passes review.

## 7. Remove a project

1. Remove the repository from the GitHub runner-group allowlist through a separately authorized policy change.
2. Remove or disable its fleet workflow.
3. Remove its entry from private fleet configuration.
4. Revoke project test secrets that are no longer needed.
5. Confirm no queued job still targets the shared label.

Leave fleet hosts unchanged so other projects can keep using the shared label.
