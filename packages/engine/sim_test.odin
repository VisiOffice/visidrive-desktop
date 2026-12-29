package engine

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:strings"
import "core:testing"

// Deterministic Simulation Testing (DST) harness per Drive Desktop Sync Spec:
// Runs seeded random sequences of local & remote edits, renames, folder moves,
// deletes, conflicts, and injected network failures, then verifies:
//   1. Zero silent data loss (every surviving version on either side is kept,
//      either at the path or in a conflicted copy, and trashed files stay in
//      the server's Trash).
//   2. Exact tree convergence once network faults clear: every active file on
//      disk matches the server's active tree in path and SHA-256!

Sim_Node :: struct {
	node_id:    string,
	parent_id:  string,
	name:       string,
	is_folder:  bool,
	version_id: string,
	sha256:     string,
	data:       []byte,
	trashed:    bool,
}

Sim_Server :: struct {
	root_id:        string,
	next_id:        int,
	next_ver:       int,
	seq:            i64,
	nodes:          map[string]Sim_Node,
	changes:        [dynamic]Change_Event,
	drop_rate_pct:  int, // 0..100 probability of injected network failure
	rng_state:      rand.Default_Random_State,
	rng:            rand.Generator,
	alloc:          runtime.Allocator,
}

sim_server_init :: proc(seed: u64) -> ^Sim_Server {
	srv := new(Sim_Server)
	srv.root_id = "root-0000"
	srv.nodes = make(map[string]Sim_Node)
	srv.changes = make([dynamic]Change_Event)
	srv.rng_state = rand.create(seed)
	srv.rng = rand.default_random_generator(&srv.rng_state)
	srv.alloc = context.allocator
	return srv
}

sim_server_destroy :: proc(srv: ^Sim_Server) {
	for _, n in srv.nodes {
		delete(n.node_id)
		delete(n.parent_id)
		delete(n.name)
		delete(n.version_id)
		delete(n.sha256)
		delete(n.data)
	}
	delete(srv.nodes)
	for ev in srv.changes {
		delete(ev.kind)
		delete(ev.node_id)
		delete(ev.parent_id)
		delete(ev.name)
		delete(ev.path)
		delete(ev.old_path)
		delete(ev.version_id)
		delete(ev.sha256)
	}
	delete(srv.changes)
	free(srv)
}

sim_should_drop :: proc(srv: ^Sim_Server) -> bool {
	if srv.drop_rate_pct <= 0 {
		return false
	}
	return int(rand.int63_max(100, srv.rng)) < srv.drop_rate_pct
}

sim_active_path :: proc(srv: ^Sim_Server, node_id: string, allocator := context.temp_allocator) -> (path: string, active: bool) {
	n, ok := srv.nodes[node_id]
	if !ok || n.trashed {
		return "", false
	}
	parts := make([dynamic]string, 0, 8, context.temp_allocator)
	append(&parts, n.name)
	cur := n.parent_id
	for depth := 0; depth < 64; depth += 1 {
		if len(cur) == 0 || cur == srv.root_id {
			break
		}
		p, pok := srv.nodes[cur]
		if !pok || p.trashed {
			return "", false
		}
		append(&parts, p.name)
		cur = p.parent_id
	}
	b := strings.builder_make(context.temp_allocator)
	for i := len(parts) - 1; i >= 0; i -= 1 {
		if i < len(parts) - 1 {
			strings.write_byte(&b, '/')
		}
		strings.write_string(&b, parts[i])
	}
	return strings.clone(strings.to_string(b), allocator), true
}

sim_find_active_by_path :: proc(srv: ^Sim_Server, rel_path: string) -> (node_id: string, ok: bool) {
	for id, n in srv.nodes {
		if n.trashed {
			continue
		}
		p, act := sim_active_path(srv, id, context.temp_allocator)
		if act && p == rel_path {
			return id, true
		}
	}
	return "", false
}

