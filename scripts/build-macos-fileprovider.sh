#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-0.3.0}"
OUT_APPEX="${2:-build/VisiDriveFileProvider.appex}"
BUILD_VER="${VERSION%%-*}"

mkdir -p build

echo "==> Building Odin File Provider C-ABI static library (libvisidrive_fp.a)"
./scripts/odin.sh build packages/fpbridge \
  -build-mode:static \
  -no-entry-point \
  -collection:visidrive=packages \
  -o:speed \
  -out:build/libvisidrive_fp.a

rm -rf "$OUT_APPEX"
mkdir -p "$OUT_APPEX/Contents/MacOS"

echo "==> Compiling Swift NSFileProviderReplicatedExtension (arm64-apple-macos13.0)"
swiftc \
  -module-name VisiDriveFileProvider \
  -target arm64-apple-macos13.0 \
  -O \
  -import-objc-header packages/fpbridge/include/visidrive_fp.h \
  packaging/macos/FileProvider/Bridge.swift \
  packaging/macos/FileProvider/VisiDriveItem.swift \
  packaging/macos/FileProvider/VisiDriveEnumerator.swift \
  packaging/macos/FileProvider/VisiDriveExtension.swift \
  packaging/macos/FileProvider/main.swift \
  build/libvisidrive_fp.a \
  -lsqlite3 -lcurl -lz \
  -framework AppKit \
  -framework FileProvider \
  -framework Foundation \
  -framework UniformTypeIdentifiers \
  -framework Security \
  -framework CoreServices \
  -framework SystemConfiguration \
  -o "$OUT_APPEX/Contents/MacOS/VisiDriveFileProvider"

sed \
  -e "s/@VERSION@/${VERSION}/g" \
  -e "s/@BUILD_VERSION@/${BUILD_VER}/g" \
  packaging/macos/FileProvider/Info.plist.in > "$OUT_APPEX/Contents/Info.plist"

echo "==> Verifying VisiDriveFileProvider.appex binary and linked libraries"
file "$OUT_APPEX/Contents/MacOS/VisiDriveFileProvider"
otool -L "$OUT_APPEX/Contents/MacOS/VisiDriveFileProvider"

# Ensure the app extension links ONLY Apple system frameworks/libraries (no Homebrew dylibs).
if otool -L "$OUT_APPEX/Contents/MacOS/VisiDriveFileProvider" | tail -n +2 | grep -Ev '^[[:space:]]+(/System/|/usr/lib/)'; then
  echo "ERROR: VisiDriveFileProvider links non-system dynamic libraries!" >&2
  exit 1
fi

echo "==> Built $OUT_APPEX successfully"
