# Fleet changes

Check the target and authority first. Get explicit approval for writes,
credential use, job dispatch and live operations on that target. Production
needs separate approval. Keep private infrastructure and credentials out of Git.
Use only disposable, isolated machines for privileged validation.

Keep existing CI until parallel results, rollback and cutover are reviewed.
Record exceptions, risks and removal criteria. Preserve notices and the
Unlicense. Do not copy GPL implementation code.

Report documentation impact and follow the [template procedure](docs/CONTRIBUTING.md#configuration-template-follow-up)
for rollouts. Never assign GitHub users. Request reviews only from Nick or
bots and avoid unnecessary notifications.

Apply the [project standard](docs/PROJECT-STANDARD.md), [migration steps](docs/MIGRATING-EXISTING-CI.md)
and [cutover checklist](docs/COMPLIANCE-CHECKLIST.md) to project changes.
Check [architecture](docs/ARCHITECTURE.md) and [secrets](docs/SECRETS.md)
before changing trust boundaries. See [host enrollment](docs/ADDING-A-HOST.md),
[project enrollment](docs/ADDING-A-PROJECT.md) and the [live pilot](docs/LIVE-PILOT.md).
