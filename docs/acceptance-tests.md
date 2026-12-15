# Validation

The initial public source matches the locally validated engine. Automated checks passed: 288 unit tests, 14 upload-pipeline checks, 16 synthetic Mirror checks, 48 GUI/CLI model checks, 12 formal-boundary checks and 30 readonly-boundary checks. Disposable Immich v2.5.6/v3.0.3/v3.1.0 each passed 39 real trash/restore checks, plus upload routing/dedup tests.

Run the commands in README.md to reproduce. Counts are a baseline, not permission to skip testing changes. Fixtures use fake sources, intercepted requests or script-created loopback Docker services; no production credentials are needed. GUI model checks do not mount a real window or exercise macOS TCC.

Covered scenarios include error pauses, bulk freeze/approval, ambiguous requests, permissions, scope/account changes, persistence failures, continuous source changes, Live Photo pairing, burst classification, shared references, restore conflicts, restart, old-state loading and incremental matching. Recent regression tests also cover cancellation retaining pauses, restore with unrelated unindexed media, historical-query scheduling, automatic expiry, HTTP details and GUI refresh preserving the audit deadline.

Developer ID distribution/notarization, all macOS/iCloud combinations, and exhaustive real-device power/permission scenarios are not certified. Use an independent test Photos library/user for manual testing; never manufacture destructive production tests.
