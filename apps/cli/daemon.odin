package main

import "core:fmt"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"
import "visidrive:api"
import "visidrive:engine"

// Dual-trigger Linux sync daemon:
//   - Remote trigger: dedicated long-poll thread calling GET /api/sync/wait
//   - Local trigger:  Linux inotify watcher on ~/VisiDrive with debounce
//   - Safety net:     periodic full scan every 60 seconds (handles sleep/overflow)

Daemon_Signals :: struct {
	client:       api.Client,
	stop:         bool,
	remote_dirty: bool,
	cursor:       i64,
}

@(private = "file")
remote_wait_worker :: proc(raw: rawptr) {
	sig := (^Daemon_Signals)(raw)
	backoff_secs := 2
	for !sync.atomic_load(&sig.stop) {
		defer free_all(context.temp_allocator)
		since := sync.atomic_load(&sig.cursor)
		resp, err := api.wait_changes(&sig.client, since, 55)
		if err != "" {
			time.sleep(time.Duration(backoff_secs) * time.Second)
			backoff_secs = min(backoff_secs * 2, 30)
			continue
		}
		backoff_secs = 2
		if resp.changed || resp.reset {
			sync.atomic_store(&sig.remote_dirty, true)
		}
	}
}

run_daemon :: proc(creds: Credentials, allow_bulk_delete: bool) -> int {
	ddir := data_dir()
	if !os.exists(ddir) {
		_ = os.make_directory_all(ddir)
	}
	client := client_from_creds(creds)
	cfg := engine.Engine_Config{
		sync_dir              = creds.sync_dir,
		device_name           = creds.device_name,
		bulk_delete_threshold = engine.DEFAULT_BULK_DELETE_THRESHOLD,
		allow_bulk_delete     = allow_bulk_delete,
	}
	eng, eerr := engine.init_engine(state_db_path(), cfg, api.as_transport(&client))
	if eerr != "" {
		fmt.eprintf("Failed to open sync state: %s\n", eerr)
		return 1
	}
	defer engine.destroy_engine(&eng)

	watcher, werr := watcher_init(creds.sync_dir)
	if werr != "" {
		fmt.eprintf("Failed to start inotify watcher: %s\n", werr)
		return 1
	}
	defer watcher_destroy(&watcher)

	fmt.printf("VisiDrive daemon watching %s (server: %s)\n", creds.sync_dir, creds.api_origin)

	// Initial sync pass before starting the long-poll worker so cursor is initialized.
	run_and_log_sync(&eng, 0)

	sig := new(Daemon_Signals)
	sig.client = client
	cur, _ := engine.get_cursor(&eng.state)
	sync.atomic_store(&sig.cursor, cur)

	wait_thr := thread.create_and_start_with_data(sig, remote_wait_worker)
	defer {
		sync.atomic_store(&sig.stop, true)
		if wait_thr != nil {
			thread.destroy(wait_thr)
		}
		free(sig)
	}

	last_full_scan := time.now()
	local_dirty := false
	local_dirty_since := time.now()
	const_debounce := 500 * time.Millisecond
	const_periodic := 60 * time.Second
	const_settle_ns := i64(1_000_000_000) // 1s stability window for in-progress writes

	for {
		free_all(context.temp_allocator)
		if watcher_poll(&watcher, 500) {
			if !local_dirty {
				local_dirty_since = time.now()
			}
			local_dirty = true
		}

		remote_dirty := sync.atomic_exchange(&sig.remote_dirty, false)
		now := time.now()
		periodic_due := time.diff(last_full_scan, now) >= const_periodic
		local_ready := local_dirty && time.diff(local_dirty_since, now) >= const_debounce

		if remote_dirty || local_ready || periodic_due {
			local_dirty = false
			last_full_scan = now
			run_and_log_sync(&eng, const_settle_ns)
			new_cur, _ := engine.get_cursor(&eng.state)
			sync.atomic_store(&sig.cursor, new_cur)
		}
	}
	return 0
}

run_and_log_sync :: proc(eng: ^engine.Sync_Engine, settle_ns: i64) {
	stats, err := engine.sync_once(eng, settle_ns)
	if err != "" {
		fmt.eprintf("[sync error] %s\n", err)
		return
	}
	if stats.bulk_delete_paused {
		fmt.eprintf("[sync paused] %s (re-run with --allow-bulk-delete to approve)\n", stats.bulk_delete_reason)
	}
	total := stats.uploaded + stats.downloaded + stats.moved_remote + stats.moved_local +
		stats.trashed_remote + stats.deleted_local + stats.conflicts_resolved
	if total > 0 || stats.errors > 0 {
		fmt.printf(
			"[sync] up=%d down=%d mv_r=%d mv_l=%d trash=%d del=%d conflicts=%d errs=%d\n",
			stats.uploaded,
			stats.downloaded,
			stats.moved_remote,
			stats.moved_local,
			stats.trashed_remote,
			stats.deleted_local,
			stats.conflicts_resolved,
			stats.errors,
		)
	}
}
