# P0 翻译引擎与缓存重构 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 给 MailTranslatorHUD 增加可离线工作的 Apple Translation provider，把「N 段 = N 次 LLM 请求」收敛为按 6 段分批的请求，并修掉打字机拖时长与缓存串模型两个问题。

**Architecture:** 保持 AppleScript 取信 + 贴边 HUD 呈现不变，只在翻译层动刀：抽出无副作用的 `LLMClient` / `BatchTranslation` / `TypewriterPlan`，由 `TranslationService` 统一调度；新增 `AppleTranslationService` 通过 SwiftUI `.translationTask` 拿到系统会话，语言包缺失或系统不可用时回退 LLM。缓存键加入 provider / model / promptVersion 指纹，避免换模型读到旧译文。

**Tech Stack:** Swift 6（tools-version 5.9）、SwiftUI、Foundation URLSession、NaturalLanguage、Apple Translation framework（macOS 15+ API / 26+ 产品门槛）、XCTest（SwiftPM），零第三方依赖。

**Spec:** `docs/macOS邮件翻译方案调研-20261126.md`（尤其 P0 清单与「开源项目横向对比」一节）

**Scope note:** 本计划只覆盖 P0。P1（`source` 取原始 MIME、AX 轮询降频、语言门升级）与 P2（`.emlx` 快速通道、MailKit compose 扩展、术语表）是独立子系统，另起计划。

## Global Constraints

- Deployment target 保持 `.macOS(.v14)`（`Package.swift` 原样），不得升高最低系统版本。
- 不得引入任何第三方 Swift package；`Package.swift` 只允许新增 `testTarget`。
- 保持 `LSUIElement` 菜单栏形态、Apple Events 取信路径（`NSAppleScript` 优先、`osascript` 兜底）完全不变。
- 本计划**不切换默认 provider**，老用户行为不变；`.appleSystem` 只是新增选项。
- Apple Translation：API 可用 macOS 15.0+；设置页只在 `#available(macOS 26, *)` 暴露该选项（依据开源实现 `mailspring-offline-translator` 的实战门槛）。
- **会话生命周期硬约束**：Apple 文档明确「attached view 消失后或 source/target 改变后继续使用 `TranslationSession` 会 `fatalError`」。会话宿主必须是**应用生命周期内永不消失的隐藏窗口**，不能挂在会随 Mail 显隐的 HUD 上。
- LLM 批量请求：`request.timeoutInterval = 60`；`URLSession` 配置保持 `180s / 300s` 不动。
- 每批最多 6 段；打字机每段总时长上限 1.5 秒。
- 缓存仍为 SHA256、L1 LRU(50) + L2 `~/Library/Caches/com.vibecoding.MailTranslatorHUD/Translations/*.json`，本计划只改键的构成。
- 提交只 stage 本 Task 的文件；**不 push、不 `baton sync-git`**，除非用户明确批准。
- commit message 必须过 `~/.githooks/commit-msg`：五段式 `## 1. 变更摘要 / ## 2. 根因与决策（含 🔴 问题现象 / 🔍 根本原因 / 💡 解决方案）/ ## 3. 官网/用户端发布日志 / ## 4. 实现与验证 / ## 5. 风险、回滚与待办`；禁止 `Agent Tool:` / `Session ID:` / 智能体 Co-Authored-By。模板见 `~/.gitmessage`。
- 每个 Task 的 commit 步骤统一使用该模板，标题行用 `<type>(<scope>): <Task N 标题>`，正文三段按本 Task 实际填写；下文不再重复模板全文。

## Review Focus

以下五类输入在现有代码里会静默出错，但没有一个现有测试覆盖；每个都在对应 Task 里新增了钉死它的测试：

