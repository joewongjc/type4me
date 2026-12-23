import AppKit
import Foundation
import IOKit
import Observation

/// Runs sync in the background and is what Settings talks to.
///
/// Local edits are picked up from the notifications the stores already post;
/// changes from other Macs by listing the folder every half minute. Nothing runs
/// while a dictation is in progress.
@MainActor
@Observable
final class SyncController {
    enum Status: Equatable {
        /// Never set up on this Mac, or disconnected.
        case notSetUp
        case paused
        case idle
        case syncing
        case waitingForDownload(Int)
        case failed(SyncError)
        /// Some of the data could not be read or written and will be retried.
        case incomplete
    }

    enum VaultProbe: Equatable {
        case missing
        case present
        case downloading
        case failed(SyncError)
    }

    /// Whether API keys can sync, which depends on iCloud Keychain.
    enum CredentialStatus: Equatable {
        case ready
        /// The key has not arrived from the Mac that set sync up.
        case waitingForKeychain
        case unsupported
    }

    static let shared = SyncController()

    static let enabledKey = "tf_syncEnabled"
    static let credentialsKey = "tf_syncCredentials"
    static let vaultIDKey = "tf_syncVaultID"

    private static let pollInterval: Duration = .seconds(30)
    /// A changed setting is sent this soon after the last edit.
    private static let settleDelay: Duration = .seconds(5)
    /// History, conversations and usage are sent in batches: nobody waits for
    /// them, and one file per dictation would bury the folder in small files.
    private static let recordInterval: TimeInterval = 5 * 60
    private static let recordCollections: Set<String> = [
        SyncDatabaseSchema.history.collection, SyncDatabaseSchema.llmUsage.collection,
        SyncDatabaseSchema.askAnything.collection,
    ]
    private static let fullSyncInterval: TimeInterval = 12 * 60 * 60

    private(set) var status: Status = .notSetUp
    private(set) var lastSync: Date?
    private(set) var devices: [SyncEngine.Device] = []
    private(set) var credentialStatus: CredentialStatus = .ready

    @ObservationIgnored private var environment: Environment?
    @ObservationIgnored private var engine: SyncEngine?
    @ObservationIgnored private var changed = Set<String>()
    @ObservationIgnored private var changedRecords = Set<String>()
    @ObservationIgnored private var recordsDue: Date?
    @ObservationIgnored private var lastFullSync: Date?
    /// Damaged files from the last round, so polling does not retry them every
    /// half minute. Only those: anything else unread is new and has to be synced.
    @ObservationIgnored private var stuckFiles = Set<String>()
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var isFolderPrepared = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    struct Environment {
        let appState: AppState
        let askAnythingStore: AskAnythingStore
        /// True while applying changes would get in the way of a dictation.
        let isBusy: @MainActor () -> Bool
    }

    private init() {}

    // MARK: - Availability

    /// The Dev app shares its data with the release but has preferences of its
    /// own. Two apps syncing one Mac would take turns overwriting each other.
    static var isSupported: Bool { Bundle.main.bundleIdentifier != AppDataLocation.devBundleID }

    static var stateURL: URL { AppDataLocation.profileDirectory.appendingPathComponent("sync-state.db") }

