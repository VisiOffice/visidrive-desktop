package syncruntime

import "core:fmt"
import "core:os"
import "core:testing"
import "visidrive:engine"

@(test)
test_credentials_and_prefs_roundtrip :: proc(t: ^testing.T) {
	tmp, terr := os.make_directory_temp("", "visidrive-runtime-test-*", context.temp_allocator)
	testing.expect_value(t, terr, nil)
	defer _ = os.remove_all(tmp)

	old_cfg, had_cfg := os.lookup_env("VISIDRIVE_CONFIG_DIR", context.temp_allocator)
	_ = os.set_env("VISIDRIVE_CONFIG_DIR", tmp)
	defer {
		if had_cfg {
			_ = os.set_env("VISIDRIVE_CONFIG_DIR", old_cfg)
		} else {
			_ = os.unset_env("VISIDRIVE_CONFIG_DIR")
		}
	}

	_, ok0 := load_credentials(context.temp_allocator)
	testing.expect(t, !ok0, "should not be signed in initially")

	sample_sync := engine.os_join(tmp, "VisiDrive", context.temp_allocator)
	creds := Credentials{
		device_id    = "dev_123",
		token        = "vd_secret_tok",
		device_name  = "ThinkPad",
		api_origin   = "https://drive.visioffice.app",
		drive_origin = "https://drive.visioffice.app",
		sync_dir     = sample_sync,
	}
	err := save_credentials(creds)
	testing.expect_value(t, err, "")

	loaded, ok1 := load_credentials(context.temp_allocator)
	testing.expect(t, ok1, "should load saved credentials")
	testing.expect_value(t, loaded.device_id, "dev_123")
	testing.expect_value(t, loaded.token, "vd_secret_tok")
	testing.expect_value(t, loaded.device_name, "ThinkPad")
	testing.expect_value(t, loaded.sync_dir, sample_sync)

	delete_credentials()
	_, ok2 := load_credentials(context.temp_allocator)
	testing.expect(t, !ok2, "credentials should be deleted")

	// Prefs roundtrip
	p0 := load_prefs()
	testing.expect_value(t, p0.close_to_tray, true)
	testing.expect_value(t, p0.start_minimized, false)

	perr := save_prefs({close_to_tray = false, start_minimized = true})
	testing.expect_value(t, perr, "")
	p1 := load_prefs()
	testing.expect_value(t, p1.close_to_tray, false)
	testing.expect_value(t, p1.start_minimized, true)
}

@(test)
test_activity_ring_and_formatters :: proc(t: ^testing.T) {
	list := make([dynamic]Activity_Entry)
	defer {
		for a in list {
			delete(a.summary)
		}
		delete(list)
	}
	for i in 0 ..< MAX_ACTIVITY_ENTRIES + 5 {
		push_activity(&list, Activity_Entry{
			timestamp = i64(1000 + i),
			summary   = fmt.tprintf("entry %d", i),
		})
	}
	testing.expect_value(t, len(list), MAX_ACTIVITY_ENTRIES)
	testing.expect_value(t, list[0].timestamp, i64(1000 + MAX_ACTIVITY_ENTRIES + 4))

	testing.expect_value(t, format_bytes(512, context.temp_allocator), "512 B")
	testing.expect_value(t, format_bytes(2048, context.temp_allocator), "2.0 KB")
	testing.expect_value(t, format_bytes(5 * 1024 * 1024, context.temp_allocator), "5.0 MB")
	testing.expect_value(t, format_bytes(2 * 1024 * 1024 * 1024, context.temp_allocator), "2.00 GB")

	testing.expect_value(t, format_relative_time(0, 1000, context.temp_allocator), "Never")
	testing.expect_value(t, format_relative_time(995, 1000, context.temp_allocator), "Just now")
	testing.expect_value(t, format_relative_time(955, 1000, context.temp_allocator), "45s ago")
	testing.expect_value(t, format_relative_time(700, 1000, context.temp_allocator), "5m ago")

	summary := format_sync_summary(engine.Sync_Stats{uploaded = 2, downloaded = 1, conflicts_resolved = 1}, context.temp_allocator)
	testing.expect_value(t, summary, "2 uploaded, 1 downloaded, 1 conflict")
}

