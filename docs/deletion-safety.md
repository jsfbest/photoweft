# Deletion and restoration safety

PhotoWeft synchronizes Apple Photos deletions into Immich trash, after explicit opt-in. It never writes deletions into Apple Photos or permanently deletes Immich assets.

## Evidence and scope

Mappings require checksums and verified Immich ownership/internal-library status. Names, dates and visual similarity never authorize mapping. Source deletion requires public PhotoKit persistent history, stable snapshots and explicit deletion evidence. Permissions, network failures, absent server assets and incomplete scans are not deletion evidence.

Live Photo roots must reference a verified mapped paired video; shared or retained references prevent deletion. Burst representatives and user-selected frames participate normally; unselected companions are classified separately. New unindexed sources prevent deletes that cannot yet exclude shared content, but do not block verified restoration of our own trash.

## Execution

The whole plan is checked before sequential item execution. Each item rechecks source, account, scope, checksum, internal-library status and references. Trash must be enabled with at least seven-day retention. The only delete request uses force:false.

Request intent is durably stored before a mutation, and remote state is read afterwards. A lost response remains uncertain; reconciliation reads state and never resends the write. Errors stop subsequent mutations and persist sanitized failure details. Read-only transient errors have at most three attempts with 1s/3s waits. No mutation is automatically retried.

## Quantity controls

Default rolling protection is a 10-minute window with strictly more than 1% of the healthy baseline. Daily protection defaults to 100 logical photos, 2% of baseline or 200 remote resources; it can be explicitly configured or disabled. Short-window and error protection remain active when daily protection is disabled. There is no fixed 25-photo batch or 50-resource window limit.

Large deletions freeze the whole plan. Approval binds plan ID, fingerprint, scope, settings and expiry. New photos cannot dilute the baseline, and restart/settings changes do not erase budgets. Manual approvals expire strictly. Unapproved automatic plans may safely replan after source changes or expiry, preserving confirmed operations and rechecking the complete remaining group and budgets. Uncertain requests cannot replan automatically.

## Pauses, upgrades and historical assets

Discarding a preview preserves safety pauses. Check and Resume Deletion rechecks before granting permission; restoring Photos access alone does not clear a pause. Restart disables deletion execution. Closing a window does not quit the menu-bar app.

Daily work queries relevant active candidates; confirmed historical trash is checked at low frequency and during explicit preview/resume. Inaccessible history may mean permanent cleanup or changed permissions: this ambiguity stops deletion. Only previously confirmed trash with matching audit records can be explicitly reviewed and archived locally. Archiving preserves mappings/history and does not clear the pause.

State fields are added compatibly, hashes are reused, and mapping/history records are retained after media disappears. There is no automatic 30-day mapping purge. State persistence failure locks execution; do not replace a corrupt existing state with an empty database.

See tests/DeletionSafetyTests and the isolated API harness. Tests are evidence for covered scenarios, not a guarantee of absolute data safety. Keep independent backups.
