package syncruntime

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "visidrive:api"
import "visidrive:cloudfiles"
import "visidrive:engine"

// Embeddable, observable dual-trigger sync daemon shared by both the CLI
// (`visidrive daemon`) and the Dagda desktop app (`visidrive-desktop`).
//
// Triggers:
//   - Remote: long-poll worker calling GET /api/sync/wait
//   - Local:  Linux inotify watcher on ~/VisiDrive with debounce
//   - Manual: daemon_trigger_sync / daemon_approve_bulk_delete
//   - Safety: periodic full scan every 60s (handles suspend/resume & overflows)

MAX_ACTIVITY_ENTRIES :: 32

Sync_Phase :: enum u8 {
	Signed_Out,
	Idle,
	Syncing,
	Paused,
	Bulk_Delete_Paused,
	Error,
}

Activity_Entry :: struct {
	timestamp:  i64,
	summary:    string,
	uploaded:   int,
	downloaded: int,
	moved:      int,
	trashed:    int,
	conflicts:  int,
	errors:     int,
}

Conflict_View :: struct {
	id:            i64,
	path:          string,
	conflict_path: string,
	created_at:    string,
}

Daemon_Snapshot :: struct {
	phase:              Sync_Phase,
	signed_in:          bool,
	device_id:          string,
	device_name:        string,
	api_origin:         string,
	drive_origin:       string,
	sync_dir:           string,
	used_bytes:         i64,
	quota_bytes:        i64,
	has_quota:          bool,
	tracked_count:      int,
	cursor:             i64,
	has_cursor:         bool,
	last_sync_unix:     i64,
	last_error:         string,
	bulk_delete_reason: string,
	activities:         []Activity_Entry,
	conflicts:          []Conflict_View,
}

Change_Callback :: #type proc(user_data: rawptr)
Log_Callback :: #type proc(user_data: rawptr, line: string)

@(private = "file")
Remote_Wait_Signals :: struct {
	client:       api.Client,
	stop:         bool,
	remote_dirty: bool,
	cursor:       i64,
}

Sync_Daemon :: struct {
	mu:                 sync.Mutex,
	creds:              Credentials,
	signed_in:          bool,
	allow_bulk_default: bool,
	paused:             bool,
	phase:              Sync_Phase,

	used_bytes:         i64,
	quota_bytes:        i64,
	has_quota:          bool,
	tracked_count:      int,
	cursor:             i64,
	has_cursor:         bool,
	last_sync_unix:     i64,
	last_error:         string,
	bulk_delete_reason: string,
	activities:         [dynamic]Activity_Entry,
	conflicts:          [dynamic]Conflict_View,

	stop_flag:          bool,
	sync_now_flag:      bool,
	allow_bulk_once:    bool,
	running:            bool,
	worker_thr:         ^thread.Thread,

	on_change:          Change_Callback,
	on_change_ud:       rawptr,
	on_log:             Log_Callback,
	on_log_ud:          rawptr,
}

daemon_init :: proc(
	d: ^Sync_Daemon,
	on_change: Change_Callback = nil,
	on_change_ud: rawptr = nil,
	on_log: Log_Callback = nil,
	on_log_ud: rawptr = nil,
) {
	d^ = {}
	d.phase = .Signed_Out
	d.activities = make([dynamic]Activity_Entry)
	d.conflicts = make([dynamic]Conflict_View)
	d.on_change = on_change
	d.on_change_ud = on_change_ud
	d.on_log = on_log
	d.on_log_ud = on_log_ud
}

daemon_destroy :: proc(d: ^Sync_Daemon) {
	daemon_stop(d)
	sync.mutex_lock(&d.mu)
	destroy_credentials(&d.creds)
	delete(d.last_error)
	delete(d.bulk_delete_reason)
	for a in d.activities {
		delete(a.summary)
	}
	delete(d.activities)
	for c in d.conflicts {
		delete(c.path)
		delete(c.conflict_path)
		delete(c.created_at)
	}
	delete(d.conflicts)
	sync.mutex_unlock(&d.mu)
	d^ = {}
}

