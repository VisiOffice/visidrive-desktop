package engine

import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "core:time"

// Ignored filename rules per Drive Desktop Sync Spec:
// .DS_Store, Thumbs.db, desktop.ini, Office ~$ lock files, *.tmp, and our own
// atomic write temp files (.visidrive-tmp-*).
is_ignored_name :: proc(name: string) -> bool {
	if len(name) == 0 || name == "." || name == ".." {
		return true
	}
	if name == ".DS_Store" ||
	   strings.equal_fold(name, "Thumbs.db") ||
	   strings.equal_fold(name, "desktop.ini") {
		return true
	}
	if strings.has_prefix(name, "~$") {
		return true
	}
	if strings.has_prefix(name, ".visidrive-tmp-") {
		return true
	}
	if strings.has_suffix(strings.to_lower(name, context.temp_allocator), ".tmp") {
		return true
	}
	return false
}

is_ignored_path :: proc(rel_path: string) -> bool {
	trimmed := strings.trim(rel_path, "/")
	if len(trimmed) == 0 {
		return true
	}
	for seg in strings.split_iterator(&trimmed, "/") {
		if is_ignored_name(seg) {
			return true
		}
	}
	return false
}

// is_remote_linked_app reports whether a remote node is backed by a cloud app
// (Grid, Write, Deck) rather than an S3 file object.
is_remote_linked_app :: proc(app: string) -> bool {
	return app == "grid" || app == "write" || app == "deck"
}

// is_read_only_remote reports whether a remote file must stay read-only on disk
// (VisiSign locked files, or shared items where the recipient is not an editor).
is_read_only_remote :: proc(r: Remote_Entry) -> bool {
	return r.locked || (r.shared && r.role != "editor")
}

is_under_shared_root :: proc(rel_path: string) -> bool {
	return rel_path == SHARED_FOLDER_NAME || strings.has_prefix(rel_path, SHARED_FOLDER_NAME + "/")
}

// rescued_local_copy_path builds a safe path outside "Shared with me" so an
// unsynced local edit on a revoked or read-only shared file is never lost.
rescued_local_copy_path :: proc(
	rel_path: string,
	device_name: string,
	date_str: string,
	attempt: int = 0,
	allocator := context.allocator,
) -> string {
	trimmed := strings.trim_prefix(rel_path, SHARED_FOLDER_NAME + "/")
	cpath := conflict_copy_name(trimmed, device_name, date_str, attempt, context.temp_allocator)
	return path_join(RECOVERED_FOLDER_NAME, cpath, allocator)
}

// Workbooks (.sheet), documents (.vwrite), and decks (.visideck) live in their
// apps and appear as read-only shortcuts on disk.
is_linked_app_file :: proc(name: string, app: string) -> bool {
	if is_remote_linked_app(app) {
		return true
	}
	lower := strings.to_lower(name, context.temp_allocator)
	return strings.has_suffix(lower, ".sheet") ||
		strings.has_suffix(lower, ".vwrite") ||
		strings.has_suffix(lower, ".visideck")
}

// shortcut_file_contents returns the small JSON payload stored in read-only
// shortcut files (.sheet, .vwrite, .visideck) on disk.
shortcut_file_contents :: proc(drive_origin, node_id, app: string, allocator := context.allocator) -> string {
	origin := strings.trim_right(strings.trim_space(drive_origin), "/")
	if len(origin) == 0 {
		origin = "https://drive.visioffice.app"
	}
	Shortcut :: struct {
		url:     string `json:"url"`,
		node_id: string `json:"node_id"`,
		app:     string `json:"app"`,
	}
	payload := Shortcut{
		url     = fmt.tprintf("%s/?item=%s", origin, node_id),
		node_id = node_id,
		app     = app,
	}
	encoded, merr := json.marshal(payload, allocator = context.temp_allocator)
	if merr != nil {
		return fmt.aprintf("{{\"url\":\"%s/?item=%s\",\"node_id\":\"%s\",\"app\":\"%s\"}}\n", origin, node_id, node_id, app, allocator = allocator)
	}
	return fmt.aprintf("%s\n", string(encoded), allocator = allocator)
}

// normalize_rel_path strips leading/trailing slashes and normalizes separators.
normalize_rel_path :: proc(p: string, allocator := context.allocator) -> string {
	slashed, _ := strings.replace_all(p, "\\", "/", context.temp_allocator)
	s := strings.trim(slashed, "/")
	return strings.clone(s, allocator)
}

path_parent :: proc(rel_path: string) -> string {
	idx := strings.last_index_byte(rel_path, '/')
	if idx < 0 {
		return ""
	}
	return rel_path[:idx]
}

