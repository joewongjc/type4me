# Type4Me — Development Guide

## Overview

macOS menu bar voice input tool with dual-engine local ASR, multi-provider cloud ASR, and LLM post-processing.
Local ASR: SenseVoice via native sherpa-onnx (streaming) + Qwen3-ASR (final calibration, Python WebSocket service managed by `SenseVoiceServerManager`).
Cloud ASR: 19 providers implemented (Volcano, DeepSeek batch, StepFun, MiMo batch, OpenAI, Microsoft Azure MAI, Deepgram, Cartesia, AssemblyAI, ElevenLabs, Gemini, Grok, Soniox, Bailian, Baidu, Meta Muse, Groq batch, Mistral AI batch, Tencent Cloud), plus Apple Speech. StepFun, Bailian, Gemini, ElevenLabs, Grok, Microsoft Azure, and Tencent Cloud let users switch between real-time streaming and batch recognition.
Swift Package Manager project, no Xcode project file. Optional `sherpa-onnx.xcframework` enables local SenseVoice, Silero VAD, and punctuation restoration.

## Machine-Local Agent Notes

A maintainer machine may keep uncommitted notes at `.agents/LOCAL.md` in the main checkout (machine paths, local-only assets, release skills under `.agents/skills/`). Before working, read it if it exists; from a linked worktree, find it next to the main checkout via `git rev-parse --path-format=absolute --git-common-dir`. Never commit `.agents/LOCAL.md`, local skills, or key files such as `*.p8`.

## Branch Naming and Lifecycle

Use one short-lived branch for one independently reviewable change. Branches must
use lowercase ASCII kebab-case and follow this form:

```
<type>/<issue-number-optional>-<concise-description>
```

Examples:

```
feat/241-cartesia-streaming-asr
fix/247-agent-context-cleanup
docs/intelli-sense-pangu-terminology
perf/reduce-startup-latency
refactor/session-output-pipeline
test/recognition-session-recovery
chore/update-swift-format
release/2.1.1
hotfix/251-crash-on-launch
```

### Allowed types

| Type | Use for |
| --- | --- |
| `feat` | A user-visible capability or substantial new behavior. |
| `fix` | A defect fix. Prefix the issue number when one exists. |
| `docs` | Documentation-only changes. |
| `perf` | A measurable performance improvement without a primary behavior change. |
| `refactor` | Internal restructuring with no intended behavior change. |
| `test` | Test-only additions or repairs. |
| `chore` | Tooling, repository maintenance, or non-product housekeeping. |
| `release` | Release preparation and versioning. |
| `hotfix` | An urgent production fix. |

### Rules

- Do not use agent, tool, model, or personal prefixes such as `agent/`,
  `codex/`, `builder/`, or a username. These are execution details, not work
  categories.
- Do not create a branch named only after a PR number, and do not combine
  unrelated changes on one branch.
- Keep descriptions specific but compact: prefer `fix/247-agent-context-cleanup`
  over `fix/247-fix-the-problem-reported-in-the-agent-context-issue`.
- Use the same branch name locally and on its published review branch.
  `origin/main` is updated only with explicit user authorization.
- Before merging or opening a PR, rebase or otherwise bring the branch up to
  date with the current `origin/main` as appropriate for the requested
  workflow. Use `--force-with-lease`, never a blind force push, after a
  published branch is rebased.
- After the change is confirmed in `main`, delete its local and published
  remote branches unless there is an explicitly stated reason to retain them.
  Never delete an integration branch without explicit authorization.
- `main` is the integration branch. Work directly on it, or push directly to
  `origin/main`, only when the user explicitly asks for a direct change.

Existing long-lived feature branches are exceptions until they are merged or
explicitly retired; do not rename them merely to satisfy this convention.

## Build & Run

```bash
# Qwen3-ASR server setup (optional, Apple Silicon only)
cd Sources/qwen3-asr-server && python3.12 -m venv .venv && source .venv/bin/activate && pip install -r requirements.txt && cd ../..

# Optional: local SenseVoice, Silero VAD, and punctuation module (~5 min, requires cmake)
bash scripts/build-sherpa.sh

swift build -c release
```

The built binary is at `.build/release/Type4Me`.

