package main

import "core:fmt"
import "core:os"
import "core:strings"
import "visidrive:api"
import "visidrive:engine"

VERSION :: "0.1.0-dev"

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
	fmt.println("  visidrive refresh-token")
	fmt.println("  visidrive version")
}

cmd_login :: proc(args: []string) -> int {
	dev_name := default_device_name()
	sync_dir := default_sync_dir()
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

	platform := "linux"
	when ODIN_OS == .Darwin {
		platform = "macos"
	} else when ODIN_OS == .Windows {
		platform = "windows"
	}

	tok, err := api.login_via_browser(drive_origin, api_origin, dev_name, platform, api.open_system_browser)
	if err != "" {
		fmt.eprintf("Sign-in failed: %s\n", err)
		return 1
	}

	creds := Credentials{
		device_id    = tok.device_id,
		token        = tok.token,
		device_name  = tok.name if len(tok.name) > 0 else dev_name,
		api_origin   = api_origin,
		drive_origin = drive_origin,
		sync_dir     = sync_dir,
	}
	if serr := save_credentials(creds); serr != "" {
		fmt.eprintf("Failed to save credentials: %s\n", serr)
		return 1
	}
	if !os.exists(sync_dir) {
		_ = os.make_directory_all(sync_dir)
	}
	fmt.printf("Signed in as device %q (%s)\n", creds.device_name, creds.device_id)
	fmt.printf("Sync folder: %s\n", creds.sync_dir)
	fmt.println("Run `visidrive sync` or `visidrive daemon` to start syncing.")
	return 0
}

cmd_logout :: proc() -> int {
	creds, ok := load_credentials(context.temp_allocator)
	if !ok {
		fmt.println("Not signed in.")
		return 0
	}
	client := client_from_creds(creds)
	if len(creds.device_id) > 0 {
		if err := api.revoke_device(&client, creds.device_id); err != "" {
			fmt.eprintf("Warning: could not revoke device on server: %s\n", err)
		}
	}
	delete_credentials()
	fmt.println("Signed out and removed local device token.")
	return 0
}

cmd_status :: proc() -> int {
	creds, ok := load_credentials(context.temp_allocator)
	if !ok {
		fmt.println("Status: Signed out (run `visidrive login`)")
		return 0
	}
	fmt.printf("Device:      %s (%s)\n", creds.device_name, creds.device_id)
	fmt.printf("Sync folder: %s\n", creds.sync_dir)
	fmt.printf("Server:      %s\n", creds.api_origin)

	client := client_from_creds(creds)
	if st, err := api.fetch_status(&client, context.temp_allocator); err == "" {
		used_mb := f64(st.used) / (1024.0 * 1024.0)
		quota_gb := f64(st.quota) / (1024.0 * 1024.0 * 1024.0)
		fmt.printf("Storage:     %.1f MB / %.1f GB\n", used_mb, quota_gb)
	} else {
		fmt.printf("Server:      unreachable (%s)\n", err)
	}

	if os.exists(state_db_path()) {
		s, serr := engine.open_state_db(state_db_path())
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
	creds, ok := load_credentials(context.temp_allocator)
	if !ok {
		fmt.eprintln("Not signed in. Run `visidrive login` first.")
		return 1
	}
	ddir := data_dir()
	if !os.exists(ddir) {
		_ = os.make_directory_all(ddir)
	}
	client := client_from_creds(creds)
	cfg := engine.Engine_Config{
		sync_dir              = creds.sync_dir,
		device_name           = creds.device_name,
		bulk_delete_threshold = engine.DEFAULT_BULK_DELETE_THRESHOLD,
		allow_bulk_delete     = allow_bulk,
	}
	eng, eerr := engine.init_engine(state_db_path(), cfg, api.as_transport(&client))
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
	ddir := data_dir()
	if !os.exists(ddir) {
		_ = os.make_directory_all(ddir)
	}
	s, serr := engine.open_state_db(state_db_path())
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
	if !os.exists(state_db_path()) {
		fmt.println("No conflicts recorded.")
		return 0
	}
	s, serr := engine.open_state_db(state_db_path())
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
	creds, ok := load_credentials(context.temp_allocator)
	if !ok {
		fmt.eprintln("Not signed in.")
		return 1
	}
	client := client_from_creds(creds)
	resp, err := api.refresh_device_token(&client, context.temp_allocator)
	if err != "" {
		fmt.eprintf("Token refresh failed: %s\n", err)
		return 1
	}
	creds.token = resp.token
	if serr := save_credentials(creds); serr != "" {
		fmt.eprintf("Failed to save refreshed token: %s\n", serr)
		return 1
	}
	fmt.printf("Refreshed device token for %s\n", resp.device_id)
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
		creds, ok := load_credentials(context.temp_allocator)
		if !ok {
			fmt.eprintln("Not signed in. Run `visidrive login` first.")
			code = 1
		} else {
			code = run_daemon(creds, allow_bulk)
		}
	case "pause":
		code = cmd_set_paused(true)
	case "resume":
		code = cmd_set_paused(false)
	case "conflicts":
		code = cmd_conflicts()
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
