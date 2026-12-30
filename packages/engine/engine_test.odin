package engine

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

@(test)
test_ignored_names_and_paths :: proc(t: ^testing.T) {
	testing.expect(t, is_ignored_name(".DS_Store"))
	testing.expect(t, is_ignored_name("Thumbs.db"))
	testing.expect(t, is_ignored_name("thumbs.db"))
	testing.expect(t, is_ignored_name("desktop.ini"))
	testing.expect(t, is_ignored_name("~$Budget.xlsx"))
	testing.expect(t, is_ignored_name("draft.tmp"))
	testing.expect(t, is_ignored_name(".visidrive-tmp-abcd"))
	testing.expect(t, !is_ignored_name("report.pdf"))
	testing.expect(t, !is_ignored_name(".env"))

	testing.expect(t, is_ignored_path("Docs/.DS_Store"))
	testing.expect(t, is_ignored_path("Work/~$plan.docx"))
	testing.expect(t, !is_ignored_path("Docs/report.pdf"))
}

@(test)
test_conflict_copy_naming :: proc(t: ^testing.T) {
	c1 := conflict_copy_name("Report.pdf", "Robert's ThinkPad", "2026-12-29", 0, context.temp_allocator)
	testing.expect_value(t, c1, "Report (Robert's ThinkPad conflicted copy 2026-12-29).pdf")

	c2 := conflict_copy_name("Work/Q4/Notes.md", "MacBook", "2026-12-29", 1, context.temp_allocator)
	testing.expect_value(t, c2, "Work/Q4/Notes (MacBook conflicted copy 2026-12-29 2).md")

	c3 := conflict_copy_name("README", "ThinkPad", "2026-12-29", 0, context.temp_allocator)
	testing.expect_value(t, c3, "README (ThinkPad conflicted copy 2026-12-29)")
}

@(test)
test_cross_platform_warnings :: proc(t: ^testing.T) {
	_, w1 := has_cross_platform_warning("Docs/CON.txt")
	testing.expect(t, w1)
	_, w2 := has_cross_platform_warning("Docs/bad:name.txt")
	testing.expect(t, w2)
	_, w3 := has_cross_platform_warning("Docs/trailing.")
	testing.expect(t, w3)
	_, w4 := has_cross_platform_warning("Docs/Normal Report 2026.pdf")
	testing.expect(t, !w4)
}

