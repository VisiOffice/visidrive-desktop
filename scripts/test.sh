#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

mkdir -p build

echo "==> Testing packages/sqlite"
./scripts/odin.sh test packages/sqlite -collection:visidrive=packages

echo "==> Testing packages/engine (including deterministic simulation)"
./scripts/odin.sh test packages/engine -collection:visidrive=packages

echo "==> Testing packages/api"
./scripts/odin.sh test packages/api -collection:visidrive=packages

echo "==> Building visidrive CLI & daemon"
./scripts/odin.sh build apps/cli -collection:visidrive=packages -out:build/visidrive

echo "==> All tests and builds passed"
