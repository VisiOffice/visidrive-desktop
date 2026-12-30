#+build windows
package syncruntime

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "core:unicode/utf16"
import win "core:sys/windows"
import "visidrive:engine"

// Recursive Windows directory watcher backed by overlapped ReadDirectoryChangesW.
// Watches the entire VisiDrive tree (including newly created subdirectories) with
// a single directory handle and wakes within timeout_ms on any non-ignored change.

@(private = "file")
WIN_WATCH_BUF_SIZE :: 64 * 1024

@(private = "file")
WIN_WATCH_FILTER :: win.DWORD(
	win.FILE_NOTIFY_CHANGE_FILE_NAME |
	win.FILE_NOTIFY_CHANGE_DIR_NAME |
	win.FILE_NOTIFY_CHANGE_SIZE |
	win.FILE_NOTIFY_CHANGE_LAST_WRITE,
)

Inotify_Watcher :: struct {
	dir_handle: win.HANDLE,
	event:      win.HANDLE,
	ov:         win.OVERLAPPED,
	buf:        []u8,
	armed:      bool,
	root_dir:   string,
}

@(private = "file")
watcher_arm :: proc(w: ^Inotify_Watcher) -> bool {
	if w.dir_handle == nil || w.dir_handle == win.INVALID_HANDLE_VALUE || w.event == nil {
		return false
	}
	_ = win.ResetEvent(w.event)
	w.ov = {}
	w.ov.hEvent = w.event

	ok := win.ReadDirectoryChangesW(
		w.dir_handle,
		raw_data(w.buf),
		win.DWORD(len(w.buf)),
		true, // bWatchSubtree: recursive
		WIN_WATCH_FILTER,
		nil,
		&w.ov,
		nil,
	)
	if !ok {
		err := win.GetLastError()
		if err != win.ERROR_IO_PENDING {
			w.armed = false
			return false
		}
	}
	w.armed = true
	return true
}

watcher_init :: proc(root_dir: string) -> (w: Inotify_Watcher, err_msg: string) {
	if !os.exists(root_dir) {
		_ = os.make_directory_all(root_dir)
	}
	native, _ := strings.replace_all(root_dir, "/", "\\", context.temp_allocator)
	wpath := win.utf8_to_wstring(native, context.temp_allocator)
	if wpath == nil {
		return {}, "failed to convert sync_dir to UTF-16"
	}

	handle := win.CreateFileW(
		wpath,
		win.FILE_LIST_DIRECTORY,
		win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE,
		nil,
		win.OPEN_EXISTING,
		win.FILE_FLAG_BACKUP_SEMANTICS | win.FILE_FLAG_OVERLAPPED,
		nil,
	)
	if handle == win.INVALID_HANDLE_VALUE {
		return {}, fmt.tprintf("CreateFileW(%s) failed: %d", root_dir, win.GetLastError())
	}

	ev := win.CreateEventW(nil, true, false, nil)
	if ev == nil {
		win.CloseHandle(handle)
		return {}, fmt.tprintf("CreateEventW failed: %d", win.GetLastError())
	}

	w = Inotify_Watcher{
		dir_handle = handle,
		event      = ev,
		buf        = make([]u8, WIN_WATCH_BUF_SIZE),
		root_dir   = strings.clone(root_dir),
	}
	_ = watcher_arm(&w)
	return w, ""
}

watcher_destroy :: proc(w: ^Inotify_Watcher) {
	if w.dir_handle != nil && w.dir_handle != win.INVALID_HANDLE_VALUE {
		if w.armed {
			_ = win.CancelIo(w.dir_handle)
			transferred: win.DWORD = 0
			_ = win.GetOverlappedResult(w.dir_handle, &w.ov, &transferred, true)
			w.armed = false
		}
		win.CloseHandle(w.dir_handle)
		w.dir_handle = nil
	}
	if w.event != nil {
		win.CloseHandle(w.event)
		w.event = nil
	}
	delete(w.buf)
	delete(w.root_dir)
	w^ = {}
}

watcher_poll :: proc(w: ^Inotify_Watcher, timeout_ms: i32) -> (changed: bool) {
	if w.dir_handle == nil || w.dir_handle == win.INVALID_HANDLE_VALUE || w.event == nil {
		if timeout_ms > 0 {
			time.sleep(time.Duration(timeout_ms) * time.Millisecond)
		}
		return false
	}
	if !w.armed {
		if !watcher_arm(w) {
			if timeout_ms > 0 {
				time.sleep(time.Duration(timeout_ms) * time.Millisecond)
			}
			return false
		}
	}

	wait_ms := win.DWORD(timeout_ms) if timeout_ms > 0 else win.DWORD(0)
	res := win.WaitForSingleObject(w.event, wait_ms)
	if res == win.WAIT_TIMEOUT {
		return false
	}
	if res != win.WAIT_OBJECT_0 {
		return false
	}

	w.armed = false
	bytes_returned: win.DWORD = 0
	if !win.GetOverlappedResult(w.dir_handle, &w.ov, &bytes_returned, false) {
		_ = watcher_arm(w)
		return true // conservative: trigger scan after transient watcher error
	}

	if bytes_returned == 0 {
		// Kernel notification buffer overflowed: force a full rescan.
		_ = watcher_arm(w)
		return true
	}

	// Walk FILE_NOTIFY_INFORMATION entries and ignore OS/temp noise.
	offset := u32(0)
	limit := min(u32(bytes_returned), u32(len(w.buf)))
	for offset + u32(size_of(win.FILE_NOTIFY_INFORMATION)) <= limit {
		info := (^win.FILE_NOTIFY_INFORMATION)(&w.buf[offset])
		name_units := int(info.FileNameLength / 2)
		if name_units > 0 {
			name_bytes_end := offset + u32(offset_of(win.FILE_NOTIFY_INFORMATION, FileName)) + info.FileNameLength
			if name_bytes_end <= limit {
				u16_slice := ([^]u16)(&info.FileName[0])[:name_units]
				utf8_buf := make([]u8, name_units * 3 + 1, context.temp_allocator)
				n := utf16.decode_to_utf8(utf8_buf, u16_slice)
				rel := engine.normalize_rel_path(string(utf8_buf[:n]), context.temp_allocator)
				if len(rel) == 0 || !engine.is_ignored_path(rel) {
					changed = true
				}
			} else {
				changed = true
			}
		} else {
			changed = true
		}

		if info.NextEntryOffset == 0 {
			break
		}
		if info.NextEntryOffset > limit - offset {
			break
		}
		offset += info.NextEntryOffset
	}

	_ = watcher_arm(w)
	return changed
}
