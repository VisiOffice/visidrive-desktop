package fpbridge

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "visidrive:api"
import "visidrive:engine"
import rt "visidrive:runtime"

// C-ABI bridge compiled as a static library (libvisidrive_fp.a) and linked by
// the macOS Swift NSFileProviderReplicatedExtension.
//
// Every exported function is stateless across calls and serializes SQLite
// updates under g_fp_mu so Apple's FileProvider daemon can terminate or restart
// the extension process at any time without corrupting state.db.

ROOT_CONTAINER_ID :: "NSFileProviderRootContainerItemIdentifier"

FP_Item :: struct {
	node_id:    string `json:"node_id"`,
	parent_id:  string `json:"parent_id"`,
	name:       string `json:"name"`,
	path:       string `json:"path"`,
	is_folder:  bool   `json:"is_folder"`,
	version_id: string `json:"version_id"`,
	sha256:     string `json:"sha256"`,
	size:       i64    `json:"size"`,
	modified:   string `json:"modified"`,
	app:        string `json:"app"`,
	locked:     bool   `json:"locked"`,
	read_only:  bool   `json:"read_only"`,
	shared:     bool   `json:"shared"`,
	role:       string `json:"role"`,
}

@(private = "file")
g_fp_mu: sync.Mutex
@(private = "file")
g_fp_initialized: bool

@(private = "file")
cstr_to_str :: proc(p: cstring) -> string {
	if p == nil {
		return ""
	}
	return string(p)
}

@(private = "file")
return_json :: proc(v: any) -> cstring {
	bytes, err := json.marshal(v, allocator = context.temp_allocator)
	if err != nil {
		return strings.clone_to_cstring(`{"ok":false,"error":"json marshal failed"}`, context.allocator)
	}
	return strings.clone_to_cstring(string(bytes), context.allocator)
}

@(private = "file")
remote_to_fp_item :: proc(r: engine.Remote_Entry, root_id: string) -> FP_Item {
	pid := r.parent_id
	if len(pid) == 0 || pid == root_id {
		pid = ROOT_CONTAINER_ID
	}
	ro := engine.is_read_only_remote(r) || r.shared || engine.is_remote_linked_app(r.app)
	return FP_Item{
		node_id    = r.node_id,
		parent_id  = pid,
		name       = r.name,
		path       = r.path,
		is_folder  = r.is_folder,
		version_id = r.version_id,
		sha256     = r.sha256,
		size       = r.size,
		modified   = r.modified,
		app        = r.app,
		locked     = r.locked,
		read_only  = ro,
		shared     = r.shared,
		role       = r.role,
	}
}

@(private = "file")
virtual_shared_folder_item :: proc() -> FP_Item {
	return FP_Item{
		node_id   = engine.SHARED_VIRTUAL_ROOT_ID,
		parent_id = ROOT_CONTAINER_ID,
		name      = engine.SHARED_FOLDER_NAME,
		path      = engine.SHARED_FOLDER_NAME,
		is_folder = true,
		read_only = true,
		shared    = true,
		role      = "viewer",
	}
}

@(private = "file")
is_root_parent :: proc(pid: string, root_id: string) -> bool {
	return len(pid) == 0 || pid == ROOT_CONTAINER_ID || (len(root_id) > 0 && pid == root_id)
}

@(private = "file")
open_db_ensuring_dir :: proc() -> (s: engine.State_DB, err: string) {
	ddir := rt.data_dir()
	if !os.exists(ddir) {
		_ = os.make_directory_all(ddir)
	}
	return engine.open_state_db(rt.state_db_path())
}

@(private = "file")
find_remote_by_id :: proc(entries: []engine.Remote_Entry, node_id: string) -> (engine.Remote_Entry, bool) {
	for e in entries {
		if e.node_id == node_id {
			return e, true
		}
	}
	return {}, false
}

