# Type4Me 手机版

iPhone 上的 Type4Me 是一个语音键盘：在输入框切到 Type4Me 键盘，按住说话，松手出字。可以用模式拨盘切换模式、左滑取消或右滑锁定录音，并使用智能感知、选中纠正、热词和片段替换。

安装（需要 iOS 26）：

- **中国大陆、欧盟地区**：当地 App Store 暂未上架，用 TestFlight 安装。先在 iPhone 上装好 [TestFlight](https://apps.apple.com/cn/app/testflight/id899247664)，再用 Safari 打开 [https://testflight.apple.com/join/57f5897s](https://testflight.apple.com/join/57f5897s)，按提示接受并安装。链接是公开的，不需要邀请码；在微信里点开的话，先选「在 Safari 中打开」。
- **其他国家和地区**：在 App Store 下载 [https://apps.apple.com/app/id6826932024](https://apps.apple.com/app/id6826932024)。想提前试用新版本，也可以走上面的 TestFlight 链接。

想自己编译的话，按下面的步骤用 Xcode 装到 iPhone 上。

<table>
  <tr>
    <td width="25%"><img src="../docs/screenshots/ios-1.1-keyboard.png" alt="键盘：按住说话，松手出字" /></td>
    <td width="25%"><img src="../docs/screenshots/ios-home.png" alt="首页：用量与我的模式" /></td>
    <td width="25%"><img src="../docs/screenshots/ios-settings.png" alt="设置：识别、模型与词汇" /></td>
    <td width="25%"><img src="../docs/screenshots/ios-scan-sync.jpg" alt="扫码同步 Mac 上的配置" /></td>
  </tr>
  <tr>
    <td align="center"><sub>键盘：按住说话，松手出字</sub></td>
    <td align="center"><sub>首页：用量与我的模式</sub></td>
    <td align="center"><sub>设置：识别、模型与词汇</sub></td>
    <td align="center"><sub>扫码同步 Mac 上的配置</sub></td>
  </tr>
</table>

## 需要准备

- iPhone，iOS 26 或更新版本。
- Mac，装好 Xcode 26 或更新版本，以及 [Homebrew](https://brew.sh)。要在 iPhone Duo 上全屏显示、按折痕分栏，需要用 Xcode 27.1 或更新版本编译。
- Apple 账号。免费的 Apple ID 就能装，但这样装的 App 7 天后会失效，需要重新运行一次；付费开发者账号没有这个限制。
- 一个云端语音识别服务的 API Key（比如火山引擎、Soniox），要润色、翻译还需要一个文本模型的 API Key。已经在用 Mac 版的话，可以直接从 Mac 同步。

## 安装

1. 下载代码，安装 XcodeGen：

   ```bash
   git clone https://github.com/joewongjc/type4me.git
   cd type4me/iOS
   brew install xcodegen
   ```

2. 在 `iOS/` 目录新建 `Signing.local.xcconfig`，填上你自己的签名信息：

   ```
   DEVELOPMENT_TEAM = ABCDE12345
   T4M_BUNDLE_ID_PREFIX = com.yourname.type4me
   ```

   - `DEVELOPMENT_TEAM`：先在 Xcode › Settings › Accounts 登录 Apple 账号，选中账号下面的团队就能看到 Team ID。
   - `T4M_BUNDLE_ID_PREFIX`：起一个只属于你的前缀，比如 `com.你的名字.type4me`。默认的 `com.type4me` 已经被注册，不能用。
   - 想和 App Store 或 TestFlight 版同时装在一台手机上，再加两行，给自己编译的这份换个名字和链接前缀：

     ```
     T4M_DISPLAY_NAME = Type4Me Dev
     T4M_URL_SCHEME = type4me-dev
     ```

     这样桌面和键盘列表里能分清两个，键盘跳回 App 也不会跳错。Mac 上的二维码固定是 `type4me://`，用 iPhone 相机扫会打开 App Store 或 TestFlight 装的那份；给这份导入配置时，在它自己的「设置 › 扫码同步」里扫。

3. 生成工程并用 Xcode 打开：

   ```bash
   xcodegen generate
   open Type4MeiOS.xcodeproj
   ```

4. 用数据线连上 iPhone。在 Xcode 顶部选 `Type4MeiOS` 和你的 iPhone，点运行（⌘R）。第一次运行时 Xcode 会自动注册 App ID 和 App Group，等它完成。
5. 第一次装到手机上时：
   - iPhone 提示需要开发者模式：打开「设置 › 隐私与安全性 › 开发者模式」，按提示重启。
   - 用免费 Apple ID 时，打开「设置 › 通用 › VPN 与设备管理」，信任你的开发者证书。
6. 打开 Type4Me，按引导添加键盘：「设置 › 通用 › 键盘 › 键盘 › 添加新键盘 › Type4Me」，再打开「允许完全访问」。键盘要靠完全访问和 App 通信。听写内容只发给你自己配置的识别服务和模型，不经过其他服务器。

## 配置

两种方式选一种：

- **从 Mac 同步**：在 Mac 版 Type4Me 的侧边栏打开「手机版」，勾选要同步的识别服务、模型、模式和词汇。在手机版里点「设置 › 扫码同步」对准二维码。内容多时 Mac 会轮播几张码，保持对准直到扫齐。
- **在手机上填**：在「设置 › 识别服务」和「设置 › 处理模型」里直接填写 API Key，每项都能测试连接。

密钥只保存在这台 iPhone 的钥匙串里。二维码里的 API Key 没有加密，不要截图分享。

## 使用

1. 打开 Type4Me App 开启语音会话，然后回到要打字的 App。
2. 切到 Type4Me 键盘，用模式拨盘选择模式，按住麦克风说话、松手出字；录音时左滑取消、右滑锁定，也可以轻点麦克风开始锁定录音。
3. App 被系统清掉或者手动划掉后，键盘上的麦克风会变成空心，点一下跳回 App 重新开启。

麦克风只在录音时打开，结束或取消录音后关闭。iOS 不允许键盘直接录音，所以默认由 App 录音、识别和调用模型，App 要留在后台待命。

不想跳回 App 开启语音会话，也不想让 App 在后台待命，可以打开「设置 › 实验功能 › 键盘内录音」：录音、识别和润色都在键盘里完成，不用跳转，App 被划掉也能用。顺带的好处是，其他 App 正在画中画播放、后台开不了麦克风时，也可以用它听写。

- 先在 App 里配好识别服务，同意向它发送语音，并允许麦克风和键盘的完全访问。
- 录音时会暂停其他 App 的播放，结束后可能要手动继续。
- 整段上传的识别服务一次最长录 5 分钟；实时识别的服务没有这个限制。
- 识别失败时，如果语音会话开着就交给 App 重试，否则插入已识别的部分并提示。
- 听写历史和在键盘上加的热词，下次打开 App 时出现。

这个开关默认关闭，以后的 iOS 版本可能让它失效。

选中输入框里的错词后，可以按住键盘上的纠正按钮，说出正确内容；需要时可补充读音或解释。配置文本模型后，纠正可以参考允许读取的输入框上下文；未配置模型时使用识别原文替换选中文字。敏感输入框不读取上下文，也可在设置中关闭上下文读取。

## 问题反馈

在 [GitHub Issues](https://github.com/joewongjc/type4me/issues) 里反馈，标题注明「手机版」。「设置 › 诊断记录」可以一键复制最近的运行记录，贴在 Issue 里方便排查。

## 给开发者

### 目录

| 路径 | 内容 |
|---|---|
| `project.yml` | XcodeGen 工程描述，改完运行 `xcodegen generate` |
| `Signing.xcconfig` | 默认签名、显示名和 URL scheme；自己的值写在 `Signing.local.xcconfig`（Git 忽略） |
| `App/` | 主 App：语音会话、热词和片段替换、引导、扫码导入、首页、历史、设置 |
| `Speech/` | 从录音到文字，主 App 和键盘都编译：云端识别（`PhoneASR.swift` 列出支持的服务商）、文本模型调用（OpenAI 兼容和 Claude）、模式处理、选中纠正 |
| `Keyboard/` | 键盘扩展：模式切换、按住说话、出字到光标、撤销，以及实验的键盘内听写 |
| `Shared/` | 两边共用：App Group 路径、键盘与 App 之间的指令和状态格式 |
| `SharedActivity/` | “开启语音会话” App Intent，控制中心按钮和操作按钮共用 |
| `Widgets/` | 控制中心按钮 |
| `../Sources/Type4MeTransferCore/` | Mac 和 iPhone 共用的同步格式（`T4M2.` 开头）和片段替换的匹配规则 |
| `../Sources/Type4Me/ASR`、`../Sources/Type4Me/Protocol` | 所有云端识别服务的客户端、协议和配置，直接复用 Mac 版源码（本地引擎和弃用的百度除外） |
| `../Sources/Type4Me/LLM/LLMProvider.swift` | 文本模型服务商的地址、模型列表和思考开关，直接复用 Mac 版 |

### 后台录音的做法

打开 App 时（必须在前台）激活 `playAndRecord` 音频会话并持续输出静音，再挂一个看不见的画中画会话，让进程留在后台，并且可以从后台打开麦克风。之后每次按住说话，App 只在后台打开麦克风输入，说完马上关掉。

- 后台开麦被系统拒绝时，App 记下错误码、音频路由和会话状态，键盘提示“原因见诊断记录”。
- 诊断记录同时写到 App 的 `Library/Caches/diagnostics.log`，连线后可以读出来：`xcrun devicectl device copy from --device <UDID> --domain-type appDataContainer --domain-identifier <bundle ID 前缀>.ios --source Library/Caches/diagnostics.log --destination .`

实验开关「键盘内录音」不经过主 App，做法和风险见[设计文档 2.1](../docs/features/mobile-app/design.md#21-实验键盘内录音)。

### 真机验证清单

结果都会记在「设置 › 诊断记录」，可以一键复制。

1. 引导：添加键盘、允许完全访问后，在引导页的输入框切到 Type4Me，能显示“已检测到 Type4Me 键盘”。
2. 导入：用 App 里的「扫码同步」扫 Mac「手机版」页面的二维码，多张码轮播时能一次扫齐；iPhone 相机扫单张码能直接打开导入页。
3. 后台开麦：打开 App，回到备忘录，按住说话，诊断里出现“后台开启麦克风成功”。
4. 只有按住说话时状态栏才有麦克风提示，松开、出字后消失，诊断里有“麦克风已关闭”。
5. 放音乐、来电、录微信语音之后，会话能不能恢复。
6. 锁屏 10 分钟、30 分钟后，键盘是否还是实心麦克风。
7. 处理过程中切换到别的输入框，文字应该进剪贴板，不插进新输入框。
8. 控制中心添加“Type4Me 语音会话”按钮，点一下打开 App 并开启会话；操作按钮也可以选它。
9. 设置里的“测试识别服务”“测试处理模型”都显示 ✓ 和耗时。
10. 词汇：在「设置 › 词汇」加一条片段替换，说出触发词，出字里已经替换；从 Mac 同步词汇后，热词和片段数量对得上。
11. 键盘内录音：打开实验开关，在后台卡片里划掉 Type4Me，再到其他 App 按住说话，不跳转就能出字；智能感知、翻译等模式也试一次。
12. 键盘内录音的诊断：重新打开 App，历史里有刚才那几条，诊断里有“键盘内录音已开麦”“在键盘内识别”和内存读数，没有“读不到键盘的服务配置”。
13. 键盘内识别失败：打开飞行模式说一句，键盘要提示错误，不能没有反应。
14. 关掉键盘内录音后，流程和第 3 条一样。
