package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"
import "visidrive:api"
import "visidrive:cloudfiles"
import "visidrive:engine"
import rt "visidrive:runtime"

APP_ID :: "app.visioffice.visidrive"
APP_TITLE :: "VisiDrive"
DEFAULT_WIN_W :: f32(520)
DEFAULT_WIN_H :: f32(620)

TRAY_ICON_PNG       :: #load("tray/visidrive-tray-32.png")
TRAY_ALERT_ICON_PNG :: #load("tray/visidrive-tray-alert-32.png")

// Stable Dagda Object IDs
ID_TRAY_OPEN             :: dagda.Object_Id(100)
ID_TRAY_FOLDER           :: dagda.Object_Id(101)
ID_TRAY_SYNC             :: dagda.Object_Id(102)
ID_TRAY_PAUSE            :: dagda.Object_Id(103)
ID_TRAY_QUIT             :: dagda.Object_Id(104)

ID_HEADER_PANEL          :: dagda.Object_Id(200)
ID_STATUS_DOT            :: dagda.Object_Id(201)
ID_STATUS_TITLE          :: dagda.Object_Id(202)
ID_STATUS_SUBTITLE       :: dagda.Object_Id(203)
ID_SYNC_NOW_BTN          :: dagda.Object_Id(204)
ID_PAUSE_BTN             :: dagda.Object_Id(205)
ID_OPEN_FOLDER_BTN       :: dagda.Object_Id(206)

ID_STORAGE_PANEL         :: dagda.Object_Id(210)
ID_STORAGE_LABEL         :: dagda.Object_Id(211)
ID_STORAGE_VALUE         :: dagda.Object_Id(212)
ID_STORAGE_TRACK         :: dagda.Object_Id(213)
ID_STORAGE_FILL          :: dagda.Object_Id(214)

ID_BANNER_PANEL          :: dagda.Object_Id(220)
ID_BANNER_TITLE          :: dagda.Object_Id(221)
ID_BANNER_BODY           :: dagda.Object_Id(222)
ID_APPROVE_BULK_BTN      :: dagda.Object_Id(223)

ID_NOTICE_LABEL          :: dagda.Object_Id(225)

ID_SIGNIN_CARD           :: dagda.Object_Id(230)
ID_SIGNIN_TITLE          :: dagda.Object_Id(231)
ID_SIGNIN_DESC           :: dagda.Object_Id(232)
ID_SIGNIN_DESC2          :: dagda.Object_Id(233)
ID_SIGNIN_BTN            :: dagda.Object_Id(234)
ID_OPEN_WEB_OUT_BTN      :: dagda.Object_Id(235)
ID_SIGNIN_ERROR          :: dagda.Object_Id(236)

ID_TABS                  :: dagda.Object_Id(300)
ID_TAB_ACTIVITY          :: dagda.Object_Id(301)
ID_TAB_CONFLICTS         :: dagda.Object_Id(302)
ID_TAB_SETTINGS          :: dagda.Object_Id(303)

ID_ACTIVITY_LIST         :: dagda.Object_Id(400)
ID_ACTIVITY_EMPTY        :: dagda.Object_Id(401)
ID_ACTIVITY_EMPTY_SUB    :: dagda.Object_Id(402)
ID_ACTIVITY_ROW_BASE     :: dagda.Object_Id(410)

ID_CONFLICT_LIST         :: dagda.Object_Id(500)
ID_CONFLICT_EMPTY        :: dagda.Object_Id(501)
ID_CONFLICT_EMPTY_SUB    :: dagda.Object_Id(502)
ID_CONFLICT_OPEN_DIR_BTN :: dagda.Object_Id(503)
ID_CONFLICT_ROW_BASE     :: dagda.Object_Id(510)

ID_SETTINGS_INFO_PANEL   :: dagda.Object_Id(600)
ID_SETTINGS_DEVICE_LBL   :: dagda.Object_Id(601)
ID_SETTINGS_FOLDER_LBL   :: dagda.Object_Id(602)
ID_SETTINGS_SERVER_LBL   :: dagda.Object_Id(603)
ID_TOGGLE_CLOSE_TRAY     :: dagda.Object_Id(610)
ID_TOGGLE_START_MIN      :: dagda.Object_Id(611)
ID_TOGGLE_AUTOSTART      :: dagda.Object_Id(612)
ID_TOGGLE_ONLINE_ONLY    :: dagda.Object_Id(613)
ID_OPEN_WEB_BTN          :: dagda.Object_Id(620)
ID_REFRESH_TOKEN_BTN     :: dagda.Object_Id(621)
ID_SIGNOUT_BTN           :: dagda.Object_Id(622)

Desktop_App :: struct {
	ui:               controls.Ui,
	daemon:           rt.Sync_Daemon,
	prefs:            rt.App_Prefs,
	active_tab:       int,

	tray:             sdlhost.Tray_Config,
	tray_items:       [6]sdlhost.Menu_Item,
	tooltip_buf:      [160]u8,

	handle_mu:        sync.Mutex,
	rebuild_handle:   sdlhost.Rebuild_Handle,
	has_handle:       bool,

	login_mu:         sync.Mutex,
	signing_in:       bool,
	login_error:      string,
	login_thr:        ^thread.Thread,

	notice_buf:       [256]u8,
	notice_text:      string,

	theme_forced:     bool,
	forced_scheme:    controls.Scheme,
	persist_disabled: bool,
	no_daemon:        bool,

	last_conflict_n:  int,
	notified_bulk:    bool,
	// Keep conflict paths from the latest frame so clicking a row can reveal it.
	frame_conflicts:  [32]string,
	frame_conflict_n: int,
}

@(private = "file")
copy_into :: proc(dst: []u8, src: string) -> string {
	n := min(len(src), len(dst))
	copy(dst[:n], src[:n])
	return string(dst[:n])
}

