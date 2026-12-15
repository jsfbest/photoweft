#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
READONLY_WORK="$(mktemp -d "${TMPDIR:-/tmp}/immibridge-readonly.XXXXXX")"
trap 'rm -rf "$READONLY_WORK"' EXIT
swiftc -O -parse-as-library -D IMMIBRIDGE_READ_ONLY -o "$READONLY_WORK/check" "$ROOT/tests/readonly/main.swift" "$ROOT"/ImmiBridge/ImmiBridge/Core/*.swift
"$READONLY_WORK/check"