@(test)
test_reconcile_detects_local_rename_and_two_sided_conflict :: proc(t: ^testing.T) {
	sum_v1 := sha256_bytes(transmute([]byte)string("hello v1"), context.temp_allocator)
	sum_v2 := sha256_bytes(transmute([]byte)string("hello v2 remote"), context.temp_allocator)
	sum_v3 := sha256_bytes(transmute([]byte)string("hello v3 local"), context.temp_allocator)

	cfg := Engine_Config{
		device_name           = "ThinkPad",
		today_date            = "2026-12-29",
		bulk_delete_threshold = 500,
	}

	// 1. Local rename detected via inode match (no delete+upload!).
	agreed := []Agreed_Entry{
		{node_id = "n1", parent_id = "root", path = "old.txt", name = "old.txt", version_id = "v1", sha256 = sum_v1, size = 8, local_inode = 999},
	}
	remote := []Remote_Entry{
		{node_id = "n1", parent_id = "root", path = "old.txt", name = "old.txt", version_id = "v1", sha256 = sum_v1, size = 8},
	}
	local := []Local_Entry{
		{path = "renamed.txt", name = "renamed.txt", size = 8, inode = 999, sha256 = sum_v1, stable = true},
	}
	plan := plan_reconcile(local, remote, agreed, cfg)
	defer destroy_plan(&plan)
	testing.expect_value(t, len(plan.actions), 1)
	testing.expect_value(t, plan.actions[0].kind, Action_Kind.Remote_Move)
	testing.expect_value(t, plan.actions[0].node_id, "n1")
	testing.expect_value(t, plan.actions[0].new_name, "renamed.txt")

	// 2. Two-sided edit produces Resolve_Conflict with proper conflicted copy name.
	remote_edited := []Remote_Entry{
		{node_id = "n1", parent_id = "root", path = "old.txt", name = "old.txt", version_id = "v2", sha256 = sum_v2, size = 15},
	}
	local_edited := []Local_Entry{
		{path = "old.txt", name = "old.txt", size = 14, inode = 999, sha256 = sum_v3, stable = true},
	}
	plan2 := plan_reconcile(local_edited, remote_edited, agreed, cfg)
	defer destroy_plan(&plan2)
	testing.expect_value(t, len(plan2.actions), 1)
	testing.expect_value(t, plan2.actions[0].kind, Action_Kind.Resolve_Conflict)
	testing.expect_value(t, plan2.actions[0].conflict_path, "old (ThinkPad conflicted copy 2026-12-29).txt")

	// 3. Server delete never deletes locally modified file -> Upload_New instead!
	plan3 := plan_reconcile(local_edited, nil, agreed, cfg)
	defer destroy_plan(&plan3)
	testing.expect_value(t, len(plan3.actions), 1)
	testing.expect_value(t, plan3.actions[0].kind, Action_Kind.Upload_New)
	testing.expect_value(t, plan3.actions[0].path, "old.txt")

	// 4. Local delete never discards newer remote edit -> Download_File instead!
	plan4 := plan_reconcile(nil, remote_edited, agreed, cfg)
	defer destroy_plan(&plan4)
	testing.expect_value(t, len(plan4.actions), 1)
	testing.expect_value(t, plan4.actions[0].kind, Action_Kind.Download_File)
	testing.expect_value(t, plan4.actions[0].path, "old.txt")

	// 5. Unstable file (still being written) is skipped.
	local_unstable := []Local_Entry{
		{path = "old.txt", name = "old.txt", size = 14, inode = 999, sha256 = sum_v3, stable = false},
	}
	plan5 := plan_reconcile(local_unstable, remote, agreed, cfg)
	defer destroy_plan(&plan5)
	testing.expect_value(t, len(plan5.actions), 0)
}

@(test)
test_bulk_delete_guard_pauses_top_level_folder_and_large_deletes :: proc(t: ^testing.T) {
	cfg := Engine_Config{
		device_name           = "ThinkPad",
		today_date            = "2026-12-29",
		bulk_delete_threshold = 3,
		allow_bulk_delete     = false,
	}

	// Top-level folder deleted locally -> paused!
	agreed_dir := []Agreed_Entry{
		{node_id = "d1", parent_id = "root", path = "Projects", name = "Projects", is_folder = true},
	}
	remote_dir := []Remote_Entry{
		{node_id = "d1", parent_id = "root", path = "Projects", name = "Projects", is_folder = true},
	}
	plan := plan_reconcile(nil, remote_dir, agreed_dir, cfg)
	defer destroy_plan(&plan)
	testing.expect(t, plan.bulk_delete_paused)
	testing.expect_value(t, len(plan.actions), 0)

	// Once user approves allow_bulk_delete = true, Remote_Trash proceeds.
	cfg_ok := cfg
	cfg_ok.allow_bulk_delete = true
	plan_ok := plan_reconcile(nil, remote_dir, agreed_dir, cfg_ok)
	defer destroy_plan(&plan_ok)
	testing.expect(t, !plan_ok.bulk_delete_paused)
	testing.expect_value(t, len(plan_ok.actions), 1)
	testing.expect_value(t, plan_ok.actions[0].kind, Action_Kind.Remote_Trash)

	// Deleting > threshold (4 > 3) files pauses!
	sum := sha256_bytes(transmute([]byte)string("x"), context.temp_allocator)
	agreed_many := make([dynamic]Agreed_Entry, 0, 4, context.temp_allocator)
	remote_many := make([dynamic]Remote_Entry, 0, 4, context.temp_allocator)
	for i := 0; i < 4; i += 1 {
		id := fmt.tprintf("n%d", i)
		p := fmt.tprintf("f%d.txt", i)
		append(&agreed_many, Agreed_Entry{node_id = id, parent_id = "root", path = p, name = p, version_id = "v1", sha256 = sum, size = 1})
		append(&remote_many, Remote_Entry{node_id = id, parent_id = "root", path = p, name = p, version_id = "v1", sha256 = sum, size = 1})
	}
	plan_many := plan_reconcile(nil, remote_many[:], agreed_many[:], cfg)
	defer destroy_plan(&plan_many)
	testing.expect(t, plan_many.bulk_delete_paused)
	testing.expect_value(t, plan_many.pending_delete_count, 4)
	testing.expect_value(t, len(plan_many.actions), 0)
}