@(private = "file")
set_notice :: proc(app: ^Desktop_App, msg: string) {
	app.notice_text = copy_into(app.notice_buf[:], msg)
}

@(private = "file")
request_ui_rebuild :: proc(app: ^Desktop_App) {
	sync.mutex_lock(&app.handle_mu)
	has := app.has_handle
	h := app.rebuild_handle
	sync.mutex_unlock(&app.handle_mu)
	if has {
		_ = sdlhost.request_rebuild(h)
	}
}

@(private = "file")
on_daemon_change :: proc(raw: rawptr) {
	app := (^Desktop_App)(raw)
	request_ui_rebuild(app)
}

@(private = "file")
ui_keep_text :: proc(ui: ^controls.Ui, s: string) -> string {
	buf := ui.text[ui.text_side]
	if ui.text_used + len(s) > len(buf) {
		return ""
	}
	copy(buf[ui.text_used:], s)
	out := string(buf[ui.text_used:ui.text_used + len(s)])
	ui.text_used += len(s)
	return out
}

@(private = "file")
ui_add_rect :: proc(
	ui: ^controls.Ui,
	id: dagda.Object_Id,
	role: string,
	rect: dagda.Rect,
	fill: dagda.Color,
	stroke: dagda.Color = {},
	stroke_width: f32 = 0,
	radius: f32 = 0,
) {
	if ui.n_elements >= len(ui.elements) || ui.n_graphics >= len(ui.graphics) {
		return
	}
	ui.elements[ui.n_elements] = {info = {id = id, role = role}, kind = .Rectangle, bounds = rect}
	ui.n_elements += 1
	ui.graphics[ui.n_graphics] = {
		id            = id,
		fill          = fill,
		stroke        = stroke,
		stroke_width  = stroke_width,
		corner_radius = radius,
	}
	ui.n_graphics += 1
}

@(private = "file")
ui_add_dot :: proc(ui: ^controls.Ui, id: dagda.Object_Id, rect: dagda.Rect, fill: dagda.Color) {
	if ui.n_elements >= len(ui.elements) || ui.n_graphics >= len(ui.graphics) {
		return
	}
	ui.elements[ui.n_elements] = {info = {id = id, role = "status.dot"}, kind = .Ellipse, bounds = rect}
	ui.n_elements += 1
	ui.graphics[ui.n_graphics] = {id = id, fill = fill}
	ui.n_graphics += 1
}

@(private = "file")
dot_color :: proc(dot: Status_Dot, t: controls.Tokens) -> dagda.Color {
	switch dot {
	case .Ok:      return {34, 197, 94, 255}   // emerald-500
	case .Syncing: return t.accent
	case .Warning: return {245, 158, 11, 255}  // amber-500
	case .Error:   return t.danger
	case .Muted:   return t.text_muted
	}
	return t.text_muted
}

@(private = "file")
sync_tray_state :: proc(app: ^Desktop_App, snap: rt.Daemon_Snapshot, signing_in: bool) {
	tip := compute_tray_tooltip(snap, signing_in, context.temp_allocator)
	app.tray.tooltip = copy_into(app.tooltip_buf[:], tip)
	app.tray.unread = needs_tray_alert(snap)
	app.tray.close_to_tray = app.prefs.close_to_tray

	is_paused := snap.phase == .Paused
	app.tray_items[0] = {info = {id = ID_TRAY_OPEN, role = "tray.open"}, text = "&Open VisiDrive", enabled = true}
	app.tray_items[1] = {info = {id = ID_TRAY_FOLDER, role = "tray.folder"}, text = "Open &VisiDrive Folder", enabled = snap.signed_in && len(snap.sync_dir) > 0}
	app.tray_items[2] = {info = {id = ID_TRAY_SYNC, role = "tray.sync"}, text = "&Sync Now", enabled = snap.signed_in && !is_paused}
	app.tray_items[3] = {
		info    = {id = ID_TRAY_PAUSE, role = "tray.pause"},
		text    = "&Resume Syncing" if is_paused else "&Pause Syncing",
		enabled = snap.signed_in,
	}
	app.tray_items[4] = sdlhost.TRAY_SEPARATOR
	app.tray_items[5] = {info = {id = ID_TRAY_QUIT, role = "tray.quit"}, text = "&Quit VisiDrive", enabled = true}
}

@(private = "file")
on_present :: proc(user_data: rawptr) {
	app := (^Desktop_App)(user_data)
	if app.persist_disabled {
		return
	}
	snap := rt.daemon_snapshot(&app.daemon, context.temp_allocator)
	if snap.phase == .Bulk_Delete_Paused && !app.notified_bulk {
		app.notified_bulk = true
		_ = sdlhost.post_notification({
			id    = "visidrive.bulk_delete",
			title = "VisiDrive paused a bulk delete",
			body  = snap.bulk_delete_reason,
		})
	} else if snap.phase != .Bulk_Delete_Paused {
		app.notified_bulk = false
	}
	if len(snap.conflicts) > app.last_conflict_n {
		if app.last_conflict_n > 0 || snap.last_sync_unix > 0 {
			_ = sdlhost.post_notification({
				id    = "visidrive.conflict",
				title = "VisiDrive saved a conflicted copy",
				body  = "Open Conflicts in VisiDrive to inspect both versions.",
			})
		}
	}
	app.last_conflict_n = len(snap.conflicts)
}