1. **3000 字长段落**：现有 10ms/字会让译文已完成后再演 30 秒 → Task 4 `testTypewriterPlan CapsTotalDuration`。
2. **换模型/换 provider 后重看旧邮件**：现有键不含模型，命中旧译文 → Task 1 `testKeyChangesWithModel` / `testKeyChangesWithProvider`。
3. **14 段邮件分 3 批**：段号错位或漏段导致双语对照串行 → Task 3 `testAlignedTextsMissingIndexThrows` / `testChunked`。
4. **系统语言包未装或用户拒绝下载**：系统 provider 抛错必须回退 LLM，不能白屏 → Task 6 `testResolveEngineFallsBackWhenSystemUnavailable` + Task 5 `testIsSupportedStatus`。
6. **会话宿主视图消失后继续用 session**：Apple 会直接 `fatalError`，不是可捕获异常 → Task 6 用常驻隐藏窗口 + `AppleTranslationSessionStore` 的版本号失效机制，人工冒烟覆盖「关 Mail 再开、切目标语言」。
5. **endpoint 拼错 / 非 2xx / 返回非 JSON**：现在静默返回空串或原文 → Task 2 `testChatCompletionsURLCases` / `testChatThrowsOnNon200`、Task 3 `testAlignedTextsRejectsMalformed`。

---

### Task 1: 测试基座 + 缓存键 v2

**Files:**
- Modify: `Package.swift`
- Modify: `Sources/MailTranslatorHUD/Services/MailCacheService.swift:48-55`
- Modify: `Sources/MailTranslatorHUD/Views/HUDContentView.swift:82,176,209,263,348,381,391`
- Modify: `Sources/MailTranslatorHUD/Services/TranslationService.swift:240`
- Create: `Sources/MailTranslatorHUD/Models/TranslationFingerprint.swift`
- Create: `Tests/MailTranslatorHUDTests/MailCacheKeyTests.swift`

**Interfaces:**
- Consumes: `TranslationProvider`、`TargetLanguage`（`Models/AppSettings.swift`）
- Produces:
  - `public struct TranslationFingerprint: Sendable, Hashable` with `public init(provider: TranslationProvider, model: String, promptVersion: String = "v1")`
  - `public static func makeCacheKey(mailId: String, content: String, targetLang: TargetLanguage, fingerprint: TranslationFingerprint) -> String`
  - SwiftPM test target `MailTranslatorHUDTests`（后续 Task 都往这里加测试）

- [ ] **Step 1: 写失败测试**

在 `Tests/MailTranslatorHUDTests/MailCacheKeyTests.swift` 写：
- `testKeyStableAnd64Hex`：同参数两次调用相等，且长度 64、只含 `[0-9a-f]`
- `testKeyChangesWithModel`：`modelName` 从 `deepseek-chat` 改成 `deepseek-reasoner`，键必须不同
- `testKeyChangesWithProvider`：`.deepseek` 与 `.appleSystem` 键必须不同
- `testKeyChangesWithPromptVersion`：`promptVersion` `v1` / `v2` 键必须不同
- `testOldThreeArgumentKeyNotReproduced`：把旧算法的拼接串 `mailId_content_zh-Hans` 做 SHA256，断言不等于新键（保证旧缓存不会误命中）
- `testChineseContentDifferentFromEnglish`：正文 `"你好"` 与 `"hello"` 键不同

- [ ] **Step 2: 运行测试确认失败**

Run: `swift test --filter MailCacheKeyTests`
Expected: FAIL，提示 `TranslationFingerprint` / `makeCacheKey(mailId:content:targetLang:fingerprint:)` 不存在（或 test target 未配置）

- [ ] **Step 3: 实现**

