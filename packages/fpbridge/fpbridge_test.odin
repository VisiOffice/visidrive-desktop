package fpbridge

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"
import "visidrive:engine"
import rt "visidrive:runtime"

@(test)
test_fpbridge_listing_shortcuts_and_urls :: proc(t: ^testing.T) {
	tmp, terr := os.make_directory_temp("", "visidrive-fpbridge-test-*", context.temp_allocator)
	testing.expect_value(t, terr, nil)
	defer _ = os.remove_all(tmp)

	old_cfg, had_cfg := os.lookup_env("VISIDRIVE_CONFIG_DIR", context.temp_allocator)
	old_data, had_data := os.lookup_env("VISIDRIVE_DATA_DIR", context.temp_allocator)
	_ = os.set_env("VISIDRIVE_CONFIG_DIR", tmp)
	_ = os.set_env("VISIDRIVE_DATA_DIR", tmp)
	defer {
		if had_cfg {
			_ = os.set_env("VISIDRIVE_CONFIG_DIR", old_cfg)
		} else {
			_ = os.unset_env("VISIDRIVE_CONFIG_DIR")
		}
		if had_data {
			_ = os.set_env("VISIDRIVE_DATA_DIR", old_data)
		} else {
			_ = os.unset_env("VISIDRIVE_DATA_DIR")
		}
	}

	// Seed remote_tree directly in state.db (own file + cloud shortcut + Shared with me item).
	s, serr := engine.open_state_db(rt.state_db_path())
	testing.expect_value(t, serr, "")
	_ = engine.set_root_id(&s, "root-1")
	_ = engine.set_cursor(&s, 42)
	_ = engine.upsert_remote_entry(&s, engine.Remote_Entry{
		node_id = "n-doc", parent_id = "root-1", path = "Report.pdf", name = "Report.pdf",
		version_id = "v1", size = 1024,
	})
	_ = engine.upsert_remote_entry(&s, engine.Remote_Entry{
		node_id = "n-sheet", parent_id = "root-1", path = "Budget.sheet", name = "Budget.sheet",
		app = "grid",
	})
	_ = engine.upsert_remote_entry(&s, engine.Remote_Entry{
		node_id = "n-shared", parent_id = engine.SHARED_VIRTUAL_ROOT_ID,
		path = "Shared with me/Alice.pdf", name = "Alice.pdf",
		version_id = "v9", size = 512, shared = true, role = "viewer",
	})
	engine.close_state_db(&s)

	// 1. Root listing returns own items + virtual Shared with me folder.
	raw_root := vd_fp_list_children(ROOT_CONTAINER_ID)
	testing.expect(t, raw_root != nil)
	defer vd_fp_free_string(raw_root)

	List_Resp :: struct {
		ok:     bool      `json:"ok"`,
		cursor: i64       `json:"cursor"`,
		items:  []FP_Item `json:"items"`,
	}
	root_resp: List_Resp
	testing.expect_value(t, json.unmarshal(transmute([]byte)string(raw_root), &root_resp, allocator = context.temp_allocator), nil)
	testing.expect(t, root_resp.ok)
	testing.expect_value(t, root_resp.cursor, i64(42))
	testing.expect_value(t, len(root_resp.items), 3)

	// 2. Listing "shared" returns the read-only shared item.
	raw_sh := vd_fp_list_children("shared")
	defer vd_fp_free_string(raw_sh)
	sh_resp: List_Resp
	testing.expect_value(t, json.unmarshal(transmute([]byte)string(raw_sh), &sh_resp, allocator = context.temp_allocator), nil)
	testing.expect_value(t, len(sh_resp.items), 1)
	testing.expect(t, sh_resp.items[0].read_only)
	testing.expect_value(t, sh_resp.items[0].node_id, "n-shared")

	// 3. Downloading a linked cloud shortcut writes valid shortcut JSON locally without network.
	dest_sheet := engine.os_join(tmp, "out.sheet", context.temp_allocator)
	raw_dl := vd_fp_download_file("n-sheet", strings.clone_to_cstring(dest_sheet, context.temp_allocator))
	defer vd_fp_free_string(raw_dl)
	testing.expect(t, strings.contains(string(raw_dl), `"ok":true`))
	sc, sc_ok := rt.parse_shortcut_file(dest_sheet, context.temp_allocator)
	testing.expect(t, sc_ok)
	testing.expect_value(t, sc.node_id, "n-sheet")
	testing.expect_value(t, sc.app, "grid")

	// 4. Share and link URLs resolve cleanly.
	raw_share := vd_fp_item_url("n-doc", "share")
	defer vd_fp_free_string(raw_share)
	testing.expect(t, strings.contains(string(raw_share), "?share=Report.pdf"))

	raw_link := vd_fp_item_url("n-doc", "link")
	defer vd_fp_free_string(raw_link)
	testing.expect(t, strings.contains(string(raw_link), "?item=n-doc"))
}