@(private = "file")
build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Desktop_App)(user_data)
	defer free_all(context.temp_allocator)

	vp, has_vp := sdlhost.current_viewport()
	size := vp if has_vp && vp.width > 0 && vp.height > 0 else dagda.Size{DEFAULT_WIN_W, DEFAULT_WIN_H}

	snap := rt.daemon_snapshot(&app.daemon, context.temp_allocator)

	sync.mutex_lock(&app.login_mu)
	signing_in := app.signing_in
	login_err := strings.clone(app.login_error, context.temp_allocator)
	sync.mutex_unlock(&app.login_mu)

	sync_tray_state(app, snap, signing_in)

	controls.ui_begin(&app.ui, size)
	t := app.ui.tokens
	pad := f32(16)
	gap := f32(10)
	w := max(size.width - 2 * pad, 200)
	y := pad

	// Window background sheet
	ui_add_rect(&app.ui, dagda.Object_Id(10), "window.bg", {0, 0, size.width, size.height}, t.sheet)

	if !snap.signed_in {
		build_signed_out_view(app, snap, signing_in, login_err, pad, y, w, size.height - 2 * pad)
		return controls.ui_end(&app.ui)
	}

	now_unix := time.to_unix_seconds(time.now())
	st := compute_status_summary(snap, signing_in, now_unix, context.temp_allocator)

	// --- Status & quick actions header card ---
	header_h := f32(110)
	controls.panel(&app.ui, ID_HEADER_PANEL, {pad, y, w, header_h}, "status.card")
	ui_add_dot(&app.ui, ID_STATUS_DOT, {pad + 14, y + 20, 12, 12}, dot_color(st.dot, t))
	controls.label(&app.ui, {id = ID_STATUS_TITLE, role = "status.title"}, {pad + 34, y + 12, w - 48, 26}, ui_keep_text(&app.ui, st.headline), .Title)
	controls.label(&app.ui, {id = ID_STATUS_SUBTITLE, role = "status.subtitle"}, {pad + 34, y + 38, w - 48, 20}, ui_keep_text(&app.ui, st.subtitle), .Small)

	btn_y := y + 66
	btn_h := f32(30)
	btn_w := (w - 28 - 2 * 8) / 3
	controls.button(&app.ui, {id = ID_SYNC_NOW_BTN, role = "action.sync"}, {pad + 14, btn_y, btn_w, btn_h}, "Sync now", .Primary)
	pause_lbl := "Resume" if snap.phase == .Paused else "Pause"
	controls.button(&app.ui, {id = ID_PAUSE_BTN, role = "action.pause"}, {pad + 14 + btn_w + 8, btn_y, btn_w, btn_h}, pause_lbl, .Standard)
	controls.button(&app.ui, {id = ID_OPEN_FOLDER_BTN, role = "action.folder"}, {pad + 14 + 2 * (btn_w + 8), btn_y, btn_w, btn_h}, "Open folder", .Standard)
	y += header_h + gap

	// --- Storage usage bar ---
	storage_h := f32(58)
	controls.panel(&app.ui, ID_STORAGE_PANEL, {pad, y, w, storage_h}, "storage.card")
	controls.label(&app.ui, {id = ID_STORAGE_LABEL, role = "storage.label"}, {pad + 14, y + 10, 120, 18}, "Cloud Storage", .Small)
	quota_text := "Checking quota…"
	if snap.has_quota {
		quota_text = fmt.tprintf("%s of %s used", rt.format_bytes(snap.used_bytes), rt.format_bytes(snap.quota_bytes))
	}
	controls.label(&app.ui, {id = ID_STORAGE_VALUE, role = "storage.value"}, {pad + 140, y + 10, w - 154, 18}, ui_keep_text(&app.ui, quota_text), .Small, .Right)

	bar_x := pad + 14
	bar_y := y + 36
	bar_w := w - 28
	bar_h := f32(8)
	ui_add_rect(&app.ui, ID_STORAGE_TRACK, "storage.track", {bar_x, bar_y, bar_w, bar_h}, t.surface_sunken, t.border, 1, 4)
	frac := storage_usage_fraction(snap.used_bytes, snap.quota_bytes)
	if frac > 0 {
		fill_w := max(bar_w * frac, 6)
		fill_col := t.danger if frac >= 0.9 else t.accent
		ui_add_rect(&app.ui, ID_STORAGE_FILL, "storage.fill", {bar_x, bar_y, fill_w, bar_h}, fill_col, radius = 4)
	}
	y += storage_h + gap

	// --- Conditional bulk-delete or error banner ---
	if snap.phase == .Bulk_Delete_Paused {
		banner_h := f32(72)
		ui_add_rect(&app.ui, ID_BANNER_PANEL, "banner.bulk_delete", {pad, y, w, banner_h}, t.surface_raised, {245, 158, 11, 255}, 1.5, 6)
		controls.label(&app.ui, {id = ID_BANNER_TITLE, role = "banner.title"}, {pad + 12, y + 8, w - 150, 22}, "Bulk delete protection triggered", .Body)
		controls.label(&app.ui, {id = ID_BANNER_BODY, role = "banner.body"}, {pad + 12, y + 32, w - 150, 30}, ui_keep_text(&app.ui, snap.bulk_delete_reason), .Small)
		controls.button(&app.ui, {id = ID_APPROVE_BULK_BTN, role = "action.approve_bulk"}, {pad + w - 134, y + 20, 122, 32}, "Approve deletes", .Danger)
		y += banner_h + gap
	} else if len(app.notice_text) > 0 {
		controls.label(&app.ui, {id = ID_NOTICE_LABEL, role = "status.notice"}, {pad + 4, y, w - 8, 20}, ui_keep_text(&app.ui, app.notice_text), .Small)
		y += 24
	}

	// --- Main tabs (Activity / Conflicts / Settings) ---
	conflicts_tab_lbl := "Conflicts"
	if len(snap.conflicts) > 0 {
		conflicts_tab_lbl = ui_keep_text(&app.ui, fmt.tprintf("Conflicts (%d)", len(snap.conflicts)))
	}
	tab_items := [3]controls.Tab{
		{info = {id = ID_TAB_ACTIVITY, role = "tab.activity"}, text = "Activity"},
		{info = {id = ID_TAB_CONFLICTS, role = "tab.conflicts"}, text = conflicts_tab_lbl},
		{info = {id = ID_TAB_SETTINGS, role = "tab.settings"}, text = "Settings"},
	}
	tabs_h := max(size.height - y - pad, 160)
	content := controls.tabs(&app.ui, {id = ID_TABS, role = "main.tabs"}, {pad, y, w, tabs_h}, tab_items[:], app.active_tab)

	switch app.active_tab {
	case 0:
		build_activity_tab(app, snap, now_unix, content)
	case 1:
		build_conflicts_tab(app, snap, content)
	case 2:
		build_settings_tab(app, snap, content)
	}

	return controls.ui_end(&app.ui)
}