在 `Package.swift` 加 `.testTarget(name: "MailTranslatorHUDTests", dependencies: ["MailTranslatorHUD"])`。
新建 `TranslationFingerprint.swift`，按 Interfaces 写结构体，`promptVersion` 默认 `"v1"`。
把 `MailCacheService.makeCacheKey` 换成四参数版本：SHA256 输入为 `mailId + "\u{1f}" + content + "\u{1f}" + targetLang.rawValue + "\u{1f}" + fingerprint.providerRaw + "\u{1f}" + fingerprint.model + "\u{1f}" + fingerprint.promptVersion`；SHA256 失败回退串也必须包含全部字段。
把 9 个调用点改成用 `settings.toConfig()` 现有的 `provider` / `modelName` 构造 fingerprint（HUDContentView 里已有 `settings` 可用；`HUDContentView.swift:263,348,381,391` 所在函数若无 settings 参数，从其调用处把 `AppSettings.shared.toConfig()` 传入或直接在函数内取 `AppSettings.shared`，不要新增成员幂等性以外的状态）。

- [ ] **Step 4: 运行测试确认通过**

Run: `swift test --filter MailCacheKeyTests`
Expected: 6 个测试全 PASS

- [ ] **Step 5: Commit**

```bash
git add Package.swift Sources/MailTranslatorHUD/Services/MailCacheService.swift Sources/MailTranslatorHUD/Models/TranslationFingerprint.swift Sources/MailTranslatorHUD/Views/HUDContentView.swift Sources/MailTranslatorHUD/Services/TranslationService.swift Tests/MailTranslatorHUDTests/MailCacheKeyTests.swift
git commit -m "$(cat <<'MSG'
test(models): 缓存键加入 provider 与模型指纹

[按 Global Constraints 的模板补全五段正文]
MSG
)"
```

---

### Task 2: LLMClient 纯函数与可注入网络

**Files:**
- Create: `Sources/MailTranslatorHUD/Services/LLMClient.swift`
- Create: `Tests/MailTranslatorHUDTests/LLMClientTests.swift`

**Interfaces:**
- Consumes: `TranslationConfig`、`TargetLanguage`、`TranslationProvider`
- Produces:
  - `public struct ChatMessage: Sendable, Codable { public let role: String; public let content: String; public init(role: String, content: String) }`
  - `public struct LLMClient: Sendable` with `public typealias DataTask = @Sendable (URLRequest) async throws -> (Data, URLResponse)`、`public init(config: TranslationConfig, dataTask: DataTask?)`、`public func chat(messages: [ChatMessage], responseFormatJSON: Bool, timeout: TimeInterval) async throws -> String`
  - `public static func chatCompletionsURL(from endpoint: String, provider: TranslationProvider) -> URL?`
  - `public static func translationSystemPrompt(targetLang: TargetLanguage, glossary: [String: String]?) -> String`
  - `public static func decodeChatContent(_ data: Data) -> String?`
  - `public struct LLMError: Error` with `case badStatus(Int)`, `case emptyContent`

- [ ] **Step 1: 写失败测试**

`LLMClientTests.swift` 中写：
- `testChatCompletionsURLCases`：`"https://api.deepseek.com/v1/"` → `https://api.deepseek.com/v1/chat/completions`；已含 `/chat/completions` 不重复追加；空串回退到 `provider.defaultBaseURL`；非法串返回 nil
- `testTranslationSystemPromptContainsTargetAndGlossary`：目标 `.zhHans` 时 prompt 含 `简体中文` 与 `仅输出翻译后的文字本身`；传 `["MVP":"最小可用产品"]` 时 prompt 同时含 key 与 value
- `testDecodeChatContentTrims`：合法 choices JSON 返回去空白文本；`content: nil` 返回 nil；坏 JSON 返回 nil
- `testChatThrowsOnNon200`：注入的 `DataTask` 返回 401 的 `HTTPURLResponse`，断言抛 `LLMError.badStatus(401)`
- `testChatSendsAuthorizationAndJSONMode`：注入 task 捕获 request，断言 `Authorization == "Bearer test-key"`、`Content-Type == application/json`、body JSON 含 `response_format.type == "json_object"`、`timeout == 60`

- [ ] **Step 2: 运行测试确认失败**

Run: `swift test --filter LLMClientTests`
Expected: FAIL，`LLMClient` 未定义

