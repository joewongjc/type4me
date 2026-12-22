import Foundation
import Security

/// Which app may replace this one.
///
/// `updates.json` only says where an update is; anyone who can edit it can also
/// edit the checksum next to the URL. What makes an update ours is its code
/// signature, so that is compared with values compiled into the running app.
struct UpdatePolicy: Sendable {
    let bundleID: String
    let teamID: String
    /// Every published build is notarized (`build-dmg.sh` refuses otherwise), so
    /// one that is not was never meant to reach users.
    var requiresNotarization = true
    /// Where to install when the app runs from a disk image or a translocated path.
    let fallbackInstallPath: String

    static let official = UpdatePolicy(
        bundleID: AppDataLocation.productionBundleID,
        teamID: "T98LK79X2K",
        fallbackInstallPath: "/Applications/Type4Me.app"
    )

    /// Signed by this team's Developer ID Application certificate, with our identifier.
    var requirement: String {
        "anchor apple generic"
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and certificate leaf[subject.OU] = \"\(teamID)\""
            + " and identifier \"\(bundleID)\""
    }

    /// Only an app that meets the requirement itself may update itself. Dev and
    /// self-built apps have another identity: replacing them would drop their
    /// permissions, so they get a link to the download page instead.
    func runningAppQualifies() -> Bool {
        var code: SecCode?
        var parsed: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &parsed) == errSecSuccess
        else { return false }
        return SecCodeCheckValidity(code, [], parsed) == errSecSuccess
    }
}

/// Why an update did not happen. The message is built when it is shown, so it
/// follows the selected language.
enum UpdateFailure: Equatable {
    case checksumMissing
    case checksumMismatch
    case downloadInterrupted
    case download(NSError)
    case fileMissing
    case cannotSave(String)
    case noPermission
    case install(InstallReason)

    /// Raw values are written by `UpdateInstallScript`.
    enum InstallReason: String, CaseIterable {
        case mountFailed = "mount_failed"
        case appMissing = "app_missing"
        case copyFailed = "copy_failed"
        case signatureInvalid = "signature_invalid"
        case wrongSigner = "wrong_signer"
        case notNotarized = "not_notarized"
        case wrongBundleID = "wrong_bundle_id"
        case wrongVersion = "wrong_version"
        case notNewer = "not_newer"
        case appDidNotQuit = "app_did_not_quit"
        case replaceFailed = "replace_failed"
        case launchFailed = "launch_failed"
        case restoreFailed = "restore_failed"
        case unexpected
    }

    func message(currentVersion: String) -> String {
        switch self {
        case .checksumMissing:
            return L("更新信息不完整，没有下载。请稍后重试，或从 GitHub 手动下载。",
                     "The update information is incomplete, so nothing was downloaded. Try again later, or download it from GitHub.")
        case .checksumMismatch:
            return L("下载的文件不完整，请重试。", "The downloaded file is damaged. Please try again.")
        case .downloadInterrupted:
            return L("下载中断，可以继续", "Download interrupted, can resume")
        case .download(let error):
            return AppUpdater.downloadFailureMessage(for: error, fallback: error.localizedDescription)
        case .fileMissing:
            return L("下载的文件不见了，请重试。", "The downloaded file is missing. Please try again.")
        case .cannotSave(let detail):
            return L("无法保存下载文件: \(detail)", "Failed to save download: \(detail)")
        case .noPermission:
            return L("没有权限替换应用，请从 GitHub 手动下载安装。",
                     "Type4Me has no permission to replace the app. Please download and install it from GitHub.")
        case .install(.restoreFailed):
            return L("没有更新成功，旧版也没能放回原位。请从 GitHub 下载安装包重新安装，你的数据不受影响。",
                     "The update failed and the previous version could not be put back. Please reinstall from GitHub; your data is not affected.")
        case .install(let reason):
            return L("没有更新成功，现在仍是 \(currentVersion)。", "The update failed. You are still on \(currentVersion). ")
                + Self.explanation(for: reason)
        }
    }

    private static func explanation(for reason: InstallReason) -> String {
        switch reason {
        case .signatureInvalid, .wrongSigner, .notNotarized, .wrongBundleID:
            return L("下载的安装包没有通过安全检查，不能确认来自 Type4Me，已停止安装。请稍后重试；如果反复出现，请反馈给我们。",
                     "The download did not pass the security check and may not come from Type4Me, so it was not installed. Try again later, and tell us if it keeps happening.")
        case .wrongVersion, .notNewer:
            return L("下载的安装包版本不对，已停止安装。请稍后重试，或从 GitHub 手动下载。",
                     "The download contains the wrong version, so it was not installed. Try again later, or download it from GitHub.")
        case .mountFailed, .appMissing:
            return L("安装包打不开。请重试，或从 GitHub 手动下载。",
                     "The disk image could not be opened. Try again, or download it from GitHub.")
        case .copyFailed:
            return L("新版本复制失败，可能是磁盘空间不足。请清理后重试，或从 GitHub 手动下载。",
                     "The new version could not be copied, possibly because the disk is full. Free some space and try again, or download it from GitHub.")
        case .appDidNotQuit:
            return L("Type4Me 没能退出。请重试，或从 GitHub 手动下载。",
                     "Type4Me could not quit. Try again, or download it from GitHub.")
        case .launchFailed:
            return L("新版本打不开，已换回原来的版本。请重试，或从 GitHub 手动下载。",
                     "The new version did not open, so the previous one was put back. Try again, or download it from GitHub.")
        case .replaceFailed, .restoreFailed, .unexpected:
            return L("安装时出错。请重试，或从 GitHub 手动下载。",
                     "Something went wrong during installation. Try again, or download it from GitHub.")
        }
    }
}