@(private = "file")
build_signed_out_view :: proc(
	app: ^Desktop_App,
	snap: rt.Daemon_Snapshot,
	signing_in: bool,
	login_err: string,
	x, y, w, h: f32,
) {
	card_h := min(f32(284 if len(login_err) > 0 else 248), h)
	cy := y + max((h - card_h) * 0.38, 0)
	controls.panel(&app.ui, ID_SIGNIN_CARD, {x, cy, w, card_h}, "signin.card")

	ix := x + 24
	iw := w - 48
	iy := cy + 26

	controls.label(&app.ui, {id = ID_SIGNIN_TITLE, role = "signin.title"}, {ix, iy, iw, 28}, "Welcome to VisiDrive", .Title)
	iy += 36
	sync_desc := ui_keep_text(&app.ui, fmt.tprintf("Keep %s synced with VisiOffice Drive.", rt.default_sync_dir(context.temp_allocator)))
	controls.label(
		&app.ui,
		{id = ID_SIGNIN_DESC, role = "signin.desc"},
		{ix, iy, iw, 22},
		sync_desc,
		.Body,
	)
	iy += 24
	controls.label(
		&app.ui,
		{id = ID_SIGNIN_DESC2, role = "signin.desc2"},
		{ix, iy, iw, 22},
		"Sign in with your browser to link this device securely via PKCE.",
		.Muted,
	)
	iy += 44

	btn_text := "Waiting for browser sign-in…" if signing_in else "Sign in with VisiOffice"
	controls.button(&app.ui, {id = ID_SIGNIN_BTN, role = "action.signin"}, {ix, iy, iw, 38}, btn_text, .Primary)
	iy += 48
	controls.button(&app.ui, {id = ID_OPEN_WEB_OUT_BTN, role = "action.open_web"}, {ix, iy, iw, 34}, "Open VisiOffice Drive in browser", .Standard)
	iy += 44

	if len(login_err) > 0 {
		controls.label(&app.ui, {id = ID_SIGNIN_ERROR, role = "signin.error"}, {ix, iy, iw, 24}, ui_keep_text(&app.ui, login_err), .Danger)
	}
}

@(private = "file")
build_activity_tab :: proc(app: ^Desktop_App, snap: rt.Daemon_Snapshot, now_unix: i64, r: dagda.Rect) {
	if len(snap.activities) == 0 {
		controls.label(&app.ui, {id = ID_ACTIVITY_EMPTY, role = "activity.empty"}, {r.x + 8, r.y + 18, r.width - 16, 24}, "No recent file transfers yet.", .Body)
		sub := ui_keep_text(&app.ui, fmt.tprintf("Drop files into %s and they will sync automatically.", snap.sync_dir))
		controls.label(&app.ui, {id = ID_ACTIVITY_EMPTY_SUB, role = "activity.empty_sub"}, {r.x + 8, r.y + 44, r.width - 16, 22}, sub, .Small)
		return
	}

	lst := controls.list_begin(&app.ui, {id = ID_ACTIVITY_LIST, role = "activity.list"}, r)
	max_rows := min(len(snap.activities), max(int((r.height - 8) / 28), 1))
	max_chars := max(int((r.width - 28) / 7.8), 24)
	for i in 0 ..< max_rows {
		a := snap.activities[i]
		rel := rt.format_relative_time(a.timestamp, now_unix, context.temp_allocator)
		raw := fmt.tprintf("[%s]  %s", rel, a.summary)
		row_txt := ui_keep_text(&app.ui, truncate_display(raw, max_chars, context.temp_allocator))
		controls.list_row(&app.ui, &lst, {id = ID_ACTIVITY_ROW_BASE + dagda.Object_Id(i), role = "activity.row"}, row_txt)
	}
	controls.list_end(&app.ui, &lst)
}

@(private = "file")
build_conflicts_tab :: proc(app: ^Desktop_App, snap: rt.Daemon_Snapshot, r: dagda.Rect) {
	// Clear cached conflict paths from previous frame.
	for i in 0 ..< app.frame_conflict_n {
		delete(app.frame_conflicts[i])
		app.frame_conflicts[i] = ""
	}
	app.frame_conflict_n = 0

	if len(snap.conflicts) == 0 {
		controls.label(&app.ui, {id = ID_CONFLICT_EMPTY, role = "conflicts.empty"}, {r.x + 8, r.y + 18, r.width - 16, 24}, "No sync conflicts.", .Body)
		controls.label(
			&app.ui,
			{id = ID_CONFLICT_EMPTY_SUB, role = "conflicts.empty_sub"},
			{r.x + 8, r.y + 44, r.width - 16, 22},
			"If a file is edited on two devices at once, both versions are preserved here.",
			.Small,
		)
		return
	}

	list_h := max(r.height - 42, 60)
	lst := controls.list_begin(&app.ui, {id = ID_CONFLICT_LIST, role = "conflicts.list"}, {r.x, r.y, r.width, list_h})
	max_rows := min(len(snap.conflicts), min(len(app.frame_conflicts), max(int((list_h - 8) / 28), 1)))
	max_chars := max(int((r.width - 28) / 7.8), 24)
	for i in 0 ..< max_rows {
		c := snap.conflicts[i]
		app.frame_conflicts[i] = strings.clone(engine.os_join(snap.sync_dir, c.conflict_path, context.temp_allocator))
		app.frame_conflict_n = i + 1
		row_txt := ui_keep_text(&app.ui, truncate_display(c.conflict_path, max_chars, context.temp_allocator))
		controls.list_row(&app.ui, &lst, {id = ID_CONFLICT_ROW_BASE + dagda.Object_Id(i), role = "conflicts.row"}, row_txt)
	}
	controls.list_end(&app.ui, &lst)

	controls.button(
		&app.ui,
		{id = ID_CONFLICT_OPEN_DIR_BTN, role = "conflicts.open_folder"},
		{r.x, r.y + list_h + 10, 152, 30},
		"Open sync folder",
		.Standard,
	)
	controls.label(
		&app.ui,
		{id = ID_CONFLICT_EMPTY_SUB, role = "conflicts.hint"},
		{r.x + 162, r.y + list_h + 10, max(r.width - 162, 40), 30},
		"Click a row to reveal file",
		.Small,
		.Right,
	)
}

