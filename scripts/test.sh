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

echo "==> Testing packages/cloudfiles"
./scripts/odin.sh test packages/cloudfiles -collection:visidrive=packages

echo "==> Testing packages/runtime"
./scripts/odin.sh test packages/runtime -collection:visidrive=packages

echo "==> Testing packages/fpbridge"
./scripts/odin.sh test packages/fpbridge -collection:visidrive=packages

echo "==> Testing apps/desktop view model"
./scripts/odin.sh test apps/desktop -collection:visidrive=packages -collection:dagda=.tools/dagda-v0.22.0

echo "==> Building visidrive CLI & daemon"
./scripts/odin.sh build apps/cli -collection:visidrive=packages -out:build/visidrive

echo "==> Building visidrive-desktop GUI & tray app"
./scripts/odin.sh build apps/desktop -collection:visidrive=packages -collection:dagda=.tools/dagda-v0.22.0 -out:build/visidrive-desktop

echo "==> Headless Dagda smoke test (signed-out + demo signed-in)"
SDL_VIDEODRIVER=dummy ./build/visidrive-desktop --no-daemon --theme dark --tree /tmp/visidrive-smoke-out.json >/dev/null
SDL_VIDEODRIVER=dummy ./build/visidrive-desktop --demo --tab activity --theme dark --tree /tmp/visidrive-smoke-demo.json >/dev/null
rm -f /tmp/visidrive-smoke-out.json /tmp/visidrive-smoke-demo.json

echo "==> Testing Omarchy bar plugin model & status probe"
python3 -m py_compile packaging/omarchy/rdo.visidrive/status.py
if command -v node >/dev/null 2>&1; then
  node packaging/omarchy/rdo.visidrive/model_test.mjs
fi

echo "==> All tests, builds, and headless smoke checks passed"
