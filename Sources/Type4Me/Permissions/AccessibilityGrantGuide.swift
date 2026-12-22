import AppKit
import Observation
import SwiftUI

// MARK: - State

@MainActor
@Observable
final class AccessibilityGrantGuideState {
    var progress: AccessibilityGrantProgress {
        didSet {
            // Every way of removing the entry ends here.
            if oldValue.step == .removeOldEntry, progress.step == .addApp { onOldEntryRemoved?() }
        }
    }
    @ObservationIgnored var onOldEntryRemoved: (() -> Void)?
    let pane: AccessibilitySettingsPane
    var app: InstalledAppIdentity

    init(progress: AccessibilityGrantProgress, pane: AccessibilitySettingsPane, app: InstalledAppIdentity) {
        self.progress = progress
        self.pane = pane
        self.app = app
    }
}

/// How this copy of the app appears in System Settings, and which other
/// Type4Me editions sit next to it there.
struct InstalledAppIdentity: Equatable {
    let name: String
    let otherEditions: [String]
    /// Paths of differently signed copies with this bundle ID, such as a
    /// self-built app next to the release. macOS keeps one entry per bundle ID,
    /// so removing or replacing it takes access away from them. Looked up only
    /// when an entry is about to be removed.
    var conflictingCopies: [String] = []

    @MainActor
    static func current() -> InstalledAppIdentity {
        let others = [AppDataLocation.productionBundleID, AppDataLocation.devBundleID]
            .filter { $0 != Bundle.main.bundleIdentifier }
            .compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
            .map(displayName(of:))
        let name = displayName(of: Bundle.main.bundleURL)
        return InstalledAppIdentity(name: name, otherEditions: others.filter { $0 != name })
    }

    @MainActor
    static func findConflictingCopies() async -> [String] {
        guard let bundleID = Bundle.main.bundleIdentifier else { return [] }
        let copies = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleID)
        let own = Bundle.main.bundleURL
        return await Task.detached(priority: .userInitiated) {
            conflictingCopies(
                among: copies, own: own,
                ownRequirement: AccessibilityGrantRecord().currentRequirement,
                requirement: AccessibilityGrantRecord.designatedRequirement(ofAppAt:)
            )
        }.value
    }

    static func conflictingCopies(
        among copies: [URL], own: URL, ownRequirement: String?, requirement: (URL) -> String?
    ) -> [String] {
        guard let ownRequirement else { return [] }
        return copies
            .filter { $0.standardizedFileURL.path != own.standardizedFileURL.path }
            .filter { canReadSilently($0) }
            // Copies with the same signature are refused along with this one.
            .filter { requirement($0).map { $0 != ownRequirement } ?? false }
            .map { ($0.path as NSString).abbreviatingWithTildeInPath }
    }

    /// Whether macOS lets the app read there without asking the user. It guards
    /// Desktop, Documents, Downloads, iCloud Drive, other apps' data and external
    /// or network volumes. A guide for one permission must not raise another.
    static func canReadSilently(
        _ url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let guarded = ["/Volumes", "/Network", "/System/Volumes"]
            + ["Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures", ".Trash"]
            .map { home.appendingPathComponent($0).path }
        func isGuarded(_ path: String) -> Bool {
            guarded.contains { (path + "/").lowercased().hasPrefix(($0 + "/").lowercased()) }
        }
        // Following links reads the disk, so the path itself is checked first.
        return !isGuarded(url.standardizedFileURL.path) && !isGuarded(url.resolvingSymlinksInPath().path)
    }

    private static func displayName(of url: URL) -> String {
        // The localized name is read from the app itself.
        let name = url == Bundle.main.bundleURL || canReadSilently(url)
            ? FileManager.default.displayName(atPath: url.path) : url.lastPathComponent
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }
}

// MARK: - View

/// Checklist shown beside System Settings while the user grants access on
/// macOS 27.3 and later. It quotes the buttons exactly as System Settings
/// labels them and highlights the current step. One action per step; what is
/// easy to get wrong is a short tag, not another sentence.
struct AccessibilityGrantGuideView: View {
    let state: AccessibilityGrantGuideState
    let onReopenSettings: () -> Void
    let onStartRemoval: (AccessibilityGrantProgress.OldEntry) -> Void
    let onRemoved: () -> Void
    /// Clears the old entry for the user; false when that did not work.
    var onRemoveForMe: () async -> Bool = { false }
    let onClose: () -> Void

    @AppStorage(SettingsTheme.storageKey) private var settingsTheme = SettingsTheme.defaultValue.rawValue
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault
    @State private var removal = AccessibilityGrantRemoval()

    /// Transparent margin for the shadow. The controller subtracts it when it
    /// lines the card up with System Settings.
    static let shadowInset: CGFloat = 24
    static let cardWidth: CGFloat = 280