    private var vaultID: String? { UserDefaults.standard.string(forKey: Self.vaultIDKey) }
    var isEnabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }
    var includesCredentials: Bool {
        UserDefaults.standard.object(forKey: Self.credentialsKey) as? Bool ?? true
    }

    // MARK: - Lifecycle

    func start(_ environment: Environment) {
        self.environment = environment
        guard Self.isSupported, let vaultID else { return }
        guard isEnabled else {
            status = .paused
            return
        }
        connect(vaultID: vaultID, role: nil)
    }

    func stop() {
        pollTask?.cancel()
        settleTask?.cancel()
        pollTask = nil
        settleTask = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        engine = nil
        changed = []
        changedRecords = []
        recordsDue = nil
        stuckFiles = []
        lastFullSync = nil
    }

    // MARK: - Setup

    static func probeVault() async -> VaultProbe {
        await Task.detached {
            let folder = SyncFolder.standard
            SyncFolder.prepare()
            do {
                _ = try folder.loadVault()
                return .present
            } catch SyncError.vaultMissing {
                return .missing
            } catch SyncError.vaultDownloading {
                return .downloading
            } catch {
                return .failed(Self.syncError(error))
            }
        }.value
    }

    /// Creates a vault, or joins the one in the folder when `role` says so.
    func setUp(role: SyncEngine.Role) async throws {
        let vaultID = try await Task.detached { () -> String in
            let folder = SyncFolder.standard
            SyncFolder.prepare()
            // Nothing is merged without a backup.
            if role != .creator {
                let vault = try folder.loadVault()
                try Self.backUp()
                return vault.vaultID
            }
            try Self.backUp()
            let vault = SyncVault()
            _ = try SyncSecretKey.create(vaultID: vault.vaultID)
            do { try folder.createVault(vault) } catch {
                SyncSecretKey.delete(vaultID: vault.vaultID)
                throw error
            }
            return vault.vaultID
        }.value

        stop()
        SyncStateStore.removeFiles(at: Self.stateURL)
        UserDefaults.standard.set(vaultID, forKey: Self.vaultIDKey)
        UserDefaults.standard.set(true, forKey: Self.enabledKey)
        connect(vaultID: vaultID, role: role)
    }

    func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        if enabled {
            guard let vaultID else {
                status = .notSetUp
                return
            }
            connect(vaultID: vaultID, role: nil)
        } else {
            stop()
            status = .paused
        }
    }

    func setIncludesCredentials(_ included: Bool) {
        UserDefaults.standard.set(included, forKey: Self.credentialsKey)
        guard isEnabled, let vaultID else { return }
        reconnect(vaultID: vaultID)
    }

    private func reconnect(vaultID: String) {
        connect(vaultID: vaultID, role: nil)
        if includesCredentials, credentialStatus == .ready, let engine {
            // API keys that arrived while they could not be read were passed over.
            Task { try? await engine.rereadEverything() }
        }
    }

    /// Leaves the vault. Local data and the shared folder both stay as they are.
    func disconnect() async {
        await runTask?.value
        stop()
        for source in databaseSources() { try? await source.removeTracking() }
        SyncStateStore.removeFiles(at: Self.stateURL)
        UserDefaults.standard.removeObject(forKey: Self.vaultIDKey)
        UserDefaults.standard.set(false, forKey: Self.enabledKey)
        devices = []
        lastSync = nil
        status = .notSetUp
    }

    /// Deletes the shared copy, then disconnects. Each Mac keeps its own data.
    func deleteSharedData() async throws {
        await runTask?.value
        let vaultID = vaultID
        try await Task.detached {
            try SyncFolder.standard.removeEverything()
            if let vaultID { SyncSecretKey.delete(vaultID: vaultID) }
        }.value
        await disconnect()
    }

    // MARK: - Running

    private func connect(vaultID: String, role: SyncEngine.Role?) {
        stop()
        let secretKey = SyncSecretKey.load(vaultID: vaultID)
        credentialStatus = switch secretKey {
        case .found: .ready
        case .missing: .waitingForKeychain
        case .unsupported: .unsupported
        }
        do {
            engine = try SyncEngine(
                folder: .standard,
                vaultID: vaultID,
                secretKey: secretKey.key,
                device: Self.deviceID(vaultID: vaultID),
                deviceName: Host.current().localizedName ?? "Mac",
                appVersion: Self.appVersion,
                stateURL: Self.stateURL,
                sources: sources(),
                role: role
            )
        } catch {
            status = .failed(Self.syncError(error))
            return
        }
        observeLocalChanges()
        status = .idle
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    func syncNow() {
        recordsDue = .distantPast
        lastFullSync = nil
        stuckFiles = []
        Task { await poll() }
    }

    private func noteChange(_ collections: Set<String>) {
        guard engine != nil else { return }
        let records = collections.intersection(Self.recordCollections)
        if !records.isEmpty {
            changedRecords.formUnion(records)
            // Picked up by the next poll after this.
            if recordsDue == nil { recordsDue = Date().addingTimeInterval(Self.recordInterval) }
        }
        let settings = collections.subtracting(records)
        guard !settings.isEmpty else { return }
        changed.formUnion(settings)
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: Self.settleDelay)
            guard !Task.isCancelled else { return }
            await self?.poll()
        }
    }

    /// What did not go through is tried again at the next poll.
    private func requeue(_ collections: Set<String>) {
        let records = collections.intersection(Self.recordCollections)
        changed.formUnion(collections.subtracting(records))
        guard !records.isEmpty else { return }
        changedRecords.formUnion(records)
        recordsDue = min(recordsDue ?? .distantFuture, Date())
    }

    private func poll() async {
        guard let engine, let environment, runTask == nil, !environment.isBusy() else { return }
        if credentialStatus == .waitingForKeychain, includesCredentials, let vaultID,
           SyncSecretKey.load(vaultID: vaultID).key != nil {
            reconnect(vaultID: vaultID) // Starts polling anew.
            return
        }
        let task = Task { await run(engine) }
        runTask = task
        await task.value
        runTask = nil
    }

    private func run(_ engine: SyncEngine) async {
        let isFull = lastFullSync.map { Date().timeIntervalSince($0) >= Self.fullSyncInterval } ?? true
        var pending = changed
        let sendsRecords = isFull || recordsDue.map { $0 <= Date() } ?? false
        if sendsRecords { pending.formUnion(changedRecords) }
        do {
            if !isFolderPrepared {
                await Task.detached { SyncFolder.prepare() }.value
                isFolderPrepared = true
            }
            if !isFull, pending.isEmpty {
                let unread = try await engine.unreadFiles()
                guard !unread.subtracting(stuckFiles).isEmpty else { return }
            }
            status = .syncing
            changed = []
            if sendsRecords {
                changedRecords = []
                recordsDue = nil
            }
            if isFull {
                for source in databaseSources() { try await source.installTracking() }
            }
            let report = try await engine.sync(full: isFull, changed: pending)
            guard self.engine === engine else { return }
            if isFull { lastFullSync = Date() }
            requeue(report.failedCollections)
            stuckFiles = report.unreadableFiles
            devices = try await engine.devices()
            lastSync = Date()
            if !report.failedCollections.isEmpty || !report.unreadableFiles.isEmpty {
                status = .incomplete
            } else if report.pendingDownloads > 0 {
                status = .waitingForDownload(report.pendingDownloads)
            } else {
                status = .idle
            }
            if report.applied + report.exported > 0 {
                DebugFileLogger.log("sync: applied \(report.applied), sent \(report.exported)")
            }
        } catch {
            guard self.engine === engine else { return }
            requeue(pending)
            // iCloud may have been signed out of, or turned on since.
            if error as? SyncError == .folderUnavailable { isFolderPrepared = false }
            status = .failed(Self.syncError(error))
            DebugFileLogger.log("sync failed: \(error)")
        }
    }

    // MARK: - Local changes

    private func observeLocalChanges() {
        let history = SyncDatabaseSchema.history.collection
        let preferences = SyncPreferencesSource().collection
        let watched: [(Notification.Name, Set<String>)] = [
            (.historyStoreDidChange, [history]),
            (.historyFeedbackDidChange, [history]),
            (.llmUsageStoreDidChange, [SyncDatabaseSchema.llmUsage.collection]),
            (.askAnythingStoreDidChange, [SyncDatabaseSchema.askAnything.collection]),
            (.modesDidChange, ["mode"]),
            (SnippetStorage.didChangeNotification, ["snippet", "app-snippet-registry", "document"]),
            (HotwordStorage.didChangeNotification, ["hotword"]),
            (.credentialsDidChange, ["credential"]),
            (.reviseSettingsDidChange, ["document"]),
            (.intelliSenseSettingsDidChange, ["document"]),
            (.recordingDisplayProfilesDidChange, ["document"]),
            (UserDefaults.didChangeNotification, [preferences]),
        ]
        observers = watched.map { name, collections in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.noteChange(collections) }
            }
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = Task { await self?.poll() } }
        })
    }

    // MARK: - Sources

    private func databaseSources() -> [SyncDatabaseSource] {
        guard let environment else { return [] }
        return [
            SyncDatabaseSource(schema: .history, host: HistoryStore.shared) {
                NotificationCenter.default.post(name: .historyStoreDidChange, object: nil)
                NotificationCenter.default.post(name: .historyFeedbackDidChange, object: nil)
            },
            SyncDatabaseSource(schema: .llmUsage, host: HistoryStore.shared) {
                NotificationCenter.default.post(name: .llmUsageStoreDidChange, object: nil)
            },
            SyncDatabaseSource(schema: .askAnything, host: environment.askAnythingStore) {
                NotificationCenter.default.post(name: .askAnythingStoreDidChange, object: nil)
            },
        ]
    }

    private func sources() -> [any SyncSource] {
        guard let appState = environment?.appState else { return [] }
        let directory = AppDataLocation.profileDirectory
        func list(
            _ collection: String, _ file: String, id: String?,
            normalize: @escaping @Sendable ([Any]) -> [Any] = { $0 },
            join: (@Sendable (Any, Any) -> Any?)? = nil,
            onApplied: @escaping @Sendable @MainActor () -> Void
        ) -> SyncListFileSource {
            SyncListFileSource(
                collection: collection, fileURL: directory.appendingPathComponent(file),
                idField: id, normalize: normalize, join: join, onApplied: onApplied
            )
        }
        let reloadSnippets: @Sendable @MainActor () -> Void = {
            SnippetStorage.invalidateCache()
            NotificationCenter.default.post(name: SnippetStorage.didChangeNotification, object: nil)
        }
        var sources: [any SyncSource] = databaseSources()
        sources += [
            SyncListFileSource.modes(directory.appendingPathComponent("modes.json")) { Self.reloadModes(appState) },
            list("snippet", "snippets.json", id: "trigger", onApplied: reloadSnippets),
            list("app-snippet-registry", "app-snippets/registry.json", id: "bundleId", onApplied: reloadSnippets),
            list("hotword", "hotwords.json", id: nil) {
                HotwordStorage.invalidateCache()
                NotificationCenter.default.post(name: HotwordStorage.didChangeNotification, object: nil)
                SenseVoiceServerManager.syncHotwordsAndRestart()
                VolcHotwordSyncManager.syncAfterEdit()
            },
            SyncDocumentSource(
                directory: directory,
                fileNames: [
                    "builtin-snippets.json", "builtin-hotwords.json", "intelli-sense-settings.json",
                    "intelli-sense-expression-profile.json", "revise-settings.json",
                    "recording-display-profiles.json", "batch-correction-suggestions-v1.json",
                ],
                subfolder: "app-snippets",
                excluded: ["app-snippets/registry.json"]
            ) { Self.reloadDocuments($0, appState) },
        ]
        // Before the preferences, so a newly selected provider already has its key.
        if includesCredentials { sources.append(SyncCredentialsSource()) }
        sources.append(
            SyncPreferencesSource(
                accepts: { key, value in Self.acceptsPreference(key, value) },
                onApplied: { Self.announcePreferences($0) }
            )
        )
        return sources
    }

    private static func reloadModes(_ appState: AppState) {
        let modes = ModeStorage().load()
        appState.availableModes = modes
        if let current = modes.first(where: { $0.id == appState.currentMode.id }) ?? modes.first {
            appState.currentMode = current
        }
        NotificationCenter.default.post(name: .modesDidSync, object: nil)
        NotificationCenter.default.post(name: .modesDidChange, object: nil)
    }

    private static func reloadDocuments(_ names: Set<String>, _ appState: AppState) {
        if names.contains(where: { $0.contains("snippets") }) {
            SnippetStorage.invalidateCache()
            NotificationCenter.default.post(name: SnippetStorage.didChangeNotification, object: nil)
        }
        if names.contains("builtin-hotwords.json") { HotwordStorage.invalidateCache() }
        if names.contains("revise-settings.json") {
            ReviseSettingsStore.shared.invalidateCache()
            NotificationCenter.default.post(name: .reviseSettingsDidChange, object: nil)
        }
        if names.contains("recording-display-profiles.json") {
            appState.recordingDisplayProfiles = RecordingDisplayProfileStore().load()
            NotificationCenter.default.post(name: .recordingDisplayProfilesDidChange, object: nil)
        }
        if names.contains("intelli-sense-expression-profile.json") {
            Task { await ExpressionProfileStore.shared.invalidateCache() }
        }
        if names.contains("intelli-sense-settings.json") {
            Task { @MainActor in
                await IntelliSenseSettingsStore.shared.invalidateCache()
                NotificationCenter.default.post(name: .intelliSenseSettingsDidChange, object: nil)
            }
        }
    }

    /// Keeps the local choice when the other Mac's provider cannot run here, such
    /// as a local model in the cloud-only build.
    nonisolated private static func acceptsPreference(_ key: String, _ value: Any?) -> Bool {
        guard key == KeychainService.selectedASRProviderKey, let raw = value as? String else { return true }
        guard let provider = ASRProvider(rawValue: raw) else { return false }
        return ASRProviderRegistry.capabilities(for: provider).isAvailable
    }

    private static func announcePreferences(_ keys: Set<String>) {
        let center = NotificationCenter.default
        if keys.contains(KeychainService.selectedASRProviderKey) {
            center.post(name: .asrProviderDidChange, object: KeychainService.selectedASRProvider)
        }
        if keys.contains(KeychainService.selectedLLMProviderKey) {
            center.post(name: .credentialsDidChange, object: nil)
        }
        if keys.contains(ManualInputSettings.storageKey) {
            center.post(name: .manualInputSettingsDidChange, object: nil)
        }
        if keys.contains(PasteLastResultShortcut.storageKey) {
            center.post(name: .pasteLastResultShortcutDidChange, object: nil)
        }
        if keys.contains(FloatingBarPlacementStore.storageKey) {
            center.post(name: .floatingBarPlacementDidChange, object: nil)
        }
        if keys.contains("tf_micKeepAlive") { AudioKeepAliveManager.syncMicState() }
    }

    // MARK: - Helpers

    nonisolated private static func backUp() throws {
        do { try DataBackupManager.snapshot() } catch {
            DebugFileLogger.log("sync: backup before setup failed: \(error)")
            throw SyncError.backupFailed
        }
    }

    /// Derived from the hardware, so a Mac set up from another one's backup does
    /// not write into that Mac's folder. Hashed, so it says nothing on its own.
    private static func deviceID(vaultID: String) -> String {
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice")
        )
        defer { IOObjectRelease(service) }
        let hardware = IORegistryEntryCreateCFProperty(
            service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? String
        return String(SyncJSON.hash(Data("\(vaultID)|\(hardware ?? "unknown")".utf8)).prefix(16))
    }

    private static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "0"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return "\(version) (\(build))"
    }

    nonisolated static func syncError(_ error: Error) -> SyncError {
        error as? SyncError ?? .corruptData((error as NSError).localizedDescription)
    }
}

