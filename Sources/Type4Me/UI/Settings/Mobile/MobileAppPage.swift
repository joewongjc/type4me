import AppKit
import SwiftUI

/// The sidebar's Mobile page: how to get Type4Me on iPhone, and the QR codes
/// that sync this Mac's setup over.
struct MobileAppPage: View, SettingsCardHelpers {
    static let appStoreURL = URL(string: "https://apps.apple.com/app/id6826932024")!
    /// The public beta: new builds early, and the way in where the App Store
    /// listing isn't available (mainland China, the EU).
    static let testFlightURL = URL(string: "https://testflight.apple.com/join/57f5897s")!
    static let sourceURL = URL(string: "https://github.com/joewongjc/type4me/tree/main/iOS")!

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSectionHeader(
                label: L("手机版", "MOBILE"),
                title: L("手机版", "Mobile"),
                description: L(
                    "在 iPhone 上用 Type4Me 键盘语音输入。识别服务、模型、模式和词汇可以从这台 Mac 同步过去。",
                    "Dictate with the Type4Me keyboard on iPhone. Speech services, models, modes and vocabulary can sync over from this Mac."
                )
            )

            VStack(alignment: .leading, spacing: 24) {
                downloadCard
                syncCard
            }
        }
    }

    private var downloadCard: some View {
        settingsGroupCard(L("下载手机版", "Get the mobile app"), icon: "arrow.down.circle") {
            VStack(alignment: .leading, spacing: 12) {
                Text(L(
                    "手机版已上架 App Store（中国大陆和欧盟地区暂未上架）。所在地区的 App Store 里找不到，或者想提前试用新版本，可以加入 TestFlight 公开测试；代码也开源在 GitHub，可以用 Xcode 自己编译安装。",
                    "The mobile app is on the App Store (not yet in mainland China or the EU). If your App Store doesn't list it, or you want new builds early, join the public TestFlight beta. The code is also open source on GitHub, so you can build and install it yourself with Xcode."
                ))
                .font(.system(size: 12))
                .foregroundStyle(TF.settingsText)
                .fixedSize(horizontal: false, vertical: true)

                Text(L(
                    "需要 iOS 26 或更新版本的 iPhone。",
                    "Requires an iPhone on iOS 26 or later."
                ))
                .font(.system(size: 11))
                .foregroundStyle(TF.settingsTextTertiary)

                HStack(spacing: 8) {
                    secondaryButton(L("在 App Store 查看", "View on the App Store"), icon: "arrow.down.app") {
                        NSWorkspace.shared.open(Self.appStoreURL)
                    }
                    secondaryButton(L("加入 TestFlight", "Join TestFlight"), icon: "airplane") {
                        NSWorkspace.shared.open(Self.testFlightURL)
                    }
                    secondaryButton(L("在 GitHub 查看", "View on GitHub"), icon: "chevron.left.forwardslash.chevron.right") {
                        NSWorkspace.shared.open(Self.sourceURL)
                    }
                }
            }
            .padding(.vertical, 12)
        }
    }

    private var syncCard: some View {
        settingsGroupCard(L("同步配置到手机版", "Sync setup to the mobile app"), icon: "qrcode") {
            VStack(alignment: .leading, spacing: 14) {
                Text(L(
                    "选好要同步的内容，在手机版里打开「设置 › 扫码同步」对准这里。内容多时会拆成几张码自动轮播，手机扫齐所有码才算完成。",
                    "Pick what to sync, then open Settings › Scan to Sync in the mobile app and point it here. Larger selections are split into several codes that cycle automatically; the phone finishes once it has scanned them all."
                ))
                .font(.system(size: 12))
                .foregroundStyle(TF.settingsTextSecondary)
                .fixedSize(horizontal: false, vertical: true)

                MobileSyncPanel()
            }
            .padding(.vertical, 12)
        }
    }
}
