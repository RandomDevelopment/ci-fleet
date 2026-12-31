# Contributing to ci-fleet

## Release model

Use [Semantic Versioning](https://semver.org/) and
[Conventional Commits](https://www.conventionalcommits.org/).
The PR title becomes the squash subject on `main`.
Before 1.0, consumers should expect incompatible changes. Never publish
a release to satisfy a version check. Preserve published history. Use a
conventional `revert` commit to correct it.

## Conventional Commits 1.0.0

Check the [validator](../scripts/validate_commits.py) and
[examples](../scripts/test_validate_commits.py) before publishing.

## Public API / compatibility contract

The versioned public API of ci-fleet consists of the following stable
interfaces. A breaking change to any entry increments the MAJOR version.

Review changes to the [fleet schema](../templates/config-repository/fleet.schema.json),
[plan schema](../examples/project/scripts/ci/plan.schema.json),
[status report](../schemas/status-report-v1.json),
[rollout evidence](../templates/config-repository/engine-rollout-evidence.json),
[installer CLI](../scripts/install-worker-controller.sh), [systemd commands](../host/systemd/ci-fleet-reconcile.service)
and [task matrix](../.github/actions/plan/plan.py) for compatibility.

## Project status

If a PR changes what operators can use or completes a milestone, update
the [roadmap](ROADMAP.md) in that PR. For a decision outside a PR, including
a reopened review, submit a roadmap update. Merge the update before closing
the tracking issue.

Link the evidence and say what it proves. For a private review, link a public
summary and keep the details in the adopting repository. For pending work,
link a tracking issue and state what closes it. Reviewers should check those
claims against the implementation and recorded results.

Use the README for supported uses and limits. Link to the roadmap for
progress instead of repeating milestones or phase labels.

## Configuration template follow-up

For each rollout, assess schema, desired state, initializer, validation,
capability evidence, examples and operator guidance in both the embedded
and [standalone templates](https://github.com/RandomDevelopment/ci-fleet-config-template).
A host feature can change setup without adding a field.

When either support or guidance is missing, search open and closed template
issues by feature, capability and source PR. Verify any claimed resolution.
Reuse a matching open issue or file one during PR preparation, before
merge or release. Preserve existing requirements. Include public source
links, the full reviewed PR head, pending status, affected files, acceptance
checks, capability staging, adoption order, rollback and documentation impact.
Use fictional examples. Separate manager staging from runtime activation.

After merge, add the full merged engine commit and retain the reviewed head.
Keep the issue open until the template work is complete. Report the issue
or why no change is needed, checks and outstanding tracking failures.
A template release, adopter promotion and host acceptance each need separate
evidence and authorization.

## Release gate

A version is released (tagged on `main`) only when:

- the tagged commit passes the complete [local suite](LOCAL-VALIDATION.md), and
  all established required hosted checks until their deliberate migration;
- the change set is reviewed and the SemVer bump matches the Conventional
  Commits classification;
- an operator has confirmed the live pilot evidence for any engine rollout
  evidence schema change.

Operators select the initial nonzero release without classifying legacy history.

Organization members publish releases after the checks and review above.
Tag-push validation detects violations after publication; it does not prevent
an authorized writer from creating a tag. Review workflow changes along with
other PR code. Ordinary CI remains read-only.

Do not tag a release to force a version number. This repository is pre-1.0.
Before the first stable release at `1.0.0` or above, confirm the roadmap
records reviewer acceptance of the [initial CI migrations](ROADMAP.md#initial-ci-migrations)
and both projects' completed [cutover checklists](COMPLIANCE-CHECKLIST.md).

## Validation

The [hosted job](../.github/workflows/build.yml) has a separate
[validation budget](DESIGN-DECISIONS.md#engine-integration-validation-budget)
for image builds and installer fixtures.

Run locally:

```bash
python3 scripts/test_validate_commits.py
python3 scripts/validate_commits.py --message - <<< 'feat: local example'
python3 scripts/validate_commits.py --version 0.1.0
```

For a focused controller run, use a private, disk-backed temporary directory.
The proxy rejects uploads on tmpfs and ramfs. When running as root, the disk
admission test creates its fixture in the checkout. Every directory in that
path must be root-owned and must deny group and other writes. The job history
tests check the temporary path in the same way, with one exception. They allow
a root-owned `/tmp` with the sticky bit set. That exception does not extend to
`/var/tmp` or to the checkout.

On a disposable worker with a protected, disk-backed home, run this from the
repository root with the controller Go toolchain. Keep the temporary path short
to stay within the Unix socket path limit.

```bash
(
  set -e
  scratch=$(mktemp -d "$HOME/go.XXXXXXXX")
  trap 'rm -rf -- "$scratch"' EXIT
  cd controller
  TMPDIR="$scratch" go test ./...
)
```

The complete validation command and evidence contract are documented in
[local validation](LOCAL-VALIDATION.md). Local execution needs no Actions event,
`gh`, hosted allowance or Actions API. The current required check remains active
while parity and rollback are pending. Issue #114 must reconcile auto-merge with
the selected evidence policy before a required check is removed. A locally
passing subset never permits a release or bypasses review.
