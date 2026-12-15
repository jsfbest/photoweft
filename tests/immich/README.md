# Immich v2 / v3 compatibility tests

ImmiBridge talks to both Immich v2 and v3. The two APIs differ in ways that mostly
fail *loudly* — except one, which fails silently and destructively. This suite exists
to keep that from regressing.

```bash
./run.sh                    # default matrix: v2.5.6, v3.0.3, v3.1.0
./run.sh v3.2.0             # a newly released version
./run.sh v2.5.6 v3.2.0      # any set
```

Needs `docker`, `python3`, `swiftc`. Each version gets a throwaway stack on its own
port, and all three harnesses are compiled against the **current** `Core/*.swift` — so
these test the shipping code, not a re-implementation of it.

## What the v3 API changed

| | v2 | v3 |
|---|---|---|
| `POST /assets/exist` | exists | **removed** |
| `deviceId` / `deviceAssetId` search filters | supported | **removed** |
| upload `duration` | seconds, fractional ok | **integer milliseconds** |
| archive | `isArchived: Bool` | `visibility: "archive" \| "timeline"` |

## The one that matters

v3's search DTO is a Zod object declared **without** `.strict()`. Zod's default is to
*strip* unknown keys, not reject them. So sending `deviceAssetId` to v3 does not
error — it returns `200` with the results of an **unfiltered** search, and `items[0]`
is an arbitrary asset from the library.

Callers use that id to delete an asset (mirror mode) or to write Photos metadata onto
it. Trusting it on v3 means silently clobbering an unrelated photo. There is no
exception to catch, which is why the client detects the server's major version up
front instead of probing and handling failure. Unknown version is treated as v3: the
v2-only endpoints are the dangerous ones, so "unsure" must never unlock them.

## Layout

- `compose.yml` — one parameterized stack (`IMMICH_TAG`, `IMMICH_PORT`). ML disabled;
  nothing here exercises it and it pulls gigabytes.
- `run.sh` — builds the upload, pipeline and deletion harnesses, runs the matrix, asserts the wire log.
- `client_harness/` — drives the real `ImmichClient`: version probe, v2 gates, upload
  field construction, visibility round-trip, metadata targeting.
- `pipeline_harness/` — drives the real `ImmichUploadPipeline` **twice** over the same
  files with `checksumPrecheck` disabled. On v3 there is no `/assets/exist`, so the
  checksum path is the only duplicate gate left; if it breaks, every run re-uploads the
  whole library and re-downloads it from iCloud. `shim.swift` is concatenated onto a
  copy of `PhotoBackupCore.swift` at build time because `ImmichUploadPipeline` is
  file-private — checking in a copy of that file would rot on the first edit.
- `proxy.py` — recording HTTP proxy. Immich does not request-log by default, so sitting
  in the request path is the only trustworthy way to prove *which endpoints were
  actually called*. `run.sh` asserts v3 issues zero calls to the removed endpoints and
  that v2 still uses them.

## Adding a new Immich version

`./run.sh v3.2.0`. If it passes, add the tag to the default matrix in `run.sh`.

## Forward deletion acceptance (disposable instances only)

The matrix now also compiles `deletion_harness/main.swift` against the current Core
sources and runs it through `fault_proxy.py`. It creates random synthetic JPEGs and
an encoded MOV, uploads only to each newly created throwaway project, and exercises
real soft deletion and restoration. It never reads PhotoKit or existing user media.

The fault proxy binds loopback in the isolated 32400–32499 range. Every delete/restore
must name exactly one ID from this harness's own upload allowlist; force deletion is
rejected. No endpoint empties trash. Only each test project's private volumes are
removed during cleanup. Existing containers and port 2283 are outside this suite.
Images must already be cached (`--pull never`); no production connection or automatic
container upgrade is involved.

The acceptance cases cover matching without adoption, Dry Run, ID/checksum preserving
restore, shared source references, manual restore conflicts, source changes, permission
failure, error before forwarding, response loss after a successful server write, actual
URLSession timeout after a successful write, restart journalling, read-only reconciliation,
rolling mass-deletion protection, linked still/MOV restoration, account changes, disabled
trash and retention below seven days. The Live Photo fixture uses the real upload API's
explicit pairing field; it does not replace acceptance of Apple's exported Live Photos.

To retain sanitized request traces (no credentials, response bodies or real media):

```bash
IMMIBRIDGE_TEST_ARTIFACTS="$PWD/artifacts" ./run.sh
```

Unit tests also kill a separate test process with SIGKILL at the backend write boundary,
then load the actual persisted state and verify that an unconfirmed intent cannot resume.
Run these with `swift test --filter ProcessCrashTests` from the repository root.

A test-only secondary user is created under `/api/admin/users` using the disposable
admin login. This setup uses the versioned server's administrative API, independent of
any production user's credentials. Native local signing/IPC and PhotoKit/iCloud acceptance
are separate from the Docker matrix.
