package engine

// Core data types for the VisiDrive three-tree sync engine.
//
// Three trees live in SQLite:
//   1. local_tree  — what is currently on disk in ~/VisiDrive
//   2. remote_tree — what is currently on the server (from snapshot + /api/changes)
//   3. agreed_tree — what both sides last agreed on
//
// Every reconciliation decision compares local and remote against agreed,
// never local clocks, so renames are told apart from delete+create and real
// conflicts are never silently lost.

SHARED_FOLDER_NAME     :: "Shared with me"
SHARED_VIRTUAL_ROOT_ID :: "shared"
RECOVERED_FOLDER_NAME  :: "Recovered local copies"

Local_Entry :: struct {
	path:       string, // relative POSIX path (no leading or trailing slash, e.g. "Docs/report.pdf" or "Docs")
	name:       string,
	is_folder:  bool,
	size:       i64,
	mtime_ns:   i64,
	inode:      u64,
	sha256:     string, // lowercase 64-hex for files; empty for folders
	stable:     bool,   // false while size/mtime is still changing on disk
	dehydrated: bool,   // true when Windows Cloud Files placeholder has no local data bytes yet
}

Remote_Entry :: struct {
	node_id:        string,
	parent_id:      string,
	path:           string, // reconstructed relative POSIX path (no trailing slash)
	name:           string,
	is_folder:      bool,
	version_id:     string,
	sha256:         string,
	size:           i64,
	modified:       string,
	app:            string, // "grid", "write", "deck", "sign", or ""
	locked:         bool,
	scan_status:    string, // "clean" or "too_large"
	role:           string, // "", "viewer", "commenter", "editor"
	shared:         bool,
	shared_root_id: string,
	owner_email:    string,
}

Agreed_Entry :: struct {
	node_id:        string,
	parent_id:      string,
	path:           string,
	name:           string,
	is_folder:      bool,
	version_id:     string,
	sha256:         string,
	size:           i64,
	local_mtime_ns: i64,
	local_inode:    u64,
	app:            string,
	locked:         bool,
	role:           string,
	shared:         bool,
	shared_root_id: string,
}

Conflict_Record :: struct {
	id:            i64,
	path:          string,
	conflict_path: string,
	node_id:       string,
	created_at:    string,
}

Action_Kind :: enum {
	Remote_Mkdir,     // create folder on server
	Upload_New,       // upload new file (If-None-Match: *)
	Upload_Update,    // upload new version of existing node (If-Match: expected_version_id)
	Remote_Move,      // move/rename existing node by node_id with expected parent/name
	Remote_Trash,     // trash existing node by node_id with expected version_id
	Local_Mkdir,      // create folder on disk
	Download_File,    // download remote file atomically to disk
	Write_Shortcut,   // write read-only shortcut file for linked app item (.sheet/.vwrite/.visideck)
	Local_Move,       // move/rename existing file or folder on disk
	Local_Delete,     // remove local file/folder (only when content matches agreed)
	Revoke_Local,     // remove revoked shared file/folder locally without trashing or bulk-delete prompt
	Resolve_Conflict, // move local file to conflicted copy, upload it, download remote to original path
	Mark_Agreed,      // both sides already match; record in agreed_tree without transfer
}

Sync_Action :: struct {
	kind:                Action_Kind,
	node_id:             string,
	parent_id:           string,
	path:                string, // primary/target relative path
	old_path:            string, // source path for moves
	conflict_path:       string, // conflicted or rescued copy path
	expected_version_id: string,
	expected_parent_id:  string,
	expected_name:       string,
	new_name:            string,
	is_folder:           bool,
	sha256:              string,
	size:                i64,
	version_id:          string,
	modified:            string,
	app:                 string,
	role:                string,
	shared:              bool,
	shared_root_id:      string,
	read_only:           bool,
	local_only_copy:     bool,
}

Reconcile_Plan :: struct {
	actions:              [dynamic]Sync_Action,
	bulk_delete_paused:   bool,
	bulk_delete_reason:   string,
	pending_delete_count: int,
}

// Cloud_Files_Hooks abstracts OS-native online-only placeholders (Windows Cloud
// Files API / cldapi.dll) so the core sync engine stays OS-independent and
// simulation-testable while supporting 0-byte placeholders and Explorer badges.
Cloud_Files_Hooks :: struct {
	ctx:                          rawptr,
	active:                       bool,
	is_dehydrated:                proc(ctx: rawptr, full_path: string) -> (dehydrated: bool, node_id: string, sha256: string),
	is_pinned_offline:            proc(ctx: rawptr, full_path: string) -> bool,
	create_or_update_placeholder: proc(ctx: rawptr, sync_dir, rel_path, node_id, version_id, sha256: string, size: i64, modified: string, read_only: bool) -> string,
	mark_in_sync:                 proc(ctx: rawptr, full_path, node_id, version_id, sha256: string) -> string,
}