extension Notification.Name {
    /// Modes were replaced by a sync, as opposed to an edit made in this app.
    static let modesDidSync = Notification.Name("Type4MeModesDidSync")
}

extension SyncListFileSource {
    static func modes(
        _ fileURL: URL, onApplied: @escaping @Sendable @MainActor () -> Void = {}
    ) -> SyncListFileSource {
        SyncListFileSource(
            collection: "mode", fileURL: fileURL, idField: "id",
            represent: SyncModePrompts.representing,
            normalize: SyncModeHotkeys.removingDuplicates, join: SyncModeHotkeys.joining,
            onApplied: onApplied
        )
    }
}

/// An update can bring a new default prompt, and `ModeStorage` moves an unedited
/// one along. That is not an edit made on this Mac, so it must not get a new stamp
/// and win over a prompt the user has just written on another Mac.
enum SyncModePrompts {
    /// Every unedited default goes into the folder as the text v3.4.2 shipped:
    /// releases that sync all know it, and `ModeStorage` replaces it on reading.
    /// Do not switch to a later text; that would look like an edit on every Mac.
    @Sendable static func representing(_ mode: Any) -> Any {
        guard var mode = mode as? [String: Any],
              mode["id"] as? String == ProcessingMode.formalWritingId.uuidString,
              let prompt = mode["prompt"] as? String,
              ProcessingMode.uneditedFormalWritingPrompts.contains(prompt)
        else { return mode }
        mode["prompt"] = ProcessingMode.formalWritingPromptTemplateV342
        return mode
    }
}

