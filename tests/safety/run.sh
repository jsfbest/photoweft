#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
ROOT="$PWD"
TEST_WORK=$(mktemp -d "${TMPDIR:-/tmp}/immibridge-safety.XXXXXX")
trap 'rm -rf "$TEST_WORK"' EXIT
swift test
mkdir -p "$TEST_WORK/core"
cp ImmiBridge/ImmiBridge/Core/*.swift "$TEST_WORK/core/"
cat tests/immich/pipeline_harness/shim.swift tests/safety/pipeline-shim.swift >> "$TEST_WORK/core/PhotoBackupCore.swift"
swiftc -O -o "$TEST_WORK/pipeline" tests/safety/main.swift "$TEST_WORK/core"/*.swift
"$TEST_WORK/pipeline" "$TEST_WORK"
swiftc -O -parse-as-library -o "$TEST_WORK/mirror" tests/mirror/Checks.swift "$TEST_WORK/core"/*.swift
"$TEST_WORK/mirror" "$TEST_WORK"
swiftc -O -parse-as-library -o "$TEST_WORK/gui-controls" tests/gui-controls/Support.swift tests/gui-controls/Controls.swift ImmiBridge/ImmiBridge/UI/ForwardSyncView.swift ImmiBridge/ImmiBridge/UI/ForwardControlDispatcher.swift ImmiBridge/ImmiBridge/UI/PhotoBackupViewModel.swift ImmiBridge/ImmiBridge/UI/LocalNetworkPermission.swift ImmiBridge/ImmiBridge/UI/NotificationManager.swift ImmiBridge/ImmiBridge/UI/PowerManager.swift "$ROOT"/ImmiBridge/ImmiBridge/Core/*.swift
CLI_BIN="$(swift build --show-bin-path)/immibridge"
"$TEST_WORK/gui-controls" "$TEST_WORK" "$CLI_BIN"
