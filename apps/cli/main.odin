package main

import "core:fmt"
import "core:os"
import "core:strings"
import "visidrive:api"
import "visidrive:cloudfiles"
import "visidrive:engine"
import rt "visidrive:runtime"

VERSION :: "0.3.0"

print_usage :: proc() {
	fmt.println("VisiDrive Desktop CLI (" + VERSION + ")")
	fmt.println("")
	fmt.println("Usage:")
	fmt.println("  visidrive login [--name <device>] [--dir <path>] [--api <url>] [--drive <url>]")
	fmt.println("  visidrive logout")
	fmt.println("  visidrive status")
	fmt.println("  visidrive sync [--allow-bulk-delete]")
	fmt.println("  visidrive daemon [--allow-bulk-delete]")
	fmt.println("  visidrive pause")
	fmt.println("  visidrive resume")
	fmt.println("  visidrive conflicts")
	fmt.println("  visidrive open <path>")
	fmt.println("  visidrive link [--copy|-c] <path>")
	fmt.println("  visidrive share <path>")
	fmt.println("  visidrive pin <path>")
	fmt.println("  visidrive free-space <path>")
	fmt.println("  visidrive refresh-token")
	fmt.println("  visidrive version")
}

cmd_login :: proc(args: []string) -> int {
	dev_name := rt.default_device_name()
	sync_dir := rt.default_sync_dir()
	api_origin := api.DEFAULT_API_ORIGIN
	drive_origin := api.DEFAULT_DRIVE_ORIGIN

	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--name":
			if i + 1 < len(args) {
				i += 1
				dev_name = args[i]
			}
		case "--dir":
			if i + 1 < len(args) {
				i += 1
				sync_dir = args[i]
			}
		case "--api":
			if i + 1 < len(args) {
				i += 1
				api_origin = args[i]
			}
		case "--drive":
			if i + 1 < len(args) {
				i += 1
				drive_origin = args[i]
			}
		}
	}

	tok, err := api.login_via_browser(drive_origin, api_origin, dev_name, rt.current_platform(), api.open_system_browser)
	if err != "" {
		fmt.eprintf("Sign-in failed: %s\n", err)
		return 1
	}

	creds := rt.Credentials{
		device_id    = tok.device_id,
		token        = tok.token,
		device_name  = tok.name if len(tok.name) > 0 else dev_name,
		api_origin   = api_origin,
		drive_origin = drive_origin,
		sync_dir     = sync_dir,
	}
	if serr := rt.save_credentials(creds); serr != "" {
		fmt.eprintf("Failed to save credentials: %s\n", serr)
		return 1
	}
	if !os.exists(sync_dir) {
		_ = os.make_directory_all(sync_dir)
	}
	fmt.printf("Signed in as device %q (%s)\n", creds.device_name, creds.device_id)
	fmt.printf("Sync folder: %s\n", creds.sync_dir)
	fmt.println("Run `visidrive sync`, `visidrive daemon`, or `visidrive-desktop` to start syncing.")
	return 0
}

cmd_logout :: proc() -> int {
	creds, ok := rt.load_credentials(context.temp_allocator)
	if !ok {
		fmt.println("Not signed in.")
		return 0
	}
	client := rt.client_from_creds(creds)
	if len(creds.device_id) > 0 {
		if err := api.revoke_device(&client, creds.device_id); err != "" {
			fmt.eprintf("Warning: could not revoke device on server: %s\n", err)
		}
	}
	rt.delete_credentials()
	if len(creds.sync_dir) > 0 {
		cloudfiles.provider_unregister(creds.sync_dir)
	}
	rt.unregister_explorer_integration()
	fmt.println("Signed out and removed local device token.")
	return 0
}

