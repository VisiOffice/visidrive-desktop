import Foundation

struct FPItemDTO: Codable {
    let node_id: String
    let parent_id: String
    let name: String
    let path: String
    let is_folder: Bool
    let version_id: String
    let sha256: String
    let size: Int64
    let modified: String
    let app: String
    let locked: Bool
    let read_only: Bool
    let shared: Bool
    let role: String
}

struct FPBasicResponse: Codable {
    let ok: Bool
    let error: String?
}

struct FPSyncResponse: Codable {
    let ok: Bool
    let cursor: Int64?
    let root_id: String?
    let error: String?
}

struct FPListResponse: Codable {
    let ok: Bool
    let cursor: Int64?
    let items: [FPItemDTO]?
    let error: String?
}

struct FPGetResponse: Codable {
    let ok: Bool
    let found: Bool?
    let item: FPItemDTO?
    let error: String?
}

struct FPChangesResponse: Codable {
    let ok: Bool
    let cursor: Int64?
    let reset: Bool?
    let updated: [FPItemDTO]?
    let deleted: [String]?
    let error: String?
}

struct FPItemMutationResponse: Codable {
    let ok: Bool
    let item: FPItemDTO?
    let conflict_path: String?
    let error: String?
}

struct FPURLResponse: Codable {
    let ok: Bool
    let url: String?
    let error: String?
}

enum OdinBridge {
    private static let decoder = JSONDecoder()

    private static func decode<T: Decodable>(_ raw: UnsafePointer<CChar>?, as type: T.Type) throws -> T {
        guard let raw else {
            throw NSError(domain: "app.visioffice.visidrive", code: -1, userInfo: [NSLocalizedDescriptionKey: "null response from Odin bridge"])
        }
        defer { vd_fp_free_string(raw) }
        let data = Data(bytes: raw, count: strlen(raw))
        return try decoder.decode(T.self, from: data)
    }

    static func syncSnapshot() throws -> FPSyncResponse {
        return try decode(vd_fp_sync_snapshot(), as: FPSyncResponse.self)
    }

    static func listChildren(parentID: String) throws -> FPListResponse {
        return try parentID.withCString { cstr in
            try decode(vd_fp_list_children(cstr), as: FPListResponse.self)
        }
    }

    static func getItem(nodeID: String) throws -> FPGetResponse {
        return try nodeID.withCString { cstr in
            try decode(vd_fp_get_item(cstr), as: FPGetResponse.self)
        }
    }

    static func fetchChanges(sinceCursor: Int64) throws -> FPChangesResponse {
        return try decode(vd_fp_fetch_changes(sinceCursor), as: FPChangesResponse.self)
    }

    static func downloadFile(nodeID: String, destPath: String) throws -> FPBasicResponse {
        return try nodeID.withCString { nid in
            try destPath.withCString { dest in
                try decode(vd_fp_download_file(nid, dest), as: FPBasicResponse.self)
            }
        }
    }

    static func createItem(parentID: String, name: String, isFolder: Bool, contentPath: String?) throws -> FPItemMutationResponse {
        return try parentID.withCString { pid in
            try name.withCString { cname in
                if let cp = contentPath {
                    return try cp.withCString { cpath in
                        try decode(vd_fp_create_item(pid, cname, isFolder, cpath), as: FPItemMutationResponse.self)
                    }
                } else {
                    return try decode(vd_fp_create_item(pid, cname, isFolder, nil), as: FPItemMutationResponse.self)
                }
            }
        }
    }

    static func modifyItem(nodeID: String, newParentID: String?, newName: String?, contentPath: String?) throws -> FPItemMutationResponse {
        return try nodeID.withCString { nid in
            let pStr = newParentID ?? ""
            let nStr = newName ?? ""
            let cStr = contentPath ?? ""
            return try pStr.withCString { pid in
                try nStr.withCString { nm in
                    try cStr.withCString { cp in
                        try decode(vd_fp_modify_item(nid, pid, nm, cp), as: FPItemMutationResponse.self)
                    }
                }
            }
        }
    }

    static func deleteItem(nodeID: String) throws -> FPBasicResponse {
        return try nodeID.withCString { nid in
            try decode(vd_fp_delete_item(nid), as: FPBasicResponse.self)
        }
    }

    static func itemURL(nodeID: String, action: String) throws -> FPURLResponse {
        return try nodeID.withCString { nid in
            try action.withCString { act in
                try decode(vd_fp_item_url(nid, act), as: FPURLResponse.self)
            }
        }
    }
}
