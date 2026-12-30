package engine

import "core:fmt"
import "core:strconv"
import "core:strings"
import "visidrive:sqlite"

// State_DB persists the three sync trees (local, remote, agreed), sync metadata
// (cursor, root_id, paused), and conflict records in SQLite.
State_DB :: struct {
	db: ^sqlite.DB,
}

SCHEMA_SQL :: `
CREATE TABLE IF NOT EXISTS sync_meta (
	key   TEXT PRIMARY KEY,
	value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS local_tree (
	path      TEXT PRIMARY KEY,
	name      TEXT NOT NULL,
	is_folder INTEGER NOT NULL DEFAULT 0,
	size      INTEGER NOT NULL DEFAULT 0,
	mtime_ns  INTEGER NOT NULL DEFAULT 0,
	inode     INTEGER NOT NULL DEFAULT 0,
	sha256    TEXT NOT NULL DEFAULT '',
	stable    INTEGER NOT NULL DEFAULT 1
);

CREATE TABLE IF NOT EXISTS remote_tree (
	node_id        TEXT PRIMARY KEY,
	parent_id      TEXT NOT NULL DEFAULT '',
	path           TEXT NOT NULL DEFAULT '',
	name           TEXT NOT NULL,
	is_folder      INTEGER NOT NULL DEFAULT 0,
	version_id     TEXT NOT NULL DEFAULT '',
	sha256         TEXT NOT NULL DEFAULT '',
	size           INTEGER NOT NULL DEFAULT 0,
	modified       TEXT NOT NULL DEFAULT '',
	app            TEXT NOT NULL DEFAULT '',
	locked         INTEGER NOT NULL DEFAULT 0,
	scan_status    TEXT NOT NULL DEFAULT 'clean',
	role           TEXT NOT NULL DEFAULT '',
	shared         INTEGER NOT NULL DEFAULT 0,
	shared_root_id TEXT NOT NULL DEFAULT '',
	owner_email    TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS idx_remote_tree_path ON remote_tree(path);

CREATE TABLE IF NOT EXISTS agreed_tree (
	node_id        TEXT PRIMARY KEY,
	parent_id      TEXT NOT NULL DEFAULT '',
	path           TEXT NOT NULL,
	name           TEXT NOT NULL,
	is_folder      INTEGER NOT NULL DEFAULT 0,
	version_id     TEXT NOT NULL DEFAULT '',
	sha256         TEXT NOT NULL DEFAULT '',
	size           INTEGER NOT NULL DEFAULT 0,
	local_mtime_ns INTEGER NOT NULL DEFAULT 0,
	local_inode    INTEGER NOT NULL DEFAULT 0,
	app            TEXT NOT NULL DEFAULT '',
	locked         INTEGER NOT NULL DEFAULT 0,
	role           TEXT NOT NULL DEFAULT '',
	shared         INTEGER NOT NULL DEFAULT 0,
	shared_root_id TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS idx_agreed_tree_path ON agreed_tree(path);

CREATE TABLE IF NOT EXISTS conflicts (
	id            INTEGER PRIMARY KEY AUTOINCREMENT,
	path          TEXT NOT NULL,
	conflict_path TEXT NOT NULL,
	node_id       TEXT NOT NULL DEFAULT '',
	created_at    TEXT NOT NULL
);
`

open_state_db :: proc(path: string, allocator := context.temp_allocator) -> (s: State_DB, err: string) {
	db, oerr := sqlite.open(path, allocator)
	if oerr != "" {
		return {}, oerr
	}
	if e := sqlite.exec_sql(db, SCHEMA_SQL, allocator); e != "" {
		sqlite.close(db)
		return {}, e
	}
	// Idempotent migrations for pre-v0.2.0 state.db files (duplicate-column errors ignored).
	_ = sqlite.exec_sql(db, "ALTER TABLE remote_tree ADD COLUMN role TEXT NOT NULL DEFAULT '';", context.temp_allocator)
	_ = sqlite.exec_sql(db, "ALTER TABLE remote_tree ADD COLUMN shared INTEGER NOT NULL DEFAULT 0;", context.temp_allocator)
	_ = sqlite.exec_sql(db, "ALTER TABLE remote_tree ADD COLUMN shared_root_id TEXT NOT NULL DEFAULT '';", context.temp_allocator)
	_ = sqlite.exec_sql(db, "ALTER TABLE remote_tree ADD COLUMN owner_email TEXT NOT NULL DEFAULT '';", context.temp_allocator)
	_ = sqlite.exec_sql(db, "ALTER TABLE agreed_tree ADD COLUMN role TEXT NOT NULL DEFAULT '';", context.temp_allocator)
	_ = sqlite.exec_sql(db, "ALTER TABLE agreed_tree ADD COLUMN shared INTEGER NOT NULL DEFAULT 0;", context.temp_allocator)
	_ = sqlite.exec_sql(db, "ALTER TABLE agreed_tree ADD COLUMN shared_root_id TEXT NOT NULL DEFAULT '';", context.temp_allocator)
	return State_DB{db = db}, ""
}

