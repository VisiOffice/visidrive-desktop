#!/usr/bin/env python3
"""Fast status & recent-files probe for the VisiDrive Omarchy bar plugin."""

import heapq
import json
import os
import shutil
import sqlite3
import sys
import urllib.error
import urllib.request
from pathlib import Path


def config_dir() -> Path:
  xdg = os.environ.get("XDG_CONFIG_HOME", "").strip()
  base = Path(xdg) if xdg else (Path.home() / ".config")
  return base / "visidrive"


def data_dir() -> Path:
  xdg = os.environ.get("XDG_DATA_HOME", "").strip()
  base = Path(xdg) if xdg else (Path.home() / ".local" / "share")
  return base / "visidrive"


def read_credentials() -> dict:
  path = config_dir() / "credentials.json"
  if not path.exists():
    return {}
  try:
    data = json.loads(path.read_text(encoding="utf-8"))
    return data if isinstance(data, dict) else {}
  except (OSError, json.JSONDecodeError):
    return {}


def find_binary(name: str) -> str:
  found = shutil.which(name)
  if found:
    return found
  local = Path.home() / ".local" / "bin" / name
  return str(local) if local.exists() and os.access(local, os.X_OK) else ""


def daemon_running() -> bool:
  proc_root = Path("/proc")
  try:
    for entry in proc_root.iterdir():
      if not entry.name.isdigit():
        continue
      try:
        raw = (entry / "cmdline").read_bytes()
      except OSError:
        continue
      if not raw:
        continue
      parts = [p.decode("utf-8", "ignore") for p in raw.split(b"\x00") if p]
      if not parts:
        continue
      exe = os.path.basename(parts[0])
      if exe == "visidrive-desktop":
        return True
      if exe == "visidrive" and len(parts) > 1 and parts[1] == "daemon":
        return True
  except OSError:
    return False
  return False


def read_state_db() -> tuple[bool, str, int, int]:
  db_path = data_dir() / "state.db"
  if not db_path.exists():
    return False, "", 0, 0
  paused = False
  bulk_reason = ""
  tracked = 0
  conflicts = 0
  try:
    uri = f"file:{db_path}?mode=ro"
    conn = sqlite3.connect(uri, uri=True, timeout=0.5)
    try:
      cur = conn.cursor()
      for key, val in cur.execute("SELECT key, value FROM sync_meta WHERE key IN ('paused', 'bulk_delete_paused')"):
        if key == "paused":
          paused = str(val) in ("1", "true", "yes")
        elif key == "bulk_delete_paused":
          bulk_reason = str(val or "")
      row = cur.execute("SELECT COUNT(*) FROM agreed_tree").fetchone()
      if row:
        tracked = int(row[0] or 0)
      crow = cur.execute("SELECT COUNT(*) FROM conflicts").fetchone()
      if crow:
        conflicts = int(crow[0] or 0)
    finally:
      conn.close()
  except sqlite3.Error:
    pass
  return paused, bulk_reason, tracked, conflicts


def fetch_remote_quota(api_origin: str, token: str) -> tuple[int, int, bool]:
  if not api_origin.startswith("https://") or not token:
    return 0, 0, False
  url = api_origin.rstrip("/") + "/api/status"
  req = urllib.request.Request(
    url,
    headers={
      "Authorization": f"Bearer {token}",
      "Accept": "application/json",
      "User-Agent": "VisiDrive-Omarchy-Plugin/1.0",
    },
  )
  try:
    with urllib.request.urlopen(req, timeout=2.5) as resp:
      if resp.status != 200:
        return 0, 0, False
      raw = resp.read(65536)
      data = json.loads(raw.decode("utf-8", "ignore"))
      if not isinstance(data, dict):
        return 0, 0, False
      used = int(data.get("used", 0) or 0)
      quota = int(data.get("quota", 0) or 0)
      return max(0, used), max(0, quota), quota > 0
  except (OSError, urllib.error.URLError, ValueError, json.JSONDecodeError):
    return 0, 0, False


def scan_sync_dir(path_str: str, limit: int) -> tuple[int, list[dict]]:
  if not path_str or not os.path.isdir(path_str):
    return 0, []
  total = 0
  counter = 0
  recent = []
  try:
    for root, dirs, files in os.walk(path_str):
      dirs[:] = [
        d for d in dirs
        if not d.startswith(".visidrive") and not os.path.islink(os.path.join(root, d))
      ]
      for name in files:
        if name.startswith(".visidrive.") or name.endswith(".visidrive.part"):
          continue
        full = os.path.join(root, name)
        if os.path.islink(full):
          continue
        try:
          st = os.stat(full)
        except OSError:
          continue
        total += st.st_size
        rel = os.path.relpath(full, path_str)
        folder = os.path.dirname(rel)
        row = {
          "name": name,
          "path": full,
          "folder": "/" if folder in ("", ".") else folder,
          "modifiedTs": int(st.st_mtime),
          "sizeBytes": int(st.st_size),
        }
        counter += 1
        entry = (row["modifiedTs"], counter, row)
        if len(recent) < limit:
          heapq.heappush(recent, entry)
        else:
          heapq.heappushpop(recent, entry)
  except OSError:
    return 0, []
  return total, [entry[2] for entry in sorted(recent, reverse=True)]


def main() -> None:
  limit = 25
  if len(sys.argv) > 1 and sys.argv[1].isdigit():
    limit = max(1, min(30, int(sys.argv[1])))
  status_only = "--status-only" in sys.argv

  cli_bin = find_binary("visidrive")
  desktop_bin = find_binary("visidrive-desktop")
  installed = bool(cli_bin or desktop_bin)

  creds = read_credentials()
  token = str(creds.get("token", "") or "")
  authenticated = bool(token)
  device_name = str(creds.get("device_name", "") or "")
  api_origin = str(creds.get("api_origin", "") or "https://api.visioffice.app")
  sync_dir = str(creds.get("sync_dir", "") or (Path.home() / "VisiDrive"))

  running = daemon_running()
  paused, bulk_reason, tracked, conflicts = read_state_db()

  used_bytes = 0
  quota_bytes = 0
  quota_known = False
  files: list[dict] = []

  if authenticated and not status_only:
    local_bytes, files = scan_sync_dir(sync_dir, limit)
    remote_used, remote_quota, has_quota = fetch_remote_quota(api_origin, token)
    if has_quota:
      used_bytes = remote_used
      quota_bytes = remote_quota
      quota_known = True
    else:
      used_bytes = local_bytes

  usage_percent = (used_bytes / quota_bytes * 100.0) if (quota_known and quota_bytes > 0) else 0.0

  if not installed:
    status_text = "Not installed"
  elif not authenticated:
    status_text = "Not signed in"
  elif bulk_reason:
    status_text = "Bulk delete paused"
  elif paused:
    status_text = "Paused"
  elif not running:
    status_text = "Stopped"
  else:
    status_text = "Up to date"

  print(json.dumps({
    "ok": True,
    "statusOnly": status_only,
    "installed": installed,
    "running": running,
    "authenticated": authenticated,
    "paused": paused,
    "syncing": False,
    "bulkDeletePaused": bulk_reason,
    "statusText": status_text,
    "deviceName": device_name,
    "syncDir": sync_dir,
    "trackedCount": tracked,
    "conflictCount": conflicts,
    "usedBytes": used_bytes,
    "quotaBytes": quota_bytes,
    "usagePercent": usage_percent,
    "quotaKnown": quota_known,
    "files": files,
  }))


if __name__ == "__main__":
  main()
