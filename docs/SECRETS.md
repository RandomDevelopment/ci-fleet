# Secrets Model

## Rule

Do not commit plaintext secrets to this repository or to a separate private Git repository. Git history is not a secret manager.

The committed history scanner and configuration validator reject files with a
`.keystore` extension, regardless of letter case or file contents. Keep keystores
outside Git.

## Secret classes

### Controller credentials

Long-lived credentials, such as a GitHub App private key, belong only in the fleet controller or an external secret manager.

The controller should use that credential to generate short-lived just-in-time runner configuration. Job runner containers must not receive the long-lived key.

Remote reconciliation keeps the installation token in a mode-`0600` file
inside its private temporary directory. Git runs a fetch-only credential
helper through `/bin/sh` so temporary files can stay non-executable. It
answers only HTTPS requests for the installed GitHub repository. This applies
to normal checks, drained recovery and rollback. Fetches disable credential
stores, redirects and tracing. The approval verifier reads the token on
standard input. The script removes the directory on exit.

### Workflow secrets

Project test or integration secrets belong in GitHub repository or environment secrets owned by the calling project. Reusable workflows should accept only explicitly declared secrets.

Normal validation should use no secret when possible. Deployment credentials must not be available to the normal shared validation pool.

### Deployment credentials

Dedicated deployer adapters receive the scoped application credential through the [contained adapter contract](DEPLOYER-HOST.md#application-adapter-contract). The Docker broker drops adapter-supplied registry authentication headers. It supports anonymous artifact pulls; private artifacts require separately authorized operator provisioning into the dedicated daemon. Keep registry provisioning credentials separate from the application credential.

### Host-local identity and secrets

A single-host prototype may use root-owned files outside the repository checkout, for example:

```text
/etc/ci-fleet/secrets/github-app.pem
/etc/ci-fleet/host.env
/etc/ci-fleet/ci-fleet.env
```

`host.env` contains the App client ID, installation ID, private-key path, runner TTL, and optional APT cache settings. `ci-fleet.env` is rendered from reviewed desired state plus those approved host fields. Neither contains the PEM or application secrets, but both remain root-owned mode `0600` because they describe the controller identity and private installation. A configured cache endpoint is intentionally visible to trusted jobs through their APT configuration. Keep it out of Git and public evidence. See [optional APT cache boundaries](APT-CACHE.md).

Credential provisioning files should be owned by root and readable only through their intended service's approved delivery mechanism. GitHub App private keys are mounted only into the controller. The installer never accepts a private key, token, or Git credential in a command-line argument.

For a distributed fleet, use a secret manager or encrypted configuration system with independently revocable host identities.

### Endpoint observer access

The [worker observer](WORKER-VIEWS.md#enable-and-check-the-observer) checks the separate backend read bearer described in the [endpoint observation design](ENDPOINT-UI-DESIGN.md#access-on-port-80). Provision the credential and gateway before enabling the listener through reviewed desired state.

Provision 32 random bytes as 43 unpadded base64url ASCII characters without a trailing newline, in root-owned mode-`0600` files outside Git. The privileged installer reads the protected access references in `/etc/ci-fleet/observer/access.json`. Systemd `LoadCredential` supplies the observer's copy through its isolated credential directory; the observer does not read the private `/etc/ci-fleet` tree. Provision the gateway copy independently through its approved secret mechanism.

The gateway strips browser-supplied authentication headers and injects the backend bearer. Every observer request requires it, including loopback requests. Keep it separate from controller, reporting, deployment and receiver credentials. Browsers and ordinary jobs receive no copy; credentials, authorization headers and query strings never enter logs.

Rotation revokes the old observer value before activating the new gateway copy. A temporary observation outage is acceptable. Committed disablement, uninstall or unsupported downgrade removes observer-owned metadata but retains operator-owned access policy and provisioning files for explicit disposition. Removing the service does not by itself revoke the bearer. Retire or revoke both provisioning copies through the authorized credential process before retiring their operator policy.

The [controller service](../deploy/compose.yaml) and
[secret isolation test](../scripts/test_validation_images.py) define the
Compose secret mount.

## Public examples

Use fictional identities and safe defaults. Review addresses, endpoints and
inventory details before publishing. The [scanner](../scripts/scan_committed_secrets.py)
can detect common key formats and secret-bearing paths, but cannot tell
whether a plausible example belongs to a real installation.
