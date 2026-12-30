#+build !windows
#+build !darwin
package syncruntime

keychain_save_token :: proc(target_key: string, token: string) -> bool {
	_ = target_key
	_ = token
	return false
}

keychain_load_token :: proc(target_key: string, allocator := context.allocator) -> (token: string, ok: bool) {
	_ = target_key
	_ = allocator
	return "", false
}

keychain_delete_token :: proc(target_key: string) {
	_ = target_key
}