close_state_db :: proc(s: ^State_DB) {
	if s.db != nil {
		sqlite.close(s.db)
		s.db = nil
	}
}

// --- sync_meta helpers ---

get_meta :: proc(s: ^State_DB, key: string, allocator := context.allocator) -> (val: string, ok: bool) {
	stmt, err := sqlite.prepare(s.db, "SELECT value FROM sync_meta WHERE key = ?;")
	if err != "" {
		return "", false
	}
	defer sqlite.finalize(stmt)
	sqlite.bind_str(stmt, 1, key)
	if int(sqlite.step(stmt)) == sqlite.ROW {
		return sqlite.col_str(stmt, 0, allocator), true
	}
	return "", false
}

set_meta :: proc(s: ^State_DB, key, val: string) -> string {
	stmt, err := sqlite.prepare(s.db, "INSERT INTO sync_meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;")
	if err != "" {
		return err
	}
	defer sqlite.finalize(stmt)
	sqlite.bind_str(stmt, 1, key)
	sqlite.bind_str(stmt, 2, val)
	rc := int(sqlite.step(stmt))
	if rc != sqlite.DONE {
		return fmt.tprintf("set_meta(%s) failed: rc=%d", key, rc)
	}
	return ""
}

get_cursor :: proc(s: ^State_DB) -> (cursor: i64, has_cursor: bool) {
	raw, ok := get_meta(s, "cursor", context.temp_allocator)
	if !ok || len(raw) == 0 {
		return 0, false
	}
	v, parsed := strconv.parse_i64(raw)
	return v, parsed
}

set_cursor :: proc(s: ^State_DB, cursor: i64) -> string {
	return set_meta(s, "cursor", fmt.tprintf("%d", cursor))
}

get_root_id :: proc(s: ^State_DB, allocator := context.allocator) -> string {
	v, _ := get_meta(s, "root_id", allocator)
	return v
}

set_root_id :: proc(s: ^State_DB, root_id: string) -> string {
	return set_meta(s, "root_id", root_id)
}

is_paused :: proc(s: ^State_DB) -> bool {
	v, ok := get_meta(s, "paused", context.temp_allocator)
	return ok && v == "1"
}

set_paused :: proc(s: ^State_DB, paused: bool) -> string {
	return set_meta(s, "paused", "1" if paused else "0")
}

// --- local_tree helpers ---

replace_local_tree :: proc(s: ^State_DB, entries: []Local_Entry) -> string {
	if e := sqlite.exec_sql(s.db, "BEGIN IMMEDIATE;"); e != "" {
		return e
	}
	if e := sqlite.exec_sql(s.db, "DELETE FROM local_tree;"); e != "" {
		sqlite.exec_sql(s.db, "ROLLBACK;")
		return e
	}
	stmt, err := sqlite.prepare(s.db, "INSERT INTO local_tree (path, name, is_folder, size, mtime_ns, inode, sha256, stable) VALUES (?, ?, ?, ?, ?, ?, ?, ?);")
	if err != "" {
		sqlite.exec_sql(s.db, "ROLLBACK;")
		return err
	}
	defer sqlite.finalize(stmt)

	for e in entries {
		sqlite.reset(stmt)
		sqlite.clear_bindings(stmt)
		sqlite.bind_str(stmt, 1, e.path)
		sqlite.bind_str(stmt, 2, e.name)
		sqlite.bind_bool(stmt, 3, e.is_folder)
		sqlite.bind_i64(stmt, 4, e.size)
		sqlite.bind_i64(stmt, 5, e.mtime_ns)
		sqlite.bind_i64(stmt, 6, i64(e.inode))
		sqlite.bind_str(stmt, 7, e.sha256)
		sqlite.bind_bool(stmt, 8, e.stable)
		if int(sqlite.step(stmt)) != sqlite.DONE {
			sqlite.exec_sql(s.db, "ROLLBACK;")
			return "insert local_tree failed"
		}
	}
	return sqlite.exec_sql(s.db, "COMMIT;")
}

