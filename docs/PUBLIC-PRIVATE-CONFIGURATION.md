# Public projects, private delivery, and private configuration

ci-fleet is public so operators can inspect, reuse, review, and improve the engine. A real installation contains organization-specific topology and policy that should not be published. Secret values do not belong in either public or private Git history.

The fleet supports both private application repositories and public applications that use a separate private repository for privileged CI, release, and deployment.

## Supported repository models

```mermaid
flowchart LR
  F[Public ci-fleet engine] --> T[Public configuration template]
  T --> C[Private organization configuration]

  subgraph PublicProject[Public application]
    PS[Public source repository] --> GH[GitHub-hosted or unprivileged PR checks]
    PS -->|approved commit or tag| PD[Private delivery repository]
  end

  subgraph PrivateProject[Private application]
    PR[Authorized private source repository]
  end

  C --> PD
  C --> PR
  PD --> RG[Restricted private runner group]
  PR --> RG
  RG --> W[Ephemeral fleet workers]
  W --> TEST[Dockerized tests]
  W --> ENV[Protected staging or production environment]
```

A private application repository may use the restricted runner group directly. A public application repository does not. Its private delivery repository selects an approved public commit, runs the privileged work, and owns the deployment policy and secrets.

## What belongs where?

| Location | Contains |
| --- | --- |
| Public fleet repository | Schemas, generic controller and deployment code, validation, examples, standards, and reusable interfaces |
| Public configuration template | Fictional examples and the expected private-repository structure |
| Public application repository | Source code, public tests, public Dockerfiles, and unprivileged workflows |
| Private application repository | Source code and workflows authorized to use an appropriate private runner group |
| Private delivery repository for a public project | Approved source mappings, CI and deployment workflows, environment policy, promotion rules, and required secret names |
| Private organization configuration | Repository mappings, logical controllers and host groups, environment policy, capacity budgets, pinned engine revisions, image names, and required secret names |
| Secret manager, GitHub environment, or host-local protected file | Actual keys, tokens, passwords, and deployment credentials |

Each organization generates its own private installation configuration from the public [configuration template](../templates/config-repository/README.md). The resulting private repository is an implementation detail of that organization and is not required to be accessible to users of the public project.

## Optional delivery inventory check

The [example companion](../examples/delivery-policy.json) pairs with the
[fictional fleet](../templates/config-repository/fleet.json). From a reviewed
engine checkout, check the pair offline.

```bash
python3 -I scripts/validate_delivery_policy.py \
  --fleet templates/config-repository/fleet.json \
  --policy examples/delivery-policy.json
```

This optional profile accepts fleet schema 3 and companion schema 2 with
deployment boundary 1. The companion records intent only. Execution and
approval evidence stay unsupported. The checker uses the embedded fleet
validator in example mode so the fictional pair can run unchanged.

- Each fleet repository has one delivery project, one builder and one
  production role. Set `development_role` to `null` for production-only
  inventory. Other deployment targets fall outside this profile.
- The app image matches the fleet. Every release image is a tag-free path
  under the fleet registry namespace. The manifest declares a single build
  per source commit and promotion by image digest.
- CI, builders and the two deployment role kinds use separate groups and
  labels. Deployment roles stay disabled. Their secret names and approval
  settings match the corresponding fleet environments. Production requires
  approval and forbids automatic deployment.

Run the checker from an independently pinned tool checkout before executing
candidate code. Keep strict validation, transition checks and private policy
checks. Review every approved engine revision against the public engine's
main branch history separately. This command checks controller membership
in the declared list only. It cannot verify live permissions, plan support,
artifact provenance or approval.

The CLI rejects deploy-ref writers. A trusted private adapter can call
`validate(fleet, policy, trusted_writers=...)` with independently reviewed
role names mapped to complete disabled writer records. The check requires
an exact match, including nested JSON types. Never derive expected records
from candidate files. Keep workflow identities, plan-specific restrictions
and authorization decisions in private policy.