@(test)
test_shortcut_parsing_and_drive_urls :: proc(t: ^testing.T) {
	tmp, terr := os.make_directory_temp("", "visidrive-links-test-*", context.temp_allocator)
	testing.expect_value(t, terr, nil)
	defer _ = os.remove_all(tmp)

	sync_dir := engine.os_join(tmp, "VisiDrive", context.temp_allocator)
	db_path := engine.os_join(tmp, "state.db", context.temp_allocator)

	sheet_body := engine.shortcut_file_contents("https://drive.visioffice.app", "node-sheet-1", "grid", context.temp_allocator)
	testing.expect_value(t, engine.write_file_atomic(sync_dir, "VisiGrid/Budget.sheet", transmute([]byte)sheet_body), "")

	// Track a regular file and folder in state.db.
	s, serr := engine.open_state_db(db_path)
	testing.expect_value(t, serr, "")
	testing.expect_value(t, engine.upsert_agreed_entry(&s, engine.Agreed_Entry{
		node_id   = "node-pdf-1",
		parent_id = "root",
		path      = "Reports/Q4 Report.pdf",
		name      = "Q4 Report.pdf",
		is_folder = false,
	}), "")
	testing.expect_value(t, engine.upsert_agreed_entry(&s, engine.Agreed_Entry{
		node_id   = "node-dir-1",
		parent_id = "root",
		path      = "Reports",
		name      = "Reports",
		is_folder = true,
	}), "")
	engine.close_state_db(&s)

	// Resolve shortcut file directly by full path (works even before DB lookup).
	sheet_full := engine.os_join(sync_dir, "VisiGrid/Budget.sheet", context.temp_allocator)
	t1, ok1 := resolve_sync_target(sheet_full, sync_dir, db_path, context.temp_allocator)
	testing.expect(t, ok1)
	testing.expect_value(t, t1.rel_path, "VisiGrid/Budget.sheet")
	testing.expect_value(t, t1.node_id, "node-sheet-1")
	testing.expect_value(t, t1.app, "grid")
	testing.expect_value(t, t1.shortcut_url, "https://drive.visioffice.app/?item=node-sheet-1")

	// Resolve regular file by Drive-relative path.
	t2, ok2 := resolve_sync_target("Reports/Q4 Report.pdf", sync_dir, db_path, context.temp_allocator)
	testing.expect(t, ok2)
	testing.expect_value(t, t2.node_id, "node-pdf-1")
	testing.expect_value(t, t2.is_folder, false)
	testing.expect_value(t, drive_item_url("https://drive.visioffice.app/", t2.node_id, context.temp_allocator), "https://drive.visioffice.app/?item=node-pdf-1")
	testing.expect_value(t, drive_share_url("https://drive.visioffice.app/", t2.rel_path, false, context.temp_allocator), "https://drive.visioffice.app/?share=Reports%2FQ4%20Report.pdf")

	// Folder share URL appends trailing slash.
	t3, ok3 := resolve_sync_target("Reports", sync_dir, db_path, context.temp_allocator)
	testing.expect(t, ok3)
	testing.expect_value(t, t3.is_folder, true)
	testing.expect_value(t, drive_share_url("https://drive.visioffice.app", t3.rel_path, t3.is_folder, context.temp_allocator), "https://drive.visioffice.app/?share=Reports%2F")
}

@(test)
test_native_watcher_detects_new_file :: proc(t: ^testing.T) {
	tmp, terr := os.make_directory_temp("", "visidrive-watch-test-*", context.temp_allocator)
	testing.expect_value(t, terr, nil)
	defer _ = os.remove_all(tmp)

	w, werr := watcher_init(tmp)
	testing.expect_value(t, werr, "")
	defer watcher_destroy(&w)

	target := engine.os_join(tmp, "hello.txt", context.temp_allocator)
	testing.expect_value(t, os.write_entire_file(target, transmute([]byte)string("hello")), nil)

	detected := false
	for _ in 0 ..< 15 {
		if watcher_poll(&w, 100) {
			detected = true
			break
		}
	}
	testing.expect(t, detected, "native filesystem watcher should detect newly created file")
}
