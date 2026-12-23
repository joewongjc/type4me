# 手机版：iPhone 语音键盘与 Mac 配置同步

> 文档类型：产品与开发设计
> 状态：已实现，测试中（自行安装）
> 设计日期：2026-10-25
> 最后校验：2026-10-25
> 实现基线：`9334f5d1`（PR #372）

## 1. 产品

iPhone 上的 Type4Me 是一个语音键盘：在任何输入框切到 Type4Me 键盘，按住说话，松手出字。识别服务、文本模型、模式、热词和片段替换都和 Mac 版对应。

- **分发**：暂未上架 App Store。代码在仓库 `iOS/` 目录，用户用 Xcode 自行安装，步骤见 [iOS/README.md](../../../iOS/README.md)。
- **入口**：Mac 版侧边栏「设置」上方的「手机版」页面。上半部分说明如何安装，下半部分是扫码同步。
- **同步**：没有服务器。Mac 把配置编码成二维码（内容多时拆成几张轮播），手机扫码后在导入页挑选要保存的内容。
- **不同步的内容**：本地识别引擎和本机模型网关（只在 Mac 上运行）、智能感知 / Mac 操作 / 随便问 / Prompt 优化（需要 Mac 的上下文或工具）、应用专属片段（手机键盘无法知道正在给哪个 App 输入）。

## 2. 架构

```
┌──────────── iPhone ────────────┐            ┌──────── Mac ────────┐
│ Keyboard 扩展                   │            │ 手机版页面           │
│  模式切换 · 按住说话 · 出字       │            │  MobileSyncPanel    │
│        │ App Group 文件 + Darwin │            │  MobileConfigExporter│
│        ▼ 通知                    │   二维码    │        │            │
│ 主 App（后台待命）               │ ◀───────── │  Type4MeTransferCore │
│  VoiceSession：录音→识别→模式    │            └─────────────────────┘
│  ConfigStore（钥匙串）            │
│  ModeStore · VocabularyStore     │
└─────────────────────────────────┘
```

- **键盘默认不录音**：iOS 不允许键盘扩展的进程打开麦克风。键盘通过 App Group 里的指令文件和 Darwin 通知（`Shared/DictationIPC.swift`）让主 App 录音、识别、调用模型，再把结果写回给键盘插入。
- **后台开麦**：主 App 在前台开启会话时激活 `playAndRecord` 音频会话并输出静音，同时保持一个不可见的画中画会话（`PiPKeeper`），之后只在按住说话时打开麦克风，松开就关。
- **键盘内录音（实验，默认关）**：打开后听写全程在键盘里完成，不经过主 App，见 2.1。
- **复用 Mac 源码**：`iOS/project.yml` 直接编译 `Sources/Type4Me/ASR`、`Sources/Type4Me/Protocol`、`LLMProvider.swift`、翻译提示词与校验等文件，识别协议和服务商表只维护一份。
- **共用模块** `Type4MeTransferCore`：同步格式和片段替换的匹配规则（`SnippetPattern`），Mac 和 iPhone 都链接它。

### 2.1 实验：键盘内录音

主要目的是免跳转：默认流程依赖主 App 在后台保活，会话一断就要跳回主 App 重新开启。打开「设置 › 实验功能 › 键盘内录音」后，一次听写从录音到出字都在键盘扩展里完成，不需要主 App 运行，也不需要语音会话和后台保活。关闭时上面的流程不变。