@(private = "file")
resolve_parent_path :: proc(entries: []engine.Remote_Entry, parent_id: string, root_id: string) -> (path: string, ok: bool) {
	if is_root_parent(parent_id, root_id) {
		return "", true
	}
	if p, found := find_remote_by_id(entries, parent_id); found && p.is_folder {
		return p.path, true
	}
	return "", false
}

@(export)
vd_fp_init :: proc "c" () {
	context = runtime.default_context()
	sync.mutex_lock(&g_fp_mu)
	defer sync.mutex_unlock(&g_fp_mu)
	if !g_fp_initialized {
		runtime._startup_runtime()
		g_fp_initialized = true
	}
}

@(export)
vd_fp_free_string :: proc "c" (ptr: cstring) {
	if ptr == nil {
		return
	}
	context = runtime.default_context()
	delete(ptr)
}

@(export)
vd_fp_status_json :: proc "c" () -> cstring {
	context = runtime.default_context()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	Status_Resp :: struct {
		ok:           bool   `json:"ok"`,
		signed_in:    bool   `json:"signed_in"`,
		device_id:    string `json:"device_id"`,
		device_name:  string `json:"device_name"`,
		api_origin:   string `json:"api_origin"`,
		drive_origin: string `json:"drive_origin"`,
		db_path:      string `json:"db_path"`,
	}

	creds, signed_in := rt.load_credentials(context.temp_allocator)
	return return_json(Status_Resp{
		ok           = true,
		signed_in    = signed_in,
		device_id    = creds.device_id,
		device_name  = creds.device_name,
		api_origin   = creds.api_origin if len(creds.api_origin) > 0 else api.DEFAULT_API_ORIGIN,
		drive_origin = creds.drive_origin if len(creds.drive_origin) > 0 else api.DEFAULT_DRIVE_ORIGIN,
		db_path      = rt.state_db_path(context.temp_allocator),
	})
}

@(export)
vd_fp_sync_snapshot :: proc "c" () -> cstring {
	context = runtime.default_context()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	sync.mutex_lock(&g_fp_mu)
	defer sync.mutex_unlock(&g_fp_mu)

	Resp :: struct {
		ok:      bool   `json:"ok"`,
		cursor:  i64    `json:"cursor"`,
		root_id: string `json:"root_id"`,
		error:   string `json:"error,omitempty"`,
	}

	creds, signed_in := rt.load_credentials(context.temp_allocator)
	if !signed_in {
		return return_json(Resp{ok = false, error = "not signed in"})
	}
	client := rt.client_from_creds(creds)
	snap := api.fetch_snapshot(&client, context.temp_allocator)
	if snap.err != "" {
		return return_json(Resp{ok = false, error = snap.err})
	}

	entries := make([dynamic]engine.Remote_Entry, 0, len(snap.entries), context.temp_allocator)
	for e in snap.entries {
		append(&entries, e)
	}
	engine.rebuild_remote_paths(&entries, snap.root_id, context.temp_allocator)

	s, serr := open_db_ensuring_dir()
	if serr != "" {
		return return_json(Resp{ok = false, error = serr})
	}
	defer engine.close_state_db(&s)

	if rerr := engine.replace_remote_tree(&s, entries[:]); rerr != "" {
		return return_json(Resp{ok = false, error = rerr})
	}
	if len(snap.root_id) > 0 {
		_ = engine.set_root_id(&s, snap.root_id)
	}
	_ = engine.set_cursor(&s, snap.cursor)
	return return_json(Resp{ok = true, cursor = snap.cursor, root_id = snap.root_id})
}