@(private = "file")
build_settings_tab :: proc(app: ^Desktop_App, snap: rt.Daemon_Snapshot, r: dagda.Rect) {
	y := r.y

	// Account & folder metadata card
	info_h := f32(84)
	controls.panel(&app.ui, ID_SETTINGS_INFO_PANEL, {r.x, y, r.width, info_h}, "settings.info")
	dev_txt := ui_keep_text(&app.ui, fmt.tprintf("Device:  %s (%s)", snap.device_name, snap.device_id))
	dir_txt := ui_keep_text(&app.ui, fmt.tprintf("Folder:  %s", snap.sync_dir))
	srv_txt := ui_keep_text(&app.ui, fmt.tprintf("Server:  %s", snap.api_origin))
	controls.label(&app.ui, {id = ID_SETTINGS_DEVICE_LBL, role = "settings.device"}, {r.x + 12, y + 8, r.width - 24, 20}, dev_txt, .Small)
	controls.label(&app.ui, {id = ID_SETTINGS_FOLDER_LBL, role = "settings.folder"}, {r.x + 12, y + 32, r.width - 24, 20}, dir_txt, .Small)
	controls.label(&app.ui, {id = ID_SETTINGS_SERVER_LBL, role = "settings.server"}, {r.x + 12, y + 56, r.width - 24, 20}, srv_txt, .Small)
	y += info_h + 12

	// Behavior toggles
	when ODIN_OS == .Darwin {
		controls.toggle_switch(&app.ui, {id = ID_TOGGLE_CLOSE_TRAY, role = "settings.close_to_tray"}, {r.x, y, r.width, 32}, "Keep running in menu bar when closed", app.prefs.close_to_tray)
		y += 36
		controls.toggle_switch(&app.ui, {id = ID_TOGGLE_START_MIN, role = "settings.start_minimized"}, {r.x, y, r.width, 32}, "Start minimized to menu bar", app.prefs.start_minimized)
	} else {
		controls.toggle_switch(&app.ui, {id = ID_TOGGLE_CLOSE_TRAY, role = "settings.close_to_tray"}, {r.x, y, r.width, 32}, "Keep running in system tray when closed", app.prefs.close_to_tray)
		y += 36
		controls.toggle_switch(&app.ui, {id = ID_TOGGLE_START_MIN, role = "settings.start_minimized"}, {r.x, y, r.width, 32}, "Start minimized to tray", app.prefs.start_minimized)
	}
	y += 36

	when ODIN_OS == .Windows {
		controls.toggle_switch(&app.ui, {id = ID_TOGGLE_ONLINE_ONLY, role = "settings.online_only"}, {r.x, y, r.width, 32}, "Online-only files (Files On-Demand)", app.prefs.online_only)
		y += 36
	}

	login_state := sdlhost.launch_at_login({app_id = APP_ID, name = APP_TITLE})
	if login_state != .Unavailable {
		controls.toggle_switch(&app.ui, {id = ID_TOGGLE_AUTOSTART, role = "settings.autostart"}, {r.x, y, r.width, 32}, "Launch VisiDrive at login", login_state == .On)
		y += 42
	} else {
		y += 8
	}

	// Footer actions
	btn_w := (r.width - 16) / 3
	controls.button(&app.ui, {id = ID_OPEN_WEB_BTN, role = "settings.open_web"}, {r.x, y, btn_w, 32}, "Open Drive web", .Standard)
	controls.button(&app.ui, {id = ID_REFRESH_TOKEN_BTN, role = "settings.refresh"}, {r.x + btn_w + 8, y, btn_w, 32}, "Refresh token", .Standard)
	controls.button(&app.ui, {id = ID_SIGNOUT_BTN, role = "settings.signout"}, {r.x + 2 * (btn_w + 8), y, btn_w, 32}, "Sign out", .Danger)
}

@(private = "file")
resolve_desktop_exe_and_icon :: proc(allocator := context.temp_allocator) -> (exe_path: string, icon_path: string) {
	if len(os.args) == 0 {
		return "", ""
	}
	abs_exe, err := filepath.abs(os.args[0], allocator)
	if err != nil {
		abs_exe = strings.clone(os.args[0], allocator)
	}
	dir := filepath.dir(abs_exe)
	cand_ico := engine.os_join(dir, "visidrive-desktop.ico", context.temp_allocator)
	if os.exists(cand_ico) {
		return abs_exe, strings.clone(cand_ico, allocator)
	}
	return abs_exe, ""
}

@(private = "file")
is_shortcut_file_arg :: proc(arg: string) -> bool {
	if len(arg) == 0 || strings.has_prefix(arg, "-") {
		return false
	}
	lower := strings.to_lower(arg, context.temp_allocator)
	return strings.has_suffix(lower, ".sheet") ||
		strings.has_suffix(lower, ".vwrite") ||
		strings.has_suffix(lower, ".visideck")
}