- [ ] **Step 3: 实现**

新建 `LLMClient.swift`。默认 `dataTask` 用 `URLSession.shared.data(for:)`。`chat` 组 body：`model`、`messages`、`temperature: 0.2`、`response_format`（仅 `responseFormatJSON == true` 时加）。非 2xx 抛 `badStatus`，解码后空内容抛 `emptyContent`。`translationSystemPrompt` 的免责声明式措辞沿用现有 `TranslationService` 里的三行原文，术语表按每行 `key -> value` 追加。

- [ ] **Step 4: 运行测试确认通过**

Run: `swift test --filter LLMClientTests`
Expected: 5 个测试全 PASS

- [ ] **Step 5: Commit**

提交本 Task 两个新文件（模板见 Global Constraints）。

---

### Task 3: 段落批量翻译通道

**Files:**
- Create: `Sources/MailTranslatorHUD/Services/BatchTranslation.swift`
- Create: `Tests/MailTranslatorHUDTests/BatchTranslationTests.swift`
- Modify: `Sources/MailTranslatorHUD/Services/TranslationService.swift:340-412`（`executeAPISegmentStreaming` 的 `parallelTasks` 生成段）

**Interfaces:**
- Consumes: `LLMClient`（Task 2）、`ChatMessage`、`TargetLanguage`
- Produces:
  - `public struct BatchTranslationResponse: Decodable` with `public let translations: [Item]`、`public struct Item: Decodable { public let index: Int; public let text: String }`
  - `public enum BatchTranslation` with `public static let maxParagraphsPerBatch = 6`、`public static func chunked<T>(_ items: [T], size: Int = maxParagraphsPerBatch) -> [[T]]`、`public static func prompt(targetLang: TargetLanguage, paragraphs: [String]) -> String`、`public static func alignedTexts(_ response: BatchTranslationResponse, expectedCount: Int) throws -> [String]`、`public static func translate(paragraphs: [String], targetLang: TargetLanguage, client: LLMClient) async throws -> [String]`

- [ ] **Step 1: 写失败测试**

`BatchTranslationTests.swift` 中写：
- `testChunked fourteenItems`：14 段 → `[[6],[6],[2]]`
- `testPromptNumbersParagraphs`：3 段时 prompt 含 `0.` `1.` `2.` 与 `JSON`
- `testAlignedTextsInOrder`：response 里 index 乱序 `[2,0,1]`，返回按 0/1/2 排好的文本
- `testAlignedTextsMissingIndexThrows`：缺 index 1，断言抛错
- `testAlignedTextsRejectsMalformed`：index 为 -1 或 >= expectedCount，断言抛错
- `testTranslateUsesAtMostThreeRequests`：注入 `client` 的 `DataTask` 计数，14 段 → 调用次数 ≤ 3（要求实现真的分 3 批而不是 14 次）

- [ ] **Step 2: 运行测试确认失败**

Run: `swift test --filter BatchTranslationTests`
Expected: FAIL，`BatchTranslation` 未定义

- [ ] **Step 3: 实现**

新建 `BatchTranslation.swift`。`prompt` 明确要求返回 `{"translations":[{"index":0,"text":"..."}]}`，并要求 index 与输入一一对应。`translate` 用 `chunked` 分批、每批 `client.chat(..., responseFormatJSON: true, timeout: 60)`，用 `alignedTexts` 校验后拼回完整数组；任一批失败则抛出（由调用方决定降级）。
改 `executeAPISegmentStreaming`：删掉 `message.paragraphs.enumerated().map { Task { fetchSingleParagraphTranslation } }`，改为一次 `try await BatchTranslation.translate(paragraphs: message.paragraphs.map(\.original), targetLang: targetLang, client: LLMClient(config: config))`；失败时按现有行为把每段回退为原文（保留 `catch { ... }` 的语义），摘要任务与回调签名不变。

- [ ] **Step 4: 运行测试确认通过**