@(export)
vd_fp_list_children :: proc "c" (parent_id_c: cstring) -> cstring {
	context = runtime.default_context()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	sync.mutex_lock(&g_fp_mu)
	defer sync.mutex_unlock(&g_fp_mu)

	Resp :: struct {
		ok:     bool      `json:"ok"`,
		cursor: i64       `json:"cursor"`,
		items:  []FP_Item `json:"items"`,
		error:  string    `json:"error,omitempty"`,
	}

	s, serr := open_db_ensuring_dir()
	if serr != "" {
		return return_json(Resp{ok = false, error = serr})
	}
	defer engine.close_state_db(&s)

	cur, _ := engine.get_cursor(&s)
	root_id := engine.get_root_id(&s, context.temp_allocator)
	entries, lerr := engine.load_remote_tree(&s, context.temp_allocator)
	if lerr != "" {
		return return_json(Resp{ok = false, error = lerr})
	}

	target_parent := cstr_to_str(parent_id_c)
	want_root := is_root_parent(target_parent, root_id)
	items := make([dynamic]FP_Item, 0, 16, context.temp_allocator)

	has_shared := false
	for e in entries {
		if e.shared {
			has_shared = true
		}
		if want_root {
			if !e.shared && is_root_parent(e.parent_id, root_id) {
				append(&items, remote_to_fp_item(e, root_id))
			}
		} else if target_parent == engine.SHARED_VIRTUAL_ROOT_ID {
			if e.shared && e.parent_id == engine.SHARED_VIRTUAL_ROOT_ID {
				append(&items, remote_to_fp_item(e, root_id))
			}
		} else {
			if e.parent_id == target_parent {
				append(&items, remote_to_fp_item(e, root_id))
			}
		}
	}

	if want_root && has_shared {
		append(&items, virtual_shared_folder_item())
	}

	return return_json(Resp{ok = true, cursor = cur, items = items[:]})
}

@(export)
vd_fp_get_item :: proc "c" (node_id_c: cstring) -> cstring {
	context = runtime.default_context()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	sync.mutex_lock(&g_fp_mu)
	defer sync.mutex_unlock(&g_fp_mu)

	Resp :: struct {
		ok:    bool    `json:"ok"`,
		found: bool    `json:"found"`,
		item:  FP_Item `json:"item"`,
		error: string  `json:"error,omitempty"`,
	}

	nid := cstr_to_str(node_id_c)
	if nid == engine.SHARED_VIRTUAL_ROOT_ID {
		return return_json(Resp{ok = true, found = true, item = virtual_shared_folder_item()})
	}

	s, serr := open_db_ensuring_dir()
	if serr != "" {
		return return_json(Resp{ok = false, error = serr})
	}
	defer engine.close_state_db(&s)

	root_id := engine.get_root_id(&s, context.temp_allocator)
	entries, lerr := engine.load_remote_tree(&s, context.temp_allocator)
	if lerr != "" {
		return return_json(Resp{ok = false, error = lerr})
	}
	if e, ok := find_remote_by_id(entries[:], nid); ok {
		return return_json(Resp{ok = true, found = true, item = remote_to_fp_item(e, root_id)})
	}
	return return_json(Resp{ok = true, found = false})
}

