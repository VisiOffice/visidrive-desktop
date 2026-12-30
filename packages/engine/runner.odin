package engine

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

// Sync_Engine orchestrates one full two-way sync pass using SQLite three-tree
// state, local disk operations, and a pluggable Transport.
Sync_Engine :: struct {
	state:     State_DB,
	cfg:       Engine_Config,
	transport: Transport,
}

init_engine :: proc(db_path: string, cfg: Engine_Config, transport: Transport) -> (eng: Sync_Engine, err: string) {
	s, serr := open_state_db(db_path)
	if serr != "" {
		return {}, serr
	}
	c := cfg
	if c.bulk_delete_threshold <= 0 {
		c.bulk_delete_threshold = DEFAULT_BULK_DELETE_THRESHOLD
	}
	return Sync_Engine{state = s, cfg = c, transport = transport}, ""
}

destroy_engine :: proc(eng: ^Sync_Engine) {
	close_state_db(&eng.state)
}

// pull_remote refreshes remote_tree from the server: uses /api/sync/snapshot on
// initial setup or change-feed reset, otherwise replays /api/changes?since=<cursor>.
pull_remote :: proc(eng: ^Sync_Engine) -> string {
	cursor, has_cursor := get_cursor(&eng.state)
	if !has_cursor {
		return pull_full_snapshot(eng)
	}

	// Drain paginated changes until the server returns an empty page or reset.
	for page := 0; page < 100; page += 1 {
		res := eng.transport.fetch_changes(eng.transport.ctx, cursor)
		defer delete(res.changes)
		if res.err != "" {
			return res.err
		}
		if res.reset {
			return pull_full_snapshot(eng)
		}
		if len(res.changes) == 0 {
			if res.cursor > cursor {
				_ = set_cursor(&eng.state, res.cursor)
			}
			return ""
		}

		// Apply change events to remote_tree in SQLite.
		needs_snapshot_refresh := false
		for ev in res.changes {
			switch ev.kind {
			case "trash", "delete", "access_revoked":
				_ = delete_remote_entry(&eng.state, ev.node_id)
			case "share_update":
				// Shared tree added, modified, or role changed: pull fresh snapshot
				// so shared hierarchy and roles stay exact.
				needs_snapshot_refresh = true
			case "create", "update", "rename", "move", "restore":
				if len(ev.node_id) > 0 {
					_ = upsert_remote_entry(&eng.state, Remote_Entry{
						node_id    = ev.node_id,
						parent_id  = ev.parent_id,
						path       = normalize_rel_path(ev.path, context.temp_allocator),
						name       = ev.name if len(ev.name) > 0 else path_base(normalize_rel_path(ev.path, context.temp_allocator)),
						is_folder  = ev.folder,
						version_id = ev.version_id,
						sha256     = ev.sha256,
						size       = ev.size,
						modified   = ev.modified,
						app        = ev.app,
					})
				}
			}
		}
		if needs_snapshot_refresh {
			return pull_full_snapshot(eng)
		}

		// Reconstruct all remote paths cleanly (handles folder moves/renames & trashed ancestors).
		entries, lerr := load_remote_tree(&eng.state, context.temp_allocator)
		if lerr != "" {
			return lerr
		}
		root_id := get_root_id(&eng.state, context.temp_allocator)
		rebuild_remote_paths(&entries, root_id, context.temp_allocator)
		if rerr := replace_remote_tree(&eng.state, entries[:]); rerr != "" {
			return rerr
		}

		cursor = res.cursor
		_ = set_cursor(&eng.state, cursor)
		if len(res.changes) < 500 {
			break
		}
	}
	return ""
}

pull_full_snapshot :: proc(eng: ^Sync_Engine) -> string {
	snap := eng.transport.fetch_snapshot(eng.transport.ctx)
	defer delete(snap.entries)
	if snap.err != "" {
		return snap.err
	}

	entries := make([dynamic]Remote_Entry, 0, len(snap.entries), context.temp_allocator)
	for e in snap.entries {
		append(&entries, e)
	}
	rebuild_remote_paths(&entries, snap.root_id, context.temp_allocator)

	if err := replace_remote_tree(&eng.state, entries[:]); err != "" {
		return err
	}
	if len(snap.root_id) > 0 {
		_ = set_root_id(&eng.state, snap.root_id)
	}
	if err := set_cursor(&eng.state, snap.cursor); err != "" {
		return err
	}

	// Replay any changes that happened while paging the snapshot (cursor-before-snapshot).
	return pull_remote(eng)
}

