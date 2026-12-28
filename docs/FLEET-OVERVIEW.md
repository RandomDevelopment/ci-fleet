# Read-only fleet overview

The overview reads the latest reports from an independently hosted
[status receiver](STATUS-REPORTING.md#receiver). It compares them with a
reviewed list of expected controller IDs and their lifecycle states. Workers
continue to send signed status-report v1 over outbound HTTPS. The overview
can show retained reports after a worker goes offline.

## Read the overview

Read report age against the signed generation time. Receipt age and
current health are unavailable. Compare the expected lifecycle with the
inventory. A missing report may have expired. Check clock skew before
responding to an alert. On HTTP 503, verify receiver access and retry.
See the [outage cases](../scripts/test_fleet_overview.py).

## Repository interface

Use a reviewed private [inventory](../examples/overview-inventory.json).
Allow for the five-minute reporting cadence and normal clock skew when
choosing the grace period. Protect it from service-account writes and
restart the overview after an approved change.

The [entry point](../scripts/fleet_overview.py) takes these arguments for a
separately authorized installation.

```bash
python3 scripts/fleet_overview.py \
  --inventory /etc/ci-fleet-overview/inventory.json \
  --gateway-token-file /etc/ci-fleet-overview/gateway.token \
  --receiver-token-file /etc/ci-fleet-overview/receiver.token \
  --port 8081 --receiver-port 8080
```

Run this as a separate unprivileged account on the dedicated receiver
host. Keep untrusted workloads off that host. Grant access to the
loopback read API only.

An approved HTTPS gateway must authenticate and authorize operators before
proxying `GET` or `HEAD` at `/` to the overview's loopback listener. Use a
dedicated origin for the overview. Strip client-supplied authorization and
identity headers before setting `Authorization: Bearer <gateway token>`
on the upstream request. Keep the loopback listeners private, preserve the
overview's no-store header and 503 response body, and exclude both tokens
from gateway logs and error pages. The overview checks this gateway token
before reading the receiver. The gateway never needs the receiver token.

Use distinct random tokens of 32 to 128 visible ASCII bytes. Provision both
overview token files as service-owned mode `0600` in a protected directory
through the approved credential process. The receiver token is a protected
copy of the receiver's existing read token. Both tokens remain server-side.
Rotate the receiver token and its protected overview copy together and
restart each service to reload its token.

## Verification and authorization

On separately authorized infrastructure, verify that unauthenticated and
unauthorized gateway requests cannot trigger a receiver read, and that an
offline worker crosses the grace period while the overview remains
available. Verify that an inventory entry without a report stays visible
and that drained and disabled entries preserve their lifecycle states.
Those checks require separate approval. Publishing this code does not
authorize deploying the overview, activating reporting under
[#66](https://github.com/RandomDevelopment/ci-fleet/issues/66), or changing
the fleet.