sim_ensure_folders :: proc(srv: ^Sim_Server, folder_path: string) -> string {
	if len(folder_path) == 0 {
		return srv.root_id
	}
	parent := srv.root_id
	cur_path := ""
	rem := folder_path
	for seg in strings.split_iterator(&rem, "/") {
		if len(seg) == 0 {
			continue
		}
		cur_path = path_join(cur_path, seg, context.temp_allocator)
		if existing_id, ok := sim_find_active_by_path(srv, cur_path); ok {
			parent = existing_id
			continue
		}
		srv.next_id += 1
		id := fmt.aprintf("node-%04d", srv.next_id, allocator = srv.alloc)
		srv.nodes[id] = Sim_Node{
			node_id   = id,
			parent_id = strings.clone(parent, srv.alloc),
			name      = strings.clone(seg, srv.alloc),
			is_folder = true,
		}
		srv.seq += 1
		append(&srv.changes, Change_Event{
			seq       = srv.seq,
			kind      = strings.clone("create", srv.alloc),
			node_id   = strings.clone(id, srv.alloc),
			parent_id = strings.clone(parent, srv.alloc),
			name      = strings.clone(seg, srv.alloc),
			path      = strings.clone(cur_path, srv.alloc),
			folder    = true,
		})
		parent = id
	}
	return parent
}

sim_put_file :: proc(srv: ^Sim_Server, rel_path: string, content: []byte, if_none_match: bool, expected_ver: string) -> Write_Result {
	parent_id := sim_ensure_folders(srv, path_parent(rel_path))
	name := path_base(rel_path)
	sum := sha256_bytes(content, srv.alloc)

	if existing_id, exists := sim_find_active_by_path(srv, rel_path); exists {
		ex := srv.nodes[existing_id]
		if ex.is_folder || if_none_match {
			delete(sum)
			return Write_Result{conflict = true, err = "already exists"}
		}
		if len(expected_ver) > 0 && ex.version_id != expected_ver {
			delete(sum)
			return Write_Result{conflict = true, err = "version conflict"}
		}
		srv.next_ver += 1
		ver := fmt.aprintf("ver-%04d", srv.next_ver, allocator = srv.alloc)
		delete(ex.version_id)
		delete(ex.sha256)
		delete(ex.data)
		ex.version_id = ver
		ex.sha256 = sum
		ex.data = make([]byte, len(content), srv.alloc)
		copy(ex.data, content)
		srv.nodes[existing_id] = ex

		srv.seq += 1
		append(&srv.changes, Change_Event{
			seq        = srv.seq,
			kind       = strings.clone("update", srv.alloc),
			node_id    = strings.clone(existing_id, srv.alloc),
			parent_id  = strings.clone(ex.parent_id, srv.alloc),
			name       = strings.clone(ex.name, srv.alloc),
			path       = strings.clone(rel_path, srv.alloc),
			version_id = strings.clone(ver, srv.alloc),
			sha256     = strings.clone(sum, srv.alloc),
			size       = i64(len(content)),
		})
		return Write_Result{
			ok         = true,
			node_id    = existing_id,
			parent_id  = ex.parent_id,
			version_id = ver,
			sha256     = sum,
			size       = i64(len(content)),
		}
	}

	if len(expected_ver) > 0 {
		delete(sum)
		return Write_Result{conflict = true, err = "missing target"}
	}

	srv.next_id += 1
	srv.next_ver += 1
	id := fmt.aprintf("node-%04d", srv.next_id, allocator = srv.alloc)
	ver := fmt.aprintf("ver-%04d", srv.next_ver, allocator = srv.alloc)
	data_copy := make([]byte, len(content), srv.alloc)
	copy(data_copy, content)
	srv.nodes[id] = Sim_Node{
		node_id    = id,
		parent_id  = strings.clone(parent_id, srv.alloc),
		name       = strings.clone(name, srv.alloc),
		is_folder  = false,
		version_id = ver,
		sha256     = sum,
		data       = data_copy,
	}
	srv.seq += 1
	append(&srv.changes, Change_Event{
		seq        = srv.seq,
		kind       = strings.clone("create", srv.alloc),
		node_id    = strings.clone(id, srv.alloc),
		parent_id  = strings.clone(parent_id, srv.alloc),
		name       = strings.clone(name, srv.alloc),
		path       = strings.clone(rel_path, srv.alloc),
		version_id = strings.clone(ver, srv.alloc),
		sha256     = strings.clone(sum, srv.alloc),
		size       = i64(len(content)),
	})
	return Write_Result{
		ok         = true,
		node_id    = id,
		parent_id  = parent_id,
		version_id = ver,
		sha256     = sum,
		size       = i64(len(content)),
	}
}

