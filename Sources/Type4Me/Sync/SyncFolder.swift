import Foundation
import Security

/// Layout of the shared folder.
///
///     vault.json                           which set of data this is
///     devices/<device>/device.t4info       name of the Mac
///     devices/<device>/<time>-<id>.t4sync  changes, never rewritten
///
/// Each Mac only writes inside its own device folder and never edits a file it
/// has already written, so iCloud has nothing to raise a conflict about. The
/// order files arrive in does not matter either: merging is per record.
struct SyncFolder: Sendable {
    static let segmentExtension = "t4sync"

    let root: URL

    var vaultURL: URL { root.appendingPathComponent("vault.json") }
    var devicesURL: URL { root.appendingPathComponent("devices", isDirectory: true) }
    func deviceURL(_ device: String) -> URL {
        devicesURL.appendingPathComponent(device, isDirectory: true)
    }
    func infoURL(_ device: String) -> URL {
        deviceURL(device).appendingPathComponent("device.t4info")
    }

    // MARK: - Location

    /// Type4Me's own folder in iCloud Drive. Having one takes an entitlement, so a
    /// copy signed by somebody else uses an ordinary folder there instead.
    static let standard: SyncFolder = {
        let library = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents", isDirectory: true)
        let path = containerIdentifier.map { containerPath($0) } ?? "com~apple~CloudDocs/Type4Me Sync"
        return SyncFolder(root: library.appendingPathComponent(path, isDirectory: true))
    }()

    /// Only what is in `Documents` shows up in iCloud Drive.
    static func containerPath(_ identifier: String) -> String {
        identifier.replacingOccurrences(of: ".", with: "~") + "/Documents"
    }

    private static let containerIdentifier: String? = {
        guard let task = SecTaskCreateFromSelf(nil) else { return nil }
        let value = SecTaskCopyValueForEntitlement(
            task, "com.apple.developer.ubiquity-container-identifiers" as CFString, nil
        )
        return (value as? [String])?.first
    }()

    /// Has the system set up the app's folder, which it only does when asked. Can
    /// take a while the first time, so not for the main thread.
    static func prepare() {
        guard let containerIdentifier else { return }
        _ = FileManager.default.url(forUbiquityContainerIdentifier: containerIdentifier)
    }

    struct Segment: Hashable, Sendable {
        let device: String
        let fileName: String
        let url: URL
        var key: String { "\(device)/\(fileName)" }
    }

    struct Listing: Sendable {
        var segments: [Segment] = []
        /// Listed by iCloud but not on this Mac yet.
        var pendingDownloads = 0
        var devices: Set<String> = []
    }

    // MARK: - Vault