// handle_shell_action handles Windows Explorer double-clicks on .sheet/.vwrite/.visideck
// files and right-click context menu verbs (--open, --share, --copy-link) without
// launching or surfacing the main window.
@(private = "file")
handle_shell_action :: proc(args: []string) -> (handled: bool, exit_code: int) {
	if len(args) == 0 {
		return false, 0
	}
	action := ""
	target := ""
	if args[0] == "--open" && len(args) >= 2 {
		action = "open"
		target = args[1]
	} else if args[0] == "--share" && len(args) >= 2 {
		action = "share"
		target = args[1]
	} else if args[0] == "--copy-link" && len(args) >= 2 {
		action = "copy-link"
		target = args[1]
	} else if args[0] == "--pin" && len(args) >= 2 {
		action = "pin"
		target = args[1]
	} else if args[0] == "--free-space" && len(args) >= 2 {
		action = "free-space"
		target = args[1]
	} else if is_shortcut_file_arg(args[0]) {
		action = "open"
		target = args[0]
	} else {
		return false, 0
	}

	switch action {
	case "open":
		if url, ok := rt.resolve_open_url(target, context.temp_allocator); ok {
			_ = api.open_system_browser(url)
			return true, 0
		}
		return true, 1
	case "share":
		if url, ok := rt.resolve_share_url(target, context.temp_allocator); ok {
			_ = api.open_system_browser(url)
			return true, 0
		}
		return true, 1
	case "copy-link":
		if url, ok := rt.resolve_item_link_url(target, context.temp_allocator); ok {
			_ = rt.copy_to_clipboard(url)
			return true, 0
		}
		return true, 1
	case "pin":
		return true, 0 if cloudfiles.pin_offline(target) == "" else 1
	case "free-space":
		return true, 0 if cloudfiles.free_up_space(target) == "" else 1
	}
	return false, 0
}

@(private = "file")
open_browser_for_login :: proc(url: string) -> bool {
	if sdlhost.open_url(url) {
		return true
	}
	return api.open_system_browser(url)
}

@(private = "file")
login_worker_proc :: proc(raw: rawptr) {
	app := (^Desktop_App)(raw)
	defer free_all(context.temp_allocator)

	dev_name := rt.default_device_name(context.temp_allocator)
	sync_dir := rt.default_sync_dir(context.temp_allocator)
	tok, err := api.login_via_browser(
		api.DEFAULT_DRIVE_ORIGIN,
		api.DEFAULT_API_ORIGIN,
		dev_name,
		rt.current_platform(),
		open_browser_for_login,
	)

	if err != "" {
		sync.mutex_lock(&app.login_mu)
		app.signing_in = false
		delete(app.login_error)
		app.login_error = strings.clone(err)
		sync.mutex_unlock(&app.login_mu)
		request_ui_rebuild(app)
		return
	}

	creds := rt.Credentials{
		device_id    = tok.device_id,
		token        = tok.token,
		device_name  = tok.name if len(tok.name) > 0 else dev_name,
		api_origin   = api.DEFAULT_API_ORIGIN,
		drive_origin = api.DEFAULT_DRIVE_ORIGIN,
		sync_dir     = sync_dir,
	}
	if serr := rt.save_credentials(creds); serr != "" {
		sync.mutex_lock(&app.login_mu)
		app.signing_in = false
		delete(app.login_error)
		app.login_error = strings.clone(serr)
		sync.mutex_unlock(&app.login_mu)
		request_ui_rebuild(app)
		return
	}
	if !os.exists(sync_dir) {
		_ = os.make_directory_all(sync_dir)
	}
	exe_path, icon_path := resolve_desktop_exe_and_icon(context.temp_allocator)
	rt.register_explorer_integration(sync_dir, exe_path, icon_path)
	rt.register_file_provider_domain()

	sync.mutex_lock(&app.login_mu)
	app.signing_in = false
	delete(app.login_error)
	app.login_error = ""
	sync.mutex_unlock(&app.login_mu)

	if !app.no_daemon {
		rt.daemon_start(&app.daemon, creds)
	}
	request_ui_rebuild(app)
}

@(private = "file")
start_browser_signin :: proc(app: ^Desktop_App) {
	sync.mutex_lock(&app.login_mu)
	if app.signing_in {
		sync.mutex_unlock(&app.login_mu)
		return
	}
	app.signing_in = true
	delete(app.login_error)
	app.login_error = ""
	if app.login_thr != nil {
		thread.join(app.login_thr)
		thread.destroy(app.login_thr)
		app.login_thr = nil
	}
	app.login_thr = thread.create_and_start_with_data(app, login_worker_proc)
	sync.mutex_unlock(&app.login_mu)
}

@(private = "file")
handle_signout :: proc(app: ^Desktop_App) {
	creds, ok := rt.load_credentials(context.temp_allocator)
	if ok && len(creds.device_id) > 0 {
		c := rt.client_from_creds(creds)
		_ = api.revoke_device(&c, creds.device_id)
	}
	rt.delete_credentials()
	if ok && len(creds.sync_dir) > 0 {
		cloudfiles.provider_unregister(creds.sync_dir)
	}
	rt.unregister_explorer_integration()
	rt.unregister_file_provider_domain()
	rt.daemon_set_signed_out(&app.daemon)
	set_notice(app, "")
}

@(private = "file")
handle_refresh_token :: proc(app: ^Desktop_App) {
	creds, ok := rt.load_credentials(context.temp_allocator)
	if !ok {
		return
	}
	c := rt.client_from_creds(creds)
	resp, err := api.refresh_device_token(&c, context.temp_allocator)
	if err != "" {
		set_notice(app, fmt.tprintf("Token refresh failed: %s", err))
		return
	}
	creds.token = resp.token
	if serr := rt.save_credentials(creds); serr != "" {
		set_notice(app, fmt.tprintf("Save token failed: %s", serr))
		return
	}
	if !app.no_daemon {
		rt.daemon_start(&app.daemon, creds)
	}
	set_notice(app, "Device token refreshed.")
}

