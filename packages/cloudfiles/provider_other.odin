#+build !windows
package cloudfiles

import "visidrive:api"
import "visidrive:engine"

Cloud_Provider :: struct {}

provider_start :: proc(sync_dir: string, device_id: string, client: api.Client) -> (^Cloud_Provider, bool) {
	_ = sync_dir
	_ = device_id
	_ = client
	return nil, false
}

provider_stop :: proc(p: ^Cloud_Provider) {
	_ = p
}

provider_unregister :: proc(sync_dir: string) {
	_ = sync_dir
}

provider_as_hooks :: proc(p: ^Cloud_Provider) -> engine.Cloud_Files_Hooks {
	_ = p
	return {}
}

pin_offline :: proc(full_path: string) -> string {
	_ = full_path
	return "online-only placeholders are only supported on Windows"
}

free_up_space :: proc(full_path: string) -> string {
	_ = full_path
	return "online-only placeholders are only supported on Windows"
}