@(export)
vd_fp_fetch_changes :: proc "c" (since_cursor: i64) -> cstring {
	context = runtime.default_context()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	sync.mutex_lock(&g_fp_mu)
	defer sync.mutex_unlock(&g_fp_mu)

	Resp :: struct {
		ok:      bool      `json:"ok"`,
		cursor:  i64       `json:"cursor"`,
		reset:   bool      `json:"reset"`,
		updated: []FP_Item `json:"updated"`,
		deleted: []string  `json:"deleted"`,
		error:   string    `json:"error,omitempty"`,
	}

	creds, signed_in := rt.load_credentials(context.temp_allocator)
	if !signed_in {
		return return_json(Resp{ok = false, error = "not signed in"})
	}
	client := rt.client_from_creds(creds)
	res := api.fetch_changes(&client, since_cursor, context.temp_allocator)
	if res.err != "" {
		return return_json(Resp{ok = false, error = res.err})
	}
	if res.reset {
		return return_json(Resp{ok = true, cursor = res.cursor, reset = true})
	}

	s, serr := open_db_ensuring_dir()
	if serr != "" {
		return return_json(Resp{ok = false, error = serr})
	}
	defer engine.close_state_db(&s)

	root_id := engine.get_root_id(&s, context.temp_allocator)
	deleted := make([dynamic]string, 0, 8, context.temp_allocator)
	updated_ids := make(map[string]bool, 16, context.temp_allocator)

	for ev in res.changes {
		switch ev.kind {
		case "share_update":
			return return_json(Resp{ok = true, cursor = res.cursor, reset = true})
		case "trash", "delete", "access_revoked":
			if len(ev.node_id) > 0 {
				_ = engine.delete_remote_entry(&s, ev.node_id)
				append(&deleted, ev.node_id)
			}
		case "create", "update", "rename", "move", "restore":
			if len(ev.node_id) > 0 {
				rel := engine.normalize_rel_path(ev.path, context.temp_allocator)
				_ = engine.upsert_remote_entry(&s, engine.Remote_Entry{
					node_id    = ev.node_id,
					parent_id  = ev.parent_id,
					path       = rel,
					name       = ev.name if len(ev.name) > 0 else engine.path_base(rel),
					is_folder  = ev.folder,
					version_id = ev.version_id,
					sha256     = ev.sha256,
					size       = ev.size,
					modified   = ev.modified,
					app        = ev.app,
				})
				updated_ids[ev.node_id] = true
			}
		}
	}

	entries, _ := engine.load_remote_tree(&s, context.temp_allocator)
	engine.rebuild_remote_paths(&entries, root_id, context.temp_allocator)
	_ = engine.replace_remote_tree(&s, entries[:])
	_ = engine.set_cursor(&s, res.cursor)

	updated := make([dynamic]FP_Item, 0, len(updated_ids), context.temp_allocator)
	for e in entries {
		if e.node_id in updated_ids {
			append(&updated, remote_to_fp_item(e, root_id))
		}
	}
	return return_json(Resp{
		ok      = true,
		cursor  = res.cursor,
		reset   = false,
		updated = updated[:],
		deleted = deleted[:],
	})
}

@(export)
vd_fp_download_file :: proc "c" (node_id_c: cstring, dest_path_c: cstring) -> cstring {
	context = runtime.default_context()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	Resp :: struct {
		ok:    bool   `json:"ok"`,
		error: string `json:"error,omitempty"`,
	}

	nid := cstr_to_str(node_id_c)
	dest := cstr_to_str(dest_path_c)
	if len(nid) == 0 || len(dest) == 0 {
		return return_json(Resp{ok = false, error = "missing node_id or dest_path"})
	}

	creds, signed_in := rt.load_credentials(context.temp_allocator)
	drive_origin := creds.drive_origin if signed_in && len(creds.drive_origin) > 0 else api.DEFAULT_DRIVE_ORIGIN

	sync.mutex_lock(&g_fp_mu)
	s, serr := open_db_ensuring_dir()
	if serr != "" {
		sync.mutex_unlock(&g_fp_mu)
		return return_json(Resp{ok = false, error = serr})
	}
	entries, lerr := engine.load_remote_tree(&s, context.temp_allocator)
	engine.close_state_db(&s)
	sync.mutex_unlock(&g_fp_mu)
	if lerr != "" {
		return return_json(Resp{ok = false, error = lerr})
	}

	entry, found := find_remote_by_id(entries[:], nid)
	if !found {
		return return_json(Resp{ok = false, error = "item not found"})
	}

	// Linked cloud apps (.sheet/.vwrite/.visideck) materialize as canonical shortcut JSON.
	if engine.is_remote_linked_app(entry.app) {
		body := engine.shortcut_file_contents(drive_origin, entry.node_id, entry.app, context.temp_allocator)
		if werr := os.write_entire_file(dest, transmute([]byte)body); werr != nil {
			return return_json(Resp{ok = false, error = fmt.tprintf("write shortcut: %v", werr)})
		}
		return return_json(Resp{ok = true})
	}

	if !signed_in {
		return return_json(Resp{ok = false, error = "not signed in"})
	}
	client := rt.client_from_creds(creds)
	dl := api.download_file_to_path(&client, entry.node_id, entry.path, entry.version_id, dest)
	if !dl.ok {
		return return_json(Resp{ok = false, error = dl.err})
	}
	return return_json(Resp{ok = true})
}