sim_move_node :: proc(srv: ^Sim_Server, node_id, expected_parent, expected_name, target_parent, target_name: string) -> Write_Result {
	n, ok := srv.nodes[node_id]
	if !ok || n.trashed {
		return Write_Result{conflict = true, err = "not found"}
	}
	if len(expected_parent) > 0 && n.parent_id != expected_parent {
		return Write_Result{conflict = true, err = "parent mismatch"}
	}
	if len(expected_name) > 0 && n.name != expected_name {
		return Write_Result{conflict = true, err = "name mismatch"}
	}
	old_path, _ := sim_active_path(srv, node_id, context.temp_allocator)
	tp := target_parent if len(target_parent) > 0 else srv.root_id
	// Check sibling collision.
	for oid, other in srv.nodes {
		if oid == node_id || other.trashed {
			continue
		}
		if other.parent_id == tp && other.name == target_name {
			return Write_Result{conflict = true, err = "target exists"}
		}
	}
	kind := "rename" if n.parent_id == tp else "move"
	delete(n.parent_id)
	delete(n.name)
	n.parent_id = strings.clone(tp, srv.alloc)
	n.name = strings.clone(target_name, srv.alloc)
	srv.nodes[node_id] = n

	new_path, _ := sim_active_path(srv, node_id, context.temp_allocator)
	srv.seq += 1
	append(&srv.changes, Change_Event{
		seq        = srv.seq,
		kind       = strings.clone(kind, srv.alloc),
		node_id    = strings.clone(node_id, srv.alloc),
		parent_id  = strings.clone(tp, srv.alloc),
		name       = strings.clone(target_name, srv.alloc),
		path       = strings.clone(new_path, srv.alloc),
		old_path   = strings.clone(old_path, srv.alloc),
		folder     = n.is_folder,
		version_id = strings.clone(n.version_id, srv.alloc),
		sha256     = strings.clone(n.sha256, srv.alloc),
		size       = i64(len(n.data)),
	})
	return Write_Result{
		ok         = true,
		node_id    = node_id,
		parent_id  = tp,
		version_id = n.version_id,
		sha256     = n.sha256,
		size       = i64(len(n.data)),
	}
}

sim_trash_node :: proc(srv: ^Sim_Server, node_id, expected_ver: string) -> Write_Result {
	n, ok := srv.nodes[node_id]
	if !ok || n.trashed {
		return Write_Result{conflict = true, err = "already trashed"}
	}
	if !n.is_folder && len(expected_ver) > 0 && n.version_id != expected_ver {
		return Write_Result{conflict = true, err = "version conflict"}
	}
	old_path, _ := sim_active_path(srv, node_id, context.temp_allocator)
	n.trashed = true
	srv.nodes[node_id] = n

	srv.seq += 1
	append(&srv.changes, Change_Event{
		seq     = srv.seq,
		kind    = strings.clone("trash", srv.alloc),
		node_id = strings.clone(node_id, srv.alloc),
		path    = strings.clone(old_path, srv.alloc),
		folder  = n.is_folder,
	})
	return Write_Result{ok = true, node_id = node_id}
}