load_local_tree :: proc(s: ^State_DB, allocator := context.allocator) -> (out: [dynamic]Local_Entry, err: string) {
	out = make([dynamic]Local_Entry, allocator)
	stmt, perr := sqlite.prepare(s.db, "SELECT path, name, is_folder, size, mtime_ns, inode, sha256, stable FROM local_tree ORDER BY path ASC;")
	if perr != "" {
		return out, perr
	}
	defer sqlite.finalize(stmt)

	for int(sqlite.step(stmt)) == sqlite.ROW {
		append(&out, Local_Entry{
			path      = sqlite.col_str(stmt, 0, allocator),
			name      = sqlite.col_str(stmt, 1, allocator),
			is_folder = sqlite.col_bool(stmt, 2),
			size      = sqlite.col_i64(stmt, 3),
			mtime_ns  = sqlite.col_i64(stmt, 4),
			inode     = u64(sqlite.col_i64(stmt, 5)),
			sha256    = sqlite.col_str(stmt, 6, allocator),
			stable    = sqlite.col_bool(stmt, 7),
		})
	}
	return out, ""
}

// --- remote_tree helpers ---

replace_remote_tree :: proc(s: ^State_DB, entries: []Remote_Entry) -> string {
	if e := sqlite.exec_sql(s.db, "BEGIN IMMEDIATE;"); e != "" {
		return e
	}
	if e := sqlite.exec_sql(s.db, "DELETE FROM remote_tree;"); e != "" {
		sqlite.exec_sql(s.db, "ROLLBACK;")
		return e
	}
	stmt, err := sqlite.prepare(s.db, `
		INSERT INTO remote_tree (node_id, parent_id, path, name, is_folder, version_id, sha256, size, modified, app, locked, scan_status, role, shared, shared_root_id, owner_email)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);`)
	if err != "" {
		sqlite.exec_sql(s.db, "ROLLBACK;")
		return err
	}
	defer sqlite.finalize(stmt)

	for e in entries {
		sqlite.reset(stmt)
		sqlite.clear_bindings(stmt)
		sqlite.bind_str(stmt, 1, e.node_id)
		sqlite.bind_str(stmt, 2, e.parent_id)
		sqlite.bind_str(stmt, 3, e.path)
		sqlite.bind_str(stmt, 4, e.name)
		sqlite.bind_bool(stmt, 5, e.is_folder)
		sqlite.bind_str(stmt, 6, e.version_id)
		sqlite.bind_str(stmt, 7, e.sha256)
		sqlite.bind_i64(stmt, 8, e.size)
		sqlite.bind_str(stmt, 9, e.modified)
		sqlite.bind_str(stmt, 10, e.app)
		sqlite.bind_bool(stmt, 11, e.locked)
		sqlite.bind_str(stmt, 12, e.scan_status if len(e.scan_status) > 0 else "clean")
		sqlite.bind_str(stmt, 13, e.role)
		sqlite.bind_bool(stmt, 14, e.shared)
		sqlite.bind_str(stmt, 15, e.shared_root_id)
		sqlite.bind_str(stmt, 16, e.owner_email)
		if int(sqlite.step(stmt)) != sqlite.DONE {
			sqlite.exec_sql(s.db, "ROLLBACK;")
			return "insert remote_tree failed"
		}
	}
	return sqlite.exec_sql(s.db, "COMMIT;")
}

