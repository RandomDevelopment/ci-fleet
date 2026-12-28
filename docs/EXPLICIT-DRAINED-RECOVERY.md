# Explicit drained recovery

The normal reconcile timer still follows the configuration repository's default
branch. It does not automatically choose historical or recovery commits.
`--installed-ref` remains check-only. Neither option authorizes admission.

A supporting, independently reviewed manager can instead reconcile one immutable
configuration commit without moving the default branch:

```bash
sudo /opt/ci-fleet/manager/current/scripts/remote-reconcile.sh \
  --ref 1111111111111111111111111111111111111111
```

Replace the fictional SHA with the full lowercase 40-hex reviewed configuration
commit. This is a **mutating** operation, not a preview. Symbolic, abbreviated,
uppercase, malformed, missing and duplicate refs are rejected before credentials,
fetch or the installer lock. `--check-only`, `--installed-ref` and `--no-op` cannot
be combined with `--ref`.

## Allowed scope

Use this path only for the same drained controller, unchanged engine and
unchanged policy. You may add reviewed `managed_images` for that engine.
The installed metadata, Git baseline and any last-known-good record must
agree. Stop on conflicting evidence and arrange a separate recovery review.

## Validation, failure and recovery

The [recovery tests](../scripts/test_explicit_recovery.py) cover candidate
validation, installer receipts, readback, fresh health and recovery after
interrupted writes. Even the installed commit goes through full validation.

After any nonzero exit, keep admission on hold. Inspect the protected
reconciliation state and installer diagnostics. Verify the attempted and
restored revisions independently. A nonzero exit alone cannot establish
rollback. A storage failure may leave a nonterminal record. Ordinary
health still treats a recorded failure or rollback as critical.

Opening admission requires separate evidence and authorization. Recovery
does not approve an active pilot, image publication or a change of engine.

## Accept an already installed recovery baseline

A supporting reviewed reconciliation checkout can accept the current installed
configuration as last-known-good without another installer transaction:

```bash
sudo /path/to/reviewed-ci-fleet/scripts/remote-reconcile.sh --accept-installed
```

Use the exact independently reviewed, merged source that supports this command.
Older managers do not support it. The runtime and installed manager do not need
to be replaced for this verification. Keep the reviewed capacities, workload
protections and automation holds in place throughout acceptance.

The command holds the installer lock and fetches only the locked installation's
full configuration identity. It requires the existing approval policy, an exact
installed check and fresh state-aware full health before replacing LKG through
the normal checked metadata writer. Authored managed-image policy is required;
image-free or staged baselines need their separate protected-checkpoint recovery
procedure and are refused by this command. Healthy or warning is accepted for active
controllers; drained and disabled controllers require matching maintenance or
warning health. The prior record remains in place during verification. Save its
protected metadata and recovery-source evidence outside Git before acceptance.

Drift, a mismatched fetch, missing or inconsistent health, and metadata write or
readback failure stop acceptance. This command never repairs configuration or
applies the older LKG, including on failure. It cannot be combined with another
reconciliation mode. Normal same-commit reconciliation, `--check-only`,
`--installed-ref` and `--no-op` retain their existing behavior and do not accept an
installed LKG. Inspect the terminal reconciliation record after any failure and
keep automation held until the actual result is established.

This provides a separate route when an older LKG has an incompatible capacity or
resource policy. It does not authorize restoration of that older state, changes
to a checkpoint, an engine upgrade, workload retirement or storage cleanup.
Template guidance and private adopter verification must follow the accepted
supporting source before live use.

## Rollout boundary

This feature requires a new reviewed supporting engine/manager pin and complete
isolated Linux validation, independent review and authorized staging. It is not
a drop-in flag for older pinned managers, including the old `312` manager. This
feature is only for an already-installed drained controller; adding reviewed image
identities does **not** prove bootstrapability. An image-free baseline requires a
matching protected activation checkpoint for the existing installer recovery path.
Updating public source does not change
an installed manager, runtime, checkpoint or private configuration pin. Preserve
compatible checkpoint recovery and stage manager support before using the flag;
never patch pinned guest source or fabricate LKG/approval records. Engine merge,
template publication, private adoption and live-host acceptance are separate gates.

## Local regression boundary

`python3 -I -B scripts/test_explicit_recovery.py` uses temporary repositories and
command doubles for authentication, installer, host collection and policy. The
rollback-state regressions use the production reconciliation-state reader and
health evaluator against persisted fixture records, including independent
critical host-health and state-persistence failures. The suite needs Linux
Bash, Git, Python and flock, but no fleet credentials, Docker or live host. It
proves orchestration and fail-closed routing, not actual image builds, installer
transactions, systemd behavior or host acceptance. Complete exact-source/base
validation still follows [local validation](LOCAL-VALIDATION.md) on a disposable
execution machine; a focused green suite is not complete acceptance evidence.
