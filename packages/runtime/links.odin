package syncruntime

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "visidrive:api"
import "visidrive:engine"

Shortcut_Payload :: struct {
	url:     string `json:"url"`,
	node_id: string `json:"node_id"`,
	app:     string `json:"app"`,
}

Resolved_Target :: struct {
	rel_path:     string,
	node_id:      string,
	app:          string,
	is_folder:    bool,
	shortcut_url: string,
}

is_http_url :: proc(raw: string) -> bool {
	return strings.has_prefix(raw, "https://") || strings.has_prefix(raw, "http://")
}

// parse_shortcut_file reads a VisiDrive shortcut file (.sheet/.vwrite/.visideck)
// and parses its JSON payload if valid and <= 4 KiB.
parse_shortcut_file :: proc(full_path: string, allocator := context.temp_allocator) -> (sc: Shortcut_Payload, ok: bool) {
	fi, serr := os.lstat(full_path, context.temp_allocator)
	if serr != nil || fi.type != .Regular || fi.size <= 0 || fi.size > 4096 {
		return {}, false
	}
	data, rerr := os.read_entire_file_from_path(full_path, context.temp_allocator)
	if rerr != nil || len(data) == 0 || data[0] != '{' {
		return {}, false
	}
	if uerr := json.unmarshal(data, &sc, allocator = allocator); uerr != nil {
		return {}, false
	}
	if len(sc.node_id) == 0 && !is_http_url(sc.url) {
		return {}, false
	}
	return sc, true
}

// path_relative_to_sync_dir converts an absolute path, cwd-relative path, or
// Drive-relative path into a clean relative POSIX path inside sync_dir.
path_relative_to_sync_dir :: proc(input_path: string, sync_dir: string, allocator := context.temp_allocator) -> (rel: string, full: string) {
	trimmed := strings.trim_space(input_path)
	if len(trimmed) == 0 {
		return "", ""
	}

	abs_sync, _ := filepath.abs(sync_dir, context.temp_allocator)
	if len(abs_sync) == 0 {
		abs_sync = sync_dir
	}
	abs_sync_norm, _ := strings.replace_all(abs_sync, "\\", "/", context.temp_allocator)
	abs_sync_norm = strings.trim_right(abs_sync_norm, "/")

	cand_abs := trimmed
	if filepath.is_abs(trimmed) {
		if a, aerr := filepath.abs(trimmed, context.temp_allocator); aerr == nil && len(a) > 0 {
			cand_abs = a
		} else if c, cerr := filepath.clean(trimmed, context.temp_allocator); cerr == nil && len(c) > 0 {
			cand_abs = c
		}
	} else {
		// If it exists relative to cwd, resolve relative to cwd; otherwise treat
		// as Drive-relative inside sync_dir.
		if os.exists(trimmed) {
			if a, err := filepath.abs(trimmed, context.temp_allocator); err == nil {
				cand_abs = a
			}
		} else {
			rel_clean := engine.normalize_rel_path(trimmed, allocator)
			return rel_clean, engine.os_join(abs_sync, rel_clean, allocator)
		}
	}

	cand_norm, _ := strings.replace_all(cand_abs, "\\", "/", context.temp_allocator)
	cand_norm = strings.trim_right(cand_norm, "/")
	prefix := fmt.tprintf("%s/", abs_sync_norm)

	when ODIN_OS == .Windows || ODIN_OS == .Darwin {
		if len(cand_norm) >= len(prefix) && strings.equal_fold(cand_norm[:len(prefix)], prefix) {
			rel_part := engine.normalize_rel_path(cand_norm[len(prefix):], allocator)
			return rel_part, strings.clone(cand_abs, allocator)
		}
		if strings.equal_fold(cand_norm, abs_sync_norm) {
			return "", strings.clone(cand_abs, allocator)
		}
	} else {
		if strings.has_prefix(cand_norm, prefix) {
			rel_part := engine.normalize_rel_path(cand_norm[len(prefix):], allocator)
			return rel_part, strings.clone(cand_abs, allocator)
		}
		if cand_norm == abs_sync_norm {
			return "", strings.clone(cand_abs, allocator)
		}
	}
	return "", strings.clone(cand_abs, allocator)
}

