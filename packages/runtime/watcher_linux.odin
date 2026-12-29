#+build linux
package syncruntime

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "visidrive:engine"

// Recursive Linux inotify directory watcher over ~/VisiDrive.
// Coalesces file events and automatically watches newly created subdirectories.

Inotify_Watcher :: struct {
	fd:       linux.Fd,
	root_dir: string,
	wd_paths: map[linux.Wd]string,
}

WATCH_MASK :: linux.Inotify_Event_Mask{
	.CREATE,
	.DELETE,
	.MODIFY,
	.CLOSE_WRITE,
	.MOVED_FROM,
	.MOVED_TO,
	.DELETE_SELF,
	.MOVE_SELF,
}

watcher_init :: proc(root_dir: string) -> (w: Inotify_Watcher, err_msg: string) {
	if !os.exists(root_dir) {
		_ = os.make_directory_all(root_dir)
	}
	fd, errno := linux.inotify_init1({.NONBLOCK, .CLOEXEC})
	if errno != .NONE {
		return {}, fmt.tprintf("inotify_init1 failed: %v", errno)
	}
	w = Inotify_Watcher{
		fd       = fd,
		root_dir = strings.clone(root_dir),
		wd_paths = make(map[linux.Wd]string),
	}
	watcher_add_recursive(&w, root_dir)
	return w, ""
}

watcher_destroy :: proc(w: ^Inotify_Watcher) {
	if w.fd > 0 {
		_ = linux.close(w.fd)
		w.fd = 0
	}
	for _, p in w.wd_paths {
		delete(p)
	}
	delete(w.wd_paths)
	delete(w.root_dir)
}

watcher_add_dir :: proc(w: ^Inotify_Watcher, dir_path: string) {
	cpath := strings.clone_to_cstring(dir_path, context.temp_allocator)
	wd, errno := linux.inotify_add_watch(w.fd, cpath, WATCH_MASK)
	if errno != .NONE {
		return
	}
	if old, exists := w.wd_paths[wd]; exists {
		delete(old)
	}
	w.wd_paths[wd] = strings.clone(dir_path)
}

watcher_add_recursive :: proc(w: ^Inotify_Watcher, dir_path: string) {
	watcher_add_dir(w, dir_path)
	fis, err := os.read_all_directory_by_path(dir_path, context.temp_allocator)
	if err != nil {
		return
	}
	for fi in fis {
		if fi.type != .Directory || engine.is_ignored_name(fi.name) {
			continue
		}
		sub := engine.os_join(dir_path, fi.name, context.temp_allocator)
		watcher_add_recursive(w, sub)
	}
}

// watcher_poll waits up to timeout_ms for any filesystem event. Returns true if
// one or more non-ignored events arrived, and re-adds watches on new folders.
watcher_poll :: proc(w: ^Inotify_Watcher, timeout_ms: i32) -> (changed: bool) {
	pfd := [1]linux.Poll_Fd{{fd = w.fd, events = {.IN}}}
	n, errno := linux.poll(pfd[:], timeout_ms)
	if errno != .NONE || n <= 0 {
		return false
	}

	buf: [8192]byte
	for {
		r, rerr := linux.read(w.fd, buf[:])
		if rerr != .NONE || r <= 0 {
			break
		}
		offset := 0
		for offset + size_of(Inotify_Event_Header) <= r {
			hdr := (^Inotify_Event_Header)(&buf[offset])
			name_start := offset + size_of(Inotify_Event_Header)
			name_end := min(name_start + int(hdr.len), r)
			raw_name := string(buf[name_start:name_end])
			// Strip trailing NUL padding from kernel inotify_event.name.
			if nul := strings.index_byte(raw_name, 0); nul >= 0 {
				raw_name = raw_name[:nul]
			}
			mask := transmute(linux.Inotify_Event_Mask)hdr.mask

			if .Q_OVERFLOW in mask {
				// Queue overflowed: force a full rescan & re-watch.
				watcher_add_recursive(w, w.root_dir)
				changed = true
			} else if len(raw_name) == 0 || !engine.is_ignored_name(raw_name) {
				changed = true
				if (.CREATE in mask || .MOVED_TO in mask) && (.ISDIR in mask) {
					if parent, ok := w.wd_paths[hdr.wd]; ok && len(raw_name) > 0 {
						sub := engine.os_join(parent, raw_name, context.temp_allocator)
						watcher_add_recursive(w, sub)
					}
				}
			}

			offset += size_of(Inotify_Event_Header) + int(hdr.len)
		}
	}
	return changed
}

@(private = "file")
Inotify_Event_Header :: struct {
	wd:     linux.Wd,
	mask:   u32,
	cookie: u32,
	len:    u32,
}