@(test)
test_state_db_three_trees_and_atomic_write :: proc(t: ^testing.T) {
	tmp_dir, terr := os.make_directory_temp("", "visidrive-engine-test-*", context.temp_allocator)
	testing.expect_value(t, terr, nil)
	defer os.remove_all(tmp_dir)

	db_path := os_join(tmp_dir, "state.db", context.temp_allocator)
	s, serr := open_state_db(db_path)
	testing.expect_value(t, serr, "")
	defer close_state_db(&s)

	testing.expect_value(t, set_cursor(&s, 42), "")
	c, ok := get_cursor(&s)
	testing.expect(t, ok)
	testing.expect_value(t, c, i64(42))

	sync_dir := os_join(tmp_dir, "VisiDrive", context.temp_allocator)
	testing.expect_value(t, write_file_atomic(sync_dir, "Docs/hello.txt", transmute([]byte)string("atomic content")), "")

	entries, scerr := scan_local_disk(sync_dir, nil, 0, context.temp_allocator)
	testing.expect_value(t, scerr, "")
	testing.expect_value(t, len(entries), 2) // "Docs" and "Docs/hello.txt"

	testing.expect_value(t, replace_local_tree(&s, entries[:]), "")
	loaded, lerr := load_local_tree(&s, context.temp_allocator)
	testing.expect_value(t, lerr, "")
	testing.expect_value(t, len(loaded), 2)
}

@(test)
test_linked_cloud_files_write_shortcuts_not_downloads :: proc(t: ^testing.T) {
	cfg := Engine_Config{
		device_name           = "rdo",
		drive_origin          = "https://drive.visioffice.app",
		today_date            = "2026-12-29",
		bulk_delete_threshold = 500,
	}

	remote := []Remote_Entry{
		{node_id = "n-sheet", parent_id = "root", path = "VisiGrid/Budget.sheet", name = "Budget.sheet", app = "grid"},
		{node_id = "n-write", parent_id = "root", path = "VisiWrite/Notes.vwrite", name = "Notes.vwrite", app = "write"},
		{node_id = "n-deck", parent_id = "root", path = "VisiDeck/Pitch.visideck", name = "Pitch.visideck", app = "deck"},
		{node_id = "n-file", parent_id = "root", path = "Archive/Local.visideck", name = "Local.visideck", version_id = "v1", sha256 = sha256_bytes(transmute([]byte)string("deckbytes"), context.temp_allocator), size = 9},
	}

	plan := plan_reconcile(nil, remote, nil, cfg)
	defer destroy_plan(&plan)
	testing.expect_value(t, len(plan.actions), 4)

	shortcut_count := 0
	download_count := 0
	for a in plan.actions {
		if a.kind == .Write_Shortcut {
			shortcut_count += 1
		} else if a.kind == .Download_File {
			download_count += 1
			testing.expect_value(t, a.path, "Archive/Local.visideck")
		}
	}
	testing.expect_value(t, shortcut_count, 3)
	testing.expect_value(t, download_count, 1)

	// Re-reconciling after shortcuts exist on disk and in agreed_tree produces 0 actions.
	body := shortcut_file_contents(cfg.drive_origin, "n-sheet", "grid", context.temp_allocator)
	testing.expect_value(t, body, "{\"url\":\"https://drive.visioffice.app/?item=n-sheet\",\"node_id\":\"n-sheet\",\"app\":\"grid\"}\n")
	sum := sha256_bytes(transmute([]byte)body, context.temp_allocator)
	agreed := []Agreed_Entry{
		{node_id = "n-sheet", parent_id = "root", path = "VisiGrid/Budget.sheet", name = "Budget.sheet", sha256 = sum, size = i64(len(body)), app = "grid"},
	}
	local := []Local_Entry{
		{path = "VisiGrid/Budget.sheet", name = "Budget.sheet", sha256 = sum, size = i64(len(body)), stable = true},
	}
	plan2 := plan_reconcile(local, remote[:1], agreed, cfg)
	defer destroy_plan(&plan2)
	testing.expect_value(t, len(plan2.actions), 0)
}

