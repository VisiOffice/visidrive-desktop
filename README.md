# VisiDrive Desktop

Native Linux-first desktop sync client for VisiOffice Drive, written in **Odin** (with Dagda UI planned next).

## Layout

- `packages/httpclient` — HTTPS client over `vendor:curl` with header capture and streaming file upload/download.
- `packages/sqlite` — Minimal `foreign import` bindings to `libsqlite3`.
- `packages/engine` — Pure-Odin three-tree sync engine (`local`, `remote`, `agreed`) persisted in SQLite, with conflict copy generation, bulk-delete safety pause, atomic temp-file writes, stability checks, and a seeded deterministic simulation suite.
- `packages/api` — VisiDrive HTTP API client: loopback PKCE S256 device sign-in, token refresh, snapshot + change feed + long-poll wait, conditional writes, upload-by-hash, resumable multipart uploads, and presigned Range downloads.
- `apps/cli` — `visidrive` CLI and Linux background daemon (`inotify` + long-poll + periodic scan for `~/VisiDrive`).

## Prerequisites (Linux)

- `libsqlite3` (`sqlite`)
- `libcurl` (`curl`)

## Build & Test

```bash
bash scripts/setup-odin.sh
bash scripts/test.sh
```

## Usage

```bash
./build/visidrive login      # Sign in via system browser (loopback PKCE)
./build/visidrive sync       # Run one reconciliation pass on ~/VisiDrive
./build/visidrive status     # Show account, cursor, synced counts, and conflicts
./build/visidrive daemon     # Continuous two-way sync (inotify + long-poll + periodic scan)
./build/visidrive pause      # Pause syncing
./build/visidrive resume     # Resume syncing
./build/visidrive conflicts  # List conflict copies
./build/visidrive logout     # Unlink this device and clear saved token
```