Run: `swift test --filter BatchTranslationTests && swift build`
Expected: 6 个测试 PASS 且 `swift build` 成功

- [ ] **Step 5: Commit**

提交 `BatchTranslation.swift`、`BatchTranslationTests.swift` 与 `TranslationService.swift`（模板见 Global Constraints）。

---

### Task 4: 打字机节奏封顶

**Files:**
- Create: `Sources/MailTranslatorHUD/Services/TypewriterPlan.swift`
- Create: `Tests/MailTranslatorHUDTests/TypewriterPlanTests.swift`
- Modify: `Sources/MailTranslatorHUD/Services/TranslationService.swift:384-400`（`onParagraphChunk` 回放循环）

**Interfaces:**
- Consumes: 无
- Produces:
  - `public struct TypewriterPlan: Sendable, Equatable` with `public let chunkSize: Int`、`public let delayNanos: UInt64`、`public var estimatedDurationNanos: UInt64`、`public static func make(characterCount: Int) -> TypewriterPlan`
  - 固定常量：`delayNanos = 10_000_000`（10ms）、单段最多 150 个 chunk

- [ ] **Step 1: 写失败测试**

`TypewriterPlanTests.swift` 中写：
- `testShortTextEmitsOneCharAtATime`：`characterCount = 10` → `chunkSize == 1`
- `testBoundaryAt150`：`150` → `1`；`151` → `2`
- `testLongTextCapsAtOnePointFiveSeconds`：`3000` → `chunkSize == 20`，`estimatedDurationNanos <= 1_500_000_000`
- `testEmptyText`：`0` → `chunkSize == 1`、`estimatedDurationNanos == 0`

- [ ] **Step 2: 运行测试确认失败**

Run: `swift test --filter TypewriterPlanTests`
Expected: FAIL，`TypewriterPlan` 未定义

- [ ] **Step 3: 实现**

新建 `TypewriterPlan.swift`：`chunkSize = max(1, Int(ceil(Double(characterCount) / 150.0)))`，`estimatedDurationNanos = characterCount == 0 ? 0 : UInt64(ceil(Double(characterCount)/Double(chunkSize))) * delayNanos`。
把回放循环从逐 `Character` 改成按 `chunkSize` 切块后整块回调，每次 `Task.sleep(nanoseconds: plan.delayNanos)`；段落间 60ms 间隔保留。

- [ ] **Step 4: 运行测试确认通过**

Run: `swift test --filter TypewriterPlanTests && swift build`
Expected: 4 个测试 PASS，`swift build` 成功

- [ ] **Step 5: Commit**

提交本 Task 三个文件（模板见 Global Constraints）。

---

### Task 5: AppleTranslationService（可测部分）

**Files:**
- Create: `Sources/MailTranslatorHUD/Services/AppleTranslationService.swift`
- Create: `Tests/MailTranslatorHUDTests/AppleTranslationServiceTests.swift`

**Interfaces:**
- Consumes: `TargetLanguage`（`Models/AppSettings.swift`）
- Produces（全部标 `@available(macOS 15.0, *)`）:
  - `public enum AppleTranslationAvailability { case ready, needsDownload, unsupported; public static func from(_ status: LanguageAvailability.Status) -> AppleTranslationAvailability }`
  - `public struct IdentifiedText: Sendable { public let identifier: String; public let text: String; public init(identifier: String, text: String) }`
  - `public static func locale(for target: TargetLanguage) -> Locale.Language`
  - `public static func align(_ items: [IdentifiedText], expectedCount: Int) throws -> [String]`
  - `public static func isSupportedStatus(_ availability: AppleTranslationAvailability) -> Bool`
  - `public func translate(_ texts: [String], target: TargetLanguage, session: TranslationSession) async throws -> [String]`

- [ ] **Step 1: 写失败测试**

