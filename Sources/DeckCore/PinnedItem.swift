import Foundation

public enum FolderOpenMode: String, Codable, CaseIterable, Identifiable {
    case overlay, finder
    public var id: Self { self }
    public var title: String {
        switch self {
        case .overlay: return "오버레이에서 탐색"
        case .finder: return "Finder에서 열기"
        }
    }
}

/// How Finder shows a registered folder or the Trash. Independent of
/// `FolderOpenMode`: an overlay folder uses it for the overlay's Finder button.
public enum FinderWindowMode: String, Codable, CaseIterable, Identifiable {
    case reuse, newWindow
    public var id: Self { self }
    public var title: String {
        switch self {
        case .reuse: return "기존 창으로 전환"
        case .newWindow: return "항상 새 창"
        }
    }
}

public struct PinnedItem: Codable, Identifiable, Equatable {
    public enum Kind: String, Codable { case app, folder, trash }
    public var id: String { path }
    public let kind: Kind
    public let path: String
    public let bundleID: String?
    public let name: String
    public private(set) var openMode: FolderOpenMode
    /// This item's explicit choice; `nil` follows the Mac-wide default.
    /// Always `nil` for apps, which have no Finder window choice.
    public private(set) var finderWindowMode: FinderWindowMode?
    public var opensInOverlay: Bool { kind == .folder && openMode == .overlay }

    public init(kind: Kind, path: String, bundleID: String?, name: String,
                openMode: FolderOpenMode = .overlay, finderWindowMode: FinderWindowMode? = nil) {
        self.kind = kind
        self.path = path
        self.bundleID = bundleID
        self.name = name
        self.openMode = kind == .trash ? .finder : openMode
        self.finderWindowMode = kind == .app ? nil : finderWindowMode
    }

    public mutating func setOpenMode(_ mode: FolderOpenMode) {
        guard kind == .folder else { return }
        openMode = mode
    }

    /// Pass `nil` to follow the Mac-wide default again.
    public mutating func setFinderWindowMode(_ mode: FinderWindowMode?) {
        guard kind != .app else { return }
        finderWindowMode = mode
    }

    public func resolvedFinderWindowMode(defaultMode: FinderWindowMode) -> FinderWindowMode {
        finderWindowMode ?? defaultMode
    }

    private enum CodingKeys: String, CodingKey {
        case kind, path, bundleID, name, openMode
        case finderWindowMode = "finderWindowOverride"
    }
    /// Build 89 always wrote this key, so its `reuse` may be just the old
    /// default. Only `newWindow` is known to be the user's choice.
    private enum LegacyCodingKeys: String, CodingKey { case finderWindowMode }

    /// A missing, unknown or malformed value must not discard the whole saved
    /// profile list. Once the new key exists, the old one is never consulted.
    private static func decodeFinderWindowMode(from decoder: Decoder) throws -> FinderWindowMode? {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if values.contains(.finderWindowMode) {
            return try? values.decode(FinderWindowMode.self, forKey: .finderWindowMode)
        }
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
        let mode = try? legacy.decode(FinderWindowMode.self, forKey: .finderWindowMode)
        return mode == .newWindow ? .newWindow : nil
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(kind: try values.decode(Kind.self, forKey: .kind),
                  path: try values.decode(String.self, forKey: .path),
                  bundleID: try values.decodeIfPresent(String.self, forKey: .bundleID),
                  name: try values.decode(String.self, forKey: .name),
                  openMode: try values.decodeIfPresent(FolderOpenMode.self, forKey: .openMode) ?? .overlay,
                  finderWindowMode: try Self.decodeFinderWindowMode(from: decoder))
    }
}