- “本地部署”“装一下”“给我体验”等请求默认授权按正式应用流程打包，备份后替换 `/Applications/Type4Me.app`。保留 `com.type4me.app`、登录钥匙串中的 Developer ID Application 签名（Team `T98LK79X2K`）及 designated requirement，完成构建、签名与安装完整性检查后交给用户体验。仅在用户明确要求 Dev 版时使用独立 Dev app。
- 公证只用登录钥匙串里的 notarytool profile `selectx-notary`（Team `T98LK79X2K` 共用，`scripts/setup-notary-profile.sh` 写入、`scripts/build-dmg.sh` 读取）。代理不得创建、覆盖、改名或删除任何公证 profile；凭据失效时停下，请用户自己运行 setup 脚本。
- 本地 UI 迭代的测试和实际体验默认交给用户。除非用户明确要求，不自行运行测试套件、操作界面测试、切换设置或启动录音；仅完成必要的编译、签名、备份和安装完整性检查。用户提供的截图和体验反馈是下一轮调整依据。
- Use `$type4me-deploy` and the current production packaging flow; default to `pure` + universal. Explicit Dev-only requests use `scripts/dev-run.sh`.
- Build a local install from `main` or an integration branch that contains every feature the user is keeping, never from a single feature branch (that silently drops unmerged work). Tell the user which features the installed build includes.
- Notarize, staple, and verify both the app and the DMG. Do not reset TCC permissions or modify Keychain ACLs.
- Outside local UI iteration, run the tests relevant to the change. `swift test` runs unattended: tests keep keychain items in memory (`SecItemStore`), and `TestBootstrap` turns keychain windows off for the test process. It also keeps every `NSWindow` off screen (`isVisible` still reports what the code asked for), silences sound players, and gives the process a private `NSPasteboard.general`; `QuietSuiteGuard` fails a test that still leaves a window on the screen or writes to the general pasteboard. The test process usually has the Accessibility permission of the terminal that started it, so `TestBootstrap` also blocks what the app's code calls directly: simulated input (`CGEvent.post`), event taps, reading or changing other apps through Accessibility, permission prompts, activating an app, AppleScript, opening URLs or apps, and audio device changes. Nor can the test process or its children connect to anything but this Mac (`BlockedNetwork.m`: `URLSession` is refused by host name, everything else by a kernel sandbox), and variables that hold credentials (`VOLC_*`, names with `KEY`, `TOKEN` or `SECRET`) and proxies are removed from its environment. Reach a fake server at `127.0.0.1`, not by the name `localhost`: code that looks the name up itself (`getaddrinfo`, Python) counts as an attempt to leave this Mac. An `XCTestCase` test that attempts one fails and should inject a stand-in; attempts in `@Test` functions or after the last test make the run fail without naming the test. Not covered: a child process that tries to connect is ended but fails nothing by itself, any code but `URLSession` can still go through a proxy on this Mac, real services running on this Mac (Ollama, Magpie) can be reached and may pass a request on, the name lookup of an `NWConnection` is neither blocked nor noted (the connection itself is), child processes can still press keys, commands are recognized only in their plain form (not `env osascript`), and registering a media-key hotkey claims the Mac's play key. Child processes cannot enter a sandbox of their own (`sandbox-exec` fails) or run setuid programs other than `/bin/ps` (`sudo` fails). `UserDefaults` (`.standard` and named suites) and the Application Support folder live in a temporary directory of each test process, so several checkouts can be tested at once. Every new test target must depend on `TestBootstrap`. Reach the keychain only through `SecItemStore.current`. `TYPE4ME_SYSTEM_KEYCHAIN_TESTS=1 swift test --filter SystemKeychainTests` checks the in-memory store against the login keychain.
- Local deployment does not authorize GitHub publication or the archived `official` subscription variant.

## Build Variants

Two supported product variants are built from the same codebase via conditional compilation flags. The compact CppJieba experiment is an independent optional capability:

| Variant | `HAS_SHERPA_ONNX` | `HAS_CLOUD_SUBSCRIPTION` | Arch | Description |
|---------|---|---|---|---|
| **pure** | no | no | universal | Open-source cloud edition (BYOK API keys) |
| **official** | no | yes | universal | Archived subscription edition; the build script intentionally rejects it. |
| **local** | yes | no | arm64 | Open-source local edition (bundled SenseVoice + Qwen3-ASR) |