`AppleTranslationServiceTests.swift` 顶部 `#if canImport(Translation)`；写：
- `testLocaleMapping`：`.zhHans → Locale.Language(identifier: "zh-Hans")`，`.en/.ja/.ko/.fr/.de/.es` 全部有对应 identifier
- `testAlignOutOfOrder`：`[IdentifiedText("2","三"),("0","一"),("1","二")]` → `["一","二","三"]`
- `testAlignMissingThrows` + `testAlignExtraThrows`
- `testIsSupportedStatus`：`ready == true`、`needsDownload == true`、`unsupported == false`
- `testAvailabilityFromStatus`：`LanguageAvailability.Status.installed → ready`、`.supported → needsDownload`、`.unsupported → unsupported`

- [ ] **Step 2: 运行测试确认失败**

Run: `swift test --filter AppleTranslationServiceTests`
Expected: FAIL，`AppleTranslationService` 未定义

- [ ] **Step 3: 实现**

新建 `AppleTranslationService.swift`。`translate` 用 `TranslationSession.Request(sourceText:clientIdentifier:)`，`clientIdentifier` 设为 `"\(index)"`；调用 `session.translations(from:)`（文档保证响应顺序与请求一致，但仍用 `align` 按 identifier 归位），把 `Response.targetText` 映射回 `[String]`；数量不符或 identifier 缺失抛错。
**注意**：不要使用 `TranslationSession(installedSource:target:)` 直接构造——`translations(from:)` 文档说明它可以在语言未安装时请求下载并在 UI 中显示进度，直接构造反而要求语言已安装。

- [ ] **Step 4: 运行测试确认通过**

Run: `swift test --filter AppleTranslationServiceTests`
Expected: 5 个测试 PASS（本机 macOS 27，`canImport(Translation)` 成立；低版本自动跳过）

- [ ] **Step 5: Commit**

提交本 Task 两个文件（模板见 Global Constraints）。

---

### Task 6: 接入系统 provider、会话宿主与回退

**Files:**
- Modify: `Sources/MailTranslatorHUD/Models/AppSettings.swift:4-30,101-112`
- Modify: `Sources/MailTranslatorHUD/Views/SettingsView.swift:29-38,87,189`
- Create: `Sources/MailTranslatorHUD/Views/TranslationSessionHostView.swift`
- Create: `Sources/MailTranslatorHUD/Services/AppleTranslationSessionStore.swift`
- Modify: `Sources/MailTranslatorHUD/App/AppDelegate.swift`（持有一个生命周期内不关闭的 1×1 隐藏 NSWindow 作为会话宿主）
- 不修改 HUDContentView 的显隐逻辑（HUD 会消失，绝不能当会话宿主）
- Modify: `Sources/MailTranslatorHUD/Services/TranslationService.swift:230-303`（分派）
- Create: `Tests/MailTranslatorHUDTests/EngineResolutionTests.swift`

**Interfaces:**
- Consumes: `AppleTranslationService`（Task 5）、`LLMClient`（Task 2）、`BatchTranslation`（Task 3）
- Produces:
  - `public enum TranslationEngine: Sendable, Equatable { case appleSystem, llm, agyCLI, mock }`
  - `public static func resolveEngine(provider: TranslationProvider, apiKey: String, appleAvailable: Bool) -> TranslationEngine`
  - `public actor AppleTranslationSessionStore` with `func store(_ session: TranslationSession)`, `func current() -> TranslationSession?`，内部维护 `generation: Int`；每次 `store` 自增，返回时只交出当前 generation 的 session
  - `public struct TranslationSessionHostView: View` with `public init(target: TargetLanguage)`

- [ ] **Step 1: 写失败测试**

`EngineResolutionTests.swift` 中写：
- `testAppleEngineWhenAvailable`：`.appleSystem` + `appleAvailable: true` → `.appleSystem`
- `testFallsBackToLLMWhenSystemUnavailable`：`.appleSystem` + `appleAvailable: false` + 有 key → `.llm`
- `testFallsBackToMockWithoutKey`：`.appleSystem` + 不可用 + 空 key → `.mock`
- `testAgyAndMockProviders`：`.agyCLI` → `.agyCLI`；`.mock` → `.mock`
- `testLLMProvidersUseLLM`：`.deepseek/.openai/.custom` + 有 key → `.llm`