upsert_remote_entry :: proc(s: ^State_DB, e: Remote_Entry) -> string {
	stmt, err := sqlite.prepare(s.db, `
		INSERT INTO remote_tree (node_id, parent_id, path, name, is_folder, version_id, sha256, size, modified, app, locked, scan_status, role, shared, shared_root_id, owner_email)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(node_id) DO UPDATE SET
			parent_id = excluded.parent_id,
			path = excluded.path,
			name = excluded.name,
			is_folder = excluded.is_folder,
			version_id = excluded.version_id,
			sha256 = excluded.sha256,
			size = excluded.size,
			modified = excluded.modified,
			app = excluded.app,
			locked = excluded.locked,
			scan_status = excluded.scan_status,
			role = excluded.role,
			shared = excluded.shared,
			shared_root_id = excluded.shared_root_id,
			owner_email = excluded.owner_email;`)
	if err != "" {
		return err
	}
	defer sqlite.finalize(stmt)
	sqlite.bind_str(stmt, 1, e.node_id)
	sqlite.bind_str(stmt, 2, e.parent_id)
	sqlite.bind_str(stmt, 3, e.path)
	sqlite.bind_str(stmt, 4, e.name)
	sqlite.bind_bool(stmt, 5, e.is_folder)
	sqlite.bind_str(stmt, 6, e.version_id)
	sqlite.bind_str(stmt, 7, e.sha256)
	sqlite.bind_i64(stmt, 8, e.size)
	sqlite.bind_str(stmt, 9, e.modified)
	sqlite.bind_str(stmt, 10, e.app)
	sqlite.bind_bool(stmt, 11, e.locked)
	sqlite.bind_str(stmt, 12, e.scan_status if len(e.scan_status) > 0 else "clean")
	sqlite.bind_str(stmt, 13, e.role)
	sqlite.bind_bool(stmt, 14, e.shared)
	sqlite.bind_str(stmt, 15, e.shared_root_id)
	sqlite.bind_str(stmt, 16, e.owner_email)
	if int(sqlite.step(stmt)) != sqlite.DONE {
		return "upsert remote_tree failed"
	}
	return ""
}

delete_remote_entry :: proc(s: ^State_DB, node_id: string) -> string {
	stmt, err := sqlite.prepare(s.db, "DELETE FROM remote_tree WHERE node_id = ?;")
	if err != "" {
		return err
	}
	defer sqlite.finalize(stmt)
	sqlite.bind_str(stmt, 1, node_id)
	if int(sqlite.step(stmt)) != sqlite.DONE {
		return "delete remote_tree failed"
	}
	return ""
}

load_remote_tree :: proc(s: ^State_DB, allocator := context.allocator) -> (out: [dynamic]Remote_Entry, err: string) {
	out = make([dynamic]Remote_Entry, allocator)
	stmt, perr := sqlite.prepare(s.db, "SELECT node_id, parent_id, path, name, is_folder, version_id, sha256, size, modified, app, locked, scan_status, role, shared, shared_root_id, owner_email FROM remote_tree ORDER BY path ASC;")
	if perr != "" {
		return out, perr
	}
	defer sqlite.finalize(stmt)

	for int(sqlite.step(stmt)) == sqlite.ROW {
		append(&out, Remote_Entry{
			node_id        = sqlite.col_str(stmt, 0, allocator),
			parent_id      = sqlite.col_str(stmt, 1, allocator),
			path           = sqlite.col_str(stmt, 2, allocator),
			name           = sqlite.col_str(stmt, 3, allocator),
			is_folder      = sqlite.col_bool(stmt, 4),
			version_id     = sqlite.col_str(stmt, 5, allocator),
			sha256         = sqlite.col_str(stmt, 6, allocator),
			size           = sqlite.col_i64(stmt, 7),
			modified       = sqlite.col_str(stmt, 8, allocator),
			app            = sqlite.col_str(stmt, 9, allocator),
			locked         = sqlite.col_bool(stmt, 10),
			scan_status    = sqlite.col_str(stmt, 11, allocator),
			role           = sqlite.col_str(stmt, 12, allocator),
			shared         = sqlite.col_bool(stmt, 13),
			shared_root_id = sqlite.col_str(stmt, 14, allocator),
			owner_email    = sqlite.col_str(stmt, 15, allocator),
		})
	}
	return out, ""
}

// disambiguate_shared_top_name appends the owner label (or short node_id) when
// two top-level shared items share the same name under "Shared with me/".
@(private = "file")
disambiguate_shared_top_name :: proc(name, owner_email, node_id: string, allocator := context.temp_allocator) -> string {
	tag := owner_email
	if at := strings.index_byte(tag, '@'); at > 0 {
		tag = tag[:at]
	}
	if len(tag) == 0 {
		tag = node_id[:min(8, len(node_id))]
	}
	dot := strings.last_index_byte(name, '.')
	if dot > 0 {
		return fmt.aprintf("%s (%s)%s", name[:dot], tag, name[dot:], allocator = allocator)
	}
	return fmt.aprintf("%s (%s)", name, tag, allocator = allocator)
}