@(test)
test_shared_with_me_paths_readonly_and_revocation :: proc(t: ^testing.T) {
	// 1. rebuild_remote_paths mounts shared items under "Shared with me/" and
	//    disambiguates colliding top-level names from different owners.
	entries := make([dynamic]Remote_Entry, 0, 4, context.temp_allocator)
	append(&entries, Remote_Entry{node_id = "sh-dir", parent_id = SHARED_VIRTUAL_ROOT_ID, name = "Team", is_folder = true, role = "viewer", shared = true, shared_root_id = "sh-dir", owner_email = "alice@example.com"})
	append(&entries, Remote_Entry{node_id = "sh-child", parent_id = "sh-dir", name = "Plan.pdf", is_folder = false, role = "viewer", shared = true, shared_root_id = "sh-dir", owner_email = "alice@example.com"})
	append(&entries, Remote_Entry{node_id = "sh-a", parent_id = SHARED_VIRTUAL_ROOT_ID, name = "Budget.xlsx", is_folder = false, role = "viewer", shared = true, shared_root_id = "sh-a", owner_email = "alice@example.com"})
	append(&entries, Remote_Entry{node_id = "sh-b", parent_id = SHARED_VIRTUAL_ROOT_ID, name = "Budget.xlsx", is_folder = false, role = "editor", shared = true, shared_root_id = "sh-b", owner_email = "bob@example.com"})

	rebuild_remote_paths(&entries, "root-1", context.temp_allocator)
	testing.expect_value(t, len(entries), 4)
	by_id := make(map[string]string, 8, context.temp_allocator)
	for e in entries {
		by_id[e.node_id] = e.path
	}
	testing.expect_value(t, by_id["sh-dir"], "Shared with me/Team")
	testing.expect_value(t, by_id["sh-child"], "Shared with me/Team/Plan.pdf")
	testing.expect_value(t, by_id["sh-a"], "Shared with me/Budget (alice).xlsx")
	testing.expect_value(t, by_id["sh-b"], "Shared with me/Budget (bob).xlsx")

	// 2. Viewer local edit on a shared file rescues locally (never uploads to My Drive),
	//    and untracked local files inside "Shared with me/" are never uploaded.
	sum_orig := sha256_bytes(transmute([]byte)string("server-v1"), context.temp_allocator)
	sum_edit := sha256_bytes(transmute([]byte)string("local-edit"), context.temp_allocator)
	cfg := Engine_Config{
		device_name           = "rdo",
		today_date            = "2026-12-29",
		bulk_delete_threshold = 2,
		allow_bulk_delete     = false,
	}
	agreed := []Agreed_Entry{
		{node_id = "sh-child", parent_id = "sh-dir", path = "Shared with me/Team/Plan.pdf", name = "Plan.pdf", version_id = "v1", sha256 = sum_orig, size = 9, role = "viewer", shared = true, shared_root_id = "sh-dir"},
	}
	remote := []Remote_Entry{
		{node_id = "sh-child", parent_id = "sh-dir", path = "Shared with me/Team/Plan.pdf", name = "Plan.pdf", version_id = "v1", sha256 = sum_orig, size = 9, role = "viewer", shared = true, shared_root_id = "sh-dir"},
	}
	local := []Local_Entry{
		{path = "Shared with me", name = "Shared with me", is_folder = true, stable = true},
		{path = "Shared with me/Team/Plan.pdf", name = "Plan.pdf", sha256 = sum_edit, size = 10, stable = true},
		{path = "Shared with me/rogue.txt", name = "rogue.txt", sha256 = sum_edit, size = 10, stable = true},
	}
	plan_edit := plan_reconcile(local, remote, agreed, cfg)
	defer destroy_plan(&plan_edit)
	testing.expect_value(t, len(plan_edit.actions), 1)
	testing.expect_value(t, plan_edit.actions[0].kind, Action_Kind.Resolve_Conflict)
	testing.expect(t, plan_edit.actions[0].local_only_copy)
	testing.expect(t, plan_edit.actions[0].read_only)
	testing.expect_value(t, plan_edit.actions[0].conflict_path, "Recovered local copies/Team/Plan (rdo conflicted copy 2026-12-29).pdf")

	// 3. Revoking access (member.left / unshare) removes many shared files cleanly via
	//    Revoke_Local without triggering bulk-delete pause or Remote_Trash, and rescues
	//    locally edited shared files!
	revoked_agreed := make([dynamic]Agreed_Entry, 0, 5, context.temp_allocator)
	revoked_local := make([dynamic]Local_Entry, 0, 5, context.temp_allocator)
	append(&revoked_agreed, Agreed_Entry{node_id = "sh-dir", parent_id = SHARED_VIRTUAL_ROOT_ID, path = "Shared with me/Team", name = "Team", is_folder = true, role = "viewer", shared = true, shared_root_id = "sh-dir"})
	append(&revoked_local, Local_Entry{path = "Shared with me/Team", name = "Team", is_folder = true, stable = true})
	for i in 0 ..< 4 {
		nid := fmt.tprintf("sh-f%d", i)
		p := fmt.tprintf("Shared with me/Team/f%d.txt", i)
		n := fmt.tprintf("f%d.txt", i)
		append(&revoked_agreed, Agreed_Entry{node_id = nid, parent_id = "sh-dir", path = p, name = n, version_id = "v1", sha256 = sum_orig, size = 9, role = "viewer", shared = true, shared_root_id = "sh-dir"})
		// Mark f0 as locally modified; f1..f3 unchanged.
		append(&revoked_local, Local_Entry{path = p, name = n, sha256 = sum_edit if i == 0 else sum_orig, size = 10 if i == 0 else 9, stable = true})
	}
	// Remote is now empty (access revoked): even though 5 items exceed threshold=2,
	// bulk_delete_paused must stay false and all actions must be Revoke_Local!
	plan_rev := plan_reconcile(revoked_local[:], nil, revoked_agreed[:], cfg)
	defer destroy_plan(&plan_rev)
	testing.expect(t, !plan_rev.bulk_delete_paused, "access revocation must never trigger bulk-delete pause")
	testing.expect_value(t, len(plan_rev.actions), 5)
	rescued_count := 0
	for act in plan_rev.actions {
		testing.expect_value(t, act.kind, Action_Kind.Revoke_Local)
		if len(act.conflict_path) > 0 {
			rescued_count += 1
		}
	}
	testing.expect_value(t, rescued_count, 1)
	// Bottom-up order: files revoked before parent folder "Shared with me/Team".
	testing.expect_value(t, plan_rev.actions[4].path, "Shared with me/Team")
	testing.expect(t, plan_rev.actions[4].is_folder)
}