`ENABLE_CPPJIEBA=1` keeps `Sources/CppJiebaBridge/marker` visible while running `build-dmg.sh`, which adds the C++ bridge and compact dictionary resources. It defaults to `0`, so normal release packages do not pay the binary/resource cost until the experiment is explicitly enabled. A compiled build also has the local `tf_cppJiebaExperimentEnabled` runtime switch; disabling it falls back to `NLTokenizer` without rebuilding.

### Subscription paused (2026-04)

We are not developing the subscription feature for the foreseeable future. The
`Sources/Type4Me/CloudSubscription/marker` file has been renamed to
`marker.archived-no-subscription`, so `swift build`, `deploy.sh`, and
`build-dmg.sh VARIANT=pure|local` all default to the no-subscription path.
`build-dmg.sh VARIANT=official` now fails fast with re-enable instructions.

The `Sources/Type4Me/CloudSubscription/` source directory is preserved as-is for
future reactivation. To re-enable:

```bash
mv Sources/Type4Me/CloudSubscription/marker.archived-no-subscription \
   Sources/Type4Me/CloudSubscription/marker
swift package clean
```

Public GitHub Releases ship only `pure` (universal) and `local` (arm64).

### How it works

- `HAS_SHERPA_ONNX`: controlled by `Frameworks/sherpa-onnx.xcframework/Info.plist` presence (existing pattern)
- `HAS_CLOUD_SUBSCRIPTION`: controlled by `Sources/Type4Me/CloudSubscription/marker` file presence
- `Package.swift` detects these files at manifest evaluation time and sets compiler defines + source excludes
- `build-dmg.sh` temporarily hides marker files to build each variant

### Build commands

```bash
# Open-source cloud edition (no subscription, no local ASR)
VARIANT=pure bash scripts/build-dmg.sh

# Same edition with the compact CppJieba experiment enabled
ENABLE_CPPJIEBA=1 VARIANT=pure bash scripts/build-dmg.sh

# Open-source local edition (bundled models, Apple Silicon only)
VARIANT=local bash scripts/build-dmg.sh

# Official member edition — archived, see "Subscription paused" above.
# VARIANT=official bash scripts/build-dmg.sh
```

### Subscription code location

All subscription/cloud-proxy code lives in `Sources/Type4Me/CloudSubscription/`. Main code uses `#if HAS_CLOUD_SUBSCRIPTION` guards; when the marker is absent, the directory is excluded from compilation entirely.

**Important**: SPM caches manifest evaluation in `~/Library/Caches/org.swift.swiftpm`. When switching variants manually (not via build-dmg.sh), clear this cache: `rm -rf .build ~/Library/Caches/org.swift.swiftpm`

## ASR Provider Architecture

Multi-provider ASR support via `ASRProvider` enum + `ASRProviderConfig` protocol + `ASRProviderRegistry`.

- `ASRProvider` enum: 26 standard cases (`sherpa`, `apple`, international and China cloud providers, and `custom`), plus conditional `cloud` when `HAS_CLOUD_SUBSCRIPTION` is enabled.
- Each provider has its own Config type (e.g., `SherpaASRConfig`, `VolcanoASRConfig`, `MetaMuseASRConfig`) defining `credentialFields` for dynamic UI rendering
- `ASRProviderRegistry`: maps provider to config type + client factory; `capabilities` indicates availability and streaming support
- **Recognition mode**: a provider entry with a `batch` variant exposes a `recognitionMode` credential (`streaming` / `batch`, default `streaming`). Its config adopts `ASRRecognitionModeConfigurable`; use `createClient(for:config:)` and `capabilities(for:config:)` inside a session so the mode captured at start is used. Fields can be scoped with `CredentialField.visibleModes`. Synchronous batch uploads share `BufferedBatchASRClient` + a `BatchASRTranscriber` (`Sources/Type4Me/Protocol/BatchASRTranscribers.swift`).
- **Fully implemented**: Apple Speech (streaming); Volcano, StepFun, Deepgram, Cartesia, AssemblyAI, ElevenLabs, Gemini, Grok, Soniox, Bailian, Baidu, Meta Muse, Microsoft Azure MAI-Transcribe-2-Streaming, and Tencent Cloud (streaming); StepFun, Bailian, Gemini, ElevenLabs, Grok, Microsoft Azure MAI-Transcribe-2, and Tencent Cloud (selectable batch mode); DeepSeek, MiMo, OpenAI, Groq, Mistral AI, and Custom (batch only); and Sherpa/SenseVoice when `HAS_SHERPA_ONNX` is enabled.
- **Config only (no client)**: google, aws, aliyun, iflytek
- **Custom**: user-described HTTP batch endpoint (`CustomASRConfig` + `CustomHTTPBatchTranscriber` in `Sources/Type4Me/Protocol/CustomHTTPASRProtocol.swift`). Headers and a JSON object template use `{{api_key}}`, `{{audio_base64}}` (JSON upload) or `{{audio_file}}` (multipart file part); `resultPath` locates the transcript, e.g. `results[0].transcript`.

