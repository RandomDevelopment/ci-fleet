# Agent instructions

Keep the fleet portable across Docker hosts. Follow the migration gates in [design decisions](docs/DESIGN-DECISIONS.md). Managed ordinary CI requires reviewed schema-v3 desired state. Production requires separate approval.

## Route the task

- [ ] Start with read-only verification. Inspect the checkout, pinned revisions and existing reports or job metadata you are authorized to read. Record what you verified and what evidence is missing, without exposing credentials or private infrastructure details.
- [ ] Stop before a write, credential access or use, or a live infrastructure action unless the task authorizes that specific action and target and the guide's prerequisites are met. This includes dispatching a job or running a host check that starts a service. Report the missing approval or prerequisite and the next safe step.

Collect the evidence required by the relevant guide.

- [First job](docs/QUICKSTART.md) or [first staging deploy](docs/STAGING-QUICKSTART.md)
- [Installed baseline](https://github.com/RandomDevelopment/ci-fleet-config-template/blob/main/docs/UPDATING.md#start-from-your-baseline) and [controller rollback](docs/DESIRED-STATE.md#check-upgrade-roll-back-and-remove)
- [Troubleshooting](docs/TROUBLESHOOTING.md) and [glossary](docs/GLOSSARY.md)

## Sources of truth

- `docs/PROJECT-STANDARD.md`: mandatory rules for participating projects.
- `docs/MIGRATING-EXISTING-CI.md`: required staged migration process.
- `docs/COMPLIANCE-CHECKLIST.md`: cutover gate.
- `docs/ARCHITECTURE.md`: fleet and trust boundaries.
- `docs/SECRETS.md`: credential boundaries.
- `docs/ADDING-A-HOST.md`: repeatable host and location enrollment.
- `docs/ADDING-A-PROJECT.md`: project authorization without host changes.

Agents modifying this repository or adapting a project MUST apply these documents. Do not create a project-specific exception silently. Record any necessary exception as an explicit design decision with risks and removal criteria.

## Required boundaries

- Keep original project code compatible with the Unlicense.
- Do not copy GPL-licensed implementation code into this repository.
- Preserve required notices for third-party code or substantial examples.
- Never commit credentials, registration tokens, private keys, real environment files, internal host inventories, host addresses, service addresses, or unredacted infrastructure reports. The sole address exception is reviewed Docker `default_address_pools[].base` CIDRs and optional `default_bridge_cidr` gateway/interface CIDRs in private Git-authored fleet policy because they are required capacity policy. This exception does not allow credentials, SSH details, secrets, VM, storage, or backup identifiers, unrelated infrastructure addresses, or rendered runtime configuration.
- Use examples and placeholders for organization-specific configuration.
- Store long-lived GitHub credentials only in a controller or external secret manager.
- Do not expose long-lived controller credentials to job runner containers.
- Prefer ephemeral, one-job runners.
- Treat every group of runners sharing one Docker daemon as one security boundary.
- Keep normal CI, release, deployment, repository-writing, and internal-network workloads separable.
- Make cleanup concurrency-aware and scoped to a workflow run, task, and shard.
- Do not use unrestricted global Docker pruning as per-job cleanup.
- Pin production dependencies and container images to reviewed versions or digests.
- Do not install project language runtimes in the generic runner image.
- Do not put repository names, project allowlists, or project-specific logic in runner images or host configuration.
- Keep project workflows independent of host, site, instance, and scale-set names; route through shared capability labels.
- Treat schema-v3 controller desired state as authoritative for routing, capacity, lifecycle, and engine revision; host-local files contain only rendered state and credentials.
- Do not allow projects to select privileged runner groups through untrusted inputs.

## Migration and verification

Keep changes small and reversible. Existing project CI must continue operating until the new fleet path has passed parallel validation, completed the compliance checklist, and has an explicit tested rollback or documented reinstall procedure appropriate to the host's failure boundary.

For runnable changes, verify formatting, static checks, builds, secrets and configuration. In isolation, demonstrate read-only jobs without controller secrets and scoped cleanup on success, failure, cancellation and timeout. Measure shard durations and compare both CI paths during migration.

## Local validation and evidence

- Use `scripts/local_validate.py` for complete exact-source/base validation.
  Follow `docs/LOCAL-VALIDATION.md` for tools, isolation, profiles and logs.
- A quick run or `scripts/validate.sh` alone is incomplete full-suite evidence.
  Missing tools and unexpected skips must fail. Privileged fixtures belong on
  disposable isolated execution machines, never active fleet hosts.
- Trusted local acceptance uses policy-v2 signed evidence from an independent
  authority and a pinned validator. Keep signing keys off execution machines.
- Preserve current required checks until coverage, recovery and a deliberate
  policy migration pass. Optional hosted convenience never creates a host gate.

Record useful timings in existing reports when practical. Include revision, workload, outcome and retries without sensitive data. Document where records live. Missing timings alone do not block work.

## GitHub reviews, assignments, and notifications

- Never request PR reviews from anyone other than Nick or a bot. Do not request reviews from other humans or teams.
- Never assign any GitHub user to anything, including PRs and issues. This includes Nick and bot accounts.
- Do not pester anyone or create unnecessary notifications through mentions, review requests, repeated comments, or other GitHub actions.

## Documentation and template

Assess documentation impact on issues, commits and PRs and whenever scope changes. Compare the implementation with the guides. Update affected docs alongside code, preserve historical records, check examples and links, and report gaps in review. State impact in PR descriptions and completion summaries, including why no update was needed.

For each rollout, follow the [template procedure](docs/CONTRIBUTING.md#configuration-template-follow-up), including guidance-only changes. Automatically find or file the matching issue when affected. Link it in the PR and completion report or explain why none is needed. Report failed tracking. A tracking issue grants no release, merge, promotion or host authority.

Keep temporary material outside the worktree.

## Testing and review

Adapted from [T3 Code's testing guidance](https://github.com/pingdotgg/t3code/blob/main/docs/internals/testing.md), using this repository's language and test tools.

Reproduce bugs with a failing test first. Extend the nearest case that catches the regression. Test behavior at trust boundaries and avoid duplicate coverage or assertions on copy and styling. Capture visual fixes before and after. Use browsers only for browser behavior.

Use fresh fixtures and release them in reverse order even on failure. Synchronize on completion events and use controlled clocks where practical. Preserve deadlines and cleanup. Never hide failures with sleeps, retries or timeout overrides. Give skips and quarantines an adjacent tracking issue and reason.
