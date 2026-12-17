import Foundation

/// Identifies one set of synced data. If the folder is emptied and set up again,
/// the ID changes, and Macs that still belong to the old one stop instead of
/// merging into it.
struct SyncVault: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version = SyncVault.currentVersion
    var vaultID = UUID().uuidString
}

/// How files are stored in the sync folder: compressed, with a checksum so that a
/// damaged or half-copied file is noticed. This is not encryption. Like any other
/// iCloud document, the content is protected by the user's Apple Account. API
/// keys are sealed separately, see `SyncSecretKey`.
enum SyncFile {
    private static let magic = Data("T4MS1".utf8)

    static func pack(_ content: Data, vaultID: String) throws -> Data {
        let compressed = content.isEmpty
            ? Data()
            : try (content as NSData).compressed(using: .zlib) as Data
        return magic + checksum(compressed, vaultID: vaultID) + compressed
    }

    static func unpack(_ file: Data, vaultID: String) throws -> Data {
        guard file.starts(with: magic), file.count >= magic.count + 32 else {
            throw SyncError.corruptData("header")
        }
        let body = Data(file.dropFirst(magic.count))
        let compressed = Data(body.dropFirst(32))
        guard Data(body.prefix(32)) == checksum(compressed, vaultID: vaultID) else {
            throw SyncError.corruptData("checksum")
        }
        guard !compressed.isEmpty else { return Data() }
        return try (compressed as NSData).decompressed(using: .zlib) as Data
    }

    /// Covers the vault ID too, so a file copied in from another vault is rejected.
    private static func checksum(_ data: Data, vaultID: String) -> Data {
        SyncJSON.digest(Data(vaultID.utf8) + data)
    }
}
