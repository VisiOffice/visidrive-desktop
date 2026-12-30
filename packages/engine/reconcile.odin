package engine

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"

// Pure 3-tree reconciler: compares (local, remote) against agreed to produce a
// deterministic, non-destructive Reconcile_Plan.
//
// Invariants upheld:
//   1. Nothing is ever silently lost (two-sided edits keep both versions via
//      conflicted copy; remote delete never erases locally modified bytes;
//      local delete never erases newer remote edits).
//   2. Local renames/moves are detected via inode or unique content hash match
//      against disappeared agreed entries (preventing delete+reupload).
//   3. Remote renames/moves are tracked by immutable node_id.
//   4. Bulk deletes (> threshold or deleting a top-level folder) pause and ask
//      unless cfg.allow_bulk_delete is set.
//   5. Files with stable == false are skipped so in-progress writes are never
//      uploaded half-written.

plan_reconcile :: proc(
	local_entries: []Local_Entry,
	remote_entries: []Remote_Entry,
	agreed_entries: []Agreed_Entry,
	cfg: Engine_Config,
	allocator := context.allocator,
) -> Reconcile_Plan {
	plan := Reconcile_Plan{
		actions = make([dynamic]Sync_Action, 0, 16, allocator),
	}

	threshold := cfg.bulk_delete_threshold if cfg.bulk_delete_threshold > 0 else DEFAULT_BULK_DELETE_THRESHOLD

	// Build lookup maps (in temp allocator).
	local_by_path := make(map[string]Local_Entry, len(local_entries) * 2 + 1, context.temp_allocator)
	for l in local_entries {
		if is_ignored_path(l.path) {
			continue
		}
		local_by_path[l.path] = l
	}

	remote_by_id := make(map[string]Remote_Entry, len(remote_entries) * 2 + 1, context.temp_allocator)
	remote_by_path := make(map[string]Remote_Entry, len(remote_entries) * 2 + 1, context.temp_allocator)
	for r in remote_entries {
		if is_ignored_path(r.path) {
			continue
		}
		remote_by_id[r.node_id] = r
		remote_by_path[r.path] = r
	}

	agreed_by_id := make(map[string]Agreed_Entry, len(agreed_entries) * 2 + 1, context.temp_allocator)
	agreed_by_path := make(map[string]Agreed_Entry, len(agreed_entries) * 2 + 1, context.temp_allocator)
	for a in agreed_entries {
		agreed_by_id[a.node_id] = a
		agreed_by_path[a.path] = a
	}

	// Track occupied paths so generated conflict copy names never collide.
	occupied := make(map[string]bool, (len(local_entries) + len(remote_entries)) * 2 + 1, context.temp_allocator)
	for p in local_by_path {
		occupied[p] = true
	}
	for p in remote_by_path {
		occupied[p] = true
	}

	pick_conflict_path :: proc(orig: string, cfg: Engine_Config, occupied: ^map[string]bool, allocator: runtime.Allocator) -> string {
		for attempt := 0; attempt < 1000; attempt += 1 {
			cand := conflict_copy_name(orig, cfg.device_name, cfg.today_date, attempt, context.temp_allocator)
			if !(cand in occupied) {
				occupied[cand] = true
				return strings.clone(cand, allocator)
			}
		}
		return conflict_copy_name(orig, cfg.device_name, cfg.today_date, 1000, allocator)
	}

	pick_rescued_path :: proc(orig: string, cfg: Engine_Config, occupied: ^map[string]bool, allocator: runtime.Allocator) -> string {
		for attempt := 0; attempt < 1000; attempt += 1 {
			cand := rescued_local_copy_path(orig, cfg.device_name, cfg.today_date, attempt, context.temp_allocator)
			if !(cand in occupied) {
				occupied[cand] = true
				return strings.clone(cand, allocator)
			}
		}
		return rescued_local_copy_path(orig, cfg.device_name, cfg.today_date, 1000, allocator)
	}

	// Phase 0: Detect unambiguous local renames/moves of existing agreed files.
	// An agreed file disappeared from a.path AND an untracked local file appeared
	// at l.path (not in agreed_by_path and not in remote_by_path) with matching
	// inode (preferred) or matching (sha256, size).
	local_rename_target := make(map[string]string, 8, context.temp_allocator) // node_id -> new_local_path
	consumed_local_paths := make(map[string]bool, 8, context.temp_allocator)
	consumed_remote_ids := make(map[string]bool, 8, context.temp_allocator)

	// Collect untracked new local files.
	untracked_locals := make([dynamic]Local_Entry, 0, 8, context.temp_allocator)
	for l_path, l in local_by_path {
		if l.is_folder || !l.stable {
			continue
		}
		if !(l_path in agreed_by_path) && !(l_path in remote_by_path) {
			append(&untracked_locals, l)
		}
	}

	// Match disappeared agreed files against untracked local files.
	for a in agreed_entries {
		if a.is_folder || a.shared || is_remote_linked_app(a.app) || a.locked {
			continue
		}
		if a.path in local_by_path {
			continue // still present at agreed path
		}
		r, r_exists := remote_by_id[a.node_id]
		if !r_exists || r.path != a.path {
			continue // remote also moved or deleted; handle in main loop
		}
		// Prefer exact inode match first.
		match_path := ""
		match_count := 0
		if a.local_inode != 0 {
			for ul in untracked_locals {
				if ul.path in consumed_local_paths {
					continue
				}
				if ul.inode == a.local_inode {
					match_path = ul.path
					match_count += 1
				}
			}
		}
		// Fall back to exact content hash + size match (covers editor save-temp-rename or copy-move).
		if match_count == 0 && len(a.sha256) > 0 {
			for ul in untracked_locals {
				if ul.path in consumed_local_paths {
					continue
				}
				if ul.sha256 == a.sha256 && ul.size == a.size {
					match_path = ul.path
					match_count += 1
				}
			}
		}
		if match_count == 1 && len(match_path) > 0 {
			local_rename_target[a.node_id] = match_path
			consumed_local_paths[match_path] = true
		}
	}

	// Phase 1: Reconcile all entries known to agreed_tree (tracked nodes).
	for a in agreed_entries {
		r, r_exists := remote_by_id[a.node_id]
		l, l_exists := local_by_path[a.path]
		rename_dst, was_local_renamed := local_rename_target[a.node_id]

		if r_exists {
			consumed_remote_ids[a.node_id] = true
		}
		if l_exists {
			consumed_local_paths[a.path] = true
		}

		// --- Case 1A: Linked shortcut files (.sheet/.vwrite/.visideck) are server-authoritative ---
		if is_remote_linked_app(a.app) || (r_exists && is_remote_linked_app(r.app)) {
			if !r_exists {
				if l_exists {
					append(&plan.actions, Sync_Action{
						kind      = .Revoke_Local if a.shared else .Local_Delete,
						node_id   = strings.clone(a.node_id, allocator),
						path      = strings.clone(a.path, allocator),
						is_folder = a.is_folder,
						shared    = a.shared,
					})
				}
			} else if !l_exists {
				append(&plan.actions, Sync_Action{
					kind           = .Write_Shortcut,
					node_id        = strings.clone(r.node_id, allocator),
					parent_id      = strings.clone(r.parent_id, allocator),
					path           = strings.clone(r.path, allocator),
					app            = strings.clone(r.app, allocator),
					role           = strings.clone(r.role, allocator),
					shared         = r.shared,
					shared_root_id = strings.clone(r.shared_root_id, allocator),
					read_only      = true,
				})
			} else if r.path != a.path {
				append(&plan.actions, Sync_Action{
					kind           = .Local_Move,
					node_id        = strings.clone(r.node_id, allocator),
					old_path       = strings.clone(a.path, allocator),
					path           = strings.clone(r.path, allocator),
					is_folder      = r.is_folder,
					app            = strings.clone(r.app, allocator),
					role           = strings.clone(r.role, allocator),
					shared         = r.shared,
					shared_root_id = strings.clone(r.shared_root_id, allocator),
					read_only      = true,
				})
			} else {
				// Ensure the on-disk shortcut matches the canonical JSON payload
				// (heals corrupted/modified or legacy shortcuts).
				expected_body := shortcut_file_contents(cfg.drive_origin, r.node_id, r.app, context.temp_allocator)
				expected_sum := sha256_bytes(transmute([]byte)expected_body, context.temp_allocator)
				if l.sha256 != expected_sum {
					append(&plan.actions, Sync_Action{
						kind           = .Write_Shortcut,
						node_id        = strings.clone(r.node_id, allocator),
						parent_id      = strings.clone(r.parent_id, allocator),
						path           = strings.clone(r.path, allocator),
						app            = strings.clone(r.app, allocator),
						role           = strings.clone(r.role, allocator),
						shared         = r.shared,
						shared_root_id = strings.clone(r.shared_root_id, allocator),
						read_only      = true,
					})
				}
			}
			continue
		}

		// --- Case 1S: Shared with me items (server-authoritative, read-only on disk, clean revocation) ---
		if a.shared || (r_exists && r.shared) {
			if !r_exists {
				// Access revoked (unshare, member.left, or owner trashed):
				// remove unchanged local copy cleanly without bulk-delete pause or
				// remote trash; rescue any locally modified bytes so nothing is lost.
				if l_exists {
					cpath := ""
					if !a.is_folder && l.sha256 != a.sha256 {
						cpath = pick_rescued_path(a.path, cfg, &occupied, allocator)
					}
					append(&plan.actions, Sync_Action{
						kind          = .Revoke_Local,
						node_id       = strings.clone(a.node_id, allocator),
						path          = strings.clone(a.path, allocator),
						conflict_path = cpath,
						is_folder     = a.is_folder,
						shared        = true,
					})
				}
				continue
			}

			if a.is_folder {
				if l_exists && r.path != a.path {
					append(&plan.actions, Sync_Action{
						kind           = .Local_Move,
						node_id        = strings.clone(r.node_id, allocator),
						old_path       = strings.clone(a.path, allocator),
						path           = strings.clone(r.path, allocator),
						is_folder      = true,
						role           = strings.clone(r.role, allocator),
						shared         = true,
						shared_root_id = strings.clone(r.shared_root_id, allocator),
					})
				} else if !l_exists {
					append(&plan.actions, Sync_Action{
						kind           = .Local_Mkdir,
						node_id        = strings.clone(r.node_id, allocator),
						parent_id      = strings.clone(r.parent_id, allocator),
						path           = strings.clone(r.path, allocator),
						is_folder      = true,
						role           = strings.clone(r.role, allocator),
						shared         = true,
						shared_root_id = strings.clone(r.shared_root_id, allocator),
					})
				}
				continue
			}

			// Shared file still accessible on server.
			ro := is_read_only_remote(r) || r.shared
			if !l_exists {
				// Never trash another user's shared file when removed locally -> re-download.
				append(&plan.actions, Sync_Action{
					kind           = .Download_File,
					node_id        = strings.clone(r.node_id, allocator),
					parent_id      = strings.clone(r.parent_id, allocator),
					path           = strings.clone(r.path, allocator),
					version_id     = strings.clone(r.version_id, allocator),
					sha256         = strings.clone(r.sha256, allocator),
					size           = r.size,
					modified       = strings.clone(r.modified, allocator),
					role           = strings.clone(r.role, allocator),
					shared         = true,
					shared_root_id = strings.clone(r.shared_root_id, allocator),
					read_only      = ro,
				})
				continue
			}
			if !l.stable {
				continue
			}
			local_changed := l.sha256 != a.sha256
			remote_changed := r.version_id != a.version_id || r.sha256 != a.sha256 || r.path != a.path || r.role != a.role
			if local_changed {
				// Preserve local edit outside Shared with me (never upload to owner's drive as viewer)
				// and restore server version on disk.
				cpath := pick_rescued_path(r.path, cfg, &occupied, allocator)
				append(&plan.actions, Sync_Action{
					kind            = .Resolve_Conflict,
					node_id         = strings.clone(r.node_id, allocator),
					parent_id       = strings.clone(r.parent_id, allocator),
					path            = strings.clone(r.path, allocator),
					conflict_path   = cpath,
					version_id      = strings.clone(r.version_id, allocator),
					sha256          = strings.clone(r.sha256, allocator),
					size            = r.size,
					role            = strings.clone(r.role, allocator),
					shared          = true,
					shared_root_id  = strings.clone(r.shared_root_id, allocator),
					read_only       = ro,
					local_only_copy = true,
				})
			} else if r.path != a.path {
				append(&plan.actions, Sync_Action{
					kind           = .Local_Move,
					node_id        = strings.clone(r.node_id, allocator),
					old_path       = strings.clone(a.path, allocator),
					path           = strings.clone(r.path, allocator),
					role           = strings.clone(r.role, allocator),
					shared         = true,
					shared_root_id = strings.clone(r.shared_root_id, allocator),
					read_only      = ro,
				})
			} else if r.version_id != a.version_id || r.sha256 != a.sha256 {
				append(&plan.actions, Sync_Action{
					kind           = .Download_File,
					node_id        = strings.clone(r.node_id, allocator),
					parent_id      = strings.clone(r.parent_id, allocator),
					path           = strings.clone(r.path, allocator),
					version_id     = strings.clone(r.version_id, allocator),
					sha256         = strings.clone(r.sha256, allocator),
					size           = r.size,
					modified       = strings.clone(r.modified, allocator),
					role           = strings.clone(r.role, allocator),
					shared         = true,
					shared_root_id = strings.clone(r.shared_root_id, allocator),
					read_only      = ro,
				})
			} else if remote_changed {
				append(&plan.actions, Sync_Action{
					kind           = .Mark_Agreed,
					node_id        = strings.clone(r.node_id, allocator),
					parent_id      = strings.clone(r.parent_id, allocator),
					path           = strings.clone(r.path, allocator),
					version_id     = strings.clone(r.version_id, allocator),
					sha256         = strings.clone(r.sha256, allocator),
					size           = r.size,
					role           = strings.clone(r.role, allocator),
					shared         = true,
					shared_root_id = strings.clone(r.shared_root_id, allocator),
					read_only      = ro,
				})
			}
			continue
		}

		// --- Case 1B: Tracked folders ---
		if a.is_folder {
			if r_exists && l_exists {
				if r.path != a.path {
					// Remote moved/renamed folder.
					if !(r.path in local_by_path) {
						append(&plan.actions, Sync_Action{
							kind      = .Local_Move,
							node_id   = strings.clone(r.node_id, allocator),
							old_path  = strings.clone(a.path, allocator),
							path      = strings.clone(r.path, allocator),
							is_folder = true,
						})
					} else {
						append(&plan.actions, Sync_Action{
							kind      = .Mark_Agreed,
							node_id   = strings.clone(r.node_id, allocator),
							parent_id = strings.clone(r.parent_id, allocator),
							path      = strings.clone(r.path, allocator),
							is_folder = true,
						})
					}
				}
			} else if !r_exists && l_exists {
				// Remote deleted/trashed folder: delete local folder only if it has no modified/untracked files inside.
				has_local_edits := false
				prefix := fmt.tprintf("%s/", a.path)
				for lp, le in local_by_path {
					if !strings.has_prefix(lp, prefix) || le.is_folder {
						continue
					}
					if ag, ok := agreed_by_path[lp]; !ok || ag.sha256 != le.sha256 {
						has_local_edits = true
						break
					}
				}
				if !has_local_edits {
					append(&plan.actions, Sync_Action{
						kind      = .Local_Delete,
						node_id   = strings.clone(a.node_id, allocator),
						path      = strings.clone(a.path, allocator),
						is_folder = true,
					})
				} else {
					// Local has unsynced edits inside this folder: re-create on remote!
					append(&plan.actions, Sync_Action{
						kind      = .Remote_Mkdir,
						path      = strings.clone(a.path, allocator),
						is_folder = true,
					})
				}
			} else if r_exists && !l_exists {
				// Local deleted folder (or moved): trash on remote (guarded by bulk delete check).
				// Only trash if remote didn't move it somewhere else.
				if r.path == a.path {
					append(&plan.actions, Sync_Action{
						kind      = .Remote_Trash,
						node_id   = strings.clone(r.node_id, allocator),
						path      = strings.clone(r.path, allocator),
						is_folder = true,
					})
				} else {
					// Remote moved folder while local removed old path -> create at new path.
					append(&plan.actions, Sync_Action{
						kind      = .Local_Mkdir,
						node_id   = strings.clone(r.node_id, allocator),
						parent_id = strings.clone(r.parent_id, allocator),
						path      = strings.clone(r.path, allocator),
						is_folder = true,
					})
				}
			}
			continue
		}

		// --- Case 1C: Tracked files ---
		if was_local_renamed && r_exists {
			// Local renamed/moved file from a.path -> rename_dst (and possibly also edited it).
			rl := local_by_path[rename_dst]
			remote_changed := r.version_id != a.version_id || r.sha256 != a.sha256
			local_edited := rl.sha256 != a.sha256
			append(&plan.actions, Sync_Action{
				kind               = .Remote_Move,
				node_id            = strings.clone(r.node_id, allocator),
				old_path           = strings.clone(a.path, allocator),
				path               = strings.clone(rename_dst, allocator),
				expected_parent_id = strings.clone(r.parent_id, allocator),
				expected_name      = strings.clone(r.name, allocator),
				new_name           = strings.clone(path_base(rename_dst), allocator),
				is_folder          = false,
			})
			if local_edited && !remote_changed && !r.locked {
				append(&plan.actions, Sync_Action{
					kind                = .Upload_Update,
					node_id             = strings.clone(r.node_id, allocator),
					path                = strings.clone(rename_dst, allocator),
					expected_version_id = strings.clone(r.version_id, allocator),
					sha256              = strings.clone(rl.sha256, allocator),
					size                = rl.size,
				})
			} else if local_edited && remote_changed && rl.sha256 != r.sha256 {
				cpath := pick_conflict_path(rename_dst, cfg, &occupied, allocator)
				append(&plan.actions, Sync_Action{
					kind          = .Resolve_Conflict,
					node_id       = strings.clone(r.node_id, allocator),
					path          = strings.clone(rename_dst, allocator),
					conflict_path = cpath,
					version_id    = strings.clone(r.version_id, allocator),
					sha256        = strings.clone(r.sha256, allocator),
					size          = r.size,
				})
			}
			continue
		}

		if r_exists && l_exists {
			// Skip unstable local files (still being written on disk).
			if !l.stable {
				continue
			}

			local_changed := l.sha256 != a.sha256
			remote_changed := r.version_id != a.version_id || r.sha256 != a.sha256
			remote_moved := r.path != a.path

			// Handle remote rename/move first if needed.
			if remote_moved {
				if !(r.path in local_by_path) {
					append(&plan.actions, Sync_Action{
						kind      = .Local_Move,
						node_id   = strings.clone(r.node_id, allocator),
						old_path  = strings.clone(a.path, allocator),
						path      = strings.clone(r.path, allocator),
						is_folder = false,
					})
				}
			}

			target_path := r.path if remote_moved else a.path

			if !local_changed && !remote_changed {
				// Nothing changed (or only moved, already handled above).
				if remote_moved {
					append(&plan.actions, Sync_Action{
						kind       = .Mark_Agreed,
						node_id    = strings.clone(r.node_id, allocator),
						parent_id  = strings.clone(r.parent_id, allocator),
						path       = strings.clone(target_path, allocator),
						version_id = strings.clone(r.version_id, allocator),
						sha256     = strings.clone(r.sha256, allocator),
						size       = r.size,
					})
				}
			} else if local_changed && !remote_changed {
				if r.locked {
					// Locked files (VisiSign) cannot be overwritten on server: keep local edit as conflict copy and restore locked copy.
					cpath := pick_conflict_path(target_path, cfg, &occupied, allocator)
					append(&plan.actions, Sync_Action{
						kind          = .Resolve_Conflict,
						node_id       = strings.clone(r.node_id, allocator),
						path          = strings.clone(target_path, allocator),
						conflict_path = cpath,
						version_id    = strings.clone(r.version_id, allocator),
						sha256        = strings.clone(r.sha256, allocator),
						size          = r.size,
					})
				} else {
					append(&plan.actions, Sync_Action{
						kind                = .Upload_Update,
						node_id             = strings.clone(r.node_id, allocator),
						path                = strings.clone(target_path, allocator),
						expected_version_id = strings.clone(r.version_id, allocator),
						sha256              = strings.clone(l.sha256, allocator),
						size                = l.size,
					})
				}
			} else if !local_changed && remote_changed {
				if l.sha256 == r.sha256 {
					// Content already matches (e.g. restored same bytes): just advance agreed version.
					append(&plan.actions, Sync_Action{
						kind       = .Mark_Agreed,
						node_id    = strings.clone(r.node_id, allocator),
						parent_id  = strings.clone(r.parent_id, allocator),
						path       = strings.clone(target_path, allocator),
						version_id = strings.clone(r.version_id, allocator),
						sha256     = strings.clone(r.sha256, allocator),
						size       = r.size,
					})
				} else {
					append(&plan.actions, Sync_Action{
						kind       = .Download_File,
						node_id    = strings.clone(r.node_id, allocator),
						parent_id  = strings.clone(r.parent_id, allocator),
						path       = strings.clone(target_path, allocator),
						version_id = strings.clone(r.version_id, allocator),
						sha256     = strings.clone(r.sha256, allocator),
						size       = r.size,
						modified   = strings.clone(r.modified, allocator),
					})
				}
			} else {
				// Both local and remote changed!
				if l.sha256 == r.sha256 {
					// Convergent identical edit on both sides -> zero conflict!
					append(&plan.actions, Sync_Action{
						kind       = .Mark_Agreed,
						node_id    = strings.clone(r.node_id, allocator),
						parent_id  = strings.clone(r.parent_id, allocator),
						path       = strings.clone(target_path, allocator),
						version_id = strings.clone(r.version_id, allocator),
						sha256     = strings.clone(r.sha256, allocator),
						size       = r.size,
					})
				} else {
					// Real two-sided conflict: preserve local bytes as conflicted copy, download server version!
					cpath := pick_conflict_path(target_path, cfg, &occupied, allocator)
					append(&plan.actions, Sync_Action{
						kind          = .Resolve_Conflict,
						node_id       = strings.clone(r.node_id, allocator),
						path          = strings.clone(target_path, allocator),
						conflict_path = cpath,
						version_id    = strings.clone(r.version_id, allocator),
						sha256        = strings.clone(r.sha256, allocator),
						size          = r.size,
					})
				}
			}
		} else if !r_exists && l_exists {
			// Remote deleted/trashed the file!
			if !l.stable {
				continue
			}
			// Spec rule: "A server delete only removes a local file whose content matches what was last synced."
			if l.sha256 == a.sha256 {
				append(&plan.actions, Sync_Action{
					kind    = .Local_Delete,
					node_id = strings.clone(a.node_id, allocator),
					path    = strings.clone(a.path, allocator),
				})
			} else {
				// Local has newer unsynced edits: never lose them -> re-upload as a new file!
				append(&plan.actions, Sync_Action{
					kind   = .Upload_New,
					path   = strings.clone(a.path, allocator),
					sha256 = strings.clone(l.sha256, allocator),
					size   = l.size,
				})
			}
		} else if r_exists && !l_exists {
			// Local deleted the file!
			remote_changed := r.version_id != a.version_id || r.sha256 != a.sha256 || r.path != a.path
			if remote_changed || r.locked {
				// Newer remote edit (or locked file): never discard it -> download server version!
				append(&plan.actions, Sync_Action{
					kind       = .Download_File,
					node_id    = strings.clone(r.node_id, allocator),
					parent_id  = strings.clone(r.parent_id, allocator),
					path       = strings.clone(r.path, allocator),
					version_id = strings.clone(r.version_id, allocator),
					sha256     = strings.clone(r.sha256, allocator),
					size       = r.size,
					modified   = strings.clone(r.modified, allocator),
				})
			} else {
				// Clean one-sided local delete -> move to Drive's Trash with expected_version_id!
				append(&plan.actions, Sync_Action{
					kind                = .Remote_Trash,
					node_id             = strings.clone(r.node_id, allocator),
					path                = strings.clone(r.path, allocator),
					expected_version_id = strings.clone(r.version_id, allocator),
				})
			}
		}
		// Else: neither local nor remote exists -> both deleted (stale agreed row cleaned up by runner).
	}

	// Phase 2: Handle remote entries not in agreed_tree (new remote files/folders).
	for r in remote_entries {
		if is_ignored_path(r.path) || (r.node_id in consumed_remote_ids) {
			continue
		}
		if r.is_folder {
			if l, ok := local_by_path[r.path]; ok {
				consumed_local_paths[r.path] = true
				if l.is_folder {
					append(&plan.actions, Sync_Action{
						kind           = .Mark_Agreed,
						node_id        = strings.clone(r.node_id, allocator),
						parent_id      = strings.clone(r.parent_id, allocator),
						path           = strings.clone(r.path, allocator),
						is_folder      = true,
						role           = strings.clone(r.role, allocator),
						shared         = r.shared,
						shared_root_id = strings.clone(r.shared_root_id, allocator),
					})
				}
			} else {
				append(&plan.actions, Sync_Action{
					kind           = .Local_Mkdir,
					node_id        = strings.clone(r.node_id, allocator),
					parent_id      = strings.clone(r.parent_id, allocator),
					path           = strings.clone(r.path, allocator),
					is_folder      = true,
					role           = strings.clone(r.role, allocator),
					shared         = r.shared,
					shared_root_id = strings.clone(r.shared_root_id, allocator),
				})
			}
			continue
		}

		// Linked cloud workbooks/documents/decks have no S3 file body: write
		// a read-only shortcut file on disk instead of downloading.
		if is_remote_linked_app(r.app) {
			consumed_local_paths[r.path] = true
			append(&plan.actions, Sync_Action{
				kind           = .Write_Shortcut,
				node_id        = strings.clone(r.node_id, allocator),
				parent_id      = strings.clone(r.parent_id, allocator),
				path           = strings.clone(r.path, allocator),
				app            = strings.clone(r.app, allocator),
				role           = strings.clone(r.role, allocator),
				shared         = r.shared,
				shared_root_id = strings.clone(r.shared_root_id, allocator),
				read_only      = true,
			})
			continue
		}

		ro := is_read_only_remote(r) || r.shared
		if l, ok := local_by_path[r.path]; ok && !(r.path in consumed_local_paths) {
			consumed_local_paths[r.path] = true
			if !l.stable {
				continue
			}
			if !l.is_folder && l.sha256 == r.sha256 {
				// Both sides independently created identical content!
				append(&plan.actions, Sync_Action{
					kind           = .Mark_Agreed,
					node_id        = strings.clone(r.node_id, allocator),
					parent_id      = strings.clone(r.parent_id, allocator),
					path           = strings.clone(r.path, allocator),
					version_id     = strings.clone(r.version_id, allocator),
					sha256         = strings.clone(r.sha256, allocator),
					size           = r.size,
					role           = strings.clone(r.role, allocator),
					shared         = r.shared,
					shared_root_id = strings.clone(r.shared_root_id, allocator),
					read_only      = ro,
				})
			} else if !l.is_folder {
				// Both sides created different content at the same path -> conflict copy!
				cpath := pick_rescued_path(r.path, cfg, &occupied, allocator) if r.shared else pick_conflict_path(r.path, cfg, &occupied, allocator)
				append(&plan.actions, Sync_Action{
					kind            = .Resolve_Conflict,
					node_id         = strings.clone(r.node_id, allocator),
					parent_id       = strings.clone(r.parent_id, allocator),
					path            = strings.clone(r.path, allocator),
					conflict_path   = cpath,
					version_id      = strings.clone(r.version_id, allocator),
					sha256          = strings.clone(r.sha256, allocator),
					size            = r.size,
					role            = strings.clone(r.role, allocator),
					shared          = r.shared,
					shared_root_id  = strings.clone(r.shared_root_id, allocator),
					read_only       = ro,
					local_only_copy = r.shared,
				})
			}
		} else {
			append(&plan.actions, Sync_Action{
				kind           = .Download_File,
				node_id        = strings.clone(r.node_id, allocator),
				parent_id      = strings.clone(r.parent_id, allocator),
				path           = strings.clone(r.path, allocator),
				version_id     = strings.clone(r.version_id, allocator),
				sha256         = strings.clone(r.sha256, allocator),
				size           = r.size,
				modified       = strings.clone(r.modified, allocator),
				role           = strings.clone(r.role, allocator),
				shared         = r.shared,
				shared_root_id = strings.clone(r.shared_root_id, allocator),
				read_only      = ro,
			})
		}
	}

	// Phase 3: Handle local entries not in agreed_tree and not matched above (new local files/folders).
	for l in local_entries {
		if is_ignored_path(l.path) || (l.path in consumed_local_paths) || is_under_shared_root(l.path) {
			continue
		}
		if l.is_folder {
			if !(l.path in remote_by_path) {
				append(&plan.actions, Sync_Action{
					kind      = .Remote_Mkdir,
					path      = strings.clone(l.path, allocator),
					is_folder = true,
				})
			}
			continue
		}
		if !l.stable || is_linked_app_file(l.name, "") {
			continue
		}
		append(&plan.actions, Sync_Action{
			kind   = .Upload_New,
			path   = strings.clone(l.path, allocator),
			sha256 = strings.clone(l.sha256, allocator),
			size   = l.size,
		})
	}

	// Phase 4: Bulk-delete safety check (spec: >500 files or a whole top-level folder).
	remote_trash_count := 0
	top_level_folder_delete := ""
	for a in plan.actions {
		if a.kind == .Remote_Trash {
			remote_trash_count += 1
			if a.is_folder && path_depth(a.path) == 1 && len(top_level_folder_delete) == 0 {
				top_level_folder_delete = a.path
			}
		}
	}
	plan.pending_delete_count = remote_trash_count
	if !cfg.allow_bulk_delete && (remote_trash_count > threshold || len(top_level_folder_delete) > 0) {
		plan.bulk_delete_paused = true
		if len(top_level_folder_delete) > 0 {
			plan.bulk_delete_reason = fmt.aprintf("Paused before moving top-level folder '%s' to Trash (%d delete actions)", top_level_folder_delete, remote_trash_count, allocator = allocator)
		} else {
			plan.bulk_delete_reason = fmt.aprintf("Paused before moving %d items to Trash (exceeds limit of %d)", remote_trash_count, threshold, allocator = allocator)
		}
		// Strip all Remote_Trash actions while keeping safe non-destructive sync actions?
		// Safer: pause deletes completely (filter out Remote_Trash so nothing destructive runs).
		filtered := make([dynamic]Sync_Action, 0, len(plan.actions), allocator)
		for a in plan.actions {
			if a.kind == .Remote_Trash {
				delete(a.node_id)
				delete(a.parent_id)
				delete(a.path)
				delete(a.old_path)
				delete(a.conflict_path)
				delete(a.expected_version_id)
				delete(a.expected_parent_id)
				delete(a.expected_name)
				delete(a.new_name)
				delete(a.sha256)
				delete(a.version_id)
				continue
			}
			append(&filtered, a)
		}
		delete(plan.actions)
		plan.actions = filtered
	}

	// Phase 5: Order actions deterministically and safely:
	//   1. Folder creations (top-down by depth)
	//   2. Moves (top-down)
	//   3. Uploads, downloads, conflicts, mark_agreed (by path)
	//   4. Deletes (bottom-up by depth, files before parent folders)
	action_priority :: proc(k: Action_Kind) -> int {
		switch k {
		case .Local_Mkdir, .Remote_Mkdir:
			return 1
		case .Local_Move, .Remote_Move:
			return 2
		case .Upload_New, .Upload_Update, .Download_File, .Write_Shortcut, .Resolve_Conflict, .Mark_Agreed:
			return 3
		case .Local_Delete, .Revoke_Local, .Remote_Trash:
			return 4
		}
		return 5
	}

	slice.sort_by(plan.actions[:], proc(a, b: Sync_Action) -> bool {
		pa := action_priority(a.kind)
		pb := action_priority(b.kind)
		if pa != pb {
			return pa < pb
		}
		da := path_depth(a.path)
		db := path_depth(b.path)
		if pa == 4 {
			// Deletes run bottom-up (deepest first, files before folders).
			if da != db {
				return da > db
			}
			if a.is_folder != b.is_folder {
				return !a.is_folder
			}
		} else {
			if da != db {
				return da < db
			}
		}
		return a.path < b.path
	})

	return plan
}