/// Two Macs can each give the same shortcut to a different mode. After merging,
/// the mode higher in the list keeps it. Both Macs see the same list, so both
/// reach the same result.
enum SyncModeHotkeys {
    private static func key(_ binding: [String: Any]) -> String {
        let code = (binding["keyCode"] as? NSNumber)?.intValue ?? -1
        let modifiers = (binding["modifiers"] as? NSNumber)?.uint64Value ?? 0
        return "\(code)/\(modifiers)"
    }

    /// When two Macs first meet, a mode keeps the shortcuts it had on both, so
    /// the keys the user is used to on either Mac go on working.
    @Sendable static func joining(kept: Any, other: Any) -> Any? {
        guard var mode = kept as? [String: Any],
              let theirs = (other as? [String: Any])?["hotkeyBindings"] as? [[String: Any]]
        else { return nil }
        let mine = mode["hotkeyBindings"] as? [[String: Any]] ?? []
        let taken = Set(mine.map(key))
        let added = theirs.filter { !taken.contains(key($0)) }
        guard !added.isEmpty else { return nil }
        mode["hotkeyBindings"] = mine + added
        return mode
    }

    @Sendable static func removingDuplicates(_ modes: [Any]) -> [Any] {
        var taken = Set<String>()
        return modes.map { element in
            guard var mode = element as? [String: Any],
                  let bindings = mode["hotkeyBindings"] as? [[String: Any]]
            else { return element }
            let kept = bindings.filter { taken.insert(key($0)).inserted }
            guard kept.count != bindings.count else { return element }
            mode["hotkeyBindings"] = kept
            return mode
        }
    }
}
