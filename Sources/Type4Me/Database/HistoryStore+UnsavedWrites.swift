import Foundation
import SQLite3

extension Notification.Name {
    /// Something has been waiting to be saved for longer than
    /// `HistorySavePolicy.warnAfter`. Posted once until everything is saved again.
    static let historyStoreSaveDelayed = Notification.Name("Type4Me.historyStoreSaveDelayed")
    /// Nothing is waiting any more after that warning. Posted once.
    static let historyStoreSaveRecovered = Notification.Name("Type4Me.historyStoreSaveRecovered")
}

/// How long to wait when another connection has the database locked: the daily
/// backup, or the Dev app, which shares this file. A transaction waits for its
/// limit once, however many statements it has.
struct HistorySavePolicy: Sendable {
    /// For what a dictation leaves behind. The next one cannot start before that.
    var lockWait: Duration = .seconds(1)
    /// For everything that holds up something else (launch runs on the main
    /// thread) or can be done later. Longer than the usual backup.
    var shortWait: Duration = .milliseconds(250)
    /// For one read. Enough for another connection's commit, and so short that
    /// a page full of them does not hold up saving a dictation.
    var readWait: Duration = .milliseconds(20)
    var firstRetry: Duration = .milliseconds(500)
    var longestRetry: Duration = .seconds(5)
    var warnAfter: Duration = .seconds(10)
    /// An update does not restart the app while something has been waiting for
    /// less than this. After that the lock is not expected to go away by itself.
    var holdsUpdateFor: Duration = .seconds(120)
}

/// Writes that could not be saved are kept in memory and tried again until they
/// are, in the order they were made, instead of being dropped.
extension HistoryStore {

    enum WriteResult {
        case saved
        /// The database could not take it now. Worth trying again.
        case failed
        /// It can never be saved, e.g. a revision of a deleted record.
        case rejected
    }

    struct UnsavedWrite: Sendable {
        let label: String
        let since: ContinuousClock.Instant
        let attempt: @Sendable (isolated HistoryStore) -> WriteResult
    }

    static var saveDelayedMessage: String {
        L("历史还没存上，先别退出。开着两个 Type4Me？", "History not saved. Don't quit. 2 copies open?")
    }

    static var saveRecoveredMessage: String {
        L("历史已补存，可以退出了", "History saved. You can quit now")
    }

    /// Returns true once the write is in the database. When it is not, it has
    /// been queued, unless it was rejected.
    @discardableResult
    func save(_ label: String, _ attempt: @escaping @Sendable (isolated HistoryStore) -> WriteResult) -> Bool {
        // Behind a waiting write, joining the queue keeps the order (a revision
        // needs its record) and spares the caller another wait for the lock.
        if unsavedWrites.isEmpty, isPrepared {
            switch attempt(self) {
            case .saved: return true
            case .rejected: return false
            case .failed: break
            }
        }
        unsavedWrites.append(UnsavedWrite(label: label, since: .now, attempt: attempt))
        DebugFileLogger.log("history: \(label) not saved yet, will retry (\(unsavedWrites.count) waiting)")
        startRetrying()
        return false
    }

    /// Also finishes the setup of a database that was locked at launch.
    func startRetrying() {
        guard retryTask == nil else { return }
        let policy = savePolicy
        retryTask = Task { [weak self] in
            var delay = policy.firstRetry
            repeat {
                try? await Task.sleep(for: delay)
                delay = min(delay * 2, policy.longestRetry)
            } while await self?.retryAgain() == true
        }
    }

    private func retryAgain() -> Bool {
        if retryUnsavedWrites() { return true }
        retryTask = nil
        return false
    }

    /// Returns true while something is still waiting.
    @discardableResult
    private func retryUnsavedWrites() -> Bool {
        isRetrying = true
        defer { isRetrying = false }
        guard prepareIfNeeded() else {
            warnIfOverdue()
            return true
        }
        while let write = unsavedWrites.first {
            let result = write.attempt(self)
            if result == .failed {
                warnIfOverdue()
                return true
            }
            unsavedWrites.removeFirst()
            if result == .saved { hasSavedAfterWaiting = true }
            DebugFileLogger.log("history: waiting \(write.label) \(result) (\(unsavedWrites.count) left)")
        }
        if hasWarnedAboutUnsavedWrites {
            hasWarnedAboutUnsavedWrites = false
            if hasSavedAfterWaiting { post(.historyStoreSaveRecovered) }
        }
        hasSavedAfterWaiting = false
        return false
    }