@(private = "file")
on_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	app := (^Desktop_App)(user_data)
	defer free_all(context.temp_allocator)

	// Tray menu commands
	switch id {
	case ID_TRAY_OPEN:
		_ = sdlhost.show_window()
		return true
	case ID_TRAY_FOLDER:
		snap := rt.daemon_snapshot(&app.daemon, context.temp_allocator)
		if len(snap.sync_dir) > 0 {
			if !os.exists(snap.sync_dir) {
				_ = os.make_directory_all(snap.sync_dir)
			}
			_ = sdlhost.open_path(snap.sync_dir)
		}
		return false
	case ID_TRAY_SYNC:
		rt.daemon_trigger_sync(&app.daemon)
		set_notice(app, "Sync requested…")
		return true
	case ID_TRAY_PAUSE:
		snap := rt.daemon_snapshot(&app.daemon, context.temp_allocator)
		rt.daemon_set_paused(&app.daemon, snap.phase != .Paused)
		return true
	case ID_TRAY_QUIT:
		sdlhost.quit_app()
		return false
	}

	ev, ok := controls.activate(&app.ui, id)
	if !ok {
		return false
	}

	#partial switch ev.kind {
	case .Tab_Selected:
		if ev.control == ID_TABS {
			app.active_tab = ev.index
			return true
		}
	case .Toggled:
		switch ev.item {
		case ID_TOGGLE_CLOSE_TRAY:
			app.prefs.close_to_tray = ev.checked
			if !app.persist_disabled {
				_ = rt.save_prefs(app.prefs)
			}
			return true
		case ID_TOGGLE_START_MIN:
			app.prefs.start_minimized = ev.checked
			if !app.persist_disabled {
				_ = rt.save_prefs(app.prefs)
			}
			return true
		case ID_TOGGLE_AUTOSTART:
			args := []string{"--minimized"} if app.prefs.start_minimized else nil
			_ = sdlhost.set_launch_at_login({app_id = APP_ID, name = APP_TITLE}, ev.checked, args)
			return true
		case ID_TOGGLE_ONLINE_ONLY:
			app.prefs.online_only = ev.checked
			if !app.persist_disabled {
				_ = rt.save_prefs(app.prefs)
				if creds, ok := rt.load_credentials(context.temp_allocator); ok && !app.no_daemon {
					rt.daemon_start(&app.daemon, creds)
				}
			}
			set_notice(app, "Online-only files enabled." if ev.checked else "Online-only files disabled (full sync).")
			return true
		}
	case .Row_Selected:
		if ev.control == ID_CONFLICT_LIST && ev.index >= 0 && ev.index < app.frame_conflict_n {
			p := app.frame_conflicts[ev.index]
			if len(p) > 0 {
				if os.exists(p) {
					_ = sdlhost.reveal_in_file_manager(p)
				} else {
					snap := rt.daemon_snapshot(&app.daemon, context.temp_allocator)
					if len(snap.sync_dir) > 0 {
						_ = sdlhost.open_path(snap.sync_dir)
					}
				}
			}
			return false
		}
	case .Pressed:
		switch ev.item {
		case ID_SIGNIN_BTN:
			start_browser_signin(app)
			return true
		case ID_OPEN_WEB_OUT_BTN:
			_ = sdlhost.open_url(api.DEFAULT_DRIVE_ORIGIN)
			return false
		case ID_SYNC_NOW_BTN:
			rt.daemon_trigger_sync(&app.daemon)
			set_notice(app, "Syncing now…")
			return true
		case ID_PAUSE_BTN:
			snap := rt.daemon_snapshot(&app.daemon, context.temp_allocator)
			rt.daemon_set_paused(&app.daemon, snap.phase != .Paused)
			set_notice(app, "")
			return true
		case ID_OPEN_FOLDER_BTN, ID_CONFLICT_OPEN_DIR_BTN:
			snap := rt.daemon_snapshot(&app.daemon, context.temp_allocator)
			if len(snap.sync_dir) > 0 {
				if !os.exists(snap.sync_dir) {
					_ = os.make_directory_all(snap.sync_dir)
				}
				_ = sdlhost.open_path(snap.sync_dir)
			}
			return false
		case ID_APPROVE_BULK_BTN:
			rt.daemon_approve_bulk_delete(&app.daemon)
			set_notice(app, "Bulk delete approved; resuming sync…")
			return true
		case ID_OPEN_WEB_BTN:
			snap := rt.daemon_snapshot(&app.daemon, context.temp_allocator)
			url := snap.drive_origin if len(snap.drive_origin) > 0 else api.DEFAULT_DRIVE_ORIGIN
			_ = sdlhost.open_url(url)
			return false
		case ID_REFRESH_TOKEN_BTN:
			handle_refresh_token(app)
			return true
		case ID_SIGNOUT_BTN:
			handle_signout(app)
			return true
		}
	}
	return false
}

@(private = "file")
on_focus_change :: proc(user_data: rawptr, change: sdlhost.Focus_Change) -> bool {
	app := (^Desktop_App)(user_data)
	if ev, ok := controls.focus_changed(&app.ui, change); ok && ev.kind == .Tab_Selected && ev.control == ID_TABS {
		app.active_tab = ev.index
		return true
	}
	return false
}

@(private = "file")
on_appearance :: proc(user_data: rawptr, ap: dagda.System_Appearance) {
	app := (^Desktop_App)(user_data)
	if app.theme_forced {
		return
	}
	controls.follow_system(&app.ui)
}

@(private = "file")
on_ready :: proc(user_data: rawptr, handle: sdlhost.Rebuild_Handle) {
	app := (^Desktop_App)(user_data)
	sync.mutex_lock(&app.handle_mu)
	app.rebuild_handle = handle
	app.has_handle = true
	sync.mutex_unlock(&app.handle_mu)
}

@(private = "file")
on_second_instance :: proc(user_data: rawptr, args: []string) -> bool {
	if handled, _ := handle_shell_action(args); handled {
		return false
	}
	_ = sdlhost.show_window()
	return true
}

