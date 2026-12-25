import Foundation
import SQLite3

extension Notification.Name {
    /// Dictations have been waiting to be saved for longer than
    /// `HistorySavePolicy.warnAfter`. Posted once until everything is saved again.
    static let historyStoreSaveDelayed = Notification.Name("Type4Me.historyStoreSaveDelayed")
}

struct HistorySavePolicy: Sendable {
    /// How long one statement waits for another connection's lock: the daily
    /// backup, or the Dev app, which shares this database. The next dictation
    /// cannot start while this one is being saved, so it must stay short. A lock
    /// held for longer is left to the retries, which wait without blocking.
    var lockWait: Duration = .seconds(1)
    var firstRetry: Duration = .milliseconds(500)
    var longestRetry: Duration = .seconds(30)
    var warnAfter: Duration = .seconds(10)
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
        L("听写记录暂时存不进历史，正在重试，请先别退出 Type4Me",
          "History can't be saved right now. Retrying, please keep Type4Me open")
    }

    /// Returns true once the write is in the database. When it is not, it has
    /// been queued, unless it was rejected.
    @discardableResult
    func save(_ label: String, _ attempt: @escaping @Sendable (isolated HistoryStore) -> WriteResult) -> Bool {
        // Behind a waiting write, joining the queue keeps the order (a revision
        // needs its record) and spares the caller another wait for the lock.
        if unsavedWrites.isEmpty {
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

    private func startRetrying() {
        guard retryTask == nil else { return }
        let policy = savePolicy
        retryTask = Task { [weak self] in
            var delay = policy.firstRetry
            repeat {
                try? await Task.sleep(for: delay)
                delay = min(delay * 2, policy.longestRetry)
            } while await self?.retryUnsavedWrites() == true
        }
    }

    /// Returns true while something is still waiting.
    private func retryUnsavedWrites() -> Bool {
        while let write = unsavedWrites.first {
            if case .failed = write.attempt(self) {
                if !hasWarnedAboutUnsavedWrites, ContinuousClock.now - write.since >= savePolicy.warnAfter {
                    hasWarnedAboutUnsavedWrites = true
                    Task { @MainActor in
                        NotificationCenter.default.post(name: .historyStoreSaveDelayed, object: nil)
                    }
                }
                return true
            }
            unsavedWrites.removeFirst()
            DebugFileLogger.log("history: \(write.label) settled by retry (\(unsavedWrites.count) waiting)")
        }
        hasWarnedAboutUnsavedWrites = false
        retryTask = nil
        return false
    }

    // MARK: - Shared by all writes

    /// Never logs what was being written, only which write and SQLite's reason.
    func logWriteFailure(_ label: String) {
        let code = db.map { sqlite3_extended_errcode($0) } ?? SQLITE_CANTOPEN
        let reason = db.map { String(cString: sqlite3_errmsg($0)) } ?? "database not open"
        DebugFileLogger.log("history: \(label) failed: \(reason) (\(code))")
    }

    /// Runs `body` in a transaction that is always closed again. A commit that
    /// fails because another connection is reading leaves the transaction open,
    /// and everything saved after that would be lost on quit.
    @discardableResult
    func inTransaction(_ label: String, _ body: () -> Bool) -> Bool {
        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
            logWriteFailure(label)
            return false
        }
        if body(), sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK { return true }
        logWriteFailure(label)
        sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
        return false
    }
}
