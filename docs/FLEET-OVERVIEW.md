# Read-only fleet overview

The overview reads the latest reports from an independently hosted
[status receiver](STATUS-REPORTING.md#receiver). It compares them with a
reviewed list of expected controller IDs and their lifecycle states. Workers
continue to send signed status-report v1 over outbound HTTPS. The overview
can show retained reports after a worker goes offline.

## Read the overview

Each card shows the reviewed lifecycle state. A retained report shows its
generation time and age, reconciliation and drift, desired and applied
commits, process and timer states, runner counts, resource summaries, and
any controlled error. All report values describe what the controller
reported at generation time.

- A report reaches the grace period when its generation age is greater than
  or equal to the configured threshold. Active controllers then show
  **Missed report grace period**. A timestamp ahead of the overview clock
  shows a clock warning.
- An expected controller without a retained report remains visible. Either
  the controller has never reported or its last report aged out under the
  receiver's existing retention rules.
- Drained and disabled controllers retain their reviewed lifecycle state and
  show report age independently. They do not get a missed-report warning.
- Reports for unlisted controllers contribute only to an aggregate count.
  They cannot add an inventory entry or change its lifecycle state.
- If the receiver cannot return validated reports, the overview returns
  HTTP 503 with the reviewed inventory and unknown report status. Reload
  to retry. An overlapping read shows the inventory with a busy notice.
  A report's age cannot establish current endpoint health.

The page derives age from the signed generation timestamp. The read API
does not provide receipt age. The overview makes no worker connections and
has no endpoint links or proxy routes. It reads no worker-local logs, job
history, capacity samples, or configuration contents.

## Repository interface

Keep the inventory in a reviewed private location. It contains a positive
integer grace period in seconds and an exact map of reporter controller
IDs to `active`, `drained`, or `disabled`. Choose a grace period with
room for the five-minute reporting cadence and normal clock skew. For
example, this inventory uses 15 minutes.

```json
{
  "report_grace_seconds": 900,
  "controllers": {
    "example-ci-01": "active",
    "example-ci-02": "drained",
    "example-ci-03": "disabled"
  }
}
```

The overview reads inventory at startup. Restart it after an approved
inventory change. The file is limited to 64 KiB. Keep it protected against
writes by the service account or other unapproved users.

The [entry point](../scripts/fleet_overview.py) takes these arguments for a
separately authorized installation.

```bash
python3 scripts/fleet_overview.py \
  --inventory /etc/ci-fleet-overview/inventory.json \
  --gateway-token-file /etc/ci-fleet-overview/gateway.token \
  --receiver-token-file /etc/ci-fleet-overview/receiver.token \
  --port 8081 --receiver-port 8080
```

Run the overview as a separate unprivileged account on the dedicated
receiver host, with no untrusted local workloads or accounts. Its only
backend request is an authenticated `GET /v1/controllers` to the configured
loopback port. It follows no redirects, reads up to 8 MiB per response,
and allows one backend read at a time. It allows one second for the
loopback connect and three seconds total for the HTTP exchange. Polling the
overview is unnecessary.
The reader does not require the receiver's database or signing keys.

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

`python3 scripts/test_fleet_overview.py` exercises the overview with a
temporary loopback receiver and synthetic signed reports. The engine's
validation registry runs this suite alongside receiver tests and records
their elapsed times in the [local validation evidence](LOCAL-VALIDATION.md).

On separately authorized infrastructure, verify that unauthenticated and
unauthorized gateway requests cannot trigger a receiver read, and that an
offline worker crosses the grace period while the overview remains
available. Verify that an inventory entry without a report stays visible
and that drained and disabled entries preserve their lifecycle states.
Those checks require separate approval. Publishing this code does not
authorize deploying the overview, activating reporting under
[#66](https://github.com/RandomDevelopment/ci-fleet/issues/66), or changing
the fleet.