### Adding a New Provider

1. Create a Config file in `Sources/Type4Me/ASR/Providers/`, implementing `ASRProviderConfig`
2. Write the client (implementing `SpeechRecognizer` protocol). If the service marks each sentence as final while audio is still being sent, return `true` from `marksEverySentenceFinal` so releasing the key waits for `.completed`
3. Register `createClient` in `ASRProviderRegistry.all`


### LLM Provider Inclusion Policy

- Built-in first-class LLM providers are reserved for primary foundation model vendors (e.g., OpenAI, Anthropic, Google Gemini, DeepSeek, Moonshot, Baidu, Xiaomi MiMo, Ollama, etc.) and established baseline routers (OpenRouter).
- Commercial third-party aggregation routers/gateways (such as Requesty, API Route, and similar services) should connect via the built-in **Custom OpenAI Compatible** provider (`.custom`) using their respective base URL and API key, rather than being added as dedicated first-class entries. This prevents the provider menu from turning into an uncurated directory of third-party proxy gateways. Locally running, user-owned model gateways (such as Ollama and Magpie) may be included as first-class providers.
## Local ASR Architecture (SenseVoice + Qwen3-ASR)

### Dual-Engine Design
- **SenseVoice**: Native sherpa-onnx integration (Swift), provides real-time streaming recognition (partial results as you speak). No Python dependency.
- **Qwen3-ASR** (`Sources/qwen3-asr-server/`): Python WebSocket service using MLX (Metal GPU), provides final calibration on complete audio for higher accuracy. Apple Silicon only.
- `SenseVoiceServerManager`: manages the Qwen3-ASR Python server process, auto-detects Apple Silicon vs Intel, assigns dynamic ports, saves PIDs for graceful shutdown

### Recognition Pipeline
1. `SenseVoiceASRClient` runs native sherpa-onnx recognition with Silero VAD for streaming partial results.
2. `SenseVoiceWSClient` connects to the local Qwen3-ASR Python service for speculative and final calibration.
3. Three modes: SenseVoice streaming only, Qwen3-only (final result), or hybrid (SenseVoice streaming + Qwen3 final calibration)
4. Qwen3 incremental speculative transcription with debounce for progressive results
5. `SherpaPunctuationProcessor` optionally performs CT-Transformer punctuation restoration when Sherpa is available.

### Models
- One streaming model in `ModelManager.StreamingModel`: `senseVoiceSmall` (~228MB, zh/en/yue/ja/ko)
- Auxiliary models: `offlineParaformer` (~700MB), `punctuation` CT-Transformer (~72MB), and `sileroVad` (~2MB)
- Models are stored at `~/Library/Application Support/Type4Me/models/`; most are downloaded as tar.bz2 archives, while Silero VAD is a single ONNX file.

### SherpaOnnx Integration (optional local ASR, VAD, and punctuation)
- `SherpaOnnxBridge.swift` — Swift wrapper over C API (no Obj-C bridging header needed)
- `sherpa-onnx.xcframework` — built locally via `scripts/build-sherpa.sh`, not checked into git
- `Package.swift` uses runtime detection: `hasSherpaFramework` flag conditionally defines `HAS_SHERPA_ONNX` and links SherpaOnnxLib

## Download Manager (`ModelManager`)

