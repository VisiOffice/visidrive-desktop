package syncruntime

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "visidrive:api"
import "visidrive:engine"

Credentials :: struct {
	device_id:    string `json:"device_id"`,
	token:        string `json:"token"`,
	device_name:  string `json:"device_name"`,
	api_origin:   string `json:"api_origin"`,
	drive_origin: string `json:"drive_origin"`,
	sync_dir:     string `json:"sync_dir"`,
}

App_Prefs :: struct {
	close_to_tray:   bool `json:"close_to_tray"`,
	start_minimized: bool `json:"start_minimized"`,
	online_only:     bool `json:"online_only"`,
}

default_prefs :: proc() -> App_Prefs {
	when ODIN_OS == .Windows {
		return {
			close_to_tray   = true,
			start_minimized = false,
			online_only     = true,
		}
	} else {
		return {
			close_to_tray   = true,
			start_minimized = false,
			online_only     = false,
		}
	}
}

clone_credentials :: proc(c: Credentials, allocator := context.allocator) -> Credentials {
	return {
		device_id    = strings.clone(c.device_id, allocator),
		token        = strings.clone(c.token, allocator),
		device_name  = strings.clone(c.device_name, allocator),
		api_origin   = strings.clone(c.api_origin, allocator),
		drive_origin = strings.clone(c.drive_origin, allocator),
		sync_dir     = strings.clone(c.sync_dir, allocator),
	}
}

destroy_credentials :: proc(c: ^Credentials, allocator := context.allocator) {
	delete(c.device_id, allocator)
	delete(c.token, allocator)
	delete(c.device_name, allocator)
	delete(c.api_origin, allocator)
	delete(c.drive_origin, allocator)
	delete(c.sync_dir, allocator)
	c^ = {}
}

get_env_str :: proc(key: string, allocator := context.temp_allocator) -> string {
	v, ok := os.lookup_env(key, allocator)
	if !ok {
		return ""
	}
	return v
}

default_home :: proc(allocator := context.temp_allocator) -> string {
	when ODIN_OS == .Windows {
		if up := get_env_str("USERPROFILE", allocator); len(up) > 0 {
			return up
		}
		drive := get_env_str("HOMEDRIVE", context.temp_allocator)
		hpath := get_env_str("HOMEPATH", context.temp_allocator)
		if len(drive) > 0 && len(hpath) > 0 {
			return strings.concatenate({drive, hpath}, allocator)
		}
	}
	h := get_env_str("HOME", allocator)
	if len(h) == 0 {
		return "."
	}
	return h
}

config_dir :: proc(allocator := context.temp_allocator) -> string {
	if env_cfg := get_env_str("VISIDRIVE_CONFIG_DIR", allocator); len(env_cfg) > 0 {
		return env_cfg
	}
	when ODIN_OS == .Windows {
		if appdata := get_env_str("APPDATA", context.temp_allocator); len(appdata) > 0 {
			return engine.os_join(appdata, "VisiDrive", allocator)
		}
		return engine.os_join(default_home(), "AppData\\Roaming\\VisiDrive", allocator)
	} else when ODIN_OS == .Darwin {
		group_dir := engine.os_join(default_home(), "Library/Group Containers/group.app.visioffice.visidrive", context.temp_allocator)
		if os.exists(group_dir) {
			return strings.clone(group_dir, allocator)
		}
		return engine.os_join(default_home(), "Library/Application Support/VisiDrive", allocator)
	} else {
		xdg := get_env_str("XDG_CONFIG_HOME", context.temp_allocator)
		if len(xdg) > 0 {
			return engine.os_join(xdg, "visidrive", allocator)
		}
		return engine.os_join(engine.os_join(default_home(), ".config", context.temp_allocator), "visidrive", allocator)
	}
}

data_dir :: proc(allocator := context.temp_allocator) -> string {
	if env_data := get_env_str("VISIDRIVE_DATA_DIR", allocator); len(env_data) > 0 {
		return env_data
	}
	when ODIN_OS == .Windows {
		if local := get_env_str("LOCALAPPDATA", context.temp_allocator); len(local) > 0 {
			return engine.os_join(local, "VisiDrive", allocator)
		}
		return engine.os_join(default_home(), "AppData\\Local\\VisiDrive", allocator)
	} else when ODIN_OS == .Darwin {
		group_dir := engine.os_join(default_home(), "Library/Group Containers/group.app.visioffice.visidrive", context.temp_allocator)
		if os.exists(group_dir) {
			return strings.clone(group_dir, allocator)
		}
		return engine.os_join(default_home(), "Library/Application Support/VisiDrive", allocator)
	} else {
		xdg := get_env_str("XDG_DATA_HOME", context.temp_allocator)
		if len(xdg) > 0 {
			return engine.os_join(xdg, "visidrive", allocator)
		}
		return engine.os_join(engine.os_join(default_home(), ".local/share", context.temp_allocator), "visidrive", allocator)
	}
}

credentials_path :: proc(allocator := context.temp_allocator) -> string {
	return engine.os_join(config_dir(), "credentials.json", allocator)
}

prefs_path :: proc(allocator := context.temp_allocator) -> string {
	return engine.os_join(config_dir(), "prefs.json", allocator)
}

state_db_path :: proc(allocator := context.temp_allocator) -> string {
	return engine.os_join(data_dir(), "state.db", allocator)
}

