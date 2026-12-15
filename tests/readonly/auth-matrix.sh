#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
AUTH_BIN="$1"
[[ "$AUTH_BIN" = /* ]] || AUTH_BIN="$PWD/$AUTH_BIN"
cd "$ROOT/tests/immich"
AUTH_WORK="$(mktemp -d)"
AUTH_SLUG=""; AUTH_TAG=""; AUTH_PORT=""
cleanup() {
    if [ -n "$AUTH_SLUG" ]; then
        IMMICH_TAG="$AUTH_TAG" IMMICH_PORT="$AUTH_PORT" docker compose -f compose.yml -p "$AUTH_SLUG" down -v >/dev/null 2>&1 || true
    fi
    rm -rf "$AUTH_WORK"
}
trap cleanup EXIT
index=0
for AUTH_TAG in v2.5.6 v3.0.3 v3.1.0; do
    AUTH_PORT=$((32480 + index));index=$((index + 1))
    AUTH_SLUG="immich-auth-test-$$-$RANDOM-$index"
    IMMICH_TAG="$AUTH_TAG" IMMICH_PORT="$AUTH_PORT" docker compose -f compose.yml -p "$AUTH_SLUG" up -d --pull never >/dev/null 2>&1
    ready=0
    for _ in $(seq 1 90); do
        if [ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$AUTH_PORT/api/server/ping" 2>/dev/null)" = "200" ]; then ready=1;break;fi
        sleep 2
    done
    [ "$ready" = 1 ] || { echo 'Fixture startup failed';exit 1; }
    python3 getkey.py "http://127.0.0.1:$AUTH_PORT" >/dev/null
    echo "=== Authentication $AUTH_TAG ==="
    "$AUTH_BIN" --auth-fixture "http://127.0.0.1:$AUTH_PORT"
    IMMICH_TAG="$AUTH_TAG" IMMICH_PORT="$AUTH_PORT" docker compose -f compose.yml -p "$AUTH_SLUG" down -v >/dev/null 2>&1
    AUTH_SLUG=""
done
echo 'ALL AUTHENTICATION VERSIONS PASSED'