    func loadVault() throws -> SyncVault {
        let parent = root.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: parent.path) else { throw SyncError.folderUnavailable }
        guard FileManager.default.fileExists(atPath: vaultURL.path) else {
            if Self.requestPlaceholderDownload(of: vaultURL) { throw SyncError.vaultDownloading }
            // Distinguishes "nothing there" from "not allowed to look".
            if FileManager.default.fileExists(atPath: root.path) { _ = try contents(of: root) }
            throw SyncError.vaultMissing
        }
        guard Self.isDownloaded(vaultURL) else { throw SyncError.vaultDownloading }
        let data = try read(vaultURL)
        guard let vault = try? JSONDecoder().decode(SyncVault.self, from: data) else {
            throw SyncError.corruptData("vault")
        }
        guard vault.version <= SyncVault.currentVersion else { throw SyncError.unsupportedVersion }
        return vault
    }

    func createVault(_ vault: SyncVault) throws {
        guard FileManager.default.fileExists(atPath: root.deletingLastPathComponent().path) else {
            throw SyncError.folderUnavailable
        }
        do {
            _ = try loadVault()
            throw SyncError.vaultAlreadyExists
        } catch SyncError.vaultMissing {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try write(try encoder.encode(vault), to: vaultURL)
        }
    }

    // MARK: - Segments

    /// Lists every change file, asking iCloud for the ones not on this Mac.
    /// `known` files are skipped without touching them.
    func list(known: Set<String> = []) throws -> Listing {
        var listing = Listing()
        guard FileManager.default.fileExists(atPath: devicesURL.path) else { return listing }
        for deviceFolder in try contents(of: devicesURL) {
            let device = deviceFolder.lastPathComponent
            guard !device.hasPrefix("."), Self.isDirectory(deviceFolder) else { continue }
            listing.devices.insert(device)
            for file in try contents(of: deviceFolder) {
                let url = Self.resolvingPlaceholder(file)
                guard url.pathExtension == Self.segmentExtension else { continue }
                let segment = Segment(device: device, fileName: url.lastPathComponent, url: url)
                if known.contains(segment.key) {
                    listing.segments.append(segment)
                } else if url == file, Self.isDownloaded(url) {
                    listing.segments.append(segment)
                } else {
                    try? FileManager.default.startDownloadingUbiquitousItem(at: url)
                    listing.pendingDownloads += 1
                }
            }
        }
        listing.segments.sort { $0.fileName < $1.fileName }
        return listing
    }

    static func makeSegmentName(now: Date) -> String {
        let millis = String(format: "%013lld", Int64(now.timeIntervalSince1970 * 1000))
        return "\(millis)-\(UUID().uuidString.prefix(8).lowercased()).\(segmentExtension)"
    }

    static func date(fromSegmentName name: String) -> Date? {
        name.split(separator: "-").first.flatMap { Int64($0) }
            .map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }

    func read(_ url: URL) throws -> Data {
        do { return try Data(contentsOf: url) } catch { throw Self.translated(error) }
    }

    func write(_ data: Data, to url: URL) throws {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
        } catch { throw Self.translated(error) }
    }

    /// Removes only what sync itself created.
    func removeEverything() throws {
        for url in [vaultURL, devicesURL] where FileManager.default.fileExists(atPath: url.path) {
            do { try FileManager.default.removeItem(at: url) } catch { throw Self.translated(error) }
        }
        guard Self.containerIdentifier == nil else { return } // The system's to manage.
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        if leftovers.allSatisfy({ $0 == ".DS_Store" }) {
            try? FileManager.default.removeItem(at: root)
        }
    }

    // MARK: - iCloud

    /// A file iCloud has evicted keeps its name but has no data on disk, and
    /// reading it blocks until it is downloaded. Skip those and come back later.
    static func isDownloaded(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(
            forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]
        ), values.isUbiquitousItem == true, let status = values.ubiquitousItemDownloadingStatus
        else { return true }
        if status == .notDownloaded {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            return false
        }
        return true
    }

    /// Older systems show an evicted `name` as a hidden `.name.icloud`.
    private static func resolvingPlaceholder(_ url: URL) -> URL {
        let name = url.lastPathComponent
        guard name.hasPrefix("."), name.hasSuffix(".icloud") else { return url }
        return url.deletingLastPathComponent()
            .appendingPathComponent(String(name.dropFirst().dropLast(".icloud".count)))
    }

    private static func requestPlaceholderDownload(of url: URL) -> Bool {
        let placeholder = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).icloud")
        guard FileManager.default.fileExists(atPath: placeholder.path) else { return false }
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        return true
    }

    private func contents(of url: URL) throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        } catch { throw Self.translated(error) }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var flag: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &flag) && flag.boolValue
    }

    private static func translated(_ error: Error) -> Error {
        let nsError = error as NSError
        let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        let codes = [nsError, underlying].compactMap { $0 }
        if codes.contains(where: {
            ($0.domain == NSPOSIXErrorDomain && ($0.code == Int(EPERM) || $0.code == Int(EACCES)))
                || ($0.domain == NSCocoaErrorDomain
                    && ($0.code == NSFileReadNoPermissionError || $0.code == NSFileWriteNoPermissionError))
        }) { return SyncError.accessDenied }
        return error
    }
}