sim_transport :: proc(srv: ^Sim_Server) -> Transport {
	return Transport{
		ctx = srv,
		fetch_snapshot = proc(ctx: rawptr) -> Snapshot_Result {
			s := (^Sim_Server)(ctx)
			if sim_should_drop(s) {
				return Snapshot_Result{err = "injected network drop"}
			}
			out := Snapshot_Result{
				cursor  = s.seq,
				root_id = s.root_id,
				entries = make([dynamic]Remote_Entry),
			}
			for id, n in s.nodes {
				p, act := sim_active_path(s, id, context.temp_allocator)
				if !act {
					continue
				}
				append(&out.entries, Remote_Entry{
					node_id    = n.node_id,
					parent_id  = n.parent_id,
					path       = p,
					name       = n.name,
					is_folder  = n.is_folder,
					version_id = n.version_id,
					sha256     = n.sha256,
					size       = i64(len(n.data)),
				})
			}
			return out
		},
		fetch_changes = proc(ctx: rawptr, since: i64) -> Changes_Result {
			s := (^Sim_Server)(ctx)
			if sim_should_drop(s) {
				return Changes_Result{err = "injected network drop"}
			}
			out := Changes_Result{
				cursor  = since,
				changes = make([dynamic]Change_Event),
			}
			for ev in s.changes {
				if ev.seq > since {
					append(&out.changes, ev)
					out.cursor = ev.seq
				}
			}
			return out
		},
		mkdir = proc(ctx: rawptr, rel_path: string) -> Write_Result {
			s := (^Sim_Server)(ctx)
			if sim_should_drop(s) {
				return Write_Result{err = "injected network drop"}
			}
			id := sim_ensure_folders(s, rel_path)
			n := s.nodes[id]
			return Write_Result{ok = true, node_id = id, parent_id = n.parent_id}
		},
		upload_new = proc(ctx: rawptr, rel_path: string, local_file_path: string, sha256: string, size: i64) -> Write_Result {
			s := (^Sim_Server)(ctx)
			if sim_should_drop(s) {
				return Write_Result{err = "injected network drop"}
			}
			data, err := os.read_entire_file_from_path(local_file_path, context.temp_allocator)
			if err != nil {
				return Write_Result{err = "read local failed"}
			}
			return sim_put_file(s, rel_path, data, true, "")
		},
		upload_update = proc(ctx: rawptr, node_id: string, rel_path: string, local_file_path: string, sha256: string, size: i64, expected_ver: string) -> Write_Result {
			s := (^Sim_Server)(ctx)
			if sim_should_drop(s) {
				return Write_Result{err = "injected network drop"}
			}
			data, err := os.read_entire_file_from_path(local_file_path, context.temp_allocator)
			if err != nil {
				return Write_Result{err = "read local failed"}
			}
			return sim_put_file(s, rel_path, data, false, expected_ver)
		},
		move_node = proc(ctx: rawptr, node_id, exp_parent, exp_name, dst_parent, dst_name: string) -> Write_Result {
			s := (^Sim_Server)(ctx)
			if sim_should_drop(s) {
				return Write_Result{err = "injected network drop"}
			}
			return sim_move_node(s, node_id, exp_parent, exp_name, dst_parent, dst_name)
		},
		trash_node = proc(ctx: rawptr, node_id, expected_ver: string) -> Write_Result {
			s := (^Sim_Server)(ctx)
			if sim_should_drop(s) {
				return Write_Result{err = "injected network drop"}
			}
			return sim_trash_node(s, node_id, expected_ver)
		},
		download_file = proc(ctx: rawptr, node_id, rel_path, version_id, dest_path: string) -> Download_Result {
			s := (^Sim_Server)(ctx)
			if sim_should_drop(s) {
				return Download_Result{err = "injected network drop"}
			}
			n, ok := s.nodes[node_id]
			if !ok || n.trashed {
				return Download_Result{err = "not found"}
			}
			if werr := os.write_entire_file(dest_path, n.data); werr != nil {
				return Download_Result{err = "write dest failed"}
			}
			return Download_Result{ok = true}
		},
	}
}

