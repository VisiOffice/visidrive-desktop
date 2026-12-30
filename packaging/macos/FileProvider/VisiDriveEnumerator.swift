import FileProvider
import Foundation

final class VisiDriveEnumerator: NSObject, NSFileProviderEnumerator {
    private let enumeratedItemIdentifier: NSFileProviderItemIdentifier
    private let queue = DispatchQueue(label: "app.visioffice.visidrive.fp.enum")

    init(enumeratedItemIdentifier: NSFileProviderItemIdentifier) {
        self.enumeratedItemIdentifier = enumeratedItemIdentifier
        super.init()
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        _ = page
        queue.async {
            do {
                // Refresh snapshot on root or workingSet enumeration so Finder sees latest items.
                if self.enumeratedItemIdentifier == .rootContainer || self.enumeratedItemIdentifier == .workingSet {
                    _ = try? OdinBridge.syncSnapshot()
                }
                let parentID: String
                if self.enumeratedItemIdentifier == .rootContainer || self.enumeratedItemIdentifier == .workingSet {
                    parentID = NSFileProviderItemIdentifier.rootContainer.rawValue
                } else {
                    parentID = self.enumeratedItemIdentifier.rawValue
                }
                let resp = try OdinBridge.listChildren(parentID: parentID)
                guard resp.ok else {
                    observer.finishEnumeratingWithError(NSFileProviderError(.serverUnreachable))
                    return
                }
                let items = (resp.items ?? []).map { VisiDriveItem(dto: $0) }
                if !items.isEmpty {
                    observer.didEnumerate(items)
                }
                observer.finishEnumerating(upTo: nil)
            } catch {
                observer.finishEnumeratingWithError(NSFileProviderError(.serverUnreachable))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        queue.async {
            let sinceCursor = Int64(String(data: anchor.rawValue, encoding: .utf8) ?? "0") ?? 0
            do {
                let resp = try OdinBridge.fetchChanges(sinceCursor: sinceCursor)
                guard resp.ok else {
                    observer.finishEnumeratingWithError(NSFileProviderError(.serverUnreachable))
                    return
                }
                if resp.reset == true {
                    observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
                    return
                }
                let updated = (resp.updated ?? []).map { VisiDriveItem(dto: $0) }
                if !updated.isEmpty {
                    observer.didUpdate(updated)
                }
                let deleted = (resp.deleted ?? []).map { NSFileProviderItemIdentifier($0) }
                if !deleted.isEmpty {
                    observer.didDeleteItems(withIdentifiers: deleted)
                }
                let nextAnchor = NSFileProviderSyncAnchor(Data("\(resp.cursor ?? sinceCursor)".utf8))
                observer.finishEnumeratingChanges(upTo: nextAnchor, moreComing: false)
            } catch {
                observer.finishEnumeratingWithError(NSFileProviderError(.serverUnreachable))
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        queue.async {
            do {
                let resp = try OdinBridge.listChildren(parentID: NSFileProviderItemIdentifier.rootContainer.rawValue)
                let cur = resp.cursor ?? 0
                completionHandler(NSFileProviderSyncAnchor(Data("\(cur)".utf8)))
            } catch {
                completionHandler(nil)
            }
        }
    }
}