    private var pane: AccessibilitySettingsPane { state.pane }
    private var step: AccessibilityGrantProgress.Step { state.progress.step }
    private var appName: String { state.app.name }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if step == .removeOldEntry {
                Text(removalNotice)
                    .font(.system(size: 12))
                    .foregroundStyle(TF.settingsAccentAmber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(steps.enumerated()), id: \.element) { index, item in
                    stepRow(number: index + 1, step: item)
                }
            }
            SettingsDivider()
            footer
        }
        .padding(16)
        .frame(width: Self.cardWidth, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: TF.cornerLG, style: .continuous)
                .fill(TF.settingsWindowBackground)
                .shadow(color: .black.opacity(0.14), radius: 12, x: 0, y: 4)
                .overlay(
                    RoundedRectangle(cornerRadius: TF.cornerLG, style: .continuous)
                        .strokeBorder(TF.settingsBorder, lineWidth: 0.5)
                )
        )
        .padding(Self.shadowInset)
        .foregroundStyle(TF.settingsText)
        .preferredColorScheme(SettingsTheme.resolve(settingsTheme).colorScheme)
        .id(language)
        .onChange(of: step) { _, newStep in
            AccessibilityNotification.Announcement(title(of: newStep)).post()
        }
    }

    private var removalNotice: String {
        if let copy = state.app.conflictingCopies.first {
            return L("另一份 App 可能在用这条授权：\(copy)", "Another copy may be using this entry: \(copy)")
        }
        switch state.progress.oldEntry {
        case .choseApps:
            return L("选了「\(pane.chooseAppsButton)」，删掉重加", "“\(pane.chooseAppsButton)” isn't enough")
        case .maybeRefused:
            return L("还没生效，可能有条旧授权", "Still no access. There may be an old entry")
        case .refused, nil:
            return L("旧授权没生效，删掉重加", "The old entry isn't working")
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                .resizable()
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
            Text(L("给「\(appName)」授权", "Allow “\(appName)”"))
                .font(.system(size: 14, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            TFCloseButton(action: onClose)
        }
    }

    private var steps: [AccessibilityGrantProgress.Step] {
        let adding: [AccessibilityGrantProgress.Step] = [
            .addApp, .chooseOverride, .confirmWarnings, .authenticate,
        ]
        return state.progress.oldEntry == nil ? adding : [.removeOldEntry] + adding
    }

    private func stepRow(number: Int, step item: AccessibilityGrantProgress.Step) -> some View {
        let isCurrent = item == step
        let isDone = item < step
        return HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle().fill(isCurrent ? TF.settingsNavActive : TF.settingsControl)
                if isDone {
                    Image(systemName: "checkmark").font(.system(size: 9, weight: .bold))
                        .foregroundStyle(TF.settingsAccentGreen)
                } else {
                    Text("\(number)").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isCurrent ? TF.settingsOnStrong : TF.settingsTextSecondary)
                }
            }
            .frame(width: 20, height: 20)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title(of: item))
                    .font(.system(size: 12.5, weight: isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? TF.settingsText : TF.settingsTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if isCurrent {
                    if let pitfall = pitfall(of: item) {
                        Text(pitfall)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(TF.settingsAccentAmber)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(TF.settingsAccentAmber.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                    }
                    if item == .addApp, state.progress.mayHaveChosenApps {
                        Button(L("点了「\(pane.chooseAppsButton)」？先删掉", "Used “\(pane.chooseAppsButton)”?")) {
                            onStartRemoval(.choseApps)
                        }
                        .buttonStyle(.tf(.secondary, size: .small))
                        .padding(.top, 2)
                    }
                    if item == .removeOldEntry {
                        removalActions
                    }
                }
            }
            .padding(.top, 2)
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(isCurrent ? TF.settingsBg : .clear, in: RoundedRectangle(cornerRadius: TF.cornerMD))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(position(number, isCurrent: isCurrent, isDone: isDone))
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    @ViewBuilder
    private var removalActions: some View {
        if removal.isAsking {
            Text(AccessibilityGrantRemoval.warning(affectsAnotherCopy: !state.app.conflictingCopies.isEmpty))
                .font(.system(size: 11))
                .foregroundStyle(TF.settingsTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button(L("确认删掉", "Remove")) { Task { await removal.confirm(onRemoveForMe) } }
                    .buttonStyle(.tf(.destructive, size: .small))
                Button(L("取消", "Cancel"), action: removal.cancel)
                    .buttonStyle(.tf(.secondary, size: .small))
            }
            .disabled(removal.phase == .removing)
            .onDisappear(perform: removal.cancel)
        } else {
            HStack(spacing: 6) {
                Button(L("帮我删掉", "Remove it for me"), action: removal.ask)
                    .buttonStyle(.tf(.primary, size: .small))
                Button(L("已删掉", "Removed"), action: onRemoved)
                    .buttonStyle(.tf(.secondary, size: .small))
            }
            .padding(.top, 2)
        }
        if removal.phase == .failed {
            Text(L("没删成，请手动删", "Didn't work. Remove it by hand."))
                .font(.system(size: 11))
                .foregroundStyle(TF.settingsAccentRed)
        }
    }

    private func title(of item: AccessibilityGrantProgress.Step) -> String {
        switch item {
        case .removeOldEntry:
            L("选中旧的「\(appName)」，点「−」", "Remove the old “\(appName)” with −")
        case .addApp:
            L("点「+」，选「\(appName)」", "Click +, choose “\(appName)”")
        case .chooseOverride:
            L("点左下角「\(pane.overrideButton)」", "Click “\(pane.overrideButton)”, lower left")
        case .confirmWarnings:
            L("逐个点「\(pane.confirmButton)」，再点左下角按钮", "Click every “\(pane.confirmButton)”, then the lower-left button")
        case .authenticate:
            L("输入 Mac 密码", "Enter your Mac password")
        }
    }

    private func pitfall(of item: AccessibilityGrantProgress.Step) -> String? {
        switch item {
        case .removeOldEntry, .addApp:
            let others = state.app.otherEditions
            guard !others.isEmpty else { return nil }
            return L("不是 \(others.joined(separator: "、"))", "Not \(others.joined(separator: " or "))")
        case .chooseOverride:
            return L("不是「\(pane.chooseAppsButton)」", "Not “\(pane.chooseAppsButton)”")
        case .confirmWarnings, .authenticate:
            return nil
        }
    }

    private func position(_ number: Int, isCurrent: Bool, isDone: Bool) -> String {
        let position = L("第 \(number) 步，共 \(steps.count) 步", "Step \(number) of \(steps.count)")
        if isCurrent { return position + L("，当前", ", current") }
        return isDone ? position + L("，已完成", ", done") : position
    }

    private var footer: some View {
        HStack(spacing: 4) {
            Button(L("重新打开", "Reopen"), action: onReopenSettings)
                .buttonStyle(.tf(.ghost, size: .small))
            Spacer(minLength: 0)
            if step != .removeOldEntry {
                Button(L("已在列表里？", "Already listed?")) { onStartRemoval(.refused) }
                    .buttonStyle(.tf(.ghost, size: .small))
            }
        }
    }
}

// MARK: - Controller

@MainActor
final class AccessibilityGrantGuideController {

    /// "Recently Requested" drops an app some time after it asked.
    private static let requestInterval: TimeInterval = 60
    private static let settingsClosedTimeout: TimeInterval = 120
    /// The guide watches System Settings only while someone is likely using it.
    static let maximumDuration: TimeInterval = 600

    // Replaced in tests, which must not prompt or put windows on screen.
    var readAccess: () -> AccessibilityAccess = { PermissionManager.accessibilityAccess() }
    var requestAccess: () -> Void = { PermissionManager.promptAccessibilityPermission() }
    var readSettings: () -> SystemSettingsSnapshot = { SystemSettingsWindowLocator.snapshot() }
    var present: (NSPanel) -> Void = { $0.orderFrontRegardless() }
    var findConflictingCopies: () async -> [String] = { await InstalledAppIdentity.findConflictingCopies() }

    private var panel: PermissionDragPanel?
    private var hosting: NSHostingView<AccessibilityGrantGuideView>?
    private(set) var state: AccessibilityGrantGuideState?
    private var timer: Timer?
    var isRunning: Bool { timer != nil }
    private var lastRequestAt = Date.distantPast
    private var settingsLastSeenAt = Date()
    private var openedAt = Date()
    private var didLookForCopies = false
    private var onGranted: (() -> Void)?
    private var onDismissed: (() -> Void)?

    func show(
        hasStaleEntry: Bool,
        removeOldEntry: @escaping () async -> Bool = { false },
        onGranted: @escaping () -> Void,
        onDismissed: @escaping () -> Void,
        onOldEntryRemoved: @escaping () -> Void
    ) {
        dismiss()
        self.onGranted = onGranted
        self.onDismissed = onDismissed

        let oldEntry: AccessibilityGrantProgress.OldEntry? =
            readAccess() == .someApps ? .choseApps : hasStaleEntry ? .refused : nil
        let state = AccessibilityGrantGuideState(
            progress: AccessibilityGrantProgress(oldEntry: oldEntry),
            pane: .current,
            app: .current()
        )
        state.onOldEntryRemoved = { [weak self] in
            // Removing the entry may also take the app off "Recently Requested".
            self?.lastRequestAt = .distantPast
            onOldEntryRemoved()
        }
        self.state = state
        openedAt = Date()
        settingsLastSeenAt = openedAt

        let hosting = NSHostingView(rootView: AccessibilityGrantGuideView(
            state: state,
            onReopenSettings: { PermissionManager.openAccessibilitySettings() },
            onStartRemoval: { state.progress = AccessibilityGrantProgress(oldEntry: $0) },
            onRemoved: { state.progress.finishRemoval() },
            onRemoveForMe: {
                guard await removeOldEntry() else { return false }
                state.progress.finishRemoval()
                return true
            },
            onClose: { [weak self] in self?.dismiss() }
        ))
        let panel = PermissionDragPanel(contentRect: NSRect(origin: .zero, size: hosting.fittingSize))
        panel.contentView = hosting
        self.hosting = hosting
        self.panel = panel

        requestListingIfNeeded()
        tick()
        // Access may have arrived already; then the guide is over before it began.
        guard self.state != nil else { return }
        present(panel)

        // `.common` keeps the panel attached while System Settings is dragged.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func dismiss() {
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
        panel = nil
        hosting = nil
        state = nil
        onGranted = nil
        lastRequestAt = .distantPast
        didLookForCopies = false
        let onDismissed = onDismissed
        self.onDismissed = nil
        onDismissed?()
    }

    func tick(now: Date = Date()) {
        guard let state else { return }
        let access = readAccess()
        if access == .allApps {
            let onGranted = onGranted
            dismiss()
            onGranted?()
            return
        }

        guard now.timeIntervalSince(openedAt) <= Self.maximumDuration else {
            dismiss()
            return
        }

        let snapshot = readSettings()
        var progress = state.progress
        progress.update(with: snapshot, access: access, now: now)
        // Someone who removed the entry by hand may go straight to "+", so the
        // app has to be listed there before they say that it is gone.
        let mayHaveRemovedEntry = progress.closedRemovalPrompts != state.progress.closedRemovalPrompts
        if progress != state.progress { state.progress = progress }
        if mayHaveRemovedEntry { lastRequestAt = .distantPast }
        if mayHaveRemovedEntry || progress.step == .addApp { requestListingIfNeeded() }
        if progress.step == .removeOldEntry { lookForCopies(state) }

        if snapshot.mainFrame != nil {
            settingsLastSeenAt = now
        } else if now.timeIntervalSince(settingsLastSeenAt) > Self.settingsClosedTimeout {
            dismiss()
            return
        }
        layOut(beside: snapshot.mainFrame)
    }

    /// Asking puts the app under "Recently Requested". On these macOS versions
    /// it shows no alert.
    private func requestListingIfNeeded() {
        guard Date().timeIntervalSince(lastRequestAt) > Self.requestInterval else { return }
        lastRequestAt = Date()
        requestAccess()
    }

    private func lookForCopies(_ state: AccessibilityGrantGuideState) {
        guard !didLookForCopies else { return }
        didLookForCopies = true
        Task { state.app.conflictingCopies = await findConflictingCopies() }
    }

    private func layOut(beside settings: CGRect?) {
        guard let panel, let hosting else { return }
        let size = hosting.fittingSize
        let screen = settings.flatMap { Self.index(ofScreenShowing: $0, in: NSScreen.screens.map(\.frame)) }
            .map { NSScreen.screens[$0] } ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        let frame = Self.panelFrame(size: size, beside: settings, in: visible)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    /// The screen that shows most of the window.
    static func index(ofScreenShowing window: CGRect, in screens: [CGRect]) -> Int? {
        let areas = screens.map { screen -> CGFloat in
            let shared = screen.intersection(window)
            return shared.isNull ? 0 : shared.width * shared.height
        }
        guard let largest = areas.max(), largest > 0 else { return nil }
        return areas.firstIndex(of: largest)
    }

    /// Beside System Settings, never below it: "+" sits at the bottom edge and
    /// its menu opens downwards.
    static func panelFrame(size: CGSize, beside settings: CGRect?, in visible: CGRect) -> CGRect {
        let inset = AccessibilityGrantGuideView.shadowInset
        let card = CGSize(width: size.width - inset * 2, height: size.height - inset * 2)
        let gap: CGFloat = 12
        var origin = CGPoint(x: visible.maxX - card.width - gap, y: visible.maxY - card.height - gap)
        if let settings {
            if settings.maxX + gap + card.width <= visible.maxX {
                origin.x = settings.maxX + gap
            } else if settings.minX - gap - card.width >= visible.minX {
                origin.x = settings.minX - gap - card.width
            }
            // Otherwise overlap the right edge, which holds no control the steps need.
            origin.y = min(settings.maxY, visible.maxY) - card.height
        }
        origin.y = max(visible.minY, origin.y)
        return CGRect(
            x: (origin.x - inset).rounded(), y: (origin.y - inset).rounded(),
            width: size.width, height: size.height
        )
    }
}
