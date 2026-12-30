import AppKit
import FileProvider
import Foundation

final class VisiDriveExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderCustomAction {
    private let domain: NSFileProviderDomain
    private let queue = DispatchQueue(label: "app.visioffice.visidrive.fp.ops", attributes: .concurrent)

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        super.init()
    }

    func invalidate() {}

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest, completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        _ = request
        let progress = Progress(totalUnitCount: 1)
        queue.async {
            defer { progress.completedUnitCount = 1 }
            if identifier == .rootContainer {
                let rootDTO = FPItemDTO(
                    node_id: NSFileProviderItemIdentifier.rootContainer.rawValue,
                    parent_id: NSFileProviderItemIdentifier.rootContainer.rawValue,
                    name: "VisiDrive",
                    path: "",
                    is_folder: true,
                    version_id: "",
                    sha256: "",
                    size: 0,
                    modified: "",
                    app: "",
                    locked: false,
                    read_only: false,
                    shared: false,
                    role: ""
                )
                completionHandler(VisiDriveItem(dto: rootDTO), nil)
                return
            }
            do {
                let resp = try OdinBridge.getItem(nodeID: identifier.rawValue)
                if resp.ok, resp.found == true, let dto = resp.item {
                    completionHandler(VisiDriveItem(dto: dto), nil)
                } else {
                    completionHandler(nil, NSFileProviderError(.noSuchItem))
                }
            } catch {
                completionHandler(nil, NSFileProviderError(.serverUnreachable))
            }
        }
        return progress
    }

    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?, request: NSFileProviderRequest, completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        _ = requestedVersion
        _ = request
        let progress = Progress(totalUnitCount: 100)
        queue.async {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("visidrive-fp-\(UUID().uuidString)")
            do {
                let dl = try OdinBridge.downloadFile(nodeID: itemIdentifier.rawValue, destPath: tempURL.path)
                guard dl.ok else {
                    try? FileManager.default.removeItem(at: tempURL)
                    completionHandler(nil, nil, NSFileProviderError(.serverUnreachable))
                    return
                }
                let itemResp = try OdinBridge.getItem(nodeID: itemIdentifier.rawValue)
                progress.completedUnitCount = 100
                if let dto = itemResp.item {
                    completionHandler(tempURL, VisiDriveItem(dto: dto), nil)
                } else {
                    completionHandler(tempURL, nil, nil)
                }
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                completionHandler(nil, nil, NSFileProviderError(.serverUnreachable))
            }
        }
        return progress
    }

    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?, options: NSFileProviderCreateItemOptions = [], request: NSFileProviderRequest, completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        _ = fields
        _ = options
        _ = request
        let progress = Progress(totalUnitCount: 1)
        queue.async {
            defer { progress.completedUnitCount = 1 }
            let isFolder = itemTemplate.contentType == .folder
            do {
                let resp = try OdinBridge.createItem(
                    parentID: itemTemplate.parentItemIdentifier.rawValue,
                    name: itemTemplate.filename,
                    isFolder: isFolder,
                    contentPath: url?.path
                )
                guard resp.ok, let dto = resp.item else {
                    completionHandler(nil, [], false, NSFileProviderError(.serverUnreachable))
                    return
                }
                completionHandler(VisiDriveItem(dto: dto), [], false, nil)
            } catch {
                completionHandler(nil, [], false, NSFileProviderError(.serverUnreachable))
            }
        }
        return progress
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields, contents newContents: URL?, options: NSFileProviderModifyItemOptions = [], request: NSFileProviderRequest, completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        _ = version
        _ = options
        _ = request
        let progress = Progress(totalUnitCount: 1)
        queue.async {
            defer { progress.completedUnitCount = 1 }
            let newParent = changedFields.contains(.parentItemIdentifier) ? item.parentItemIdentifier.rawValue : nil
            let newName = changedFields.contains(.filename) ? item.filename : nil
            let contentPath = changedFields.contains(.contents) ? newContents?.path : nil
            do {
                let resp = try OdinBridge.modifyItem(
                    nodeID: item.itemIdentifier.rawValue,
                    newParentID: newParent,
                    newName: newName,
                    contentPath: contentPath
                )
                guard resp.ok, let dto = resp.item else {
                    completionHandler(nil, [], false, NSFileProviderError(.serverUnreachable))
                    return
                }
                completionHandler(VisiDriveItem(dto: dto), [], false, nil)
            } catch {
                completionHandler(nil, [], false, NSFileProviderError(.serverUnreachable))
            }
        }
        return progress
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion, options: NSFileProviderDeleteItemOptions = [], request: NSFileProviderRequest, completionHandler: @escaping (Error?) -> Void) -> Progress {
        _ = version
        _ = options
        _ = request
        let progress = Progress(totalUnitCount: 1)
        queue.async {
            defer { progress.completedUnitCount = 1 }
            do {
                let resp = try OdinBridge.deleteItem(nodeID: identifier.rawValue)
                if resp.ok {
                    completionHandler(nil)
                } else {
                    completionHandler(NSFileProviderError(.notAuthenticated))
                }
            } catch {
                completionHandler(NSFileProviderError(.serverUnreachable))
            }
        }
        return progress
    }

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        _ = request
        return VisiDriveEnumerator(enumeratedItemIdentifier: containerItemIdentifier)
    }

    // Finder right-click custom actions: Open in VisiDrive, Share…, Copy VisiDrive link.
    func performAction(identifier actionIdentifier: NSFileProviderExtensionActionIdentifier, onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier], completionHandler: @escaping (Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: Int64(max(itemIdentifiers.count, 1)))
        queue.async {
            defer { progress.completedUnitCount = progress.totalUnitCount }
            guard let firstID = itemIdentifiers.first else {
                completionHandler(nil)
                return
            }
            let action: String
            switch actionIdentifier.rawValue {
            case "app.visioffice.visidrive.action.share":
                action = "share"
            case "app.visioffice.visidrive.action.copyLink":
                action = "link"
            default:
                action = "open"
            }

            do {
                let resp = try OdinBridge.itemURL(nodeID: firstID.rawValue, action: action)
                guard resp.ok, let urlStr = resp.url, let url = URL(string: urlStr) else {
                    completionHandler(NSFileProviderError(.noSuchItem))
                    return
                }
                DispatchQueue.main.async {
                    if action == "link" {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(urlStr, forType: .string)
                    } else {
                        NSWorkspace.shared.open(url)
                    }
                    completionHandler(nil)
                }
            } catch {
                completionHandler(error)
            }
        }
        return progress
    }
}
