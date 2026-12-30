# VisiDrive Desktop

Native desktop sync client for [VisiOffice Drive](https://drive.visioffice.app), written in **Odin** with **Dagda v0.22.0** (SDL3 native UI + system tray + Omarchy live theme support).

## Architecture

- `packages/sqlite/` — SQLite3 C FFI wrapper (WAL mode, prepared statements).
- `packages/httpclient/` — `libcurl` HTTP client with streaming uploads/downloads, Range support, and `ETag` capture.
- `packages/engine/` — Pure three-tree sync engine (`agreed_tree`, `remote_tree`, local disk scan), atomic `.visidrive.part.*` downloads, inode-based rename detection, conflict copy preservation, bulk-delete circuit breaker, and a 25-seed deterministic simulation test suite.
- `packages/api/` — VisiOffice Drive REST client: PKCE S256 loopback browser sign-in, cursor change feed (`/api/changes`, `/api/sync/snapshot`, `/api/sync/wait`), optimistic concurrency (`If-Match`), deduplicated upload-by-hash, and R2 multipart uploads with per-part SHA-256 checksums.
- `packages/runtime/` — Shared XDG config/credentials (`0600`), recursive Linux `inotify` watcher, and embeddable observable `Sync_Daemon` used by both the CLI and the GUI.
- `apps/cli/` (`build/visidrive`) — Full CLI + headless background daemon (`login`, `logout`, `status`, `sync`, `daemon`, `pause`, `resume`, `conflicts`, `refresh-token`).
- `apps/desktop/` (`build/visidrive-desktop`) — Native Dagda desktop window + system tray app:
  - System tray icon with alert badge, live status tooltip, close-to-tray, `--minimized` start-hidden, and single-instance focus handoff.
  - Browser PKCE sign-in flow, Sync now, Pause/Resume, Open `~/VisiDrive`, Cloud Storage quota meter, bulk-delete approval banner, recent Activity feed, Conflicts inspector (click to reveal file), and Settings (close-to-tray, start minimized, launch at login, token refresh, sign out).
  - Follows system / Omarchy appearance live.
- `packaging/linux/` — `systemd --user` service units (`visidrive-desktop.service`, `visidrive-daemon.service`), XDG `.desktop` launcher entry, and 256×256 icon.

## Toolchain Setup

Toolchain versions are pinned in [`visidrive.lock`](visidrive.lock).

```bash
./scripts/setup-odin.sh
./scripts/setup-dagda.sh
```

## Build & Test

```bash
bash scripts/test.sh
```

This runs all unit tests (`sqlite`, `engine` + 25-seed deterministic simulation, `api`, `runtime`, `desktop`), builds both `build/visidrive` and `build/visidrive-desktop`, and runs headless Dagda smoke checks under `SDL_VIDEODRIVER=dummy`.

## Install on Linux / Omarchy

### From GitHub Release (prebuilt, no toolchain required)

```bash
tmpdir=$(mktemp -d)
gh release download --repo VisiOffice/visidrive-desktop -p 'visidrive-linux-x86_64.tar.gz' -D "$tmpdir"
tar -xzf "$tmpdir/visidrive-linux-x86_64.tar.gz" -C "$tmpdir"
"$tmpdir/visidrive-linux-x86_64/install.sh"
rm -rf "$tmpdir"
```

### From source

```bash
./scripts/install-linux.sh
```

This builds optimized release binaries (`-o:speed`), installs them into `~/.local/bin/`, registers the desktop launcher (`~/.local/share/applications/visidrive.desktop`) and icon, and installs both user systemd units:

- Desktop tray + sync daemon (graphical session):
  ```bash
  systemctl --user enable --now visidrive-desktop.service
  ```
- Headless sync daemon (CLI / server):
  ```bash
  systemctl --user enable --now visidrive-daemon.service
  ```

## CLI Quickstart

```bash
./build/visidrive login          # opens browser PKCE sign-in
./build/visidrive status         # shows device, quota, cursor, tracked count
./build/visidrive sync           # runs one full two-way sync pass
./build/visidrive daemon         # continuous inotify + /api/sync/wait sync
./build/visidrive open <path>    # open a .sheet/.vwrite or synced file in the browser
./build/visidrive link -c <path> # print & copy the Drive link for a synced file
./build/visidrive share <path>   # open Drive's Share dialog for a file or folder
```

## Desktop Flags

```bash
./build/visidrive-desktop                  # open window + system tray
./build/visidrive-desktop --minimized      # start hidden in system tray
./build/visidrive-desktop --demo           # preview signed-in UI without credentials
./build/visidrive-desktop --theme dark     # force dark or light scheme
```