@(test)
test_windows_paths_and_readonly_replace :: proc(t: ^testing.T) {
	testing.expect_value(t, normalize_rel_path("\\VisiGrid\\Q1\\Budget.sheet\\", context.temp_allocator), "VisiGrid/Q1/Budget.sheet")

	tmp_dir, terr := os.make_directory_temp("", "visidrive-ro-test-*", context.temp_allocator)
	testing.expect_value(t, terr, nil)
	defer {
		clear_read_only_recursive(tmp_dir)
		_ = os.remove_all(tmp_dir)
	}

	// Write a file, mark read-only, then overwrite atomically and remove cleanly
	// (critical on Windows where MoveFileExW/DeleteFileW fail on FILE_ATTRIBUTE_READONLY).
	testing.expect_value(t, write_file_atomic(tmp_dir, "Shared with me/Budget.sheet", transmute([]byte)string("v1")), "")
	full := os_join(tmp_dir, "Shared with me/Budget.sheet", context.temp_allocator)
	set_file_read_only(full, true)

	testing.expect_value(t, write_file_atomic(tmp_dir, "Shared with me/Budget.sheet", transmute([]byte)string("v2")), "")
	set_file_read_only(full, true)
	testing.expect_value(t, remove_local_entry(tmp_dir, "Shared with me", true), "")
	testing.expect(t, !os.exists(full), "read-only tree should be removed cleanly")
}

