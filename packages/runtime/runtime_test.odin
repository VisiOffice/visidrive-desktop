package syncruntime

import "core:fmt"
import "core:os"
import "core:testing"
import "visidrive:engine"

@(test)
test_credentials_and_prefs_roundtrip :: proc(t: ^testing.T) {
	tmp := fmt.tprintf("/tmp/visidrive-runtime-test-%d", os.get_pid())
	_ = os.remove_all(tmp)
	defer _ = os.remove_all(tmp)

	old_xdg, had_xdg := os.lookup_env("XDG_CONFIG_HOME", context.temp_allocator)
	_ = os.set_env("XDG_CONFIG_HOME", tmp)
	defer {
		if had_xdg {
			_ = os.set_env("XDG_CONFIG_HOME", old_xdg)
		} else {
			_ = os.unset_env("XDG_CONFIG_HOME")
		}
	}

	_, ok0 := load_credentials(context.temp_allocator)
	testing.expect(t, !ok0, "should not be signed in initially")

	creds := Credentials{
		device_id    = "dev_123",
		token        = "vd_secret_tok",
		device_name  = "ThinkPad",
		api_origin   = "https://drive.visioffice.app",
		drive_origin = "https://drive.visioffice.app",
		sync_dir     = "/tmp/VisiDrive",
	}
	err := save_credentials(creds)
	testing.expect_value(t, err, "")

	loaded, ok1 := load_credentials(context.temp_allocator)
	testing.expect(t, ok1, "should load saved credentials")
	testing.expect_value(t, loaded.device_id, "dev_123")
	testing.expect_value(t, loaded.token, "vd_secret_tok")
	testing.expect_value(t, loaded.device_name, "ThinkPad")
	testing.expect_value(t, loaded.sync_dir, "/tmp/VisiDrive")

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
