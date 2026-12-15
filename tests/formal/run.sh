#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
FORMAL_WORK="$(mktemp -d "${TMPDIR:-/tmp}/immibridge-formal.XXXXXX")"
trap 'rm -rf "$FORMAL_WORK"' EXIT
swiftc -O -parse-as-library -D IMMIBRIDGE_FORMAL -o "$FORMAL_WORK/check" \
  "$ROOT/tests/formal/main.swift" "$ROOT"/ImmiBridge/ImmiBridge/Core/*.swift
"$FORMAL_WORK/check"