@(test)
test_online_only_placeholders_and_hydration_lifecycle :: proc(t: ^testing.T) {
	tmp_dir, terr := os.make_directory_temp("", "visidrive-cf-test-*", context.temp_allocator)
	testing.expect_value(t, terr, nil)
	defer _ = os.remove_all(tmp_dir)

	sync_dir := os_join(tmp_dir, "VisiDrive", context.temp_allocator)
	db_path := os_join(tmp_dir, "state.db", context.temp_allocator)

	Mock_CF :: struct {
		placeholders: map[string]struct{node_id, version_id, sha256: string, dehydrated, pinned: bool},
		downloads:    int,
		in_sync_hits: int,
		remote_body:  string,
		remote_ver:   string,
		remote_gone:  bool,
		dirty:        bool,
	}

	m := Mock_CF{
		placeholders = make(map[string]struct{node_id, version_id, sha256: string, dehydrated, pinned: bool}),
		remote_body  = "remote-v1-content-large-file",
		remote_ver   = "v1",
	}
	defer {
		for k, v in m.placeholders {
			delete(k)
			delete(v.sha256)
		}
		delete(m.placeholders)
	}

	transport := Transport{
		ctx = &m,
		fetch_snapshot = proc(ctx: rawptr) -> Snapshot_Result {
			mc := (^Mock_CF)(ctx)
			mc.dirty = false
			entries := make([dynamic]Remote_Entry, 0, 2, context.temp_allocator)
			if !mc.remote_gone {
				sum := sha256_bytes(transmute([]byte)mc.remote_body, context.temp_allocator)
				append(&entries, Remote_Entry{
					node_id    = "n-big",
					parent_id  = "root",
					path       = "Demo.mp4",
					name       = "Demo.mp4",
					version_id = mc.remote_ver,
					sha256     = sum,
					size       = i64(len(mc.remote_body)),
				})
			}
			return Snapshot_Result{cursor = 1, root_id = "root", entries = entries}
		},
		fetch_changes = proc(ctx: rawptr, since: i64) -> Changes_Result {
			mc := (^Mock_CF)(ctx)
			if mc.dirty {
				mc.dirty = false
				return Changes_Result{cursor = since, reset = true}
			}
			return Changes_Result{cursor = since}
		},
		download_file = proc(ctx: rawptr, node_id, rel_path, version_id, dest_path: string) -> Download_Result {
			mc := (^Mock_CF)(ctx)
			mc.downloads += 1
			_ = os.write_entire_file(dest_path, transmute([]byte)mc.remote_body)
			return Download_Result{ok = true}
		},
	}

	cloud_hooks := Cloud_Files_Hooks{
		ctx    = &m,
		active = true,
		is_dehydrated = proc(ctx: rawptr, full_path: string) -> (bool, string, string) {
			mc := (^Mock_CF)(ctx)
			if st, ok := mc.placeholders[full_path]; ok && st.dehydrated {
				return true, st.node_id, st.sha256
			}
			return false, "", ""
		},
		is_pinned_offline = proc(ctx: rawptr, full_path: string) -> bool {
			mc := (^Mock_CF)(ctx)
			if st, ok := mc.placeholders[full_path]; ok {
				return st.pinned
			}
			return false
		},
		create_or_update_placeholder = proc(ctx: rawptr, sync_dir, rel_path, node_id, version_id, sha256: string, size: i64, modified: string, read_only: bool) -> string {
			mc := (^Mock_CF)(ctx)
			// Write 0-byte stub on disk to emulate NTFS dehydrated placeholder.
			if err := write_file_atomic(sync_dir, rel_path, nil); err != "" {
				return err
			}
			full := os_join(sync_dir, rel_path, context.temp_allocator)
			if prev, exists := mc.placeholders[full]; exists {
				delete(prev.sha256)
				mc.placeholders[full] = {node_id = node_id, version_id = version_id, sha256 = strings.clone(sha256), dehydrated = true}
			} else {
				mc.placeholders[strings.clone(full)] = {node_id = node_id, version_id = version_id, sha256 = strings.clone(sha256), dehydrated = true}
			}
			return ""
		},
		mark_in_sync = proc(ctx: rawptr, full_path, node_id, version_id, sha256: string) -> string {
			mc := (^Mock_CF)(ctx)
			mc.in_sync_hits += 1
			if st, ok := mc.placeholders[full_path]; ok {
				delete(st.sha256)
				st.dehydrated = false
				st.sha256 = strings.clone(sha256)
				mc.placeholders[full_path] = st
			}
			return ""
		},
	}

	cfg := Engine_Config{sync_dir = sync_dir, device_name = "WinBox", cloud = cloud_hooks}
	eng, eerr := init_engine(db_path, cfg, transport)
	testing.expect_value(t, eerr, "")
	defer destroy_engine(&eng)

	// 1. Initial sync creates a 0-byte placeholder with ZERO network downloads!
	st1, err1 := sync_once(&eng, 0)
	testing.expect_value(t, err1, "")
	testing.expect_value(t, st1.downloaded, 1)
	testing.expect_value(t, m.downloads, 0)

	// 2. Second sync scans disk without hydrating or falsely conflicting!
	st2, err2 := sync_once(&eng, 0)
	testing.expect_value(t, err2, "")
	testing.expect_value(t, st2.uploaded, 0)
	testing.expect_value(t, st2.downloaded, 0)
	testing.expect_value(t, st2.conflicts_resolved, 0)
	testing.expect_value(t, m.downloads, 0)

	// 3. Remote updates while dehydrated -> updates placeholder in place, still 0 downloads!
	m.remote_body = "remote-v2-updated-content"
	m.remote_ver = "v2"
	m.dirty = true
	st3, err3 := sync_once(&eng, 0)
	testing.expect_value(t, err3, "")
	testing.expect_value(t, st3.downloaded, 1)
	testing.expect_value(t, m.downloads, 0)

	// 4. User hydrates/pins file locally; next remote update downloads real bytes & calls mark_in_sync!
	full := os_join(sync_dir, "Demo.mp4", context.temp_allocator)
	for k, v in m.placeholders {
		if k == full {
			nv := v
			nv.dehydrated = false
			nv.pinned = true
			m.placeholders[k] = nv
		}
	}
	_ = os.write_entire_file(full, transmute([]byte)m.remote_body)
	m.remote_body = "remote-v3-hydrated-update"
	m.remote_ver = "v3"
	m.dirty = true
	st4, err4 := sync_once(&eng, 0)
	testing.expect_value(t, err4, "")
	testing.expect_value(t, st4.downloaded, 1)
	testing.expect_value(t, m.downloads, 1)
	testing.expect(t, m.in_sync_hits >= 1, "hydrated update should mark file in-sync")

	// 5. Remote delete removes file cleanly.
	m.remote_gone = true
	m.dirty = true
	st5, err5 := sync_once(&eng, 0)
	testing.expect_value(t, err5, "")
	testing.expect_value(t, st5.deleted_local, 1)
	testing.expect(t, !os.exists(full), "deleted remote file should be removed locally")
}
