package api

import "visidrive:engine"

// as_transport wraps an api.Client in the engine.Transport vtable.
as_transport :: proc(c: ^Client) -> engine.Transport {
	return engine.Transport{
		ctx = c,
		fetch_snapshot = proc(ctx: rawptr) -> engine.Snapshot_Result {
			return fetch_snapshot((^Client)(ctx))
		},
		fetch_changes = proc(ctx: rawptr, since: i64) -> engine.Changes_Result {
			return fetch_changes((^Client)(ctx), since)
		},
		mkdir = proc(ctx: rawptr, rel_path: string) -> engine.Write_Result {
			return mkdir_remote((^Client)(ctx), rel_path)
		},
		upload_new = proc(ctx: rawptr, rel_path, local_file_path, sha256: string, size: i64) -> engine.Write_Result {
			return upload_file((^Client)(ctx), rel_path, local_file_path, sha256, size, true, "")
		},
		upload_update = proc(ctx: rawptr, node_id, rel_path, local_file_path, sha256: string, size: i64, expected_version_id: string) -> engine.Write_Result {
			return upload_file((^Client)(ctx), rel_path, local_file_path, sha256, size, false, expected_version_id)
		},
		move_node = proc(ctx: rawptr, node_id, exp_parent, exp_name, dst_parent, dst_name: string) -> engine.Write_Result {
			return move_node((^Client)(ctx), node_id, exp_parent, exp_name, dst_parent, dst_name)
		},
		trash_node = proc(ctx: rawptr, node_id, expected_version_id: string) -> engine.Write_Result {
			return trash_node((^Client)(ctx), node_id, expected_version_id)
		},
		download_file = proc(ctx: rawptr, node_id, rel_path, version_id, dest_path: string) -> engine.Download_Result {
			return download_file_to_path((^Client)(ctx), node_id, rel_path, version_id, dest_path)
		},
	}
}