daemon_start :: proc(d: ^Sync_Daemon, creds: Credentials, allow_bulk_delete := false) {
	daemon_stop(d)

	sync.mutex_lock(&d.mu)
	destroy_credentials(&d.creds)
	d.creds = clone_credentials(creds)
	d.signed_in = len(creds.token) > 0
	d.allow_bulk_default = allow_bulk_delete
	d.paused = false
	d.phase = .Syncing if d.signed_in else .Signed_Out
	delete(d.last_error)
	d.last_error = ""
	delete(d.bulk_delete_reason)
	d.bulk_delete_reason = ""
	sync.atomic_store(&d.stop_flag, false)
	sync.atomic_store(&d.sync_now_flag, true)
	sync.atomic_store(&d.allow_bulk_once, allow_bulk_delete)
	d.running = d.signed_in
	if d.signed_in {
		d.worker_thr = thread.create_and_start_with_data(d, daemon_worker_proc)
	}
	sync.mutex_unlock(&d.mu)

	notify_change(d)
}

daemon_stop :: proc(d: ^Sync_Daemon) {
	sync.atomic_store(&d.stop_flag, true)
	sync.mutex_lock(&d.mu)
	thr := d.worker_thr
	d.worker_thr = nil
	d.running = false
	sync.mutex_unlock(&d.mu)
	if thr != nil {
		thread.join(thr)
		thread.destroy(thr)
	}
}

daemon_set_signed_out :: proc(d: ^Sync_Daemon) {
	daemon_stop(d)
	sync.mutex_lock(&d.mu)
	destroy_credentials(&d.creds)
	d.signed_in = false
	d.paused = false
	d.phase = .Signed_Out
	d.has_quota = false
	d.used_bytes = 0
	d.quota_bytes = 0
	d.tracked_count = 0
	d.has_cursor = false
	d.cursor = 0
	d.last_sync_unix = 0
	delete(d.last_error)
	d.last_error = ""
	delete(d.bulk_delete_reason)
	d.bulk_delete_reason = ""
	for a in d.activities {
		delete(a.summary)
	}
	clear(&d.activities)
	for c in d.conflicts {
		delete(c.path)
		delete(c.conflict_path)
		delete(c.created_at)
	}
	clear(&d.conflicts)
	sync.mutex_unlock(&d.mu)
	notify_change(d)
}

daemon_trigger_sync :: proc(d: ^Sync_Daemon) {
	sync.atomic_store(&d.sync_now_flag, true)
}

daemon_approve_bulk_delete :: proc(d: ^Sync_Daemon) {
	sync.atomic_store(&d.allow_bulk_once, true)
	sync.atomic_store(&d.sync_now_flag, true)
}

daemon_set_paused :: proc(d: ^Sync_Daemon, paused: bool) {
	sync.mutex_lock(&d.mu)
	d.paused = paused
	if d.signed_in {
		if paused {
			d.phase = .Paused
		} else {
			d.phase = .Idle
		}
	}
	sync.mutex_unlock(&d.mu)

	// Persist pause state to SQLite so CLI `visidrive status` stays in sync.
	ddir := data_dir()
	if !os.exists(ddir) {
		_ = os.make_directory_all(ddir)
	}
	if s, serr := engine.open_state_db(state_db_path()); serr == "" {
		_ = engine.set_paused(&s, paused)
		engine.close_state_db(&s)
	}
	if !paused {
		sync.atomic_store(&d.sync_now_flag, true)
	}
	notify_change(d)
}

