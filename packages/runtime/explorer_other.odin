#+build !windows
package syncruntime

register_explorer_integration :: proc(sync_dir: string, exe_path: string, icon_path: string) {
	_ = sync_dir
	_ = exe_path
	_ = icon_path
}

unregister_explorer_integration :: proc() {}
