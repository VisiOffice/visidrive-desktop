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
}

default_prefs :: proc() -> App_Prefs {
	return {
		close_to_tray   = true,
		start_minimized = false,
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
	h := get_env_str("HOME", allocator)
	if len(h) == 0 {
		return "."
	}
	return h
}

config_dir :: proc(allocator := context.temp_allocator) -> string {
	xdg := get_env_str("XDG_CONFIG_HOME", context.temp_allocator)
	if len(xdg) > 0 {
		return engine.os_join(xdg, "visidrive", allocator)
	}
	return engine.os_join(engine.os_join(default_home(), ".config", context.temp_allocator), "visidrive", allocator)
}

data_dir :: proc(allocator := context.temp_allocator) -> string {
	xdg := get_env_str("XDG_DATA_HOME", context.temp_allocator)
	if len(xdg) > 0 {
		return engine.os_join(xdg, "visidrive", allocator)
	}
	return engine.os_join(engine.os_join(default_home(), ".local/share", context.temp_allocator), "visidrive", allocator)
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
	if data, err := os.read_entire_file_from_path("/etc/hostname", context.temp_allocator); err == nil {
		h := strings.trim_space(string(data))
		if len(h) > 0 {
			return strings.clone(h, allocator)
		}
	}
	return strings.clone("Linux Desktop", allocator)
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

save_credentials :: proc(creds: Credentials) -> string {
	cdir := config_dir()
	if !os.exists(cdir) {
		if err := os.make_directory_all(cdir); err != nil {
			return fmt.tprintf("create %s: %v", cdir, err)
		}
	}
	bytes, merr := json.marshal(creds, {pretty = true}, context.temp_allocator)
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
