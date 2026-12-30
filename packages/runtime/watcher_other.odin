#+build !linux
#+build !windows
#+build !darwin
package syncruntime

import "core:time"

Inotify_Watcher :: struct {
	root_dir: string,
}

watcher_init :: proc(root_dir: string) -> (Inotify_Watcher, string) {
	return {root_dir = root_dir}, ""
}

watcher_destroy :: proc(w: ^Inotify_Watcher) {
	w^ = {}
}

watcher_poll :: proc(w: ^Inotify_Watcher, timeout_ms: i32) -> bool {
	if timeout_ms > 0 {
		time.sleep(time.Duration(timeout_ms) * time.Millisecond)
	}
	return false
}