// sync_once runs a complete pull -> scan -> reconcile -> execute pass.
// settle_window_ns should be 0 in deterministic tests and ~1s in the live daemon.
sync_once :: proc(eng: ^Sync_Engine, settle_window_ns: i64 = 0) -> (stats: Sync_Stats, err: string) {
	if is_paused(&eng.state) {
		return stats, ""
	}

	if perr := pull_remote(eng); perr != "" {
		return stats, perr
	}

	prev_local, _ := load_local_tree(&eng.state, context.temp_allocator)
	local_entries, serr := scan_local_disk(eng.cfg.sync_dir, prev_local[:], settle_window_ns, context.temp_allocator, eng.cfg.cloud)
	if serr != "" {
		return stats, serr
	}
	if rerr := replace_local_tree(&eng.state, local_entries[:]); rerr != "" {
		return stats, rerr
	}

	remote_entries, rerr := load_remote_tree(&eng.state, context.temp_allocator)
	if rerr != "" {
		return stats, rerr
	}
	agreed_entries, aerr := load_agreed_tree(&eng.state, context.temp_allocator)
	if aerr != "" {
		return stats, aerr
	}

	// Prune agreed rows where both local and remote are already gone.
	local_set := make(map[string]bool, len(local_entries) * 2 + 1, context.temp_allocator)
	for l in local_entries {
		local_set[l.path] = true
	}
	remote_set := make(map[string]bool, len(remote_entries) * 2 + 1, context.temp_allocator)
	for r in remote_entries {
		remote_set[r.node_id] = true
	}
	for a in agreed_entries {
		if !(a.node_id in remote_set) && !(a.path in local_set) {
			_ = delete_agreed_entry(&eng.state, a.node_id)
		}
	}
	agreed_entries, _ = load_agreed_tree(&eng.state, context.temp_allocator)

	plan := plan_reconcile(local_entries[:], remote_entries[:], agreed_entries[:], eng.cfg, context.temp_allocator)
	stats.bulk_delete_paused = plan.bulk_delete_paused
	if plan.bulk_delete_paused {
		stats.bulk_delete_reason = strings.clone(plan.bulk_delete_reason, context.temp_allocator)
		_ = set_meta(&eng.state, "bulk_delete_paused", plan.bulk_delete_reason)
	} else {
		_ = set_meta(&eng.state, "bulk_delete_paused", "")
	}

	// Build remote folder path -> node_id lookup for resolving target_parent_id on Remote_Move.
	folder_id_by_path := make(map[string]string, len(remote_entries) + 1, context.temp_allocator)
	root_id := get_root_id(&eng.state, context.temp_allocator)
	folder_id_by_path[""] = root_id
	for r in remote_entries {
		if r.is_folder {
			folder_id_by_path[r.path] = r.node_id
		}
	}

	for act in plan.actions {
		switch act.kind {
		case .Remote_Mkdir:
			res := eng.transport.mkdir(eng.transport.ctx, act.path)
			if res.ok {
				folder_id_by_path[act.path] = res.node_id
				_ = upsert_remote_entry(&eng.state, Remote_Entry{
					node_id   = res.node_id,
					parent_id = res.parent_id,
					path      = act.path,
					name      = path_base(act.path),
					is_folder = true,
				})
				_ = upsert_agreed_entry(&eng.state, Agreed_Entry{
					node_id   = res.node_id,
					parent_id = res.parent_id,
					path      = act.path,
					name      = path_base(act.path),
					is_folder = true,
				})
				stats.uploaded += 1
			} else if res.conflict {
				stats.had_conflict_retry = true
			} else {
				fmt.eprintf("sync error (mkdir %s): %s\n", act.path, res.err)
				stats.errors += 1
			}

		case .Upload_New:
			full := os_join(eng.cfg.sync_dir, act.path, context.temp_allocator)
			res := eng.transport.upload_new(eng.transport.ctx, act.path, full, act.sha256, act.size)
			if res.ok {
				sz, mtime, ino, _ := stat_local_file(eng.cfg.sync_dir, act.path)
				final_sha := res.sha256 if len(res.sha256) > 0 else act.sha256
				if eng.cfg.cloud.active && eng.cfg.cloud.mark_in_sync != nil {
					_ = eng.cfg.cloud.mark_in_sync(eng.cfg.cloud.ctx, full, res.node_id, res.version_id, final_sha)
				}
				_ = upsert_remote_entry(&eng.state, Remote_Entry{
					node_id    = res.node_id,
					parent_id  = res.parent_id,
					path       = act.path,
					name       = path_base(act.path),
					is_folder  = false,
					version_id = res.version_id,
					sha256     = final_sha,
					size       = res.size if res.size > 0 else sz,
					modified   = res.modified,
				})
				_ = upsert_agreed_entry(&eng.state, Agreed_Entry{
					node_id        = res.node_id,
					parent_id      = res.parent_id,
					path           = act.path,
					name           = path_base(act.path),
					is_folder      = false,
					version_id     = res.version_id,
					sha256         = final_sha,
					size           = sz,
					local_mtime_ns = mtime,
					local_inode    = ino,
				})
				stats.uploaded += 1
			} else if res.conflict {
				stats.had_conflict_retry = true
			} else {
				fmt.eprintf("sync error (upload %s): %s\n", act.path, res.err)
				stats.errors += 1
			}

		case .Upload_Update:
			full := os_join(eng.cfg.sync_dir, act.path, context.temp_allocator)
			res := eng.transport.upload_update(eng.transport.ctx, act.node_id, act.path, full, act.sha256, act.size, act.expected_version_id)
			if res.ok {
				sz, mtime, ino, _ := stat_local_file(eng.cfg.sync_dir, act.path)
				final_nid := res.node_id if len(res.node_id) > 0 else act.node_id
				final_sha := res.sha256 if len(res.sha256) > 0 else act.sha256
				if eng.cfg.cloud.active && eng.cfg.cloud.mark_in_sync != nil {
					_ = eng.cfg.cloud.mark_in_sync(eng.cfg.cloud.ctx, full, final_nid, res.version_id, final_sha)
				}
				_ = upsert_remote_entry(&eng.state, Remote_Entry{
					node_id    = final_nid,
					parent_id  = res.parent_id,
					path       = act.path,
					name       = path_base(act.path),
					is_folder  = false,
					version_id = res.version_id,
					sha256     = final_sha,
					size       = sz,
					modified   = res.modified,
				})
				_ = upsert_agreed_entry(&eng.state, Agreed_Entry{
					node_id        = final_nid,
					parent_id      = res.parent_id,
					path           = act.path,
					name           = path_base(act.path),
					is_folder      = false,
					version_id     = res.version_id,
					sha256         = final_sha,
					size           = sz,
					local_mtime_ns = mtime,
					local_inode    = ino,
				})
				stats.uploaded += 1
			} else if res.conflict {
				stats.had_conflict_retry = true
			} else {
				fmt.eprintf("sync error (update %s): %s\n", act.path, res.err)
				stats.errors += 1
			}

		case .Remote_Move:
			target_parent_path := path_parent(act.path)
			target_parent_id, found_parent := folder_id_by_path[target_parent_path]
			if !found_parent {
				// Ensure parent folder exists on server first.
				mk := eng.transport.mkdir(eng.transport.ctx, target_parent_path)
				if !mk.ok {
					stats.errors += 1
					continue
				}
				target_parent_id = mk.node_id
				folder_id_by_path[target_parent_path] = target_parent_id
			}
			res := eng.transport.move_node(
				eng.transport.ctx,
				act.node_id,
				act.expected_parent_id,
				act.expected_name,
				target_parent_id,
				act.new_name,
			)
			if res.ok {
				sz, mtime, ino, _ := stat_local_file(eng.cfg.sync_dir, act.path)
				_ = upsert_remote_entry(&eng.state, Remote_Entry{
					node_id    = act.node_id,
					parent_id  = target_parent_id,
					path       = act.path,
					name       = act.new_name,
					is_folder  = act.is_folder,
					version_id = res.version_id,
					sha256     = res.sha256,
					size       = res.size if res.size > 0 else sz,
					modified   = res.modified,
				})
				_ = upsert_agreed_entry(&eng.state, Agreed_Entry{
					node_id        = act.node_id,
					parent_id      = target_parent_id,
					path           = act.path,
					name           = act.new_name,
					is_folder      = act.is_folder,
					version_id     = res.version_id,
					sha256         = res.sha256,
					size           = sz,
					local_mtime_ns = mtime,
					local_inode    = ino,
				})
				stats.moved_remote += 1
			} else if res.conflict {
				stats.had_conflict_retry = true
			} else {
				fmt.eprintf("sync error (move %s): %s\n", act.path, res.err)
				stats.errors += 1
			}

		case .Remote_Trash:
			res := eng.transport.trash_node(eng.transport.ctx, act.node_id, act.expected_version_id)
			if res.ok {
				_ = delete_remote_entry(&eng.state, act.node_id)
				_ = delete_agreed_entry(&eng.state, act.node_id)
				stats.trashed_remote += 1
			} else if res.conflict {
				stats.had_conflict_retry = true
			} else {
				fmt.eprintf("sync error (trash %s): %s\n", act.path, res.err)
				stats.errors += 1
			}

		case .Local_Mkdir:
			full := os_join(eng.cfg.sync_dir, act.path, context.temp_allocator)
			if merr := os.make_directory_all(full); merr != nil {
				fmt.eprintf("sync error (local mkdir %s): %v\n", act.path, merr)
				stats.errors += 1
				continue
			}
			_ = upsert_agreed_entry(&eng.state, Agreed_Entry{
				node_id        = act.node_id,
				parent_id      = act.parent_id,
				path           = act.path,
				name           = path_base(act.path),
				is_folder      = true,
				role           = act.role,
				shared         = act.shared,
				shared_root_id = act.shared_root_id,
			})
			stats.downloaded += 1

		case .Download_File:
			if dl_err := execute_download(eng, act.node_id, act.parent_id, act.path, act.version_id, act.sha256, act.size, act.modified, act.role, act.shared, act.shared_root_id, act.read_only); dl_err != "" {
				fmt.eprintf("sync error (download %s): %s\n", act.path, dl_err)
				stats.errors += 1
				continue
			}
			stats.downloaded += 1

		case .Write_Shortcut:
			if sc_err := execute_write_shortcut(eng, act.node_id, act.parent_id, act.path, act.app, act.role, act.shared, act.shared_root_id); sc_err != "" {
				fmt.eprintf("sync error (shortcut %s): %s\n", act.path, sc_err)
				stats.errors += 1
				continue
			}
			stats.downloaded += 1

		case .Local_Move:
			if merr := move_local_entry(eng.cfg.sync_dir, act.old_path, act.path); merr != "" {
				fmt.eprintf("sync error (local move %s -> %s): %s\n", act.old_path, act.path, merr)
				stats.errors += 1
				continue
			}
			// Update agreed path immediately (or next pass reconciles content).
			for r in remote_entries {
				if r.node_id == act.node_id {
					sz, mtime, ino, _ := stat_local_file(eng.cfg.sync_dir, act.path)
					_ = upsert_agreed_entry(&eng.state, Agreed_Entry{
						node_id        = r.node_id,
						parent_id      = r.parent_id,
						path           = act.path,
						name           = r.name,
						is_folder      = r.is_folder,
						version_id     = r.version_id,
						sha256         = r.sha256,
						size           = sz,
						local_mtime_ns = mtime,
						local_inode    = ino,
						app            = r.app,
						locked         = r.locked,
						role           = r.role,
						shared         = r.shared,
						shared_root_id = r.shared_root_id,
					})
					break
				}
			}
			stats.moved_local += 1

		case .Local_Delete:
			if derr := remove_local_entry(eng.cfg.sync_dir, act.path, act.is_folder); derr != "" {
				fmt.eprintf("sync error (local delete %s): %s\n", act.path, derr)
				stats.errors += 1
				continue
			}
			_ = delete_agreed_entry(&eng.state, act.node_id)
			stats.deleted_local += 1

		case .Revoke_Local:
			// Clean up revoked shared file/folder without touching the server.
			// If the user had unsynced local edits (conflict_path != ""), move
			// them out safely before removing the revoked path.
			if len(act.conflict_path) > 0 && !act.is_folder {
				if merr := move_local_entry(eng.cfg.sync_dir, act.path, act.conflict_path); merr != "" {
					fmt.eprintf("sync error (rescue revoked %s -> %s): %s\n", act.path, act.conflict_path, merr)
					stats.errors += 1
					continue
				}
				rescued_full := os_join(eng.cfg.sync_dir, act.conflict_path, context.temp_allocator)
				set_file_read_only(rescued_full, false)
				_ = record_conflict(&eng.state, act.path, act.conflict_path, act.node_id, eng.cfg.today_date if len(eng.cfg.today_date) > 0 else today_iso_date(context.temp_allocator))
				stats.conflicts_resolved += 1
			} else if act.is_folder {
				// Remove only if empty (children are removed first bottom-up),
				// so any unexpected untracked file is never silently destroyed.
				target := os_join(eng.cfg.sync_dir, act.path, context.temp_allocator)
				if os.exists(target) {
					_ = os.remove(target)
				}
			} else {
				target := os_join(eng.cfg.sync_dir, act.path, context.temp_allocator)
				if os.exists(target) {
					set_file_read_only(target, false)
				}
				if derr := remove_local_entry(eng.cfg.sync_dir, act.path, false); derr != "" {
					fmt.eprintf("sync error (revoke delete %s): %s\n", act.path, derr)
					stats.errors += 1
					continue
				}
			}
			_ = delete_agreed_entry(&eng.state, act.node_id)
			stats.deleted_local += 1

		case .Resolve_Conflict:
			// 1. Move local file to conflict_path so local bytes are NEVER lost.
			if merr := move_local_entry(eng.cfg.sync_dir, act.path, act.conflict_path); merr != "" {
				fmt.eprintf("sync error (conflict move %s -> %s): %s\n", act.path, act.conflict_path, merr)
				stats.errors += 1
				continue
			}
			if act.local_only_copy {
				rescued_full := os_join(eng.cfg.sync_dir, act.conflict_path, context.temp_allocator)
				set_file_read_only(rescued_full, false)
			}
			// 2. Download server version to original path.
			if dl_err := execute_download(eng, act.node_id, act.parent_id, act.path, act.version_id, act.sha256, act.size, act.modified, act.role, act.shared, act.shared_root_id, act.read_only); dl_err != "" {
				// Restore original local file on download failure so nothing is misplaced.
				_ = move_local_entry(eng.cfg.sync_dir, act.conflict_path, act.path)
				fmt.eprintf("sync error (conflict download %s): %s\n", act.path, dl_err)
				stats.errors += 1
				continue
			}
			// 3. Upload conflict copy as a new file on the server (unless local-only for read-only/shared files).
			if !act.local_only_copy {
				conflict_full := os_join(eng.cfg.sync_dir, act.conflict_path, context.temp_allocator)
				csum, cherr := sha256_file(conflict_full, context.temp_allocator)
				csz, cmtime, cino, _ := stat_local_file(eng.cfg.sync_dir, act.conflict_path)
				if cherr == "" {
					up := eng.transport.upload_new(eng.transport.ctx, act.conflict_path, conflict_full, csum, csz)
					if up.ok {
						_ = upsert_remote_entry(&eng.state, Remote_Entry{
							node_id    = up.node_id,
							parent_id  = up.parent_id,
							path       = act.conflict_path,
							name       = path_base(act.conflict_path),
							is_folder  = false,
							version_id = up.version_id,
							sha256     = up.sha256 if len(up.sha256) > 0 else csum,
							size       = csz,
							modified   = up.modified,
						})
						_ = upsert_agreed_entry(&eng.state, Agreed_Entry{
							node_id        = up.node_id,
							parent_id      = up.parent_id,
							path           = act.conflict_path,
							name           = path_base(act.conflict_path),
							is_folder      = false,
							version_id     = up.version_id,
							sha256         = up.sha256 if len(up.sha256) > 0 else csum,
							size           = csz,
							local_mtime_ns = cmtime,
							local_inode    = cino,
						})
					}
				}
			}
			_ = record_conflict(&eng.state, act.path, act.conflict_path, act.node_id, eng.cfg.today_date if len(eng.cfg.today_date) > 0 else today_iso_date(context.temp_allocator))
			stats.conflicts_resolved += 1

		case .Mark_Agreed:
			if !act.is_folder {
				full := os_join(eng.cfg.sync_dir, act.path, context.temp_allocator)
				if act.read_only {
					set_file_read_only(full, true)
				}
				if eng.cfg.cloud.active && eng.cfg.cloud.mark_in_sync != nil {
					_ = eng.cfg.cloud.mark_in_sync(eng.cfg.cloud.ctx, full, act.node_id, act.version_id, act.sha256)
				}
			}
			sz, mtime, ino, _ := stat_local_file(eng.cfg.sync_dir, act.path)
			_ = upsert_agreed_entry(&eng.state, Agreed_Entry{
				node_id        = act.node_id,
				parent_id      = act.parent_id,
				path           = act.path,
				name           = path_base(act.path),
				is_folder      = act.is_folder,
				version_id     = act.version_id,
				sha256         = act.sha256,
				size           = sz,
				local_mtime_ns = mtime,
				local_inode    = ino,
				role           = act.role,
				shared         = act.shared,
				shared_root_id = act.shared_root_id,
			})
		}
	}

	_ = set_meta(&eng.state, "last_sync_at", fmt.tprintf("%d", time.time_to_unix_nano(time.now())))
	return stats, ""
}