daemon_snapshot :: proc(d: ^Sync_Daemon, allocator := context.allocator) -> Daemon_Snapshot {
	sync.mutex_lock(&d.mu)
	defer sync.mutex_unlock(&d.mu)

	acts := make([]Activity_Entry, len(d.activities), allocator)
	for a, i in d.activities {
		acts[i] = a
		acts[i].summary = strings.clone(a.summary, allocator)
	}
	confs := make([]Conflict_View, len(d.conflicts), allocator)
	for c, i in d.conflicts {
		confs[i] = {
			id            = c.id,
			path          = strings.clone(c.path, allocator),
			conflict_path = strings.clone(c.conflict_path, allocator),
			created_at    = strings.clone(c.created_at, allocator),
		}
	}

	return {
		phase              = d.phase,
		signed_in          = d.signed_in,
		device_id          = strings.clone(d.creds.device_id, allocator),
		device_name        = strings.clone(d.creds.device_name, allocator),
		api_origin         = strings.clone(d.creds.api_origin, allocator),
		drive_origin       = strings.clone(d.creds.drive_origin, allocator),
		sync_dir           = strings.clone(d.creds.sync_dir, allocator),
		used_bytes         = d.used_bytes,
		quota_bytes        = d.quota_bytes,
		has_quota          = d.has_quota,
		tracked_count      = d.tracked_count,
		cursor             = d.cursor,
		has_cursor         = d.has_cursor,
		last_sync_unix     = d.last_sync_unix,
		last_error         = strings.clone(d.last_error, allocator),
		bulk_delete_reason = strings.clone(d.bulk_delete_reason, allocator),
		activities         = acts,
		conflicts          = confs,
	}
}

destroy_snapshot :: proc(s: ^Daemon_Snapshot, allocator := context.allocator) {
	delete(s.device_id, allocator)
	delete(s.device_name, allocator)
	delete(s.api_origin, allocator)
	delete(s.drive_origin, allocator)
	delete(s.sync_dir, allocator)
	delete(s.last_error, allocator)
	delete(s.bulk_delete_reason, allocator)
	for a in s.activities {
		delete(a.summary, allocator)
	}
	delete(s.activities, allocator)
	for c in s.conflicts {
		delete(c.path, allocator)
		delete(c.conflict_path, allocator)
		delete(c.created_at, allocator)
	}
	delete(s.conflicts, allocator)
	s^ = {}
}

// run_daemon_blocking runs the daemon in the foreground until process exit (used by CLI).
run_daemon_blocking :: proc(creds: Credentials, allow_bulk_delete: bool) -> int {
	d: Sync_Daemon
	daemon_init(&d, on_log = proc(_: rawptr, line: string) {
		fmt.println(line)
	})
	defer daemon_destroy(&d)

	fmt.printf("VisiDrive daemon watching %s (server: %s)\n", creds.sync_dir, creds.api_origin)
	daemon_start(&d, creds, allow_bulk_delete)
	if d.worker_thr != nil {
		thread.join(d.worker_thr)
	}
	return 0
}

// push_activity prepends an activity entry (newest first), keeping at most MAX_ACTIVITY_ENTRIES.
push_activity :: proc(list: ^[dynamic]Activity_Entry, entry: Activity_Entry) {
	cloned := entry
	cloned.summary = strings.clone(entry.summary)
	inject_at(list, 0, cloned)
	for len(list^) > MAX_ACTIVITY_ENTRIES {
		last := pop(list)
		delete(last.summary)
	}
}

