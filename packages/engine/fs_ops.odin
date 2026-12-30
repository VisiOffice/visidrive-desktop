package engine

import "base:runtime"
import "core:crypto"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

os_join :: proc(a, b: string, allocator := context.temp_allocator) -> string {
	res, _ := filepath.join({a, b}, allocator)
	return res
}

// Local filesystem operations: scanning ~/VisiDrive with stability detection,
// cached SHA-256 hashing, atomic temp-file writes, and safe moves/deletes.

// scan_local_disk walks sync_dir recursively, ignoring temp/OS junk files and
// symlinks. It reuses cached sha256 hashes from prev_local when (size, mtime_ns,
// inode) are unchanged. When settle_window_ns > 0, any file whose mtime is newer
// than (now_ns - settle_window_ns) or whose (size, mtime_ns) just changed since
// prev_local is marked stable=false on this pass so in-progress writes settle first.
scan_local_disk :: proc(
	sync_dir: string,
	prev_local: []Local_Entry,
	settle_window_ns: i64 = 0,
	allocator := context.allocator,
	cloud: Cloud_Files_Hooks = {},
) -> (entries: [dynamic]Local_Entry, err_msg: string) {
	entries = make([dynamic]Local_Entry, 0, 64, allocator)
	prev_map := make(map[string]Local_Entry, len(prev_local) * 2 + 1, context.temp_allocator)
	for p in prev_local {
		prev_map[p.path] = p
	}

	if !os.exists(sync_dir) {
		if merr := os.make_directory_all(sync_dir); merr != nil {
			return entries, fmt.aprintf("create sync_dir %s: %v", sync_dir, merr, allocator = allocator)
		}
		return entries, ""
	}

	now_ns := time.time_to_unix_nano(time.now())
	err_msg = scan_dir_recursive(sync_dir, "", prev_map, settle_window_ns, now_ns, cloud, &entries, allocator)
	return entries, err_msg
}

@(private = "file")
scan_dir_recursive :: proc(
	root_dir: string,
	rel_dir: string,
	prev_map: map[string]Local_Entry,
	settle_window_ns: i64,
	now_ns: i64,
	cloud: Cloud_Files_Hooks,
	out: ^[dynamic]Local_Entry,
	allocator: runtime.Allocator,
) -> string {
	full_dir := root_dir if len(rel_dir) == 0 else os_join(root_dir, rel_dir, context.temp_allocator)
	fis, rerr := os.read_all_directory_by_path(full_dir, context.temp_allocator)
	if rerr != nil {
		return fmt.aprintf("read_dir %s: %v", full_dir, rerr, allocator = allocator)
	}

	for fi in fis {
		if is_ignored_name(fi.name) {
			continue
		}
		if fi.type == .Symlink {
			continue // never follow symlinks outside ~/VisiDrive
		}
		rel_path := path_join(rel_dir, fi.name, allocator)
		mtime_ns := time.time_to_unix_nano(fi.modification_time)
		ino := u64(fi.inode)

		if fi.type == .Directory {
			append(out, Local_Entry{
				path      = rel_path,
				name      = strings.clone(fi.name, allocator),
				is_folder = true,
				mtime_ns  = mtime_ns,
				inode     = ino,
				stable    = true,
			})
			if sub_err := scan_dir_recursive(root_dir, rel_path, prev_map, settle_window_ns, now_ns, cloud, out, allocator); sub_err != "" {
				return sub_err
			}
		} else if fi.type == .Regular {
			prev, had_prev := prev_map[rel_path]
			full_file := os_join(root_dir, rel_path, context.temp_allocator)

			// Critical Cloud Files invariant: NEVER open/read/hash a dehydrated
			// online-only placeholder, or we would accidentally trigger hydration
			// for every online-only file on disk.
			if cloud.active && cloud.is_dehydrated != nil {
				dehydrated, _, ph_sha := cloud.is_dehydrated(cloud.ctx, full_file)
				if dehydrated {
					sum := ""
					if len(ph_sha) == 64 {
						sum = strings.clone(ph_sha, allocator)
					} else if had_prev && len(prev.sha256) == 64 {
						sum = strings.clone(prev.sha256, allocator)
					}
					append(out, Local_Entry{
						path       = rel_path,
						name       = strings.clone(fi.name, allocator),
						is_folder  = false,
						size       = fi.size,
						mtime_ns   = mtime_ns,
						inode      = ino,
						sha256     = sum,
						stable     = true,
						dehydrated = true,
					})
					continue
				}
			}

			stable := true
			if settle_window_ns > 0 {
				if now_ns - mtime_ns < settle_window_ns {
					stable = false
				} else if had_prev && (prev.size != fi.size || prev.mtime_ns != mtime_ns) && prev.stable {
					// Size or mtime changed since last probe: wait one cycle to confirm writer finished.
					stable = false
				}
			}

			sum := ""
			if had_prev && !prev.is_folder && !prev.dehydrated && prev.size == fi.size && prev.mtime_ns == mtime_ns && prev.inode == ino && len(prev.sha256) == 64 {
				sum = strings.clone(prev.sha256, allocator)
			} else if stable {
				h, herr := sha256_file(full_file, allocator)
				if herr != "" {
					// File may have vanished mid-scan; skip cleanly and retry next pass.
					delete(rel_path)
					continue
				}
				sum = h
			}

			append(out, Local_Entry{
				path      = rel_path,
				name      = strings.clone(fi.name, allocator),
				is_folder = false,
				size      = fi.size,
				mtime_ns  = mtime_ns,
				inode     = ino,
				sha256    = sum,
				stable    = stable,
			})
		} else {
			delete(rel_path)
		}
	}
	return ""
}