// rebuild_remote_paths reconstructs canonical relative paths for every entry in
// remote_tree from (node_id, parent_id, name) rooted at root_id (or under
// "Shared with me" for shared items rooted at SHARED_VIRTUAL_ROOT_ID), dropping
// any orphaned entries whose ancestor was trashed/deleted/revoked.
rebuild_remote_paths :: proc(entries: ^[dynamic]Remote_Entry, root_id: string, allocator := context.allocator) {
	by_id := make(map[string]int, len(entries) * 2 + 1, context.temp_allocator)
	for e, idx in entries {
		by_id[e.node_id] = idx
	}

	// Detect colliding top-level shared item names under "Shared with me/".
	shared_name_counts := make(map[string]int, 16, context.temp_allocator)
	for e in entries {
		if e.parent_id == SHARED_VIRTUAL_ROOT_ID && len(e.name) > 0 {
			lower := strings.to_lower(e.name, context.temp_allocator)
			shared_name_counts[lower] = shared_name_counts[lower] + 1
		}
	}
	shared_top_name := make(map[string]string, 16, context.temp_allocator)
	for e in entries {
		if e.parent_id == SHARED_VIRTUAL_ROOT_ID && len(e.name) > 0 {
			lower := strings.to_lower(e.name, context.temp_allocator)
			if shared_name_counts[lower] > 1 {
				shared_top_name[e.node_id] = disambiguate_shared_top_name(e.name, e.owner_email, e.node_id, context.temp_allocator)
			} else {
				shared_top_name[e.node_id] = e.name
			}
		}
	}

	resolved := make([dynamic]Remote_Entry, 0, len(entries), allocator)
	for e in entries {
		if len(e.name) == 0 {
			continue
		}
		// Walk ancestors up to root_id, SHARED_VIRTUAL_ROOT_ID, or empty parent_id.
		parts := make([dynamic]string, 0, 8, context.temp_allocator)
		self_name := shared_top_name[e.node_id] if e.parent_id == SHARED_VIRTUAL_ROOT_ID else e.name
		append(&parts, self_name)
		cur_parent := e.parent_id
		valid := true
		for depth := 0; depth < 64; depth += 1 {
			if len(cur_parent) == 0 || cur_parent == root_id {
				break
			}
			if cur_parent == SHARED_VIRTUAL_ROOT_ID {
				append(&parts, SHARED_FOLDER_NAME)
				break
			}
			pidx, found := by_id[cur_parent]
			if !found {
				// Ancestor was trashed, deleted, or revoked: subtree is not active.
				valid = false
				break
			}
			pe := entries[pidx]
			if len(pe.name) > 0 {
				pname := shared_top_name[pe.node_id] if pe.parent_id == SHARED_VIRTUAL_ROOT_ID else pe.name
				append(&parts, pname)
			}
			cur_parent = pe.parent_id
		}
		if !valid {
			continue
		}
		// Reverse parts to form root-down POSIX path.
		b := strings.builder_make(context.temp_allocator)
		for i := len(parts) - 1; i >= 0; i -= 1 {
			if i < len(parts) - 1 {
				strings.write_byte(&b, '/')
			}
			strings.write_string(&b, parts[i])
		}
		re := e
		re.path = strings.clone(strings.to_string(b), allocator)
		append(&resolved, re)
	}

	clear(entries)
	for re in resolved {
		append(entries, re)
	}
	delete(resolved)
}

// --- agreed_tree helpers ---

upsert_agreed_entry :: proc(s: ^State_DB, e: Agreed_Entry) -> string {
	stmt, err := sqlite.prepare(s.db, `
		INSERT INTO agreed_tree (node_id, parent_id, path, name, is_folder, version_id, sha256, size, local_mtime_ns, local_inode, app, locked, role, shared, shared_root_id)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(node_id) DO UPDATE SET
			parent_id = excluded.parent_id,
			path = excluded.path,
			name = excluded.name,
			is_folder = excluded.is_folder,
			version_id = excluded.version_id,
			sha256 = excluded.sha256,
			size = excluded.size,
			local_mtime_ns = excluded.local_mtime_ns,
			local_inode = excluded.local_inode,
			app = excluded.app,
			locked = excluded.locked,
			role = excluded.role,
			shared = excluded.shared,
			shared_root_id = excluded.shared_root_id;`)
	if err != "" {
		return err
	}
	defer sqlite.finalize(stmt)
	sqlite.bind_str(stmt, 1, e.node_id)
	sqlite.bind_str(stmt, 2, e.parent_id)
	sqlite.bind_str(stmt, 3, e.path)
	sqlite.bind_str(stmt, 4, e.name)
	sqlite.bind_bool(stmt, 5, e.is_folder)
	sqlite.bind_str(stmt, 6, e.version_id)
	sqlite.bind_str(stmt, 7, e.sha256)
	sqlite.bind_i64(stmt, 8, e.size)
	sqlite.bind_i64(stmt, 9, e.local_mtime_ns)
	sqlite.bind_i64(stmt, 10, i64(e.local_inode))
	sqlite.bind_str(stmt, 11, e.app)
	sqlite.bind_bool(stmt, 12, e.locked)
	sqlite.bind_str(stmt, 13, e.role)
	sqlite.bind_bool(stmt, 14, e.shared)
	sqlite.bind_str(stmt, 15, e.shared_root_id)
	if int(sqlite.step(stmt)) != sqlite.DONE {
		return "upsert agreed_tree failed"
	}
	return ""
}