@(private = "file")
execute_download :: proc(
	eng: ^Sync_Engine,
	node_id, parent_id, rel_path, version_id, expected_sha256: string,
	expected_size: i64 = 0,
	modified := "",
	role := "",
	shared := false,
	shared_root_id := "",
	read_only := false,
) -> string {
	full_dest := os_join(eng.cfg.sync_dir, rel_path, context.temp_allocator)
	dir := filepath.dir(full_dest)
	if !os.exists(dir) {
		if merr := os.make_directory_all(dir); merr != nil {
			return fmt.tprintf("mkdir %s: %v", dir, merr)
		}
	}

	// Online-only placeholder path (Windows Cloud Files API):
	// Materialize as a 0-byte placeholder when the file does not exist locally
	// yet, or when it is already dehydrated and not pinned offline.
	if eng.cfg.cloud.active && eng.cfg.cloud.create_or_update_placeholder != nil {
		use_placeholder := false
		if !os.exists(full_dest) {
			use_placeholder = true
		} else if eng.cfg.cloud.is_dehydrated != nil {
			dehydrated, _, _ := eng.cfg.cloud.is_dehydrated(eng.cfg.cloud.ctx, full_dest)
			pinned := eng.cfg.cloud.is_pinned_offline != nil && eng.cfg.cloud.is_pinned_offline(eng.cfg.cloud.ctx, full_dest)
			if dehydrated && !pinned {
				use_placeholder = true
			}
		}
		if use_placeholder {
			if perr := eng.cfg.cloud.create_or_update_placeholder(
				eng.cfg.cloud.ctx,
				eng.cfg.sync_dir,
				rel_path,
				node_id,
				version_id,
				expected_sha256,
				expected_size,
				modified,
				read_only,
			); perr != "" {
				return perr
			}
			if read_only {
				set_file_read_only(full_dest, true)
			}
			sz, mtime, ino, _ := stat_local_file(eng.cfg.sync_dir, rel_path)
			_ = upsert_agreed_entry(&eng.state, Agreed_Entry{
				node_id        = node_id,
				parent_id      = parent_id,
				path           = rel_path,
				name           = path_base(rel_path),
				is_folder      = false,
				version_id     = version_id,
				sha256         = expected_sha256,
				size           = expected_size if expected_size > 0 else sz,
				local_mtime_ns = mtime,
				local_inode    = ino,
				role           = role,
				shared         = shared,
				shared_root_id = shared_root_id,
			})
			return ""
		}
	}

	tmp := make_temp_file_path(full_dest, context.temp_allocator)
	dl := eng.transport.download_file(eng.transport.ctx, node_id, rel_path, version_id, tmp)
	if !dl.ok {
		_ = os.remove(tmp)
		return dl.err if len(dl.err) > 0 else "download failed"
	}
	if len(dl.data) > 0 && !os.exists(tmp) {
		if werr := os.write_entire_file(tmp, dl.data); werr != nil {
			_ = os.remove(tmp)
			return fmt.tprintf("write temp: %v", werr)
		}
	}
	// Verify downloaded SHA-256 when known.
	actual_sha, herr := sha256_file(tmp, context.temp_allocator)
	if herr != "" {
		_ = os.remove(tmp)
		return herr
	}
	if len(expected_sha256) == 64 && actual_sha != expected_sha256 {
		_ = os.remove(tmp)
		return fmt.tprintf("checksum mismatch on %s: got %s want %s", rel_path, actual_sha, expected_sha256)
	}
	prepare_path_for_replace(full_dest)
	if rerr := os.rename(tmp, full_dest); rerr != nil {
		_ = os.remove(tmp)
		return fmt.tprintf("rename temp: %v", rerr)
	}
	if read_only {
		set_file_read_only(full_dest, true)
	}
	if eng.cfg.cloud.active && eng.cfg.cloud.mark_in_sync != nil {
		_ = eng.cfg.cloud.mark_in_sync(eng.cfg.cloud.ctx, full_dest, node_id, version_id, actual_sha)
	}
	sz, mtime, ino, _ := stat_local_file(eng.cfg.sync_dir, rel_path)
	_ = upsert_agreed_entry(&eng.state, Agreed_Entry{
		node_id        = node_id,
		parent_id      = parent_id,
		path           = rel_path,
		name           = path_base(rel_path),
		is_folder      = false,
		version_id     = version_id,
		sha256         = actual_sha,
		size           = sz,
		local_mtime_ns = mtime,
		local_inode    = ino,
		role           = role,
		shared         = shared,
		shared_root_id = shared_root_id,
	})
	return ""
}