@(export)
vd_fp_create_item :: proc "c" (parent_id_c: cstring, name_c: cstring, is_folder: bool, content_path_c: cstring) -> cstring {
	context = runtime.default_context()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	sync.mutex_lock(&g_fp_mu)
	defer sync.mutex_unlock(&g_fp_mu)

	Resp :: struct {
		ok:    bool    `json:"ok"`,
		item:  FP_Item `json:"item"`,
		error: string  `json:"error,omitempty"`,
	}

	creds, signed_in := rt.load_credentials(context.temp_allocator)
	if !signed_in {
		return return_json(Resp{ok = false, error = "not signed in"})
	}
	parent_id := cstr_to_str(parent_id_c)
	name := strings.trim_space(cstr_to_str(name_c))
	content_path := cstr_to_str(content_path_c)
	if len(name) == 0 {
		return return_json(Resp{ok = false, error = "empty filename"})
	}

	s, serr := open_db_ensuring_dir()
	if serr != "" {
		return return_json(Resp{ok = false, error = serr})
	}
	defer engine.close_state_db(&s)

	root_id := engine.get_root_id(&s, context.temp_allocator)
	entries, _ := engine.load_remote_tree(&s, context.temp_allocator)
	parent_path, pok := resolve_parent_path(entries[:], parent_id, root_id)
	if !pok {
		return return_json(Resp{ok = false, error = "parent folder not found"})
	}
	if engine.is_under_shared_root(parent_path) || parent_id == engine.SHARED_VIRTUAL_ROOT_ID {
		return return_json(Resp{ok = false, error = "Shared with me is read-only"})
	}

	rel_path := engine.path_join(parent_path, name, context.temp_allocator)
	client := rt.client_from_creds(creds)

	if is_folder {
		res := api.mkdir_remote(&client, rel_path, context.temp_allocator)
		if !res.ok {
			return return_json(Resp{ok = false, error = res.err})
		}
		created := engine.Remote_Entry{
			node_id   = res.node_id,
			parent_id = res.parent_id if len(res.parent_id) > 0 else root_id,
			path      = rel_path,
			name      = name,
			is_folder = true,
		}
		_ = engine.upsert_remote_entry(&s, created)
		return return_json(Resp{ok = true, item = remote_to_fp_item(created, root_id)})
	}

	if len(content_path) == 0 || !os.exists(content_path) {
		return return_json(Resp{ok = false, error = "missing content file"})
	}
	fi, ferr := os.lstat(content_path, context.temp_allocator)
	if ferr != nil {
		return return_json(Resp{ok = false, error = fmt.tprintf("stat content: %v", ferr)})
	}
	sum, herr := engine.sha256_file(content_path, context.temp_allocator)
	if herr != "" {
		return return_json(Resp{ok = false, error = herr})
	}
	res := api.upload_file(&client, rel_path, content_path, sum, fi.size, true, "", context.temp_allocator)
	if !res.ok {
		return return_json(Resp{ok = false, error = res.err})
	}
	created := engine.Remote_Entry{
		node_id    = res.node_id,
		parent_id  = res.parent_id if len(res.parent_id) > 0 else root_id,
		path       = rel_path,
		name       = name,
		is_folder  = false,
		version_id = res.version_id,
		sha256     = res.sha256 if len(res.sha256) > 0 else sum,
		size       = res.size if res.size > 0 else fi.size,
		modified   = res.modified,
	}
	_ = engine.upsert_remote_entry(&s, created)
	return return_json(Resp{ok = true, item = remote_to_fp_item(created, root_id)})
}

