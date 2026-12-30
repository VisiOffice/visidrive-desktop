#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-$(git describe --tags --always --dirty)}"
ARCH="$(uname -m)"
PKG_NAME="visidrive-linux-${ARCH}"
DIST_DIR="dist"
STAGE_DIR="${DIST_DIR}/${PKG_NAME}"
TARBALL="${DIST_DIR}/${PKG_NAME}.tar.gz"

echo "==> Running full test suite before packaging (${VERSION})"
bash scripts/test.sh

echo "==> Building optimized Linux release binaries (${ARCH})"
mkdir -p build
./scripts/odin.sh build apps/cli -collection:visidrive=packages -o:speed -out:build/visidrive
./scripts/odin.sh build apps/desktop -collection:visidrive=packages -collection:dagda=.tools/dagda-v0.22.0 -define:DAGDA_DRIVER=false -o:speed -out:build/visidrive-desktop

echo "==> Staging release archive at ${STAGE_DIR}"
rm -rf "${STAGE_DIR}" "${TARBALL}"
mkdir -p "${STAGE_DIR}/bin" "${STAGE_DIR}/packaging/linux" "${STAGE_DIR}/packaging/omarchy/rdo.visidrive/i18n"

install -m 0755 build/visidrive "${STAGE_DIR}/bin/visidrive"
install -m 0755 build/visidrive-desktop "${STAGE_DIR}/bin/visidrive-desktop"
install -m 0755 packaging/linux/install-release.sh "${STAGE_DIR}/install.sh"
printf '%s\n' "${VERSION}" > "${STAGE_DIR}/VERSION"

install -m 0644 packaging/linux/visidrive.desktop "${STAGE_DIR}/packaging/linux/visidrive.desktop"
install -m 0644 packaging/linux/visidrive-open.desktop "${STAGE_DIR}/packaging/linux/visidrive-open.desktop"
install -m 0644 packaging/linux/visidrive-mime.xml "${STAGE_DIR}/packaging/linux/visidrive-mime.xml"
install -m 0644 packaging/linux/visidrive.png "${STAGE_DIR}/packaging/linux/visidrive.png"
install -m 0644 packaging/linux/visidrive-daemon.service "${STAGE_DIR}/packaging/linux/visidrive-daemon.service"
install -m 0644 packaging/linux/visidrive-desktop.service "${STAGE_DIR}/packaging/linux/visidrive-desktop.service"

install -m 0644 packaging/omarchy/rdo.visidrive/manifest.json "${STAGE_DIR}/packaging/omarchy/rdo.visidrive/manifest.json"
install -m 0644 packaging/omarchy/rdo.visidrive/Panel.qml "${STAGE_DIR}/packaging/omarchy/rdo.visidrive/Panel.qml"
install -m 0644 packaging/omarchy/rdo.visidrive/Service.qml "${STAGE_DIR}/packaging/omarchy/rdo.visidrive/Service.qml"
install -m 0644 packaging/omarchy/rdo.visidrive/VisiDriveIcon.qml "${STAGE_DIR}/packaging/omarchy/rdo.visidrive/VisiDriveIcon.qml"
install -m 0644 packaging/omarchy/rdo.visidrive/Model.js "${STAGE_DIR}/packaging/omarchy/rdo.visidrive/Model.js"
install -m 0755 packaging/omarchy/rdo.visidrive/status.py "${STAGE_DIR}/packaging/omarchy/rdo.visidrive/status.py"
install -m 0644 packaging/omarchy/rdo.visidrive/i18n/en.json "${STAGE_DIR}/packaging/omarchy/rdo.visidrive/i18n/en.json"

tar -C "${DIST_DIR}" -czf "${TARBALL}" "${PKG_NAME}"
(cd "${DIST_DIR}" && sha256sum "${PKG_NAME}.tar.gz" > SHA256SUMS.txt)

echo "==> Built release artifacts:"
ls -lh "${TARBALL}" "${DIST_DIR}/SHA256SUMS.txt"
cat "${DIST_DIR}/SHA256SUMS.txt"
