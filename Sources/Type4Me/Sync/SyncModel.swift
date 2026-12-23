import CryptoKit
import Foundation

/// When a record was last changed, and by which Mac.
///
/// A hybrid logical clock: it follows the wall clock, but never goes backwards
/// and never falls behind a stamp it has already seen, so an edit made after
/// reading another Mac's change always beats that change even if the two clocks
/// disagree.
struct SyncStamp: Comparable, Hashable, Sendable {
    let millis: Int64
    let counter: Int
    let device: String

    /// Older than any real change. A Mac joining an existing vault stamps its
    /// current data with this, so whatever the vault already holds wins.
    static func floor(device: String) -> SyncStamp {
        SyncStamp(millis: 0, counter: 0, device: device)
    }

    /// For a setting nobody has chosen here yet: also older than any real
    /// change, but newer than what a joining Mac brings along.
    static func neverChosen(device: String) -> SyncStamp {
        SyncStamp(millis: 0, counter: 1, device: device)
    }

    static func < (lhs: SyncStamp, rhs: SyncStamp) -> Bool {
        (lhs.millis, lhs.counter, lhs.device) < (rhs.millis, rhs.counter, rhs.device)
    }

    var encoded: String { "\(millis)-\(counter)-\(device)" }

    init(millis: Int64, counter: Int, device: String) {
        self.millis = millis
        self.counter = counter
        self.device = device
    }

    init?(encoded: String) {
        let parts = encoded.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let millis = Int64(parts[0]), let counter = Int(parts[1]),
              millis >= 0, counter >= 0, !parts[2].isEmpty
        else { return nil }
        self.init(millis: millis, counter: counter, device: String(parts[2]))
    }
}

struct SyncClock: Sendable {
    let device: String
    private(set) var last: SyncStamp?

    init(device: String, last: SyncStamp? = nil) {
        self.device = device
        self.last = last
    }

    mutating func next(now: Date) -> SyncStamp {
        let millis = Int64(now.timeIntervalSince1970 * 1000)
        let stamp: SyncStamp
        if let last, last.millis >= millis {
            stamp = SyncStamp(millis: last.millis, counter: last.counter + 1, device: device)
        } else {
            stamp = SyncStamp(millis: millis, counter: 0, device: device)
        }
        last = stamp
        return stamp
    }

    mutating func observe(_ stamp: SyncStamp) {
        if last.map({ $0 < stamp }) ?? true { last = stamp }
    }
}

/// One change as written to the sync folder. Keys are short because every
/// record repeats them.
struct SyncRecord: Codable, Equatable, Sendable {
    var collection: String
    var id: String
    var stamp: String
    /// Canonical JSON, sealed if the source holds secrets. Nil means the record was deleted.
    var payload: String?

    private enum CodingKeys: String, CodingKey {
        case collection = "c"
        case id = "i"
        case stamp = "s"
        case payload = "p"
    }
}

struct SyncSegment: Codable, Sendable {
    static let currentVersion = 1
    var version = SyncSegment.currentVersion
    var device: String
    var records: [SyncRecord]
}

enum SyncJSON {
    /// Byte-stable encoding, so equal content always hashes the same.
    static func canonical(_ object: Any) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        )
    }

    static func object(_ data: Data) throws -> Any {
        try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    static func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    static func hash(_ data: Data) -> String {
        digest(data).map { String(format: "%02x", $0) }.joined()
    }
}

enum SyncError: Error, Equatable {
    /// iCloud Drive is off, or the chosen folder is gone.
    case folderUnavailable
    /// macOS refused access to the folder.
    case accessDenied
    /// The vault this Mac joined is no longer in the folder.
    case vaultMissing
    /// The folder now holds a different vault.
    case vaultChanged
    case vaultAlreadyExists
    /// iCloud has listed the vault but not downloaded it yet.
    case vaultDownloading
    /// Written by a newer Type4Me.
    case unsupportedVersion
    /// The key for API keys could not be put in iCloud Keychain.
    case keychainUnavailable
    case backupFailed
    case stateUnavailable
    case corruptData(String)
}
