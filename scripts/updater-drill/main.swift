// A menu bar app without a menu bar item that contains the real AppUpdater,
// UpdateChecker, UpdatePolicy and UpdateInstallScript and nothing else of
// Type4Me. See run.sh.
import AppKit
import Observation

// MARK: - Stand-ins for the parts of Type4Me the updater refers to

enum AppDataLocation {
    static let productionBundleID = "com.type4me.app"
    static let runtimeDirectoryName = "Type4Me Updater Drill/" + Bundle.main.bundleIdentifier!
}

@MainActor final class AppState {
    var availableUpdates: [UpdateInfo] = []
    var hasUnseenUpdate = false
    var isCheckingUpdate = false
    var lastUpdateCheck: Date?
}

func L(_ zh: String, _ en: String) -> String { info("DrillLanguage") == "en" ? en : zh }

// MARK: - Drill

func info(_ key: String) -> String? { Bundle.main.object(forInfoDictionaryKey: key) as? String }

let caseDirectory = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()

func log(_ text: String) {
    let line = "\(Date().formatted(.iso8601.time(includingFractionalSeconds: true))) [\(AppUpdater.currentVersion) pid \(getpid())] \(text)\n"
    let file = caseDirectory.appendingPathComponent("events.log")
    if !FileManager.default.fileExists(atPath: file.path) { try? Data().write(to: file) }
    guard let handle = try? FileHandle(forWritingTo: file) else { return }
    handle.seekToEndOfFile()
    handle.write(Data(line.utf8))
}

@MainActor final class Delegate: NSObject, NSApplicationDelegate {
    let state = AppState()
    let updater = AppUpdater(policy: UpdatePolicy(
        bundleID: Bundle.main.bundleIdentifier!,
        teamID: "T98LK79X2K",
        requiresNotarization: info("DrillRequiresNotarization") == "1",
        downloadPrefix: "http://127.0.0.1:",
        fallbackInstallPath: Bundle.main.bundlePath
    ))
    lazy var checker = UpdateChecker(url: URL(string: info("DrillFeed")!)!)

    func applicationDidFinishLaunching(_ notification: Notification) {
        log("launched, can install updates: \(updater.canInstallUpdates)")
        if info("DrillFailsToLaunch") == "1" { log("exiting right away"); exit(1) }
        updater.onInstallFailure = { log("asked to show the failure") }
        if let seconds = info("DrillBusySeconds").flatMap(Double.init) {
            let end = Date().addingTimeInterval(seconds)
            updater.isBusy = { Date() < end }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                log("no longer busy")
            }
        }
        observe()
        updater.checkPostUpdateStatus()
        checker.startPeriodicChecking(appState: state)
        log("restored updates: \(state.availableUpdates.map(\.version)), badge: \(state.hasUnseenUpdate)")
        Task {
            try? await Task.sleep(for: .seconds(1))
            log("available updates: \(state.availableUpdates.map(\.version))")
            guard info("DrillOnlyChecks") != "1", case .idle = updater.state else { return }
            guard let release = state.availableUpdates.first else { return log("nothing to install") }
            updater.downloadUpdate(release: release)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        log("quitting")
        updater.appWillTerminate()
        if info("DrillHangsOnQuit") == "1" { log("hanging"); Thread.sleep(forTimeInterval: 600) }
    }

    private func observe() {
        let current = withObservationTracking { updater.state } onChange: {
            Task { @MainActor in self.observe() }
        }
        switch current {
        case .downloading: break
        case .failed(let failure): log("FAILED \(failure): \(failure.message(currentVersion: AppUpdater.currentVersion))")
        case .readyToInstall: log("downloaded"); updater.installAndRestart()
        default: log("state: \(current)")
        }
    }
}

if let seconds = info("DrillSlowStart").flatMap(Double.init) {
    log("starting slowly")
    Thread.sleep(forTimeInterval: seconds)
}
let delegate = MainActor.assumeIsolated { Delegate() }
NSApplication.shared.delegate = delegate
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.run()
