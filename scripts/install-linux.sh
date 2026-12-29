#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

echo "==> Building release binaries"
mkdir -p build
./scripts/odin.sh build apps/cli -collection:visidrive=packages -o:speed -out:build/visidrive
./scripts/odin.sh build apps/desktop -collection:visidrive=packages -collection:dagda=.tools/dagda-v0.22.0 -define:DAGDA_DRIVER=false -o:speed -out:build/visidrive-desktop

BIN_DIR="${HOME}/.local/bin"
APP_DIR="${HOME}/.local/share/applications"
ICON_DIR="${HOME}/.local/share/icons/hicolor/256x256/apps"
UNIT_DIR="${HOME}/.config/systemd/user"

mkdir -p "${BIN_DIR}" "${APP_DIR}" "${ICON_DIR}" "${UNIT_DIR}"

install -m 0755 build/visidrive "${BIN_DIR}/visidrive"
install -m 0755 build/visidrive-desktop "${BIN_DIR}/visidrive-desktop"
install -m 0644 packaging/linux/visidrive.png "${ICON_DIR}/visidrive.png"
install -m 0644 packaging/linux/visidrive.desktop "${APP_DIR}/app.visioffice.visidrive.desktop"
install -m 0644 packaging/linux/visidrive-daemon.service "${UNIT_DIR}/visidrive-daemon.service"
install -m 0644 packaging/linux/visidrive-desktop.service "${UNIT_DIR}/visidrive-desktop.service"

if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database "${APP_DIR}" || true
fi
if command -v systemctl >/dev/null 2>&1; then
  systemctl --user daemon-reload || true
fi

cat <<'EOF'

Installed VisiDrive to ~/.local/bin/:
  - visidrive          (CLI + headless sync daemon)
  - visidrive-desktop  (Dagda desktop window + system tray)

Next steps:
  1. Launch "VisiDrive" from your app launcher (or run `visidrive-desktop`).
  2. Or enable automatic background startup with systemd:
       systemctl --user enable --now visidrive-desktop.service
     (For headless servers without a desktop session, use `visidrive-daemon.service`.)
EOF
