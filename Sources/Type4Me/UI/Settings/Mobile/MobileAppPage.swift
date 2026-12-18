import AppKit
import SwiftUI

/// The sidebar's Mobile page: how to get Type4Me on iPhone, and the QR codes
/// that sync this Mac's setup over.
struct MobileAppPage: View, SettingsCardHelpers {
    static let appStoreURL = URL(string: "https://apps.apple.com/app/id6826932024")!
    /// The public beta. Mainland China and the EU have no App Store listing,
    /// so this is how people there install the app.
    static let testFlightURL = URL(string: "https://testflight.apple.com/join/57f5897s")!
    static let sourceURL = URL(string: "https://github.com/joewongjc/type4me/tree/main/iOS")!

    /// The links as codes: opened on the Mac they only lead to a page that
    /// says to open them on the iPhone.
    private static let appStoreQR = MobileSyncPanel.qrImage(for: appStoreURL.absoluteString)
    private static let testFlightQR = MobileSyncPanel.qrImage(for: testFlightURL.absoluteString)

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
                    "用 iPhone 相机扫码安装。中国大陆和欧盟地区的 App Store 暂未上架，请用 TestFlight：先在 iPhone 上装好 TestFlight，再扫 TestFlight 的码，按提示接受并安装，不需要邀请码。",
                    "Scan a code with your iPhone's Camera to install. The App Store in mainland China and the EU doesn't list the app yet; there, use TestFlight: get the TestFlight app on your iPhone, scan the TestFlight code, then accept and install. No invitation code is needed."
                ))
                .font(.system(size: 12))
                .foregroundStyle(TF.settingsText)
                .fixedSize(horizontal: false, vertical: true)

                HStack(alignment: .top, spacing: 20) {
                    installCode(
                        Self.testFlightQR,
                        title: "TestFlight",
                        caption: L("中国大陆、欧盟地区", "Mainland China and the EU"),
                        url: Self.testFlightURL
                    )
                    installCode(
                        Self.appStoreQR,
                        title: "App Store",
                        caption: L("其他国家和地区", "Everywhere else"),
                        url: Self.appStoreURL
                    )
                }

                Text(L(
                    "需要 iOS 26 或更新版本的 iPhone。代码开源在 GitHub，也可以用 Xcode 自己编译安装。",
                    "Requires an iPhone on iOS 26 or later. The code is open source on GitHub, so you can also build and install it yourself with Xcode."
                ))
                .font(.system(size: 11))
                .foregroundStyle(TF.settingsTextTertiary)
                .fixedSize(horizontal: false, vertical: true)

                secondaryButton(L("在 GitHub 查看", "View on GitHub"), icon: "chevron.left.forwardslash.chevron.right") {
                    NSWorkspace.shared.open(Self.sourceURL)
                }
            }
            .padding(.vertical, 12)
        }
    }

    /// One way to install: its code for the iPhone, and the link itself for
    /// copying or sending on.
    private func installCode(_ code: NSImage?, title: String, caption: String, url: URL) -> some View {
        VStack(spacing: 6) {
            if let code {
                Image(nsImage: code)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 104, height: 104)
                    .padding(6)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityLabel(L("\(title) 二维码", "\(title) QR code"))
            }
            Button(title) { NSWorkspace.shared.open(url) }
                .buttonStyle(.tf(.secondary, size: .small))
                .help(url.absoluteString)
            Text(caption)
                .font(.system(size: 11))
                .foregroundStyle(TF.settingsTextTertiary)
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