// daemon_seed_demo populates representative signed-in state without touching disk or network.
daemon_seed_demo :: proc(d: ^Sync_Daemon) {
	sync.mutex_lock(&d.mu)
	defer sync.mutex_unlock(&d.mu)
	now := time.to_unix_seconds(time.now())
	destroy_credentials(&d.creds)
	d.creds = clone_credentials({
		device_id    = "dev_demo_linux01",
		token        = "demo",
		device_name  = "omarchy-workstation",
		api_origin   = api.DEFAULT_API_ORIGIN,
		drive_origin = api.DEFAULT_DRIVE_ORIGIN,
		sync_dir     = default_sync_dir(context.temp_allocator),
	})
	d.signed_in = true
	d.phase = .Idle
	d.used_bytes = 14_820_000_000
	d.quota_bytes = 50_000_000_000
	d.has_quota = true
	d.tracked_count = 184
	d.cursor = 412
	d.has_cursor = true
	d.last_sync_unix = now - 14
	push_activity(&d.activities, {timestamp = now - 3600, summary = "12 downloaded", downloaded = 12})
	push_activity(&d.activities, {timestamp = now - 420, summary = "2 uploaded, 1 moved", uploaded = 2, moved = 1})
	push_activity(&d.activities, {timestamp = now - 14, summary = "1 uploaded", uploaded = 1})
	append(&d.conflicts, Conflict_View{
		id            = 1,
		path          = strings.clone("Notes/Q1-Plan.md"),
		conflict_path = strings.clone("Notes/Q1-Plan (conflicted copy omarchy 2026-12-29).md"),
		created_at    = strings.clone("2026-12-29T14:30:00Z"),
	})
}

@(private = "file")
notify_change :: proc(d: ^Sync_Daemon) {
	if d.on_change != nil {
		d.on_change(d.on_change_ud)
	}
}

@(private = "file")
emit_log :: proc(d: ^Sync_Daemon, line: string) {
	if d.on_log != nil {
		d.on_log(d.on_log_ud, line)
	}
}

@(private = "file")
remote_wait_worker :: proc(raw: rawptr) {
	sig := (^Remote_Wait_Signals)(raw)
	backoff_secs := 2
	for !sync.atomic_load(&sig.stop) {
		defer free_all(context.temp_allocator)
		since := sync.atomic_load(&sig.cursor)
		// Short wait timeout (15s) so clean shutdown doesn't block for a full minute.
		resp, err := api.wait_changes(&sig.client, since, 15)
		if sync.atomic_load(&sig.stop) {
			break
		}
		if err != "" {
			// Sleep in small increments so stop_flag is observed quickly.
			for i := 0; i < backoff_secs * 5 && !sync.atomic_load(&sig.stop); i += 1 {
				time.sleep(200 * time.Millisecond)
			}
			backoff_secs = min(backoff_secs * 2, 30)
			continue
		}
		backoff_secs = 2
		if resp.changed || resp.reset {
			sync.atomic_store(&sig.remote_dirty, true)
			signal_file_provider_working_set()
		}
	}
}