@(private = "file")
on_file_drop :: proc(user_data: rawptr, ev: sdlhost.File_Drop_Event) -> bool {
	app := (^Desktop_App)(user_data)
	defer free_all(context.temp_allocator)
	opened := false
	for p in ev.paths {
		if url, ok := rt.resolve_open_url(p, context.temp_allocator); ok {
			_ = open_browser_for_login(url)
			opened = true
		}
	}
	if opened {
		set_notice(app, "Opened in VisiOffice Drive.")
		return true
	}
	return false
}

@(private = "file")
on_notification :: proc(user_data: rawptr, ev: sdlhost.Notification_Event) -> bool {
	app := (^Desktop_App)(user_data)
	if ev.id == "visidrive.conflict" {
		app.active_tab = 1
	}
	_ = sdlhost.show_window()
	return true
}

main :: proc() {
	if handled, exit_code := handle_shell_action(os.args[1:]); handled {
		os.exit(exit_code)
	}

	opts, app_argv, ok := sdlhost.parse_cli_args_split(os.args[1:], context.allocator)
	if !ok {
		fmt.eprintln("usage: visidrive-desktop [dagda flags] [--minimized|--start-hidden] [--no-close-to-tray] [--no-single-instance] [--theme dark|light] [--no-daemon]")
		os.exit(2)
	}
	defer delete(app_argv)

	app := new(Desktop_App)
	defer free(app)

	app.persist_disabled = len(opts.snap_path) > 0 || len(opts.tree_path) > 0 || len(opts.final_frame_dir) > 0
	app.prefs = rt.default_prefs() if app.persist_disabled else rt.load_prefs()

	start_hidden := app.prefs.start_minimized && !app.persist_disabled
	use_single_instance := !app.persist_disabled
	demo_mode := false

	for i := 0; i < len(app_argv); i += 1 {
		switch app_argv[i] {
		case "--minimized", "--start-hidden":
			start_hidden = true
		case "--no-close-to-tray":
			app.prefs.close_to_tray = false
		case "--no-single-instance":
			use_single_instance = false
		case "--no-daemon":
			app.no_daemon = true
		case "--demo":
			demo_mode = true
			app.no_daemon = true
		case "--tab":
			if i + 1 < len(app_argv) {
				i += 1
				switch app_argv[i] {
				case "conflicts": app.active_tab = 1
				case "settings":  app.active_tab = 2
				case:             app.active_tab = 0
				}
			}
		case "--theme":
			if i + 1 < len(app_argv) {
				i += 1
				app.theme_forced = true
				app.forced_scheme = .Light if app_argv[i] == "light" else .Dark
			}
		case "--help", "-h":
			fmt.println("VisiDrive Desktop (Dagda v0.22.0)")
			fmt.println("Usage: visidrive-desktop [--minimized] [--no-close-to-tray] [--no-single-instance] [--theme dark|light] [--no-daemon]")
			os.exit(0)
		}
	}

	if !controls.ui_init(&app.ui, .Dark) {
		fmt.eprintln("Failed to initialize Dagda UI")
		os.exit(1)
	}
	defer controls.ui_destroy(&app.ui)

	if app.theme_forced {
		controls.set_theme(&app.ui, app.forced_scheme)
	} else {
		controls.follow_system(&app.ui)
	}

	rt.daemon_init(&app.daemon, on_change = on_daemon_change, on_change_ud = app)
	defer {
		rt.daemon_destroy(&app.daemon)
		if app.login_thr != nil {
			thread.join(app.login_thr)
			thread.destroy(app.login_thr)
		}
		delete(app.login_error)
		for i in 0 ..< app.frame_conflict_n {
			delete(app.frame_conflicts[i])
		}
	}

	if demo_mode {
		rt.daemon_seed_demo(&app.daemon)
	} else if !app.no_daemon && !app.persist_disabled {
		if creds, signed_in := rt.load_credentials(context.temp_allocator); signed_in {
			exe_path, icon_path := resolve_desktop_exe_and_icon(context.temp_allocator)
			rt.register_explorer_integration(creds.sync_dir, exe_path, icon_path)
			rt.register_file_provider_domain()
			rt.daemon_start(&app.daemon, creds)
		}
	}

	app.tray = {
		enabled       = true,
		close_to_tray = app.prefs.close_to_tray,
		start_hidden  = start_hidden,
		icon          = {id = 1, format = .PNG, bytes = TRAY_ICON_PNG},
		unread_icon   = {id = 2, format = .PNG, bytes = TRAY_ALERT_ICON_PNG},
		tooltip       = "VisiDrive",
		items         = app.tray_items[:],
	}

	// Pre-populate initial frame & tray items before sdlhost.run borrows the slices.
	_ = build_canvas(app)

	single_cfg := sdlhost.Single_Instance_Config{}
	if use_single_instance {
		single_cfg = {
			app_id = APP_ID,
		}
	}

	handle_storage: sdlhost.Rebuild_Handle
	host_app := sdlhost.App{
		title               = APP_TITLE,
		width               = i32(DEFAULT_WIN_W),
		height              = i32(DEFAULT_WIN_H),
		user_data           = app,
		canvas              = build_canvas,
		handle              = on_handle,
		on_focus_change     = on_focus_change,
		on_appearance       = on_appearance,
		on_ready            = on_ready,
		on_present          = on_present,
		on_second_instance  = on_second_instance,
		on_file_drop        = on_file_drop,
		on_notification     = on_notification,
		rebuild_handle      = &handle_storage,
		tray                = &app.tray,
		single_instance     = single_cfg,
		reduced_motion      = .Auto,
		follow_desktop_font = false,
	}
	controls.attach(&app.ui, &host_app)
	// No editable text fields in the main window; disable text_edit to avoid spurious IME activation.
	host_app.text_edit.enabled = false

	code := sdlhost.run(host_app, opts)
	if code != 0 {
		os.exit(code)
	}
}
