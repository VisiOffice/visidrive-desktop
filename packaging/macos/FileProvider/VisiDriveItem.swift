import FileProvider
import Foundation
import UniformTypeIdentifiers

final class VisiDriveItem: NSObject, NSFileProviderItem {
    let dto: FPItemDTO

    private static let isoFormatterWithFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    init(dto: FPItemDTO) {
        self.dto = dto
        super.init()
    }

    var itemIdentifier: NSFileProviderItemIdentifier {
        if dto.node_id == NSFileProviderItemIdentifier.rootContainer.rawValue {
            return .rootContainer
        }
        return NSFileProviderItemIdentifier(dto.node_id)
    }

    var parentItemIdentifier: NSFileProviderItemIdentifier {
        if dto.parent_id.isEmpty || dto.parent_id == NSFileProviderItemIdentifier.rootContainer.rawValue {
            return .rootContainer
        }
        return NSFileProviderItemIdentifier(dto.parent_id)
    }

    var filename: String {
        return dto.name
    }

    var contentType: UTType {
        if dto.is_folder {
            return .folder
        }
        let ext = (dto.name as NSString).pathExtension.lowercased()
        switch ext {
        case "sheet":
            return UTType("app.visioffice.sheet") ?? .json
        case "vwrite":
            return UTType("app.visioffice.vwrite") ?? .json
        case "visideck":
            return UTType("app.visioffice.visideck") ?? .json
        default:
            if !ext.isEmpty, let ut = UTType(filenameExtension: ext) {
                return ut
            }
            return .data
        }
    }

    var documentSize: NSNumber? {
        if dto.is_folder {
            return nil
        }
        return NSNumber(value: dto.size)
    }

    var contentModificationDate: Date? {
        if dto.modified.isEmpty {
            return nil
        }
        return VisiDriveItem.isoFormatterWithFractional.date(from: dto.modified)
            ?? VisiDriveItem.isoFormatter.date(from: dto.modified)
    }

    var itemVersion: NSFileProviderItemVersion {
        let cv = Data((dto.version_id.isEmpty ? dto.sha256 : dto.version_id).utf8)
        let mv = Data("\(dto.parent_id):\(dto.name):\(dto.read_only ? "ro" : "rw")".utf8)
        return NSFileProviderItemVersion(contentVersion: cv, metadataVersion: mv)
    }

    var capabilities: NSFileProviderItemCapabilities {
        if dto.read_only {
            if dto.is_folder {
                return [.allowsReading]
            }
            return [.allowsReading, .allowsEvicting]
        }
        if dto.is_folder {
            return [.allowsReading, .allowsAddingSubItems, .allowsRenaming, .allowsReparenting, .allowsDeleting]
        }
        return [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsDeleting, .allowsEvicting]
    }
}
