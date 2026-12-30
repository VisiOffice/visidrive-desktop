#+build windows
package engine

import "core:os"
import "core:strings"
import win "core:sys/windows"

// set_file_read_only toggles Windows FILE_ATTRIBUTE_READONLY on full_path while
// preserving all other file attributes (hidden, archive, etc.).
set_file_read_only :: proc(full_path: string, read_only: bool) {
	if len(full_path) == 0 {
		return
	}
	native, _ := strings.replace_all(full_path, "/", "\\", context.temp_allocator)
	wpath := win.utf8_to_wstring(native, context.temp_allocator)
	if wpath == nil {
		return
	}
	attrs := win.GetFileAttributesW(wpath)
	if attrs == win.INVALID_FILE_ATTRIBUTES {
		return
	}
	new_attrs := (attrs | win.FILE_ATTRIBUTE_READONLY) if read_only else (attrs & ~win.FILE_ATTRIBUTE_READONLY)
	if new_attrs != attrs {
		_ = win.SetFileAttributesW(wpath, new_attrs)
	}
}

// prepare_path_for_replace clears FILE_ATTRIBUTE_READONLY on an existing target
// so MoveFileExW(MOVEFILE_REPLACE_EXISTING) and DeleteFileW succeed on Windows.
prepare_path_for_replace :: proc(full_path: string) {
	set_file_read_only(full_path, false)
}

// clear_read_only_recursive clears FILE_ATTRIBUTE_READONLY across a directory
// tree before os.remove_all so folders containing shortcuts or shared files
// remove cleanly on Windows.
clear_read_only_recursive :: proc(dir_path: string) {
	if len(dir_path) == 0 || !os.exists(dir_path) {
		return
	}
	set_file_read_only(dir_path, false)
	fis, err := os.read_all_directory_by_path(dir_path, context.temp_allocator)
	if err != nil {
		return
	}
	for fi in fis {
		child := os_join(dir_path, fi.name, context.temp_allocator)
		if fi.type == .Directory {
			clear_read_only_recursive(child)
		} else {
			set_file_read_only(child, false)
		}
	}
}
