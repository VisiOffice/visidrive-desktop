#ifndef VISIDRIVE_FP_H
#define VISIDRIVE_FP_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Initializes the Odin runtime once when hosted in a non-Odin binary (.appex).
void vd_fp_init(void);

// Frees any UTF-8 JSON string returned by vd_fp_* functions.
void vd_fp_free_string(const char *ptr);

// Returns JSON: {"signed_in":bool,"device_id":str,"device_name":str,"api_origin":str,"drive_origin":str,"db_path":str}
const char *vd_fp_status_json(void);

// Refreshes the full remote snapshot from api.visioffice.app into state.db.
// Returns JSON: {"ok":bool,"cursor":int64,"root_id":str,"error":str}
const char *vd_fp_sync_snapshot(void);

// Lists direct children of parent_id ("" or "NSFileProviderRootContainerItemIdentifier" for root,
// "shared" for Shared with me).
// Returns JSON: {"ok":bool,"cursor":int64,"items":[FPItem...],"error":str}
const char *vd_fp_list_children(const char *parent_id);

// Returns a single item by node_id ("shared" returns the virtual Shared with me folder).
// Returns JSON: {"ok":bool,"found":bool,"item":FPItem,"error":str}
const char *vd_fp_get_item(const char *node_id);

// Polls /api/changes?since=<since_cursor> and updates remote_tree in state.db.
// Returns JSON: {"ok":bool,"cursor":int64,"reset":bool,"updated":[FPItem...],"deleted":[str...],"error":str}
const char *vd_fp_fetch_changes(int64_t since_cursor);

// Downloads file bytes (or writes canonical read-only JSON shortcut for linked cloud apps) to dest_path.
// Returns JSON: {"ok":bool,"error":str}
const char *vd_fp_download_file(const char *node_id, const char *dest_path);

// Creates a new folder (is_folder=true) or uploads a new file from content_path.
// Returns JSON: {"ok":bool,"item":FPItem,"error":str}
const char *vd_fp_create_item(const char *parent_id, const char *name, bool is_folder, const char *content_path);

// Moves/renames and/or uploads updated file content for node_id.
// Pass NULL or "" for unchanged fields. On 409 conflict, preserves local edit as a conflicted copy.
// Returns JSON: {"ok":bool,"item":FPItem,"conflict_path":str,"error":str}
const char *vd_fp_modify_item(const char *node_id, const char *new_parent_id, const char *new_name, const char *content_path);

// Moves node_id to Drive Trash (refuses read-only/shared items).
// Returns JSON: {"ok":bool,"error":str}
const char *vd_fp_delete_item(const char *node_id);

// Resolves a browser URL for action ("open", "share", or "link").
// Returns JSON: {"ok":bool,"url":str,"error":str}
const char *vd_fp_item_url(const char *node_id, const char *action);

#ifdef __cplusplus
}
#endif

#endif // VISIDRIVE_FP_H