Engine_Config :: struct {
	sync_dir:              string,
	device_name:           string,
	drive_origin:          string, // e.g. https://drive.visioffice.app
	bulk_delete_threshold: int,    // default 500
	allow_bulk_delete:     bool,   // user must explicitly approve bulk deletes
	today_date:            string, // YYYY-MM-DD (used for deterministic conflict copy names)
	cloud:                 Cloud_Files_Hooks,
}

DEFAULT_BULK_DELETE_THRESHOLD :: 500

// Remote change event returned by /api/changes.
Change_Event :: struct {
	seq:        i64,
	kind:       string, // create, update, rename, move, trash, restore, delete
	node_id:    string,
	parent_id:  string,
	name:       string,
	path:       string,
	old_path:   string,
	folder:     bool,
	version_id: string,
	sha256:     string,
	size:       i64,
	modified:   string,
	app:        string,
}

Snapshot_Result :: struct {
	cursor:  i64,
	root_id: string,
	entries: [dynamic]Remote_Entry,
	err:     string,
}

Changes_Result :: struct {
	cursor:  i64,
	reset:   bool,
	changes: [dynamic]Change_Event,
	err:     string,
}

Write_Result :: struct {
	ok:         bool,
	conflict:   bool, // HTTP 409 precondition failure
	quota_full: bool, // HTTP 413
	refused:    bool, // HTTP 422 virus or 409 locked
	node_id:    string,
	parent_id:  string,
	version_id: string,
	sha256:     string,
	size:       i64,
	modified:   string,
	err:        string,
}

Download_Result :: struct {
	ok:   bool,
	data: []byte, // populated when downloading into memory (sim) or empty when dest_path used
	err:  string,
}

// Transport abstracts VisiDrive's HTTP API so the exact same Sync_Engine runs
// against both the real server (packages/api) and deterministic simulation.
Transport :: struct {
	ctx:            rawptr,
	fetch_snapshot: proc(ctx: rawptr) -> Snapshot_Result,
	fetch_changes:  proc(ctx: rawptr, since: i64) -> Changes_Result,
	mkdir:          proc(ctx: rawptr, rel_path: string) -> Write_Result,
	upload_new:     proc(ctx: rawptr, rel_path: string, local_file_path: string, sha256: string, size: i64) -> Write_Result,
	upload_update:  proc(ctx: rawptr, node_id: string, rel_path: string, local_file_path: string, sha256: string, size: i64, expected_version_id: string) -> Write_Result,
	move_node:      proc(ctx: rawptr, node_id: string, expected_parent_id: string, expected_name: string, target_parent_id: string, target_name: string) -> Write_Result,
	trash_node:     proc(ctx: rawptr, node_id: string, expected_version_id: string) -> Write_Result,
	download_file:  proc(ctx: rawptr, node_id: string, rel_path: string, version_id: string, dest_path: string) -> Download_Result,
}

Sync_Stats :: struct {
	uploaded:           int,
	downloaded:         int,
	moved_remote:       int,
	moved_local:        int,
	trashed_remote:     int,
	deleted_local:      int,
	conflicts_resolved: int,
	errors:             int,
	had_conflict_retry: bool,
	bulk_delete_paused: bool,
	bulk_delete_reason: string,
}

destroy_plan :: proc(plan: ^Reconcile_Plan) {
	for a in plan.actions {
		delete(a.node_id)
		delete(a.parent_id)
		delete(a.path)
		delete(a.old_path)
		delete(a.conflict_path)
		delete(a.expected_version_id)
		delete(a.expected_parent_id)
		delete(a.expected_name)
		delete(a.new_name)
		delete(a.sha256)
		delete(a.version_id)
		delete(a.modified)
		delete(a.app)
		delete(a.role)
		delete(a.shared_root_id)
	}
	delete(plan.actions)
	delete(plan.bulk_delete_reason)
	plan^ = {}
}

destroy_local_entry :: proc(e: Local_Entry) {
	delete(e.path)
	delete(e.name)
	delete(e.sha256)
}

destroy_remote_entry :: proc(e: Remote_Entry) {
	delete(e.node_id)
	delete(e.parent_id)
	delete(e.path)
	delete(e.name)
	delete(e.version_id)
	delete(e.sha256)
	delete(e.modified)
	delete(e.app)
	delete(e.scan_status)
	delete(e.role)
	delete(e.shared_root_id)
	delete(e.owner_email)
}

destroy_agreed_entry :: proc(e: Agreed_Entry) {
	delete(e.node_id)
	delete(e.parent_id)
	delete(e.path)
	delete(e.name)
	delete(e.version_id)
	delete(e.sha256)
	delete(e.app)
	delete(e.role)
	delete(e.shared_root_id)
}