@(export)
vd_fp_modify_item :: proc "c" (node_id_c: cstring, new_parent_id_c: cstring, new_name_c: cstring, content_path_c: cstring) -> cstring {
	context = runtime.default_context()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	sync.mutex_lock(&g_fp_mu)
	defer sync.mutex_unlock(&g_fp_mu)

	Resp :: struct {
		ok:            bool    `json:"ok"`,
		item:          FP_Item `json:"item"`,
		conflict_path: string  `json:"conflict_path,omitempty"`,
		error:         string  `json:"error,omitempty"`,
	}

	creds, signed_in := rt.load_credentials(context.temp_allocator)
	if !signed_in {
		return return_json(Resp{ok = false, error = "not signed in"})
	}
	nid := cstr_to_str(node_id_c)
	new_parent := cstr_to_str(new_parent_id_c)
	new_name := strings.trim_space(cstr_to_str(new_name_c))
	content_path := cstr_to_str(content_path_c)

	s, serr := open_db_ensuring_dir()
	if serr != "" {
		return return_json(Resp{ok = false, error = serr})
	}
	defer engine.close_state_db(&s)

	root_id := engine.get_root_id(&s, context.temp_allocator)
	entries, _ := engine.load_remote_tree(&s, context.temp_allocator)
	cur, found := find_remote_by_id(entries[:], nid)
	if !found {
		return return_json(Resp{ok = false, error = "item not found"})
	}
	if engine.is_read_only_remote(cur) || cur.shared || engine.is_remote_linked_app(cur.app) {
		return return_json(Resp{ok = false, error = "item is read-only"})
	}

	client := rt.client_from_creds(creds)

	// 1. Move / rename if requested.
	target_parent_id := cur.parent_id
	target_name := cur.name
	if len(new_parent) > 0 {
		target_parent_id = root_id if is_root_parent(new_parent, root_id) else new_parent
	}
	if len(new_name) > 0 {
		target_name = new_name
	}
	if target_parent_id != cur.parent_id || target_name != cur.name {
		mv := api.move_node(&client, cur.node_id, cur.parent_id, cur.name, target_parent_id, target_name, context.temp_allocator)
		if !mv.ok {
			return return_json(Resp{ok = false, error = mv.err})
		}
		parent_path, _ := resolve_parent_path(entries[:], target_parent_id, root_id)
		cur.parent_id = target_parent_id
		cur.name = target_name
		cur.path = engine.path_join(parent_path, target_name, context.temp_allocator)
		if len(mv.version_id) > 0 {
			cur.version_id = mv.version_id
		}
		_ = engine.upsert_remote_entry(&s, cur)
	}

	// 2. Upload new file content if provided.
	conflict_path := ""
	if !cur.is_folder && len(content_path) > 0 && os.exists(content_path) {
		fi, ferr := os.lstat(content_path, context.temp_allocator)
		if ferr != nil {
			return return_json(Resp{ok = false, error = fmt.tprintf("stat content: %v", ferr)})
		}
		sum, herr := engine.sha256_file(content_path, context.temp_allocator)
		if herr != "" {
			return return_json(Resp{ok = false, error = herr})
		}
		up := api.upload_file(&client, cur.path, content_path, sum, fi.size, false, cur.version_id, context.temp_allocator)
		if up.conflict {
			// Server changed concurrently: preserve local bytes as conflicted copy so nothing is lost.
			conflict_path = engine.conflict_copy_name(cur.path, creds.device_name, "", 0, context.temp_allocator)
			cup := api.upload_file(&client, conflict_path, content_path, sum, fi.size, true, "", context.temp_allocator)
			if !cup.ok {
				return return_json(Resp{ok = false, error = fmt.tprintf("conflict upload failed: %s", cup.err)})
			}
			_ = engine.record_conflict(&s, cur.path, conflict_path, cur.node_id, engine.today_iso_date(context.temp_allocator))
		} else if !up.ok {
			return return_json(Resp{ok = false, error = up.err})
		} else {
			cur.version_id = up.version_id
			cur.sha256 = up.sha256 if len(up.sha256) > 0 else sum
			cur.size = up.size if up.size > 0 else fi.size
			cur.modified = up.modified
			_ = engine.upsert_remote_entry(&s, cur)
		}
	}

	return return_json(Resp{ok = true, item = remote_to_fp_item(cur, root_id), conflict_path = conflict_path})
}

