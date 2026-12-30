#+build !windows
package engine

import "core:os"

// set_file_read_only marks a synced file read-only (0444) or writable (0644) on Unix.
set_file_read_only :: proc(full_path: string, read_only: bool) {
	if len(full_path) == 0 {
		return
	}
	mode := os.perm_number(0o444) if read_only else os.perm_number(0o644)
	_ = os.chmod(full_path, mode)
}

// prepare_path_for_replace is a no-op on POSIX because rename/unlink depend on
// parent directory permissions rather than the file's own read-only bit.
prepare_path_for_replace :: proc(full_path: string) {
	_ = full_path
}

// clear_read_only_recursive is a no-op on POSIX for remove_all of owned trees.
clear_read_only_recursive :: proc(dir_path: string) {
	_ = dir_path
}