## Engine and template rollouts

The [standalone configuration template](https://github.com/RandomDevelopment/ci-fleet-config-template)
has its own reviewed changes and releases. Assess every engine feature for
template support and operator-guidance impact, including host features that
require adoption documentation without new schema fields. When affected, the
responsible contributor or agent automatically creates or reuses a matching
open template issue by engine merge or release, whichever happens first. Follow
the [search, issue-content, and PR checklist procedure](CONTRIBUTING.md#configuration-template-follow-up).
Link that issue in the engine PR and completion report, or explain why the
template needs no change. Failed tracking remains outstanding rollout work.

Template compatibility tests establish compatibility with their pinned reviewed
engine baseline. They do not prove that the template supports every feature on
the latest engine. Keep these milestones separate:

| Milestone | Required evidence |
| --- | --- |
| Engine feature available | Reviewed merged engine commit and applicable checks |
| Template support published | Implemented template follow-up, reviewed compatibility baseline, and immutable template release |
| Adopter engine promoted | Reviewed private configuration and applicable capability-staging/migration evidence |
| Host accepted | Separately authorized activation, health, recovery, and workload evidence for that host |

A follow-up issue records a gap; it proves none of the implementation or rollout
milestones. It grants no authority to merge a template PR, publish a release,
change private configuration, or activate a host. Keep credentials and private
infrastructure details out of public tracking.

## Public source with private CI and deployment

A public project can use fleet workers without granting the public repository access to them:

1. Pull requests run on GitHub-hosted runners or another unprivileged environment.
2. A maintainer, protected workflow, release tag, or trusted automation selects an approved commit.
3. The private delivery repository receives or records the exact public repository and full commit SHA.
4. It verifies that the repository, revision, branch or tag policy, and requested operation are allowed.
5. Its private workflow checks out that exact revision and runs the project's Dockerized tests on the fleet.
6. Deployment runs only through a protected private environment with the minimum required secrets and approvals.
7. Results and release metadata may be published back without exposing runner or deployment credentials.

The private delivery repository is the authorized GitHub Actions identity. Fleet hosts and worker images remain generic and do not contain the public project's name or credentials.

## Security requirements for public projects

- Never authorize the public source repository or its forks for a privileged self-hosted runner group.
- Never allow pull-request code to choose an arbitrary repository URL, Git ref, shell command, runner label, environment, or deployment target.
- Use a full immutable commit SHA and verify that it belongs to the approved public repository.
- Treat artifacts produced by an untrusted public workflow as untrusted; rebuild them privately or verify their provenance before signing or deployment.
- Keep the private delivery workflow, repository allowlist, promotion policy, and environment protections outside the public repository's control.
- Keep validation runners and deployment runners separated when deployment credentials or internal network access are involved.
- Give workflows and GitHub Apps only the permissions required for the selected operation.
- Ensure logs and published results cannot reveal private configuration or credentials.

## General rules

- Public repositories never receive direct access to privileged self-hosted runner groups.
- Reusable public workflow references are pinned to reviewed immutable commits.
- Public examples use fictional organizations, domains, repositories, hosts, and addresses.
- Private configuration may declare required secret names but never their values.
- GitHub App keys, tokens, project secrets, and deployment credentials stay outside Git history.
- Real private configuration is validated against the same public schema used by examples.
- Real machine addresses, VM IDs, storage/backup identifiers, credentials, and rendered runtime files remain outside both public and private Git history.
- A host remains generic; adding a repository changes policy and project configuration, not every worker image.

## Secret locations

Use one of these mechanisms according to the credential's scope:

- GitHub repository or environment secrets for job-specific credentials;
- root-owned host-local files for a small single-host controller;
- an external secret manager for a distributed or higher-assurance fleet.

See the [secrets model](SECRETS.md) and [security policy](../SECURITY.md) before configuring a live installation.