@(export)
vd_fp_delete_item :: proc "c" (node_id_c: cstring) -> cstring {
	context = runtime.default_context()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	sync.mutex_lock(&g_fp_mu)
	defer sync.mutex_unlock(&g_fp_mu)

	Resp :: struct {
		ok:    bool   `json:"ok"`,
		error: string `json:"error,omitempty"`,
	}

	creds, signed_in := rt.load_credentials(context.temp_allocator)
	if !signed_in {
		return return_json(Resp{ok = false, error = "not signed in"})
	}
	nid := cstr_to_str(node_id_c)
	if len(nid) == 0 || nid == engine.SHARED_VIRTUAL_ROOT_ID {
		return return_json(Resp{ok = false, error = "cannot delete root or Shared with me"})
	}

	s, serr := open_db_ensuring_dir()
	if serr != "" {
		return return_json(Resp{ok = false, error = serr})
	}
	defer engine.close_state_db(&s)

	entries, _ := engine.load_remote_tree(&s, context.temp_allocator)
	cur, found := find_remote_by_id(entries[:], nid)
	if !found {
		return return_json(Resp{ok = true})
	}
	if cur.shared || cur.locked {
		return return_json(Resp{ok = false, error = "cannot delete shared or locked item"})
	}

	client := rt.client_from_creds(creds)
	tr := api.trash_node(&client, cur.node_id, cur.version_id, context.temp_allocator)
	if !tr.ok {
		return return_json(Resp{ok = false, error = tr.err})
	}
	_ = engine.delete_remote_entry(&s, cur.node_id)
	return return_json(Resp{ok = true})
}

@(export)
vd_fp_item_url :: proc "c" (node_id_c: cstring, action_c: cstring) -> cstring {
	context = runtime.default_context()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	Resp :: struct {
		ok:    bool   `json:"ok"`,
		url:   string `json:"url,omitempty"`,
		error: string `json:"error,omitempty"`,
	}

	nid := cstr_to_str(node_id_c)
	action := cstr_to_str(action_c)
	creds, signed_in := rt.load_credentials(context.temp_allocator)
	drive_origin := creds.drive_origin if signed_in && len(creds.drive_origin) > 0 else api.DEFAULT_DRIVE_ORIGIN

	sync.mutex_lock(&g_fp_mu)
	s, serr := open_db_ensuring_dir()
	if serr != "" {
		sync.mutex_unlock(&g_fp_mu)
		return return_json(Resp{ok = false, error = serr})
	}
	entries, _ := engine.load_remote_tree(&s, context.temp_allocator)
	engine.close_state_db(&s)
	sync.mutex_unlock(&g_fp_mu)

	cur, found := find_remote_by_id(entries[:], nid)
	if !found {
		return return_json(Resp{ok = false, error = "item not found"})
	}

	switch action {
	case "share":
		return return_json(Resp{ok = true, url = rt.drive_share_url(drive_origin, cur.path, cur.is_folder, context.temp_allocator)})
	case "link":
		return return_json(Resp{ok = true, url = rt.drive_item_url(drive_origin, cur.node_id, context.temp_allocator)})
	case "open", "":
		if signed_in && engine.is_remote_linked_app(cur.app) && len(cur.path) > 0 {
			client := rt.client_from_creds(creds)
			if editor_url, err := api.open_linked_url(&client, cur.path, context.temp_allocator); err == "" && len(editor_url) > 0 {
				return return_json(Resp{ok = true, url = editor_url})
			}
		}
		return return_json(Resp{ok = true, url = rt.drive_item_url(drive_origin, cur.node_id, context.temp_allocator)})
	}
	return return_json(Resp{ok = false, error = "unknown action"})
}