delete_agreed_entry :: proc(s: ^State_DB, node_id: string) -> string {
	stmt, err := sqlite.prepare(s.db, "DELETE FROM agreed_tree WHERE node_id = ?;")
	if err != "" {
		return err
	}
	defer sqlite.finalize(stmt)
	sqlite.bind_str(stmt, 1, node_id)
	if int(sqlite.step(stmt)) != sqlite.DONE {
		return "delete agreed_tree failed"
	}
	return ""
}

load_agreed_tree :: proc(s: ^State_DB, allocator := context.allocator) -> (out: [dynamic]Agreed_Entry, err: string) {
	out = make([dynamic]Agreed_Entry, allocator)
	stmt, perr := sqlite.prepare(s.db, "SELECT node_id, parent_id, path, name, is_folder, version_id, sha256, size, local_mtime_ns, local_inode, app, locked, role, shared, shared_root_id FROM agreed_tree ORDER BY path ASC;")
	if perr != "" {
		return out, perr
	}
	defer sqlite.finalize(stmt)

	for int(sqlite.step(stmt)) == sqlite.ROW {
		append(&out, Agreed_Entry{
			node_id        = sqlite.col_str(stmt, 0, allocator),
			parent_id      = sqlite.col_str(stmt, 1, allocator),
			path           = sqlite.col_str(stmt, 2, allocator),
			name           = sqlite.col_str(stmt, 3, allocator),
			is_folder      = sqlite.col_bool(stmt, 4),
			version_id     = sqlite.col_str(stmt, 5, allocator),
			sha256         = sqlite.col_str(stmt, 6, allocator),
			size           = sqlite.col_i64(stmt, 7),
			local_mtime_ns = sqlite.col_i64(stmt, 8),
			local_inode    = u64(sqlite.col_i64(stmt, 9)),
			app            = sqlite.col_str(stmt, 10, allocator),
			locked         = sqlite.col_bool(stmt, 11),
			role           = sqlite.col_str(stmt, 12, allocator),
			shared         = sqlite.col_bool(stmt, 13),
			shared_root_id = sqlite.col_str(stmt, 14, allocator),
		})
	}
	return out, ""
}

// --- conflicts helpers ---

record_conflict :: proc(s: ^State_DB, path, conflict_path, node_id, created_at: string) -> string {
	stmt, err := sqlite.prepare(s.db, "INSERT INTO conflicts (path, conflict_path, node_id, created_at) VALUES (?, ?, ?, ?);")
	if err != "" {
		return err
	}
	defer sqlite.finalize(stmt)
	sqlite.bind_str(stmt, 1, path)
	sqlite.bind_str(stmt, 2, conflict_path)
	sqlite.bind_str(stmt, 3, node_id)
	sqlite.bind_str(stmt, 4, created_at)
	if int(sqlite.step(stmt)) != sqlite.DONE {
		return "insert conflict failed"
	}
	return ""
}

list_conflicts :: proc(s: ^State_DB, allocator := context.allocator) -> (out: [dynamic]Conflict_Record, err: string) {
	out = make([dynamic]Conflict_Record, allocator)
	stmt, perr := sqlite.prepare(s.db, "SELECT id, path, conflict_path, node_id, created_at FROM conflicts ORDER BY id DESC;")
	if perr != "" {
		return out, perr
	}
	defer sqlite.finalize(stmt)

	for int(sqlite.step(stmt)) == sqlite.ROW {
		append(&out, Conflict_Record{
			id            = sqlite.col_i64(stmt, 0),
			path          = sqlite.col_str(stmt, 1, allocator),
			conflict_path = sqlite.col_str(stmt, 2, allocator),
			node_id       = sqlite.col_str(stmt, 3, allocator),
			created_at    = sqlite.col_str(stmt, 4, allocator),
		})
	}
	return out, ""
}