cmd_status :: proc() -> int {
	creds, ok := rt.load_credentials(context.temp_allocator)
	if !ok {
		fmt.println("Status: Signed out (run `visidrive login`)")
		return 0
	}
	fmt.printf("Device:      %s (%s)\n", creds.device_name, creds.device_id)
	fmt.printf("Sync folder: %s\n", creds.sync_dir)
	fmt.printf("Server:      %s\n", creds.api_origin)

	client := rt.client_from_creds(creds)
	if st, err := api.fetch_status(&client, context.temp_allocator); err == "" {
		fmt.printf("Storage:     %s / %s\n", rt.format_bytes(st.used), rt.format_bytes(st.quota))
	} else {
		fmt.printf("Server:      unreachable (%s)\n", err)
	}

	if os.exists(rt.state_db_path()) {
		s, serr := engine.open_state_db(rt.state_db_path())
		if serr == "" {
			defer engine.close_state_db(&s)
			cur, has_cur := engine.get_cursor(&s)
			paused := engine.is_paused(&s)
			agreed, _ := engine.load_agreed_tree(&s, context.temp_allocator)
			conflicts, _ := engine.list_conflicts(&s, context.temp_allocator)
			fmt.printf("Sync state:  %s\n", "Paused" if paused else "Active")
			if has_cur {
				fmt.printf("Cursor:      %d\n", cur)
			}
			fmt.printf("Tracked:     %d items\n", len(agreed))
			fmt.printf("Conflicts:   %d recorded\n", len(conflicts))
			if bd, ok_bd := engine.get_meta(&s, "bulk_delete_paused", context.temp_allocator); ok_bd && len(bd) > 0 {
				fmt.printf("Warning:     %s\n", bd)
			}
		}
	}
	return 0
}

cmd_sync :: proc(args: []string) -> int {
	allow_bulk := false
	for a in args {
		if a == "--allow-bulk-delete" {
			allow_bulk = true
		}
	}
	creds, ok := rt.load_credentials(context.temp_allocator)
	if !ok {
		fmt.eprintln("Not signed in. Run `visidrive login` first.")
		return 1
	}
	ddir := rt.data_dir()
	if !os.exists(ddir) {
		_ = os.make_directory_all(ddir)
	}
	client := rt.client_from_creds(creds)
	cfg := engine.Engine_Config{
		sync_dir              = creds.sync_dir,
		device_name           = creds.device_name,
		drive_origin          = creds.drive_origin,
		bulk_delete_threshold = engine.DEFAULT_BULK_DELETE_THRESHOLD,
		allow_bulk_delete     = allow_bulk,
	}
	eng, eerr := engine.init_engine(rt.state_db_path(), cfg, api.as_transport(&client))
	if eerr != "" {
		fmt.eprintf("Failed to open sync state: %s\n", eerr)
		return 1
	}
	defer engine.destroy_engine(&eng)

	stats, err := engine.sync_once(&eng, 0)
	if err != "" {
		fmt.eprintf("Sync failed: %s\n", err)
		return 1
	}
	if stats.bulk_delete_paused {
		fmt.eprintf("Paused: %s\nRe-run with `visidrive sync --allow-bulk-delete` to approve.\n", stats.bulk_delete_reason)
		return 2
	}
	fmt.printf(
		"Synced %s (up=%d down=%d mv_r=%d mv_l=%d trash=%d del=%d conflicts=%d errs=%d)\n",
		creds.sync_dir,
		stats.uploaded,
		stats.downloaded,
		stats.moved_remote,
		stats.moved_local,
		stats.trashed_remote,
		stats.deleted_local,
		stats.conflicts_resolved,
		stats.errors,
	)
	return 0 if stats.errors == 0 else 1
}

cmd_set_paused :: proc(paused: bool) -> int {
	ddir := rt.data_dir()
	if !os.exists(ddir) {
		_ = os.make_directory_all(ddir)
	}
	s, serr := engine.open_state_db(rt.state_db_path())
	if serr != "" {
		fmt.eprintf("Failed to open sync state: %s\n", serr)
		return 1
	}
	defer engine.close_state_db(&s)
	_ = engine.set_paused(&s, paused)
	fmt.println("Syncing paused." if paused else "Syncing resumed.")
	return 0
}

cmd_conflicts :: proc() -> int {
	if !os.exists(rt.state_db_path()) {
		fmt.println("No conflicts recorded.")
		return 0
	}
	s, serr := engine.open_state_db(rt.state_db_path())
	if serr != "" {
		fmt.eprintf("Failed to open sync state: %s\n", serr)
		return 1
	}
	defer engine.close_state_db(&s)
	conflicts, _ := engine.list_conflicts(&s, context.temp_allocator)
	if len(conflicts) == 0 {
		fmt.println("No conflicts recorded.")
		return 0
	}
	for c in conflicts {
		fmt.printf("[%s] %s -> %s\n", c.created_at, c.path, c.conflict_path)
	}
	return 0
}