- Progress tracking via delegate-based `URLSession.downloadTask` (NOT async `session.download()` which doesn't report progress)
- **Resumable downloads**: captures `NSURLSessionDownloadTaskResumeData` from errors, uses `downloadTask(withResumeData:)` to resume
- Auto-retry up to N times with exponential backoff
- Active sessions stored in `activeSessions` dict for cancellation via `invalidateAndCancel()`
- Cancel clears: activeTasks, activeSessions, downloadProgress, resumeData

## Credential Storage

Credentials use a hybrid storage model:
- **Secure fields** (`isSecure: true` in CredentialField, e.g. API keys): stored in macOS Keychain (`com.type4me.grouped` / `com.type4me.scalar` services)
- **Non-secure fields** (model, language, etc.): stored in `~/Library/Application Support/Type4Me/credentials.json` (file permissions 0600)
- Auto-migration on first launch moves existing secure fields from JSON to Keychain

**Do not rely on environment variables** for credentials in production. GUI-launched apps cannot read shell env vars from `~/.zshrc`. Credentials must be configured through the Settings UI.

### credentials.json Structure (non-secure fields only)

```json
{
    "tf_asr_volcano": { "appKey": "...", "resourceId": "..." },
    "tf_asr_openai": {},
    "tf_llmModel": "...",
    "tf_llmBaseURL": "..."
}
```

API keys and other secure values are stored in Keychain, not in this file.

## Sync Between Macs (`Sources/Type4Me/Sync/`)

Serverless sync through Type4Me's own iCloud Drive folder (container `iCloud.com.type4me.app`), without a password. History and settings are plain compressed files there; only API keys are sealed, with a key that lives in iCloud Keychain (`SyncSecretKey`) and never in the folder.

- The container and iCloud Keychain need `scripts/Type4Me.provisionprofile` (Developer ID, valid until 2044, covers both Developer ID certificates; an app with an expired profile does not launch). `scripts/icloud-entitlements.sh` embeds it in release builds and fails if it is missing. Other builds sync through an ordinary `Type4Me Sync` folder in iCloud Drive, without API keys.
- Each Mac only adds files to its own `devices/<id>/` folder and never edits one it has written, so iCloud never has a conflict to resolve. Never put a live SQLite file in the synced folder.
- `SyncEngine` merges per record; the newest `SyncStamp` wins. A `SyncSource` only reads and writes one store.
- Joining is the one exception to newest-wins: for records both Macs already had, a source can keep parts of the losing version (`SyncSource.joining`). Modes keep the shortcuts of both sides. After that, a removed shortcut stays removed.
- Timing lives in `SyncController`: a changed setting is sent 5 seconds after the last edit, history, conversations and usage in batches every 5 minutes, and changes from other Macs are picked up by a poll every 30 seconds.
- Absence is not deletion. `history.db` and `ask-anything.db` log touched rows through triggers, so a row that is gone but was never touched is restored, not deleted on other Macs. Sources must throw when a store cannot be read (e.g. a locked Keychain) instead of returning nothing.
- Sync borrows the stores' own SQLite connection (`withSyncDatabase`); a second writer would hold up saving a dictation.
- Never open a live database with `SQLITE_OPEN_READONLY` from inside the app: while such a connection reads, writes in the same process fail with "disk I/O error" at once, and no busy timeout applies. Open it read-write, as `DataBackupManager` does. `HistoryStore` waits up to 1 second for a lock, then keeps the write in memory and retries (`HistoryStore+UnsavedWrites.swift`); write through `save` or `inTransaction`, never with an unchecked `BEGIN` / `COMMIT`. Its setup runs on the main thread at launch, so put new tables and columns in `createSchema`: one transaction, one short wait, finished later if the database was locked. Only trouble with the database is retried; a write the table refuses is dropped, or it would hold up every later one.
- Adding a `tf_` preference: list it in `SyncedPreferences.synced` or `.localOnly` (a test enforces this). Adding a data file: add a source in `SyncController.sources()`.
- A settings page that keeps its own copy of a store must reload when sync replaces it (see `.modesDidSync`), or its next save undoes the other Mac's change.
- The Dev app does not sync: it shares the release app's data but not its preferences.

## In-App Updates

`UpdateChecker` reads `updates.json`, `AppUpdater` downloads the DMG, and `UpdateInstallScript` checks and installs it.

- An update must be signed by Developer ID Team `T98LK79X2K` as `com.type4me.app`, be notarized, and have exactly the announced version, newer than the installed one. The values are compiled into the app (`UpdatePolicy.official`): releasing under another team or bundle ID would strand every installed copy.
- `cloud_dmg_sha256` / `local_dmg_sha256` are required; a release without them cannot be installed from the app. Versions must look like `3.4.2`, downloads must start with `UpdatePolicy.downloadPrefix`, and the DMG itself must be signed by the team (`build-dmg.sh` does this).
- Dev and self-built apps do not meet the requirement themselves, so they only get a link to the releases page.
- All checks run on a copy next to the installed app before the app is asked to quit, and again on the installed copy before it is opened. The app quits only when no dictation or answer is in progress and no settings are unsaved (`AppUpdater.isBusy`).
- The app and the script talk through files in the state directory, listed at the top of `UpdateInstallScript`. The previous version is deleted once the new one creates `launched`, or if it is still running after 3 minutes. The previous release waits for that file, so keep writing it.
- Identify running versions by file (`lsof`), never by path text: paths can contain Chinese and spaces, and a process keeps its old path after its bundle was renamed. Other programs that read the file show up too, so the process must also have the executable's name. Never put the previous version back while the new one runs.
- If the new version does not start, the previous one runs on the same data again. A release that changes a data format must keep it readable for the previous version, or back it up first.
- After changing any of this, run `bash scripts/updater-drill/run.sh <new directory>`, and once more with `SLOW_START=200`. It uses throwaway apps with their own bundle IDs.

## Permissions Required

| Permission | Purpose |
|---|---|
| Microphone | Audio capture |
| Speech Recognition | Apple Speech recognition engine |
| Accessibility | Global hotkey listening + text injection into other apps |
| iCloud Drive files | Only when sync between Macs is turned on |

## Key Files

| Path | Responsibility |
|---|---|
| `Sources/Type4Me/ASR/ASRProvider.swift` | Provider enum + protocol + CredentialField |
| `Sources/Type4Me/ASR/ASRProviderRegistry.swift` | Registry: provider → config + client factory + capabilities |
| `Sources/Type4Me/ASR/Providers/*.swift` | Per-vendor Config implementations |
| `Sources/Type4Me/ASR/SpeechRecognizer.swift` | SpeechRecognizer protocol + LLMConfig + event types |
| `Sources/Type4Me/ASR/SenseVoiceASRClient.swift` | Native Sherpa/Silero streaming local ASR |
| `Sources/Type4Me/ASR/SenseVoiceWSClient.swift` | Qwen3-ASR speculative and final-calibration client |
| `Sources/Type4Me/ASR/VolcASRClient.swift` | Cloud streaming ASR (Volcano, WebSocket) |
| `Sources/Type4Me/ASR/DeepgramASRClient.swift` | Cloud streaming ASR (Deepgram, WebSocket) |
| `Sources/Type4Me/ASR/ElevenLabsASRClient.swift` | Cloud streaming ASR (ElevenLabs Scribe v2, WebSocket) |
| `Sources/Type4Me/ASR/StepFunASRClient.swift` | Cloud streaming ASR (StepFun, WebSocket) |
| `Sources/Type4Me/Protocol/StepFunASRProtocol.swift` | StepFun realtime wire format and response parsing |
| `Sources/Type4Me/ASR/GeminiASRClient.swift` | Cloud streaming ASR (Gemini Live API, model selectable) |
| `Sources/Type4Me/Protocol/GeminiTranscribeProtocol.swift` | Gemini Live wire format: setup/audio messages, response parsing |
| `Sources/Type4Me/ASR/GeminiConnectionGate.swift` | Gemini connection gate, close tracker, WebSocket delegate |
| `Sources/Type4Me/ASR/AzureMAIASRClient.swift` | Cloud streaming ASR (Microsoft Foundry Realtime API, MAI-Transcribe-2-Streaming) |
| `Sources/Type4Me/Protocol/AzureMAIProtocol.swift` | MAI Realtime wire format: session.update, append/commit, delta/intermediate/completed parsing |
| `Sources/Type4Me/ASR/OpenAIASRClient.swift` | Cloud batch ASR (OpenAI, REST) |
| `Sources/Type4Me/ASR/MiMoASRClient.swift` | Cloud batch ASR (Xiaomi MiMo, REST/SSE) |
| `Sources/Type4Me/ASR/TencentASRClient.swift` | Cloud streaming ASR (Tencent Cloud, WebSocket) |
| `Sources/Type4Me/Protocol/TencentASRProtocol.swift` | Tencent Cloud realtime wire format and response parsing |
| `Sources/Type4Me/Protocol/TencentRecTaskProtocol.swift` | Tencent Cloud batch task creation and polling |
| `Sources/Type4Me/Protocol/TencentCloudSigner.swift` | Tencent Cloud HMAC-SHA1 and TC3-HMAC-SHA256 signing |
| `Sources/Type4Me/Protocol/MistralASRProtocol.swift` | Mistral AI Voxtral batch transcriber (transcriptions + chat completions) |
| `Sources/Type4Me/ASR/GroqHallucinationPhrases.swift` | Groq Whisper hallucination phrase filtering |
| `Sources/Type4Me/ASR/PCMSilenceDetector.swift` | Pre-upload PCM silence and audible energy detection |
| `Sources/Type4Me/ASR/SherpaPunctuationProcessor.swift` | Optional punctuation restoration (SherpaOnnx) |
| `Sources/Type4Me/Bridge/SherpaOnnxBridge.swift` | SherpaOnnx C API Swift bridge (conditional) |
| `Sources/Type4Me/Services/SenseVoiceServerManager.swift` | Local Qwen3-ASR Python server lifecycle |
| `Sources/Type4Me/Session/RecognitionSession.swift` | Core state machine: record → ASR → inject |
| `Sources/Type4Me/Audio/AudioCaptureEngine.swift` | Audio capture, `getRecordedAudio()` returns full recording |
| `Sources/Type4Me/UI/AppState.swift` | `ProcessingMode` definition, built-in mode list |
| `Sources/Type4Me/Services/ModeStorage.swift` | Persistent processing-mode configuration and migration |
| `Sources/Type4Me/Services/RecordingDisplayProfileStore.swift` | Per-mode recording-display overrides: Follow Global uses live Global Configuration values and disables controls; off copies globals, on removes the override. Preview labels show the selected mode. |
| `Sources/Type4Me/UI/FloatingBar/FloatingBarView.swift` | Mode/action/transcript bubbles use active frosted blur with a fixed theme tint for contrast across focus changes; the main recording capsule retains native Liquid Glass. |
| `Sources/Type4Me/UI/TFButtonStyles.swift` | Settings/setup button system: `.tf(role, size:)` text buttons, `.tfIcon(kind)` icon buttons, `TFCloseButton`, `TFSpinner` (foreground-colored loading arc) |
| `Sources/Type4Me/Injection/LocalClipboard.swift` | The only way dictated text and temporary pastes reach the system clipboard: they stay on this Mac, not on Universal Clipboard. Never write them with `NSPasteboard` directly |
| `Sources/Type4Me/Services/TextOutputFormatter.swift` | Shared final-output formatting, including punctuation policies |
| `Sources/Type4Me/Services/ModelManager.swift` | SenseVoice model download, validation, selection |
| `Sources/Type4Me/Services/KeychainService.swift` | Credential read/write (provider groups + migration) |
| `Sources/Type4Me/Services/HotwordStorage.swift` | ASR hotword storage (UserDefaults) |
| `Sources/Type4Me/Database/HistoryStore.swift` | Persistent transcription and processing history |
| `Sources/Type4MeIntelliSenseCore/` | Intelli Sense context, guard, and preference-learning core |
| `Sources/Type4MeReviseCore/` | Voice Revise tracking, slot targeting, and replacement core |
| `Sources/Type4Me/LLM/Magpie/` | Magpie local gateway discovery, agent file parsing, model catalog, and reconciliation |
| `Sources/Type4Me/LLM/LLMProvider.swift` | 16 LLM providers, including Xiaomi MiMo, Codex CLI, local Ollama, and Magpie |
| `Sources/Type4Me/LLM/LLMProviderRegistry.swift` | LLM provider → config + client factory |
| `Sources/Type4Me/Session/SoundFeedback.swift` | Start/stop/error sounds, multiple sound styles |
| `Sources/qwen3-asr-server/server.py` | Qwen3-ASR calibration engine (MLX/Metal, Apple Silicon) |
| `scripts/dev-run.sh` | Signed Dev App build, install, and launch |
| `scripts/deploy.sh` | Build + deploy + launch |
| `scripts/build-sherpa.sh` | Build sherpa-onnx.xcframework for optional local ASR features |

## Development Lessons & Patterns

### Streaming ASR: Duplicate Text Prevention
- Streaming ASR emits partial results that get replaced by final results
- Must track `confirmedText` (finalized segments) separately from `currentPartial`
- Display `confirmedText + currentPartial`, replace partial on each update, append on segment finalization
- Endpoint detection signals segment boundaries

### First-Character Accuracy
- Recording start sound bleeds into first ~400ms of audio
- Solution: skip initial 6400 samples (at 16kHz) in the ASR client before feeding to recognizer
- This dramatically improves first-character recognition accuracy

### URLSession Download Progress
- `async let (url, response) = session.download(for: request)` does NOT trigger delegate progress callbacks
- Must use `session.downloadTask(with:)` + `DownloadProgressDelegate` for real-time progress
- Store URLSession reference in a dict for proper cancellation

### Large File Downloads
- Keep large binaries out of the repository; build the optional Sherpa framework locally with `scripts/build-sherpa.sh`
- For downloads >100MB, connection drops are common (error -1005)
- `NSURLSessionDownloadTaskResumeData` in error's userInfo enables resume
- Also check `NSUnderlyingErrorKey` for nested resume data

### UI Patterns
- Settings, setup, and permission buttons use `.buttonStyle(.tf(.primary | .secondary | .ghost | .destructive, size: .small | .regular | .large))` from `TFButtonStyles.swift`; primary is ink (`settingsNavActive`) and marks each surface's main action (e.g. Test Connection, Add Mode, Check for Updates); keep exactly one visible at a time by demoting the other when a Save/Download action appears. Do not hand-roll padding, fills, corner radii, or disabled opacity on a `.plain` button; the style handles hover, press, and `.disabled`. Icon-only actions use `.tfIcon(...)`, sheet dismissal uses `TFCloseButton`. List rows, segmented pickers, chips, and the floating bar keep their dedicated styles.
- Dangerous actions (delete) should require two-step confirmation (show button → confirm)
- Undownloaded items shouldn't show selection UI (radio buttons) — show download button instead
- Test/action buttons should be spatially separated from destructive actions
- Download progress UI must use `@Published` properties on `@MainActor` for SwiftUI updates

### Localization & Language Adaptation (Mandatory)
- Chinese and English are first-class product languages. Any user-facing copy in a new or changed screen, menu, popover, dialog, floating bar, indicator, or accessibility label must have Chinese and English equivalents.
- Switching `tf_language` must update every currently visible user-facing surface without an app relaunch. Persistent surfaces such as `MenuBarExtra`, floating/non-activating panels, overlays, and existing settings windows must observe the setting (for example, with `@AppStorage`) rather than capture a launch-time string.
- Persist semantic values, stable IDs, and user-entered text—not a single-language UI string as the only source of truth. Render Type4Me-provided labels at display time for the selected language.
- System-provided `ProcessingMode` names must be rendered through `localizedDisplayName` (or an explicitly equivalent language-aware API), never through the persisted raw `name`. A custom mode name or a user-renamed system mode must remain verbatim and must not be auto-translated.
- Add or update automated coverage for language-sensitive behavior, including switching between Chinese and English for changed persistent UI paths. Review both languages before declaring a UI change complete.

### Git Workflow
- The main checkout may hold someone else's uncommitted work: check `git status` first, keep unrelated changes, and stage explicit paths only (no `git add -A`).
- `sherpa-onnx.xcframework` is not committed; `.gitignore` it and build it locally with `scripts/build-sherpa.sh`.
- Before opening or updating a PR, run `git fetch origin && git rebase origin/main` when the requested workflow calls for a rebase.
- Resolve conflicts by preserving the intended behavior from both sides and re-run the relevant tests.
- After rebasing a published work branch, update that branch with `--force-with-lease`; never use a blind force push.
- Never force-push an integration branch. Direct updates to `origin/main` require explicit user authorization.

### Package.swift Conditional Dependencies
```swift
let hasSherpaFramework = FileManager.default.fileExists(
    atPath: packageDir + "/Frameworks/sherpa-onnx.xcframework/Info.plist"
)
// Conditionally add binary target and linker settings
```
This allows the project to build even without the framework (graceful degradation).

### Sound Feedback
- `StartSoundStyle` enum: off, chime, keyboard, waterDrop1, waterDrop2
- Bundled WAV files in `Sources/Type4Me/Resources/Sounds/`, copied to app bundle by deploy.sh
- Use cached `AVAudioPlayer` instances for playback
- Sound selection persisted via UserDefaults key `tf_startSound`