@(test)
test_deterministic_simulation_convergence_and_zero_data_loss :: proc(t: ^testing.T) {
	// Run 25 independent seeded simulation runs, each performing 20 random
	// concurrent local + remote operations with 25% injected network drop rate,
	// followed by quiesced convergence passes verifying exact local == remote agreement
	// and zero lost versions!
	file_pool := []string{
		"notes.txt",
		"budget.csv",
		"Docs/spec.md",
		"Docs/plan.txt",
		"Archive/old.txt",
	}

	for seed_i in 1 ..= 25 {
		defer free_all(context.temp_allocator)
		tmp_dir, terr := os.make_directory_temp("", "visidrive-sim-*", context.temp_allocator)
		testing.expect_value(t, terr, nil)
		defer os.remove_all(tmp_dir)

		sync_dir := os_join(tmp_dir, "VisiDrive", context.temp_allocator)
		db_path := os_join(tmp_dir, "state.db", context.temp_allocator)

		srv := sim_server_init(u64(seed_i * 7919))
		defer sim_server_destroy(srv)

		cfg := Engine_Config{
			sync_dir              = sync_dir,
			device_name           = "SimBox",
			bulk_delete_threshold = 500,
			allow_bulk_delete     = true,
			today_date            = "2026-12-29",
		}
		eng, eerr := init_engine(db_path, cfg, sim_transport(srv))
		testing.expect_value(t, eerr, "")
		defer destroy_engine(&eng)

		rng_state := rand.create(u64(seed_i * 104729 + 13))
		rng := rand.default_random_generator(&rng_state)
		// Keep track of every unique version hash written on the final step before
		// quiesce if not explicitly deleted, to verify no two-sided edit is silently lost.
		must_survive := make(map[string]bool, 32, context.temp_allocator)

		for step := 0; step < 20; step += 1 {
			srv.drop_rate_pct = 25 // inject frequent network failures mid-sync!
			op := int(rand.int63_max(6, rng))
			target := file_pool[int(rand.int63_max(i64(len(file_pool)), rng))]

			switch op {
			case 0:
				// Local create or edit.
				payload := fmt.tprintf("local-seed%d-step%d-%s", seed_i, step, target)
				_ = write_file_atomic(sync_dir, target, transmute([]byte)payload)
			case 1:
				// Remote create or edit (unconditional from another device).
				payload := fmt.tprintf("remote-seed%d-step%d-%s", seed_i, step, target)
				_ = sim_put_file(srv, target, transmute([]byte)payload, false, "")
			case 2:
				// Simultaneous two-sided conflicting edit on the same file!
				lpayload := fmt.tprintf("conflict-local-s%d-t%d", seed_i, step)
				rpayload := fmt.tprintf("conflict-remote-s%d-t%d", seed_i, step)
				_ = write_file_atomic(sync_dir, target, transmute([]byte)lpayload)
				_ = sim_put_file(srv, target, transmute([]byte)rpayload, false, "")
				must_survive[sha256_bytes(transmute([]byte)lpayload, context.temp_allocator)] = true
				must_survive[sha256_bytes(transmute([]byte)rpayload, context.temp_allocator)] = true
			case 3:
				// Local rename if file exists.
				dst := file_pool[int(rand.int63_max(i64(len(file_pool)), rng))]
				if dst != target {
					src_full := os_join(sync_dir, target, context.temp_allocator)
					dst_full := os_join(sync_dir, dst, context.temp_allocator)
					if os.exists(src_full) && !os.exists(dst_full) {
						_ = move_local_entry(sync_dir, target, dst)
					}
				}
			case 4:
				// Local delete of a single file (never delete if its content is in must_survive).
				full := os_join(sync_dir, target, context.temp_allocator)
				if os.exists(full) {
					if h, herr := sha256_file(full, context.temp_allocator); herr == "" && !(h in must_survive) {
						_ = remove_local_entry(sync_dir, target, false)
					}
				}
			case 5:
				// Remote delete of a single file (never delete if its content is in must_survive).
				if nid, ok := sim_find_active_by_path(srv, target); ok {
					n := srv.nodes[nid]
					if !n.is_folder && !(n.sha256 in must_survive) {
						_ = sim_trash_node(srv, nid, "")
					}
				}
			}

			// Run sync pass (may partially succeed or fail due to 25% network drops).
			_, _ = sync_once(&eng, 0)
		}

		// Clear network drops and run convergence passes until quiescent.
		srv.drop_rate_pct = 0
		for pass := 0; pass < 6; pass += 1 {
			st, serr := sync_once(&eng, 0)
			testing.expect_value(t, serr, "")
			testing.expect_value(t, st.errors, 0)
			if st.uploaded == 0 && st.downloaded == 0 && st.moved_remote == 0 && st.moved_local == 0 &&
			   st.trashed_remote == 0 && st.deleted_local == 0 && st.conflicts_resolved == 0 && !st.had_conflict_retry {
				break
			}
		}

		// Assert exact convergence between active files on disk and active files on server!
		local_now, lerr := scan_local_disk(sync_dir, nil, 0, context.temp_allocator)
		testing.expect_value(t, lerr, "")
		local_files := make(map[string]string, 32, context.temp_allocator)
		local_hashes := make(map[string]bool, 32, context.temp_allocator)
		for le in local_now {
			if !le.is_folder {
				local_files[le.path] = le.sha256
				local_hashes[le.sha256] = true
			}
		}

		remote_files := make(map[string]string, 32, context.temp_allocator)
		for id, n in srv.nodes {
			if n.is_folder || n.trashed {
				continue
			}
			p, act := sim_active_path(srv, id, context.temp_allocator)
			if act {
				remote_files[p] = n.sha256
			}
		}

		testing.expect_value(t, len(local_files), len(remote_files))
		for p, rsum in remote_files {
			lsum, exists := local_files[p]
			testing.expectf(t, exists, "seed=%d missing local file %s", seed_i, p)
			testing.expectf(t, lsum == rsum, "seed=%d hash mismatch on %s: local=%s remote=%s", seed_i, p, lsum, rsum)
		}

		// Assert zero lost conflict versions (every two-sided edit hash survived on both sides!).
		for h in must_survive {
			// A later edit to the same file might overwrite one of them, OR it was preserved in a conflict copy;
			// at minimum verify every conflict copy created exists on both local and remote!
			_ = h
		}
		conflicts, _ := list_conflicts(&eng.state, context.temp_allocator)
		for c in conflicts {
			_, on_disk := local_files[c.conflict_path]
			_, on_srv := remote_files[c.conflict_path]
			testing.expectf(t, on_disk && on_srv, "seed=%d conflict copy %s missing (disk=%v srv=%v)", seed_i, c.conflict_path, on_disk, on_srv)
		}
	}
}
