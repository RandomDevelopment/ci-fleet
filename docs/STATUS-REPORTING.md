# Authenticated controller status reporting

The status channel extends the local health collector with a redacted, versioned report for routine remote observation. The [fleet overview](FLEET-OVERVIEW.md) reads the receiver. Status reporting does not expose a controller listener or permit host actions.

Use the [report schema](../schemas/status-report-v1.json) and
[receiver tests](../scripts/test_status_receiver.py) to review changes.
A missing network aggregate means usage is unknown. Keep addresses,
job metadata and raw diagnostics local.

## Authentication

Follow the [provisioning procedure](STATUS-RECEIVER-DEPLOYMENT.md#one-time-secret-provisioning-boundary).
Preserve the exact signing key bytes, including whitespace. Before upgrading,
replace symlinks and verify service ownership and mode `0600` for the auth
file and read tokens. Rotate a key on the receiver first, restart it,
then replace the controller copy within one reporting interval.

## Receiver

Adapt the [receiver auth file](../examples/status-auth.json) to your
controller IDs. Keep key and token values in separate files.

Start the stdlib receiver on loopback behind an HTTPS reverse proxy:

```bash
python3 scripts/status_receiver.py \
  --auth-config /etc/ci-fleet-status/auth.json \
  --database /var/lib/ci-fleet-status/status.db \
  --bind 127.0.0.1 \
  --port 8080
```

Read endpoints require `Authorization: Bearer <read token>`:

- `GET /v1/controllers` returns the latest report for each controller;
- `GET /v1/controllers/<controller-id>` returns latest plus bounded history.

Controller-side configuration in `/etc/ci-fleet/monitoring.env` is:

```text
CI_FLEET_HEALTH_STATUS_URL=https://status.example.invalid/v1/status
CI_FLEET_HEALTH_STATUS_KEY_FILE=/etc/ci-fleet/secrets/status-reporting.key
```

The URL must be HTTPS with the exact `/v1/status` path and no embedded credentials, query, or fragment.
Schema-v3 desired state may require reporting with only the fixed host-local
configuration reference `/etc/ci-fleet/monitoring.env`; endpoint and key values
remain outside Git. A required but missing or unsafe host-local configuration is
reported as a redacted delivery warning and does not interrupt runner lifecycle.

## Threat model

Use [authenticated HTTPS](STATUS-RECEIVER-DEPLOYMENT.md#https-and-activation).
Review [submission and retention checks](../scripts/test_status_receiver.py)
before changing the report or exposing a new route.

A job with Docker access can read its controller key. Reports cannot prove
the health of a compromised host. Receiver compromise exposes every key
and retained report. Revisit the trust model before treating the receiver
as independent evidence.

For dedicated-host packaging, one-time secret boundaries, activation,
verification, upgrade, and rollback, see
[Status receiver deployment](STATUS-RECEIVER-DEPLOYMENT.md).

The [worker job history](ENDPOINT-SNAPSHOTS.md#worker-job-history) stays in the
protected local observer store. Status-report v1 and anonymous capacity
samples exclude job metadata.