default_sync_dir :: proc(allocator := context.temp_allocator) -> string {
	if env_dir := get_env_str("VISIDRIVE_DIR", allocator); len(env_dir) > 0 {
		return env_dir
	}
	return engine.os_join(default_home(), "VisiDrive", allocator)
}

default_device_name :: proc(allocator := context.temp_allocator) -> string {
	when ODIN_OS == .Windows {
		if comp := get_env_str("COMPUTERNAME", context.temp_allocator); len(comp) > 0 {
			return strings.clone(strings.trim_space(comp), allocator)
		}
		return strings.clone("Windows PC", allocator)
	} else when ODIN_OS == .Darwin {
		if host := get_env_str("HOSTNAME", context.temp_allocator); len(host) > 0 {
			h := strings.trim_suffix(strings.trim_space(host), ".local")
			if len(h) > 0 {
				return strings.clone(h, allocator)
			}
		}
		return strings.clone("Mac", allocator)
	} else {
		if data, err := os.read_entire_file_from_path("/etc/hostname", context.temp_allocator); err == nil {
			h := strings.trim_space(string(data))
			if len(h) > 0 {
				return strings.clone(h, allocator)
			}
		}
		return strings.clone("Linux Desktop", allocator)
	}
}

current_platform :: proc() -> string {
	when ODIN_OS == .Darwin {
		return "macos"
	} else when ODIN_OS == .Windows {
		return "windows"
	} else {
		return "linux"
	}
}

@(private = "file")
token_keychain_target :: proc(allocator := context.temp_allocator) -> string {
	if env_cfg := get_env_str("VISIDRIVE_CONFIG_DIR", context.temp_allocator); len(env_cfg) > 0 {
		tag := engine.sha256_bytes(transmute([]byte)env_cfg, context.temp_allocator)
		return fmt.aprintf("VisiOffice:VisiDrive:token:%s", tag[:16], allocator = allocator)
	}
	return strings.clone("VisiOffice:VisiDrive:token", allocator)
}

save_credentials :: proc(creds: Credentials) -> string {
	cdir := config_dir()
	if !os.exists(cdir) {
		if err := os.make_directory_all(cdir); err != nil {
			return fmt.tprintf("create %s: %v", cdir, err)
		}
	}

	to_write := creds
	// On Windows, keep the secret device token in Windows Credential Manager
	// and write only non-secret device metadata to credentials.json.
	if len(creds.token) > 0 && keychain_save_token(token_keychain_target(), creds.token) {
		to_write.token = ""
	}

	bytes, merr := json.marshal(to_write, {pretty = true}, context.temp_allocator)
	if merr != nil {
		return "marshal credentials failed"
	}
	path := credentials_path()
	// Owner-only permissions (0600) so the device token is never world-readable.
	f, ferr := os.open(path, {.Write, .Create, .Trunc}, os.perm_number(0o600))
	if ferr != nil {
		return fmt.tprintf("open %s: %v", path, ferr)
	}
	defer os.close(f)
	if _, werr := os.write(f, bytes); werr != nil {
		return fmt.tprintf("write %s: %v", path, werr)
	}
	return ""
}

load_credentials :: proc(allocator := context.allocator) -> (creds: Credentials, ok: bool) {
	path := credentials_path()
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil {
		return {}, false
	}
	if uerr := json.unmarshal(data, &creds, allocator = allocator); uerr != nil {
		return {}, false
	}
	if len(creds.token) == 0 {
		if kc_tok, kc_ok := keychain_load_token(token_keychain_target(), allocator); kc_ok {
			creds.token = kc_tok
		}
	}
	if len(creds.api_origin) == 0 {
		creds.api_origin = strings.clone(api.DEFAULT_API_ORIGIN, allocator)
	}
	if len(creds.drive_origin) == 0 {
		creds.drive_origin = strings.clone(api.DEFAULT_DRIVE_ORIGIN, allocator)
	}
	if len(creds.sync_dir) == 0 {
		creds.sync_dir = default_sync_dir(allocator)
	}
	if len(creds.device_name) == 0 {
		creds.device_name = default_device_name(allocator)
	}
	return creds, len(creds.token) > 0
}

delete_credentials :: proc() {
	keychain_delete_token(token_keychain_target())
	_ = os.remove(credentials_path())
}

save_prefs :: proc(prefs: App_Prefs) -> string {
	cdir := config_dir()
	if !os.exists(cdir) {
		if err := os.make_directory_all(cdir); err != nil {
			return fmt.tprintf("create %s: %v", cdir, err)
		}
	}
	bytes, merr := json.marshal(prefs, {pretty = true}, context.temp_allocator)
	if merr != nil {
		return "marshal prefs failed"
	}
	path := prefs_path()
	if err := os.write_entire_file(path, bytes); err != nil {
		return fmt.tprintf("write %s: %v", path, err)
	}
	return ""
}

load_prefs :: proc() -> App_Prefs {
	prefs := default_prefs()
	path := prefs_path()
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil {
		return prefs
	}
	_ = json.unmarshal(data, &prefs, allocator = context.temp_allocator)
	return prefs
}

client_from_creds :: proc(creds: Credentials) -> api.Client {
	return api.Client{
		api_origin   = creds.api_origin,
		drive_origin = creds.drive_origin,
		token        = creds.token,
		device_id    = creds.device_id,
	}
}