// resolve_sync_target resolves any local path or Drive-relative path to its
// tracked node metadata (using shortcut JSON and state.db agreed/remote trees).
resolve_sync_target :: proc(
	input_path: string,
	sync_dir: string,
	db_path: string,
	allocator := context.temp_allocator,
) -> (res: Resolved_Target, ok: bool) {
	rel, full := path_relative_to_sync_dir(input_path, sync_dir, context.temp_allocator)
	if len(rel) == 0 && len(full) == 0 {
		return {}, false
	}

	if len(full) > 0 {
		if sc, sc_ok := parse_shortcut_file(full, context.temp_allocator); sc_ok {
			res.node_id = strings.clone(sc.node_id, allocator)
			res.app = strings.clone(sc.app, allocator)
			if is_http_url(sc.url) {
				res.shortcut_url = strings.clone(sc.url, allocator)
			}
		}
	}

	if len(rel) > 0 {
		res.rel_path = strings.clone(rel, allocator)
	}

	if len(db_path) > 0 && os.exists(db_path) {
		s, serr := engine.open_state_db(db_path)
		if serr == "" {
			defer engine.close_state_db(&s)
			agreed, _ := engine.load_agreed_tree(&s, context.temp_allocator)
			for a in agreed {
				if (len(rel) > 0 && a.path == rel) || (len(res.node_id) > 0 && a.node_id == res.node_id) {
					if len(res.rel_path) == 0 {
						res.rel_path = strings.clone(a.path, allocator)
					}
					if len(res.node_id) == 0 {
						res.node_id = strings.clone(a.node_id, allocator)
					}
					if len(res.app) == 0 {
						res.app = strings.clone(a.app, allocator)
					}
					res.is_folder = a.is_folder
					return res, true
				}
			}
			remote, _ := engine.load_remote_tree(&s, context.temp_allocator)
			for r in remote {
				if (len(rel) > 0 && r.path == rel) || (len(res.node_id) > 0 && r.node_id == res.node_id) {
					if len(res.rel_path) == 0 {
						res.rel_path = strings.clone(r.path, allocator)
					}
					if len(res.node_id) == 0 {
						res.node_id = strings.clone(r.node_id, allocator)
					}
					if len(res.app) == 0 {
						res.app = strings.clone(r.app, allocator)
					}
					res.is_folder = r.is_folder
					return res, true
				}
			}
		}
	}

	return res, len(res.node_id) > 0 || len(res.shortcut_url) > 0
}

drive_item_url :: proc(drive_origin: string, node_id: string, allocator := context.allocator) -> string {
	origin := strings.trim_right(strings.trim_space(drive_origin), "/")
	if len(origin) == 0 {
		origin = api.DEFAULT_DRIVE_ORIGIN
	}
	return fmt.aprintf("%s/?item=%s", origin, api.url_encode_component(node_id, context.temp_allocator), allocator = allocator)
}

drive_share_url :: proc(drive_origin: string, rel_path: string, is_folder: bool, allocator := context.allocator) -> string {
	origin := strings.trim_right(strings.trim_space(drive_origin), "/")
	if len(origin) == 0 {
		origin = api.DEFAULT_DRIVE_ORIGIN
	}
	key := engine.normalize_rel_path(rel_path, context.temp_allocator)
	if is_folder && len(key) > 0 && !strings.has_suffix(key, "/") {
		key = fmt.tprintf("%s/", key)
	}
	return fmt.aprintf("%s/?share=%s", origin, api.url_encode_component(key, context.temp_allocator), allocator = allocator)
}

// resolve_open_url resolves the browser URL for a synced file, folder, or
// shortcut (.sheet/.vwrite/.visideck), preferring a signed-in editor link for
// linked cloud apps.
resolve_open_url :: proc(input_path: string, allocator := context.temp_allocator) -> (url: string, ok: bool) {
	creds, signed_in := load_credentials(context.temp_allocator)
	sync_dir := creds.sync_dir if signed_in && len(creds.sync_dir) > 0 else default_sync_dir()
	drive_origin := creds.drive_origin if signed_in && len(creds.drive_origin) > 0 else api.DEFAULT_DRIVE_ORIGIN

	target, tok := resolve_sync_target(input_path, sync_dir, state_db_path(), context.temp_allocator)
	if !tok {
		return "", false
	}

	if signed_in && len(target.rel_path) > 0 && engine.is_remote_linked_app(target.app) {
		client := client_from_creds(creds)
		if editor_url, err := api.open_linked_url(&client, target.rel_path, allocator); err == "" && len(editor_url) > 0 {
			return editor_url, true
		}
	}
	if len(target.shortcut_url) > 0 {
		return strings.clone(target.shortcut_url, allocator), true
	}
	if len(target.node_id) > 0 {
		return drive_item_url(drive_origin, target.node_id, allocator), true
	}
	return "", false
}

// resolve_share_url resolves the Drive share dialog URL for a synced item.
resolve_share_url :: proc(input_path: string, allocator := context.temp_allocator) -> (url: string, ok: bool) {
	creds, signed_in := load_credentials(context.temp_allocator)
	sync_dir := creds.sync_dir if signed_in && len(creds.sync_dir) > 0 else default_sync_dir()
	drive_origin := creds.drive_origin if signed_in && len(creds.drive_origin) > 0 else api.DEFAULT_DRIVE_ORIGIN

	target, tok := resolve_sync_target(input_path, sync_dir, state_db_path(), context.temp_allocator)
	if !tok || len(target.rel_path) == 0 {
		return "", false
	}
	return drive_share_url(drive_origin, target.rel_path, target.is_folder, allocator), true
}

// resolve_item_link_url resolves the shareable Drive item URL for a synced item.
resolve_item_link_url :: proc(input_path: string, allocator := context.temp_allocator) -> (url: string, ok: bool) {
	creds, signed_in := load_credentials(context.temp_allocator)
	sync_dir := creds.sync_dir if signed_in && len(creds.sync_dir) > 0 else default_sync_dir()
	drive_origin := creds.drive_origin if signed_in && len(creds.drive_origin) > 0 else api.DEFAULT_DRIVE_ORIGIN

	target, tok := resolve_sync_target(input_path, sync_dir, state_db_path(), context.temp_allocator)
	if !tok {
		return "", false
	}
	if len(target.node_id) > 0 {
		return drive_item_url(drive_origin, target.node_id, allocator), true
	}
	if len(target.shortcut_url) > 0 {
		return strings.clone(target.shortcut_url, allocator), true
	}
	return "", false
}
