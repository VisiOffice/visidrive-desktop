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
MIME_DIR="${HOME}/.local/share/mime/packages"
UNIT_DIR="${HOME}/.config/systemd/user"

mkdir -p "${BIN_DIR}" "${APP_DIR}" "${ICON_DIR}" "${MIME_DIR}" "${UNIT_DIR}"

install -m 0755 build/visidrive "${BIN_DIR}/visidrive"
install -m 0755 build/visidrive-desktop "${BIN_DIR}/visidrive-desktop"
install -m 0644 packaging/linux/visidrive.png "${ICON_DIR}/visidrive.png"

# Remove legacy dotted desktop filename if present from earlier installs.
rm -f "${APP_DIR}/app.visioffice.visidrive.desktop"

# Write launcher entry with absolute Exec/TryExec so graphical launchers find it
# regardless of whether ~/.local/bin is in the session's initial PATH.
sed \
  -e "s|^Exec=.*|Exec=${BIN_DIR}/visidrive-desktop\nTryExec=${BIN_DIR}/visidrive-desktop|" \
  packaging/linux/visidrive.desktop > "${APP_DIR}/visidrive.desktop"
chmod 0755 "${APP_DIR}/visidrive.desktop"

sed \
  -e "s|^Exec=.*|Exec=${BIN_DIR}/visidrive open %f\nTryExec=${BIN_DIR}/visidrive|" \
  packaging/linux/visidrive-open.desktop > "${APP_DIR}/visidrive-open.desktop"
chmod 0644 "${APP_DIR}/visidrive-open.desktop"
install -m 0644 packaging/linux/visidrive-mime.xml "${MIME_DIR}/visidrive.xml"

install -m 0644 packaging/linux/visidrive-daemon.service "${UNIT_DIR}/visidrive-daemon.service"
install -m 0644 packaging/linux/visidrive-desktop.service "${UNIT_DIR}/visidrive-desktop.service"

if [[ -d "${HOME}/.config/omarchy" ]]; then
  PLUGIN_DIR="${HOME}/.config/omarchy/plugins/rdo.visidrive"
  mkdir -p "${PLUGIN_DIR}/i18n"
  install -m 0644 packaging/omarchy/rdo.visidrive/manifest.json "${PLUGIN_DIR}/manifest.json"
  install -m 0644 packaging/omarchy/rdo.visidrive/Panel.qml "${PLUGIN_DIR}/Panel.qml"
  install -m 0644 packaging/omarchy/rdo.visidrive/Service.qml "${PLUGIN_DIR}/Service.qml"
  install -m 0644 packaging/omarchy/rdo.visidrive/VisiDriveIcon.qml "${PLUGIN_DIR}/VisiDriveIcon.qml"
  install -m 0644 packaging/omarchy/rdo.visidrive/Model.js "${PLUGIN_DIR}/Model.js"
  install -m 0755 packaging/omarchy/rdo.visidrive/status.py "${PLUGIN_DIR}/status.py"
  install -m 0644 packaging/omarchy/rdo.visidrive/i18n/en.json "${PLUGIN_DIR}/i18n/en.json"
  if command -v omarchy-shell >/dev/null 2>&1; then
    omarchy-shell -q shell rescanPlugins || true
  fi
  if command -v omarchy >/dev/null 2>&1; then
    omarchy bar put rdo.visidrive --after omarchy.dropbox >/dev/null 2>&1 || omarchy bar put rdo.visidrive --section right >/dev/null 2>&1 || true
  fi
fi

if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache "${HOME}/.local/share/icons/hicolor" >/dev/null 2>&1 || true
fi
if command -v update-mime-database >/dev/null 2>&1; then
  update-mime-database "${HOME}/.local/share/mime" >/dev/null 2>&1 || true
fi
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database "${APP_DIR}" || true
fi
if command -v xdg-mime >/dev/null 2>&1; then
  xdg-mime default visidrive-open.desktop application/x-visioffice-sheet application/x-visioffice-document >/dev/null 2>&1 || true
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