- [ ] **Step 2: 运行测试确认失败**

Run: `swift test --filter EngineResolutionTests`
Expected: FAIL，`resolveEngine` 未定义

- [ ] **Step 3: 实现**

1. `AppSettings.TranslationProvider` 增加 `case appleSystem = "Apple 系统翻译（离线·macOS 26+）"`；`defaultBaseURL` / `defaultModel` 返回空串与 `"system-on-device"`。默认 provider 仍是 `.deepseek`，不改。
2. `SettingsView` 的 `ForEach(TranslationProvider.allCases)` 在 `macOS < 26` 时过滤掉 `.appleSystem`；两处 `settings.provider != .mock` 的 API Key 区块改成只对 `.deepseek/.openai/.custom` 显示。
3. 新建 `AppleTranslationSessionStore`（actor）与 `TranslationSessionHostView`（`Color.clear.frame(width: 0, height: 0).translationTask(source: nil, target: locale) { session in await store.store(session) }`）。在 `AppDelegate` 里创建一个 1×1、`alphaValue = 0`、`ignoresMouseEvents = true` 的 `NSWindow`，用 `NSHostingView(rootView: TranslationSessionHostView(...))` 装进去并 `orderFront`；强引用持有到 App 退出，绝不在 Mail 隐藏/退出时关掉。目标语言变化时 `translationTask` 会给新 session，store 自增 generation，旧 session 一律判失效（Apple 文档：用过期的 session 会 fatalError）。
4. `TranslationService.translateEmailSegmentStreaming` 开头用 `resolveEngine` 决定引擎：`.appleSystem` 时从 store 取 session，取不到就按 `LanguageAvailability.status(from:to:)` 判 `appleAvailable` 再分派；系统翻译失败（抛错/用户取消下载）统一回退 LLM 路径，并把 fingerprint 的 provider 记为实际使用的引擎。
5. `isChineseText` 中文直出与缓存前置拦截保持原顺序不变。

- [ ] **Step 4: 运行测试确认通过**

Run: `swift test && swift build`
Expected: 全部测试 PASS，`swift build` 成功；`./Scripts/build_app.sh` 产出 `MailTranslatorHUD.app` 且 Info.plist 版本不变

- [ ] **Step 5: 人工冒烟（不可自动化）**

Run: `open MailTranslatorHUD.app`，在 Mail 选一封英文邮件按 ⌥+T；分别在设置里切 DeepSeek 与 Apple 系统翻译各跑一次。Expected: 两种 provider 都能出双语对照；切模型后重看同一封邮件会重新翻译（不命中旧缓存）；长段落不再出现几十秒打字机；关掉 Mail 再打开、切换目标语言后继续翻译均不崩溃。

- [ ] **Step 6: Commit**

提交本 Task 七个文件（模板见 Global Constraints）。

---

## Self-Review 记录

- **Spec 覆盖**：P0 五条（系统翻译 provider、批量请求、打字机封顶、缓存键、LLMClient 抽取）分别落在 Task 5/6、3、4、1、2，无遗漏。P1/P2 按 Scope note 另起计划。
- **类型一致性**：`TranslationFingerprint`（Task 1）→ 缓存调用点；`LLMClient`/`ChatMessage`（Task 2）→ `BatchTranslation.translate`（Task 3）；`IdentifiedText`/`AppleTranslationAvailability`（Task 5）→ Task 6 分派；`TranslationEngine`（Task 6）只在 Task 6 内使用。无跨 Task 命名冲突。
- **Review Focus**：五类输入各有对应测试（见上方清单），无空项。
- **比例**：计划只写决策、签名、测试断言与命令，未抄写实现体。