@(private = "file")
execute_write_shortcut :: proc(
	eng: ^Sync_Engine,
	node_id, parent_id, rel_path, app: string,
	role := "",
	shared := false,
	shared_root_id := "",
) -> string {
	body := shortcut_file_contents(eng.cfg.drive_origin, node_id, app, context.temp_allocator)
	data := transmute([]byte)body
	if werr := write_file_atomic(eng.cfg.sync_dir, rel_path, data); werr != "" {
		return werr
	}
	full_dest := os_join(eng.cfg.sync_dir, rel_path, context.temp_allocator)
	set_file_read_only(full_dest, true)
	sum := sha256_bytes(data, context.temp_allocator)
	if eng.cfg.cloud.active && eng.cfg.cloud.mark_in_sync != nil {
		_ = eng.cfg.cloud.mark_in_sync(eng.cfg.cloud.ctx, full_dest, node_id, "", sum)
	}
	sz, mtime, ino, _ := stat_local_file(eng.cfg.sync_dir, rel_path)
	_ = upsert_agreed_entry(&eng.state, Agreed_Entry{
		node_id        = node_id,
		parent_id      = parent_id,
		path           = rel_path,
		name           = path_base(rel_path),
		is_folder      = false,
		sha256         = sum,
		size           = sz,
		local_mtime_ns = mtime,
		local_inode    = ino,
		app            = app,
		role           = role,
		shared         = shared,
		shared_root_id = shared_root_id,
	})
	return ""
}