path_base :: proc(rel_path: string) -> string {
	idx := strings.last_index_byte(rel_path, '/')
	if idx < 0 {
		return rel_path
	}
	return rel_path[idx + 1:]
}

path_join :: proc(parent, name: string, allocator := context.allocator) -> string {
	if len(parent) == 0 {
		return strings.clone(name, allocator)
	}
	return fmt.aprintf("%s/%s", parent, name, allocator = allocator)
}

path_depth :: proc(rel_path: string) -> int {
	if len(rel_path) == 0 {
		return 0
	}
	return strings.count(rel_path, "/") + 1
}

// conflict_copy_name formats:
//   dir/Name (<Device> conflicted copy YYYY-MM-DD).ext
// Matches Drive Desktop Sync Spec:
//   `Name (Robert's MacBook conflicted copy 2026-12-19).ext`
conflict_copy_name :: proc(
	rel_path: string,
	device_name: string,
	date_str: string,
	attempt: int = 0,
	allocator := context.allocator,
) -> string {
	dev := strings.trim_space(device_name)
	if len(dev) == 0 {
		dev = "This device"
	}
	date := strings.trim_space(date_str)
	if len(date) == 0 {
		date = today_iso_date(context.temp_allocator)
	}
	parent := path_parent(rel_path)
	base := path_base(rel_path)

	stem := base
	ext := ""
	dot := strings.last_index_byte(base, '.')
	if dot > 0 {
		stem = base[:dot]
		ext = base[dot:]
	}

	tag: string
	if attempt <= 0 {
		tag = fmt.tprintf("%s (%s conflicted copy %s)%s", stem, dev, date, ext)
	} else {
		tag = fmt.tprintf("%s (%s conflicted copy %s %d)%s", stem, dev, date, attempt + 1, ext)
	}
	return path_join(parent, tag, allocator)
}

today_iso_date :: proc(allocator := context.allocator) -> string {
	now := time.now()
	y, m, d := time.date(now)
	return fmt.aprintf("%04d-%02d-%02d", y, int(m), d, allocator = allocator)
}

// Cross-platform filename check per spec: warns on names Windows/macOS cannot
// represent without silently renaming in Drive.
has_cross_platform_warning :: proc(rel_path: string) -> (warning: string, has_warning: bool) {
	if len(rel_path) > 260 {
		return "Path exceeds Windows 260-character limit", true
	}
	rem := rel_path
	for seg in strings.split_iterator(&rem, "/") {
		if len(seg) == 0 {
			continue
		}
		if strings.has_suffix(seg, ".") || strings.has_suffix(seg, " ") {
			return "Name ends with a trailing dot or space", true
		}
		for ch in seg {
			switch ch {
			case '<', '>', ':', '"', '\\', '|', '?', '*':
				return "Name contains characters forbidden on Windows", true
			}
		}
		upper := strings.to_upper(seg, context.temp_allocator)
		stem := upper
		if dot := strings.index_byte(upper, '.'); dot >= 0 {
			stem = upper[:dot]
		}
		switch stem {
		case "CON", "PRN", "AUX", "NUL",
		     "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
		     "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9":
			return "Name is reserved on Windows", true
		}
	}
	return "", false
}

// sha256_bytes returns the lowercase 64-character hex SHA-256 of data.
sha256_bytes :: proc(data: []byte, allocator := context.allocator) -> string {
	digest: [32]byte
	hash.hash_bytes_to_buffer(.SHA256, data, digest[:])
	encoded := hex.encode(digest[:], context.temp_allocator)
	return strings.to_lower(string(encoded), allocator)
}

// sha256_file streams a file through SHA-256 in 64 KiB chunks.
sha256_file :: proc(full_path: string, allocator := context.allocator) -> (sum: string, err_msg: string) {
	f, err := os.open(full_path, {.Read})
	if err != nil {
		return "", fmt.aprintf("open %s: %v", full_path, err, allocator = allocator)
	}
	defer os.close(f)

	ctx: hash.Context
	hash.init(&ctx, .SHA256)

	buf: [64 * 1024]byte
	for {
		n, rerr := os.read(f, buf[:])
		if n > 0 {
			hash.update(&ctx, buf[:n])
		}
		if rerr == io.Error.EOF {
			break
		}
		if rerr != nil {
			return "", fmt.aprintf("read %s: %v", full_path, rerr, allocator = allocator)
		}
		if n == 0 {
			break
		}
	}

	digest: [32]byte
	hash.final(&ctx, digest[:])
	encoded := hex.encode(digest[:], context.temp_allocator)
	return strings.to_lower(string(encoded), allocator), ""
}