cmd_refresh_token :: proc() -> int {
	creds, ok := rt.load_credentials(context.temp_allocator)
	if !ok {
		fmt.eprintln("Not signed in.")
		return 1
	}
	client := rt.client_from_creds(creds)
	resp, err := api.refresh_device_token(&client, context.temp_allocator)
	if err != "" {
		fmt.eprintf("Token refresh failed: %s\n", err)
		return 1
	}
	creds.token = resp.token
	if serr := rt.save_credentials(creds); serr != "" {
		fmt.eprintf("Failed to save refreshed token: %s\n", serr)
		return 1
	}
	fmt.printf("Refreshed device token for %s\n", resp.device_id)
	return 0
}

cmd_open :: proc(args: []string) -> int {
	if len(args) < 1 || len(strings.trim_space(args[0])) == 0 {
		fmt.eprintln("Usage: visidrive open <path>")
		return 2
	}
	creds, signed_in := rt.load_credentials(context.temp_allocator)
	sync_dir := creds.sync_dir if signed_in && len(creds.sync_dir) > 0 else rt.default_sync_dir()
	drive_origin := creds.drive_origin if signed_in && len(creds.drive_origin) > 0 else api.DEFAULT_DRIVE_ORIGIN

	target, ok := rt.resolve_sync_target(args[0], sync_dir, rt.state_db_path(), context.temp_allocator)
	if !ok {
		fmt.eprintf("Could not find %q in VisiDrive sync state or shortcut metadata.\n", args[0])
		return 1
	}

	url := ""
	if signed_in && len(target.rel_path) > 0 && engine.is_remote_linked_app(target.app) {
		client := rt.client_from_creds(creds)
		if editor_url, err := api.open_linked_url(&client, target.rel_path, context.temp_allocator); err == "" && len(editor_url) > 0 {
			url = editor_url
		}
	}
	if len(url) == 0 && len(target.shortcut_url) > 0 {
		url = target.shortcut_url
	}
	if len(url) == 0 && len(target.node_id) > 0 {
		url = rt.drive_item_url(drive_origin, target.node_id, context.temp_allocator)
	}
	if len(url) == 0 {
		fmt.eprintf("No Drive link available for %q.\n", args[0])
		return 1
	}
	if !api.open_system_browser(url) {
		fmt.println(url)
	}
	return 0
}

cmd_link :: proc(args: []string) -> int {
	copy_flag := false
	file_arg := ""
	for a in args {
		if a == "--copy" || a == "-c" {
			copy_flag = true
		} else if len(file_arg) == 0 {
			file_arg = a
		}
	}
	if len(file_arg) == 0 {
		fmt.eprintln("Usage: visidrive link [--copy|-c] <path>")
		return 2
	}
	creds, signed_in := rt.load_credentials(context.temp_allocator)
	sync_dir := creds.sync_dir if signed_in && len(creds.sync_dir) > 0 else rt.default_sync_dir()
	drive_origin := creds.drive_origin if signed_in && len(creds.drive_origin) > 0 else api.DEFAULT_DRIVE_ORIGIN

	target, ok := rt.resolve_sync_target(file_arg, sync_dir, rt.state_db_path(), context.temp_allocator)
	if !ok {
		fmt.eprintf("Could not find %q in VisiDrive sync state.\n", file_arg)
		return 1
	}
	url := ""
	if len(target.node_id) > 0 {
		url = rt.drive_item_url(drive_origin, target.node_id, context.temp_allocator)
	} else if len(target.shortcut_url) > 0 {
		url = target.shortcut_url
	}
	if len(url) == 0 {
		fmt.eprintf("No Drive link available for %q.\n", file_arg)
		return 1
	}
	fmt.println(url)
	if copy_flag {
		if !rt.copy_to_clipboard(url) {
			when ODIN_OS == .Linux {
				fmt.eprintln("Warning: could not copy to clipboard (install wl-copy or xclip).")
			} else {
				fmt.eprintln("Warning: could not copy to clipboard.")
			}
		}
	}
	return 0
}

