#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"

BIN_DIR="${HOME}/.local/bin"
APP_DIR="${HOME}/.local/share/applications"
ICON_DIR="${HOME}/.local/share/icons/hicolor/256x256/apps"
MIME_DIR="${HOME}/.local/share/mime/packages"
UNIT_DIR="${HOME}/.config/systemd/user"

mkdir -p "${BIN_DIR}" "${APP_DIR}" "${ICON_DIR}" "${MIME_DIR}" "${UNIT_DIR}"

install -m 0755 "${ROOT_DIR}/bin/visidrive" "${BIN_DIR}/visidrive"
install -m 0755 "${ROOT_DIR}/bin/visidrive-desktop" "${BIN_DIR}/visidrive-desktop"
install -m 0644 "${ROOT_DIR}/packaging/linux/visidrive.png" "${ICON_DIR}/visidrive.png"

# Remove legacy dotted desktop filename if present from earlier installs.
rm -f "${APP_DIR}/app.visioffice.visidrive.desktop"

# Write launcher entry with absolute Exec/TryExec so graphical launchers find it
# regardless of whether ~/.local/bin is in the session's initial PATH.
sed \
  -e "s|^Exec=.*|Exec=${BIN_DIR}/visidrive-desktop\nTryExec=${BIN_DIR}/visidrive-desktop|" \
  "${ROOT_DIR}/packaging/linux/visidrive.desktop" > "${APP_DIR}/visidrive.desktop"
chmod 0755 "${APP_DIR}/visidrive.desktop"

sed \
  -e "s|^Exec=.*|Exec=${BIN_DIR}/visidrive open %f\nTryExec=${BIN_DIR}/visidrive|" \
  "${ROOT_DIR}/packaging/linux/visidrive-open.desktop" > "${APP_DIR}/visidrive-open.desktop"
chmod 0644 "${APP_DIR}/visidrive-open.desktop"
install -m 0644 "${ROOT_DIR}/packaging/linux/visidrive-mime.xml" "${MIME_DIR}/visidrive.xml"

install -m 0644 "${ROOT_DIR}/packaging/linux/visidrive-daemon.service" "${UNIT_DIR}/visidrive-daemon.service"
install -m 0644 "${ROOT_DIR}/packaging/linux/visidrive-desktop.service" "${UNIT_DIR}/visidrive-desktop.service"

if [[ -d "${HOME}/.config/omarchy" ]]; then
  PLUGIN_DIR="${HOME}/.config/omarchy/plugins/rdo.visidrive"
  mkdir -p "${PLUGIN_DIR}/i18n"
  install -m 0644 "${ROOT_DIR}/packaging/omarchy/rdo.visidrive/manifest.json" "${PLUGIN_DIR}/manifest.json"
  install -m 0644 "${ROOT_DIR}/packaging/omarchy/rdo.visidrive/Panel.qml" "${PLUGIN_DIR}/Panel.qml"
  install -m 0644 "${ROOT_DIR}/packaging/omarchy/rdo.visidrive/Service.qml" "${PLUGIN_DIR}/Service.qml"
  install -m 0644 "${ROOT_DIR}/packaging/omarchy/rdo.visidrive/VisiDriveIcon.qml" "${PLUGIN_DIR}/VisiDriveIcon.qml"
  install -m 0644 "${ROOT_DIR}/packaging/omarchy/rdo.visidrive/Model.js" "${PLUGIN_DIR}/Model.js"
  install -m 0755 "${ROOT_DIR}/packaging/omarchy/rdo.visidrive/status.py" "${PLUGIN_DIR}/status.py"
  install -m 0644 "${ROOT_DIR}/packaging/omarchy/rdo.visidrive/i18n/en.json" "${PLUGIN_DIR}/i18n/en.json"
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

if command -v ldd >/dev/null 2>&1; then
  missing="$(ldd "${BIN_DIR}/visidrive-desktop" 2>/dev/null | grep 'not found' || true)"
  if [[ -n "${missing}" ]]; then
    echo ""
    echo "Warning: some shared libraries required by visidrive-desktop are missing:"
    echo "${missing}"
    echo "On Arch / Omarchy, install them with:"
    echo "  sudo pacman -S --needed sdl3 curl sqlite freetype2"
  fi
fi

VERSION="unknown"
if [[ -f "${ROOT_DIR}/VERSION" ]]; then
  VERSION="$(cat "${ROOT_DIR}/VERSION")"
fi

cat <<EOF

Installed VisiDrive (${VERSION}) to ${BIN_DIR}/:
  - visidrive          (CLI + headless sync daemon)
  - visidrive-desktop  (Dagda desktop window + system tray)

Next steps:
  1. Sign in and sync:
       ${BIN_DIR}/visidrive login
       ${BIN_DIR}/visidrive sync
  2. Enable automatic background startup:
       systemctl --user enable --now visidrive-desktop.service
     (Or launch "VisiDrive" from your app launcher / Omarchy bar plugin.)
EOF