次要收益是不再依赖画中画：其他 App 正在画中画播放时，我们的画中画可能开不起来，后台开麦会失败（[#413](https://github.com/joewongjc/type4me/issues/413)），键盘内录音不受此影响。

```
主 App：服务、词汇、文本输出设置有变化 ──▶ 共享钥匙串里的一份副本
键盘：  隐藏 WKWebView（getUserMedia）→ 16 kHz PCM
        → 识别服务 → 片段替换、模式处理 → 插入
        → 历史和新热词放进 App Group 收件箱 ──▶ 主 App 下次运行时收走
```

- **同一套代码**：识别客户端、模式处理、智能感知、翻译校验和选中纠正放在 `iOS/Speech`，主 App 和键盘都编译（`project.yml` 的 `Dictation` 模板）。模式、热词和片段在键盘里不缩水。
- **配置副本**（`KeyboardSetup`）：只有开关打开、且用户同意过当前服务时才写，存成一个钥匙串条目，access group 用 App Group ID。换服务、改词汇、撤回授权都会马上更新或删除，关闭开关即删除。键盘每次按下都重新读取。没有副本时走原来的主 App 流程。
- **开麦时机**：键盘出现时只加载页面，按下才开麦，松手、取消、键盘消失都关。键盘每 0.5 秒发一次心跳，页面 2 秒没收到就自行关麦。锁定录音时会一直录到用户结束。
- **识别失败**：录音同时存一份在 App Group。主 App 的会话碰巧开着时，把整段录音交给它重新识别（`replaysAudio`）；主 App 也不行或没开着时，插入已识别的部分并注明可能不完整，一个字都没有就报错。不会为此跳转。
- **录音失败**：2.5 秒内没有首块音频、中途 2 秒没有音频、麦克风轨道结束或静音、音频会话被打断、网页进程退出，都算失败。已录到内容就识别这部分并提示；没录到且会话开着，就改用主 App 麦克风；否则提示重按。
- **键盘中途收起**：录音中等于取消。处理中会向系统争取时间做完，文字记入历史，下次键盘出现时放进剪贴板；系统提前结束进程的话会丢。
- **内存**：流式服务边录边发，不攒音频。整段上传的服务要把录音留在内存里（每分钟约 1.9 MB，上传时再放大三四倍），所以键盘内一次最长 5 分钟；剩余内存低于 24 MB 也会提前结束并识别已录部分。
- **权限**：需要「允许完全访问」；麦克风权限由主 App 申请。WebKit 会检查键盘 Info.plist 里的 `NSMicrophoneUsageDescription`。
- **风险**：只用公开 API，但这是绕开键盘进程限制的做法，苹果可能在系统更新中封掉，App Store 审核也可能因此拒绝。WebKit 录音会暂停其他 App 的播放，也可能打断主 App 的静音输出，所以会话开着时的回退只能尽力而为。

采集代码改自 [stephancill/ios-keyboard-dictation](https://github.com/stephancill/ios-keyboard-dictation)（MIT）。

## 3. 同步格式

`Type4MeTransferPayload`，zlib 压缩后 base64url 编码，前缀 `T4M2.`；超过约 1000 字符时拆成 `T4MP.<组>.<序号>.<总数>.<内容>` 多张码，任意顺序扫齐即可。单张码是 `type4me://import?c=…`，iPhone 相机扫码能直接打开导入页。

| 字段 | 键 | 内容 |
|---|---|---|
| `asr` / `asrProfiles` | `a` / `as` | 识别服务，第一个为默认 |
| `llm` / `llmProfiles` | `l` / `ls` | 文本模型，第一个为默认 |
| `modes` | `m` | 模式；内置模式只传类型和用户改过的提示词 |
| `hotwords` | `h` | 用户热词 |
| `snippets` | `s` | 全局片段替换 |
| `sourceName` / `createdAt` | `d` / `t` | 来源 Mac 名称与时间 |

新增字段都是可选的，旧版接收方会忽略，因此版本号保持 2。二维码里的 API Key 没有加密，界面上默认模糊，点击后才显示。

## 4. 导入规则

- **服务**：按服务商合并到手机的服务列表，勾选「默认」的直接启用。密钥只存在 iPhone 钥匙串（`ConfigStore`；打开键盘内录音时，键盘另有一份，见 2.1）。
- **模式**：内置模式更新名称和提示词；自定义模式按 ID 更新或新增，键盘有空位时直接放上去。
- **词汇**：只增不删。热词按忽略大小写去重；片段按触发词（忽略大小写和空格）匹配，已有的以 Mac 为准。
- 识别时把热词传给识别服务；片段替换在模式处理之前作用于识别结果，与 Mac 顺序一致。

## 5. 自行安装的签名

`iOS/Signing.xcconfig` 提供默认值，用户在 Git 忽略的 `Signing.local.xcconfig` 里填 Team ID 和 bundle ID 前缀。App、键盘、App Group 分别是 `<前缀>.ios`、`<前缀>.ios.keyboard`、`group.<前缀>.ios`；App Group 写进每个 target 的 Info.plist（`T4MAppGroup`），运行时由 `SharedContainer` 读取。

## 6. 测试

- Mac：`Type4MeTransferTests`（编解码、多码拼接、词汇字段）、`MobileConfigExporterTests`（导出内容与模式映射）。
- iPhone：`iOS/UnitTests`（键盘内录音的 PCM 处理、音频传递、键盘内识别、兜底判定、配置副本的条件、收件箱）；`iOS/README.md` 的真机验证清单；`iOS/UITests` 是模拟器截图脚本，不作为 CI 门槛。