cmd_share :: proc(args: []string) -> int {
	if len(args) < 1 || len(strings.trim_space(args[0])) == 0 {
		fmt.eprintln("Usage: visidrive share <path>")
		return 2
	}
	creds, signed_in := rt.load_credentials(context.temp_allocator)
	sync_dir := creds.sync_dir if signed_in && len(creds.sync_dir) > 0 else rt.default_sync_dir()
	drive_origin := creds.drive_origin if signed_in && len(creds.drive_origin) > 0 else api.DEFAULT_DRIVE_ORIGIN

	target, ok := rt.resolve_sync_target(args[0], sync_dir, rt.state_db_path(), context.temp_allocator)
	if !ok || len(target.rel_path) == 0 {
		fmt.eprintf("Could not find %q inside %s.\n", args[0], sync_dir)
		return 1
	}
	url := rt.drive_share_url(drive_origin, target.rel_path, target.is_folder, context.temp_allocator)
	if !api.open_system_browser(url) {
		fmt.println(url)
	}
	return 0
}

cmd_pin :: proc(args: []string) -> int {
	if len(args) < 1 || len(strings.trim_space(args[0])) == 0 {
		fmt.eprintln("Usage: visidrive pin <path>")
		return 2
	}
	creds, signed_in := rt.load_credentials(context.temp_allocator)
	sync_dir := creds.sync_dir if signed_in && len(creds.sync_dir) > 0 else rt.default_sync_dir()
	_, full := rt.path_relative_to_sync_dir(args[0], sync_dir, context.temp_allocator)
	if len(full) == 0 {
		full = args[0]
	}
	if err := cloudfiles.pin_offline(full); err != "" {
		fmt.eprintf("Pin failed: %s\n", err)
		return 1
	}
	fmt.printf("Pinned for offline access: %s\n", full)
	return 0
}

cmd_free_space :: proc(args: []string) -> int {
	if len(args) < 1 || len(strings.trim_space(args[0])) == 0 {
		fmt.eprintln("Usage: visidrive free-space <path>")
		return 2
	}
	creds, signed_in := rt.load_credentials(context.temp_allocator)
	sync_dir := creds.sync_dir if signed_in && len(creds.sync_dir) > 0 else rt.default_sync_dir()
	_, full := rt.path_relative_to_sync_dir(args[0], sync_dir, context.temp_allocator)
	if len(full) == 0 {
		full = args[0]
	}
	if err := cloudfiles.free_up_space(full); err != "" {
		fmt.eprintf("Free up space failed: %s\n", err)
		return 1
	}
	fmt.printf("Freed local space (online-only): %s\n", full)
	return 0
}

main :: proc() {
	args := os.args
	if len(args) < 2 {
		print_usage()
		os.exit(0)
	}
	cmd := strings.trim_space(args[1])
	rest := args[2:]

	code := 0
	switch cmd {
	case "login":
		code = cmd_login(rest)
	case "logout":
		code = cmd_logout()
	case "status":
		code = cmd_status()
	case "sync":
		code = cmd_sync(rest)
	case "daemon":
		allow_bulk := false
		for a in rest {
			if a == "--allow-bulk-delete" {
				allow_bulk = true
			}
		}
		creds, ok := rt.load_credentials(context.temp_allocator)
		if !ok {
			fmt.eprintln("Not signed in. Run `visidrive login` first.")
			code = 1
		} else {
			code = rt.run_daemon_blocking(creds, allow_bulk)
		}
	case "pause":
		code = cmd_set_paused(true)
	case "resume":
		code = cmd_set_paused(false)
	case "conflicts":
		code = cmd_conflicts()
	case "open":
		code = cmd_open(rest)
	case "link":
		code = cmd_link(rest)
	case "share":
		code = cmd_share(rest)
	case "pin":
		code = cmd_pin(rest)
	case "free-space":
		code = cmd_free_space(rest)
	case "refresh-token":
		code = cmd_refresh_token()
	case "version", "--version", "-v":
		fmt.println("visidrive " + VERSION)
	case "help", "--help", "-h":
		print_usage()
	case:
		fmt.eprintf("Unknown command: %s\n\n", cmd)
		print_usage()
		code = 2
	}
	os.exit(code)
}