@(private = "file")
daemon_worker_proc :: proc(raw: rawptr) {
	d := (^Sync_Daemon)(raw)
	defer free_all(context.temp_allocator)

	sync.mutex_lock(&d.mu)
	creds := clone_credentials(d.creds)
	allow_default := d.allow_bulk_default
	sync.mutex_unlock(&d.mu)
	defer destroy_credentials(&creds)

	ddir := data_dir()
	if !os.exists(ddir) {
		_ = os.make_directory_all(ddir)
	}
	client := client_from_creds(creds)
	prefs := load_prefs()
	cf_provider: ^cloudfiles.Cloud_Provider = nil
	if prefs.online_only {
		if p, ok := cloudfiles.provider_start(creds.sync_dir, creds.device_id, client); ok {
			cf_provider = p
			emit_log(d, fmt.tprintf("[cloudfiles] online-only placeholders active on %s", creds.sync_dir))
		}
	}
	defer cloudfiles.provider_stop(cf_provider)

	cfg := engine.Engine_Config{
		sync_dir              = creds.sync_dir,
		device_name           = creds.device_name,
		drive_origin          = creds.drive_origin,
		bulk_delete_threshold = engine.DEFAULT_BULK_DELETE_THRESHOLD,
		allow_bulk_delete     = allow_default,
		cloud                 = cloudfiles.provider_as_hooks(cf_provider),
	}
	eng, eerr := engine.init_engine(state_db_path(), cfg, api.as_transport(&client))
	if eerr != "" {
		set_error_state(d, fmt.tprintf("Open state DB: %s", eerr))
		emit_log(d, fmt.tprintf("[sync error] open state DB: %s", eerr))
		return
	}
	defer engine.destroy_engine(&eng)

	watcher, werr := watcher_init(creds.sync_dir)
	if werr != "" {
		set_error_state(d, fmt.tprintf("Start watcher: %s", werr))
		emit_log(d, fmt.tprintf("[sync error] start watcher: %s", werr))
		return
	}
	defer watcher_destroy(&watcher)

	// Load initial persisted pause & tree metrics immediately for the UI.
	refresh_db_and_quota(d, &eng, &client, fetch_quota = true)

	// Perform initial sync if not paused.
	if !engine.is_paused(&eng.state) && !sync.atomic_load(&d.stop_flag) {
		_ = sync.atomic_exchange(&d.sync_now_flag, false)
		run_one_cycle(d, &eng, &client, 0)
	}

	sig := new(Remote_Wait_Signals)
	sig.client = client
	cur, _ := engine.get_cursor(&eng.state)
	sync.atomic_store(&sig.cursor, cur)
	wait_thr := thread.create_and_start_with_data(sig, remote_wait_worker)
	defer {
		sync.atomic_store(&sig.stop, true)
		if wait_thr != nil {
			thread.join(wait_thr)
			thread.destroy(wait_thr)
		}
		free(sig)
	}

	last_full_scan := time.now()
	last_quota_fetch := time.now()
	local_dirty := false
	local_dirty_since := time.now()
	const_debounce := 500 * time.Millisecond
	const_periodic := 60 * time.Second
	const_quota_interval := 120 * time.Second
	const_settle_ns := i64(1_000_000_000) // 1s stability window for active writes

	for !sync.atomic_load(&d.stop_flag) {
		free_all(context.temp_allocator)
		if watcher_poll(&watcher, 250) {
			if !local_dirty {
				local_dirty_since = time.now()
			}
			local_dirty = true
		}
		if sync.atomic_load(&d.stop_flag) {
			break
		}

		paused_in_db := engine.is_paused(&eng.state)
		sync.mutex_lock(&d.mu)
		d.paused = paused_in_db
		if paused_in_db && d.phase != .Paused {
			d.phase = .Paused
			sync.mutex_unlock(&d.mu)
			notify_change(d)
		} else {
			sync.mutex_unlock(&d.mu)
		}

		if paused_in_db {
			_ = sync.atomic_exchange(&d.sync_now_flag, false)
			_ = sync.atomic_exchange(&sig.remote_dirty, false)
			local_dirty = false
			continue
		}

		remote_dirty := sync.atomic_exchange(&sig.remote_dirty, false)
		manual_now := sync.atomic_exchange(&d.sync_now_flag, false)
		now := time.now()
		periodic_due := time.diff(last_full_scan, now) >= const_periodic
		local_ready := local_dirty && time.diff(local_dirty_since, now) >= const_debounce

		if manual_now || remote_dirty || local_ready || periodic_due {
			local_dirty = false
			last_full_scan = now
			settle := i64(0) if manual_now else const_settle_ns
			run_one_cycle(d, &eng, &client, settle)
			new_cur, _ := engine.get_cursor(&eng.state)
			sync.atomic_store(&sig.cursor, new_cur)
			if manual_now || time.diff(last_quota_fetch, now) >= const_quota_interval {
				last_quota_fetch = now
				refresh_db_and_quota(d, &eng, &client, fetch_quota = true)
			}
		}
	}
}

@(private = "file")
set_error_state :: proc(d: ^Sync_Daemon, msg: string) {
	sync.mutex_lock(&d.mu)
	d.phase = .Error
	delete(d.last_error)
	d.last_error = strings.clone(msg)
	sync.mutex_unlock(&d.mu)
	notify_change(d)
}

