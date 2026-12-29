package main

import "core:testing"
import rt "visidrive:runtime"

@(test)
test_status_summary_and_tray_helpers :: proc(t: ^testing.T) {
	// Signed out
	s0 := rt.Daemon_Snapshot{signed_in = false, phase = .Signed_Out}
	st0 := compute_status_summary(s0, false, 1000, context.temp_allocator)
	testing.expect_value(t, st0.headline, "Not signed in")
	testing.expect_value(t, st0.dot, Status_Dot.Muted)
	testing.expect_value(t, compute_tray_tooltip(s0, false, context.temp_allocator), "VisiDrive — Not signed in")
	testing.expect(t, !needs_tray_alert(s0), "signed out should not alert tray")

	// Signing in
	st_in := compute_status_summary(s0, true, 1000, context.temp_allocator)
	testing.expect_value(t, st_in.dot, Status_Dot.Syncing)

	// Idle / up to date
	s_idle := rt.Daemon_Snapshot{
		signed_in      = true,
		phase          = .Idle,
		tracked_count  = 42,
		last_sync_unix = 995,
		sync_dir       = "/home/user/VisiDrive",
	}
	st_idle := compute_status_summary(s_idle, false, 1000, context.temp_allocator)
	testing.expect_value(t, st_idle.headline, "Up to date")
	testing.expect_value(t, st_idle.subtitle, "Last synced Just now · 42 tracked")
	testing.expect_value(t, st_idle.dot, Status_Dot.Ok)
	testing.expect_value(t, compute_tray_tooltip(s_idle, false, context.temp_allocator), "VisiDrive — Up to date (42 items)")
	testing.expect(t, !needs_tray_alert(s_idle), "idle should not alert tray")

	// Bulk delete paused triggers alert
	s_bd := rt.Daemon_Snapshot{
		signed_in          = true,
		phase              = .Bulk_Delete_Paused,
		bulk_delete_reason = "30 local deletions exceed threshold 25",
	}
	st_bd := compute_status_summary(s_bd, false, 1000, context.temp_allocator)
	testing.expect_value(t, st_bd.dot, Status_Dot.Warning)
	testing.expect(t, needs_tray_alert(s_bd), "bulk delete pause should alert tray")

	// Error triggers alert
	s_err := rt.Daemon_Snapshot{
		signed_in  = true,
		phase      = .Error,
		last_error = "network timeout",
	}
	st_err := compute_status_summary(s_err, false, 1000, context.temp_allocator)
	testing.expect_value(t, st_err.dot, Status_Dot.Error)
	testing.expect(t, needs_tray_alert(s_err), "error should alert tray")

	// Storage fraction clamping
	testing.expect_value(t, storage_usage_fraction(0, 100), f32(0))
	testing.expect_value(t, storage_usage_fraction(50, 100), f32(0.5))
	testing.expect_value(t, storage_usage_fraction(200, 100), f32(1.0))
	testing.expect_value(t, storage_usage_fraction(10, 0), f32(0))

	// Truncation
	testing.expect_value(t, truncate_display("short.txt", 20, context.temp_allocator), "short.txt")
	testing.expect_value(t, truncate_display("very-long-filename.txt", 12, context.temp_allocator), "very-long...")
}