    private func warnIfOverdue() {
        guard !hasWarnedAboutUnsavedWrites, let oldest = unsavedWrites.first,
              ContinuousClock.now - oldest.since >= savePolicy.warnAfter
        else { return }
        hasWarnedAboutUnsavedWrites = true
        post(.historyStoreSaveDelayed)
    }

    private func post(_ name: Notification.Name) {
        Task { @MainActor in NotificationCenter.default.post(name: name, object: nil) }
    }

    // MARK: - Quitting

    /// True while an update should wait for unsaved writes before it restarts
    /// the app. See `HistorySavePolicy.holdsUpdateFor`.
    nonisolated var holdsUpdate: Bool {
        guard let since = oldestUnsavedWrite.withLock({ $0 }) else { return false }
        return ContinuousClock.now - since < savePolicy.holdsUpdateFor
    }

    /// Tries once more to save what is waiting, for when the lock is gone but the
    /// next retry has not come yet. Blocks the caller for `limit` at most: long
    /// enough for a save that is waiting for the lock right now, and one retry.
    nonisolated func saveBeforeQuitting(limit: Duration = .milliseconds(1500)) {
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await self.retryUnsavedWrites()
            done.signal()
        }
        if done.wait(timeout: .now() + .milliseconds(Int(limit / .milliseconds(1)))) == .timedOut {
            DebugFileLogger.log("history: quitting without waiting any longer for unsaved writes")
        }
    }

    // MARK: - Shared by all writes

    /// Runs `body` in a transaction that is always closed again. A commit that
    /// fails because another connection is reading leaves the transaction open,
    /// and everything saved after that would be lost on quit.
    @discardableResult
    func inTransaction(_ label: String, wait: Duration? = nil, _ body: () -> Bool) -> WriteResult {
        defer { Self.setLockWait(savePolicy.readWait, db) }
        guard let failure = Self.runTransaction(db, wait: wait ?? savePolicy.shortWait, body) else { return .saved }
        let result: WriteResult = Self.isWorthRetrying(failure.code) ? .failed : .rejected
        // The log would grow by a line per retry for as long as the lock lasts.
        // Never logs what was being written, only which write and SQLite's reason.
        if !isRetrying || result == .rejected {
            DebugFileLogger.log("history: \(label) \(result): \(failure.reason) (\(failure.code))")
        }
        return result
    }

    /// Waits `shortWait` for a lock instead of `readWait` while `body` runs.
    func waitingForLock<T>(_ body: () throws -> T) rethrows -> T {
        Self.setLockWait(savePolicy.shortWait, db)
        defer { Self.setLockWait(savePolicy.readWait, db) }
        return try body()
    }

    /// What a dictation leaves behind waits longer, except in a retry: nobody
    /// waits for that one, and it should not hold up the next dictation.
    var saveWait: Duration { isRetrying ? savePolicy.shortWait : savePolicy.lockWait }

    static func setLockWait(_ wait: Duration, _ db: OpaquePointer?) {
        sqlite3_busy_timeout(db, Int32(max(0, wait / .milliseconds(1))))
    }

    /// Returns nil once committed, otherwise why it was not. `wait` is for the
    /// whole transaction and stays set on the connection.
    static func runTransaction(
        _ db: OpaquePointer?, wait: Duration, _ body: () -> Bool
    ) -> (code: Int32, reason: String)? {
        guard let db else { return (SQLITE_CANTOPEN, "database not open") }
        func failure() -> (code: Int32, reason: String) {
            (sqlite3_extended_errcode(db), String(cString: sqlite3_errmsg(db)))
        }
        let deadline = ContinuousClock.now + wait
        setLockWait(wait, db)
        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return failure() }
        if body() {
            setLockWait(deadline - .now, db)
            if sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK { return nil }
        }
        let reason = failure()
        sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
        return reason
    }

    /// True when the database is the problem, so that any other write would fail
    /// too. Everything else is about this one write (a value the table does not
    /// accept, or one too large) and would hold up all later ones for good.
    static func isWorthRetrying(_ code: Int32) -> Bool {
        switch code & 0xFF {
        case SQLITE_BUSY, SQLITE_LOCKED, SQLITE_PROTOCOL, SQLITE_INTERRUPT,
             SQLITE_FULL, SQLITE_IOERR, SQLITE_CANTOPEN, SQLITE_NOMEM,
             SQLITE_READONLY, SQLITE_PERM, SQLITE_AUTH, SQLITE_CORRUPT, SQLITE_NOTADB:
            true
        default:
            false
        }
    }
}