@(private = "file")
refresh_db_and_quota :: proc(d: ^Sync_Daemon, eng: ^engine.Sync_Engine, client: ^api.Client, fetch_quota: bool) {
	used, quota: i64
	has_quota := false
	if fetch_quota {
		if st, err := api.fetch_status(client, context.temp_allocator); err == "" {
			used = st.used
			quota = st.quota
			has_quota = true
		}
	}

	cur, has_cur := engine.get_cursor(&eng.state)
	paused := engine.is_paused(&eng.state)
	agreed, _ := engine.load_agreed_tree(&eng.state, context.temp_allocator)
	conflicts, _ := engine.list_conflicts(&eng.state, context.temp_allocator)
	bd_reason, has_bd := engine.get_meta(&eng.state, "bulk_delete_paused", context.temp_allocator)

	sync.mutex_lock(&d.mu)
	if has_quota {
		d.used_bytes = used
		d.quota_bytes = quota
		d.has_quota = true
	}
	d.tracked_count = len(agreed)
	d.cursor = cur
	d.has_cursor = has_cur
	d.paused = paused
	if has_bd && len(bd_reason) > 0 {
		delete(d.bulk_delete_reason)
		d.bulk_delete_reason = strings.clone(bd_reason)
		if !paused {
			d.phase = .Bulk_Delete_Paused
		}
	}
	for c in d.conflicts {
		delete(c.path)
		delete(c.conflict_path)
		delete(c.created_at)
	}
	clear(&d.conflicts)
	for c in conflicts {
		append(&d.conflicts, Conflict_View{
			id            = c.id,
			path          = strings.clone(c.path),
			conflict_path = strings.clone(c.conflict_path),
			created_at    = strings.clone(c.created_at),
		})
	}
	if paused {
		d.phase = .Paused
	}
	sync.mutex_unlock(&d.mu)
	notify_change(d)
}

@(private = "file")
run_one_cycle :: proc(d: ^Sync_Daemon, eng: ^engine.Sync_Engine, client: ^api.Client, settle_ns: i64) {
	sync.mutex_lock(&d.mu)
	d.phase = .Syncing
	sync.mutex_unlock(&d.mu)
	notify_change(d)

	allow_once := sync.atomic_exchange(&d.allow_bulk_once, false)
	prev_allow := eng.cfg.allow_bulk_delete
	if allow_once {
		eng.cfg.allow_bulk_delete = true
	}
	stats, err := engine.sync_once(eng, settle_ns)
	eng.cfg.allow_bulk_delete = prev_allow

	now_unix := time.to_unix_seconds(time.now())

	if err != "" {
		emit_log(d, fmt.tprintf("[sync error] %s", err))
		sync.mutex_lock(&d.mu)
		d.phase = .Error
		delete(d.last_error)
		d.last_error = strings.clone(err)
		push_activity(&d.activities, Activity_Entry{
			timestamp = now_unix,
			summary   = fmt.tprintf("Sync error: %s", err),
			errors    = 1,
		})
		sync.mutex_unlock(&d.mu)
		notify_change(d)
		return
	}

	if stats.bulk_delete_paused {
		emit_log(d, fmt.tprintf("[sync paused] %s", stats.bulk_delete_reason))
		sync.mutex_lock(&d.mu)
		d.phase = .Bulk_Delete_Paused
		delete(d.bulk_delete_reason)
		d.bulk_delete_reason = strings.clone(stats.bulk_delete_reason)
		delete(d.last_error)
		d.last_error = ""
		push_activity(&d.activities, Activity_Entry{
			timestamp = now_unix,
			summary   = fmt.tprintf("Paused: %s", stats.bulk_delete_reason),
		})
		sync.mutex_unlock(&d.mu)
		refresh_db_and_quota(d, eng, client, fetch_quota = false)
		return
	}

	moved := stats.moved_remote + stats.moved_local
	trashed := stats.trashed_remote + stats.deleted_local
	total := stats.uploaded + stats.downloaded + moved + trashed + stats.conflicts_resolved

	sync.mutex_lock(&d.mu)
	d.last_sync_unix = now_unix
	delete(d.bulk_delete_reason)
	d.bulk_delete_reason = ""
	if stats.errors > 0 {
		d.phase = .Error
		delete(d.last_error)
		d.last_error = fmt.aprintf("%d item(s) failed during sync", stats.errors)
	} else {
		d.phase = .Paused if d.paused else .Idle
		delete(d.last_error)
		d.last_error = ""
	}
	if total > 0 || stats.errors > 0 {
		summary := format_sync_summary(stats, context.temp_allocator)
		push_activity(&d.activities, Activity_Entry{
			timestamp  = now_unix,
			summary    = summary,
			uploaded   = stats.uploaded,
			downloaded = stats.downloaded,
			moved      = moved,
			trashed    = trashed,
			conflicts  = stats.conflicts_resolved,
			errors     = stats.errors,
		})
		emit_log(d, fmt.tprintf(
			"[sync] up=%d down=%d mv_r=%d mv_l=%d trash=%d del=%d conflicts=%d errs=%d",
			stats.uploaded, stats.downloaded, stats.moved_remote, stats.moved_local,
			stats.trashed_remote, stats.deleted_local, stats.conflicts_resolved, stats.errors,
		))
	}
	sync.mutex_unlock(&d.mu)

	refresh_db_and_quota(d, eng, client, fetch_quota = total > 0)
}