// make_temp_file_path generates a hidden temp filename in the target file's
// directory so os.rename is atomic on the same filesystem.
make_temp_file_path :: proc(full_dest: string, allocator := context.temp_allocator) -> string {
	dir := filepath.dir(full_dest)
	rand_bytes: [8]byte
	crypto.rand_bytes(rand_bytes[:])
	tag := hex.encode(rand_bytes[:], context.temp_allocator)
	return os_join(dir, fmt.tprintf(".visidrive-tmp-%s", string(tag)), allocator)
}

// write_file_atomic writes data to a temp file in the destination folder and
// renames it into place so partial downloads are never visible to users.
write_file_atomic :: proc(root_dir: string, rel_path: string, data: []byte) -> string {
	full_dest := os_join(root_dir, rel_path, context.temp_allocator)
	dir := filepath.dir(full_dest)
	if !os.exists(dir) {
		if merr := os.make_directory_all(dir); merr != nil {
			return fmt.tprintf("mkdir %s: %v", dir, merr)
		}
	}
	tmp := make_temp_file_path(full_dest, context.temp_allocator)
	werr := os.write_entire_file(tmp, data)
	if werr != nil {
		_ = os.remove(tmp)
		return fmt.tprintf("write temp %s: %v", tmp, werr)
	}
	prepare_path_for_replace(full_dest)
	if rerr := os.rename(tmp, full_dest); rerr != nil {
		_ = os.remove(tmp)
		return fmt.tprintf("rename %s -> %s: %v", tmp, full_dest, rerr)
	}
	return ""
}

// move_local_entry moves/renames a file or folder inside sync_dir, creating any
// missing parent directories first.
move_local_entry :: proc(root_dir: string, old_rel, new_rel: string) -> string {
	src := os_join(root_dir, old_rel, context.temp_allocator)
	dst := os_join(root_dir, new_rel, context.temp_allocator)
	dst_dir := filepath.dir(dst)
	if !os.exists(dst_dir) {
		if merr := os.make_directory_all(dst_dir); merr != nil {
			return fmt.tprintf("mkdir %s: %v", dst_dir, merr)
		}
	}
	prepare_path_for_replace(dst)
	if rerr := os.rename(src, dst); rerr != nil {
		return fmt.tprintf("rename %s -> %s: %v", src, dst, rerr)
	}
	return ""
}

remove_local_entry :: proc(root_dir: string, rel_path: string, is_folder: bool) -> string {
	target := os_join(root_dir, rel_path, context.temp_allocator)
	if !os.exists(target) {
		return ""
	}
	if is_folder {
		clear_read_only_recursive(target)
		if rerr := os.remove_all(target); rerr != nil {
			return fmt.tprintf("remove_all %s: %v", target, rerr)
		}
		return ""
	}
	prepare_path_for_replace(target)
	if rerr := os.remove(target); rerr != nil {
		return fmt.tprintf("remove %s: %v", target, rerr)
	}
	return ""
}

stat_local_file :: proc(root_dir: string, rel_path: string) -> (size: i64, mtime_ns: i64, inode: u64, ok: bool) {
	full := os_join(root_dir, rel_path, context.temp_allocator)
	fi, err := os.lstat(full, context.temp_allocator)
	if err != nil {
		return 0, 0, 0, false
	}
	return fi.size, time.time_to_unix_nano(fi.modification_time), u64(fi.inode), true
}