format_sync_summary :: proc(s: engine.Sync_Stats, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	append_part :: proc(b: ^strings.Builder, count: int, singular, plural: string) {
		if count <= 0 {
			return
		}
		if strings.builder_len(b^) > 0 {
			strings.write_string(b, ", ")
		}
		fmt.sbprintf(b, "%d %s", count, singular if count == 1 else plural)
	}
	append_part(&b, s.uploaded, "uploaded", "uploaded")
	append_part(&b, s.downloaded, "downloaded", "downloaded")
	append_part(&b, s.moved_remote + s.moved_local, "moved", "moved")
	append_part(&b, s.trashed_remote + s.deleted_local, "removed", "removed")
	append_part(&b, s.conflicts_resolved, "conflict", "conflicts")
	append_part(&b, s.errors, "error", "errors")
	if strings.builder_len(b) == 0 {
		strings.write_string(&b, "Up to date")
	}
	return strings.to_string(b)
}

format_bytes :: proc(n: i64, allocator := context.temp_allocator) -> string {
	v := f64(max(n, 0))
	if v < 1024 {
		return fmt.aprintf("%d B", max(n, 0), allocator = allocator)
	}
	if v < 1024 * 1024 {
		return fmt.aprintf("%.1f KB", v / 1024.0, allocator = allocator)
	}
	if v < 1024 * 1024 * 1024 {
		return fmt.aprintf("%.1f MB", v / (1024.0 * 1024.0), allocator = allocator)
	}
	return fmt.aprintf("%.2f GB", v / (1024.0 * 1024.0 * 1024.0), allocator = allocator)
}

format_relative_time :: proc(ts: i64, now: i64, allocator := context.temp_allocator) -> string {
	if ts <= 0 {
		return strings.clone("Never", allocator)
	}
	diff := max(now - ts, 0)
	if diff < 10 {
		return strings.clone("Just now", allocator)
	}
	if diff < 60 {
		return fmt.aprintf("%ds ago", diff, allocator = allocator)
	}
	if diff < 3600 {
		return fmt.aprintf("%dm ago", diff / 60, allocator = allocator)
	}
	if diff < 86400 {
		return fmt.aprintf("%dh ago", diff / 3600, allocator = allocator)
	}
	return fmt.aprintf("%dd ago", diff / 86400, allocator = allocator)
}
