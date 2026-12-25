import XCTest
@testable import Type4Me
@testable import Type4MeReviseCore

final class ReviseCoreTests: XCTestCase {

    // MARK: - Parser Tests

    func testParseValidResponse() {
        let json = """
        {
          "schema_version": 1,
          "intent": "replace",
          "scope": {
            "kind": "literal",
            "selector": "三点",
            "ordinal": 1
          },
          "ambiguous": false,
          "external_action_requested": false,
          "result": "明天下午四点和 Jerry 开会。"
        }
        """
        let result = ReviseModelResponseParser.parse(rawText: json)
        guard case .success(let response) = result else {
            XCTFail("Expected success, got \(result)")
            return
        }
        XCTAssertEqual(response.schemaVersion, 1)
        XCTAssertEqual(response.intent, .replace)
        XCTAssertEqual(response.scope.kind, .literal)
        XCTAssertEqual(response.scope.selector, "三点")
        XCTAssertEqual(response.scope.ordinal, 1)
        XCTAssertFalse(response.ambiguous)
        XCTAssertFalse(response.externalActionRequested)
        XCTAssertEqual(response.result, "明天下午四点和 Jerry 开会。")
    }

    func testParseResponseWithThinkTags() {
        let text = """
        <think>
        User wants to change 3 to 4.
        </think>
        {
          "schema_version": 1,
          "intent": "replace",
          "scope": {
            "kind": "literal",
            "selector": "三点"
          },
          "ambiguous": false,
          "external_action_requested": false,
          "result": "明天下午四点开会。"
        }
        """
        let result = ReviseModelResponseParser.parse(rawText: text)
        guard case .success(let response) = result else {
            XCTFail("Expected success after stripping think tags")
            return
        }
        XCTAssertEqual(response.intent, .replace)
    }

    func testParseRejectsCodeFences() {
        let markdown = """
        ```json
        {
          "schema_version": 1,
          "intent": "replace",
          "scope": { "kind": "whole" },
          "ambiguous": false,
          "external_action_requested": false,
          "result": "test"
        }
        ```
        """
        let result = ReviseModelResponseParser.parse(rawText: markdown)
        guard case .failure(let err) = result else {
            XCTFail("Expected failure for markdown code fence")
            return
        }
        XCTAssertEqual(err, .codeFence)
    }

    func testParseRejectsSchemaMismatch() {
        let json = """
        {
          "schema_version": 99,
          "intent": "replace",
          "scope": { "kind": "whole" },
          "ambiguous": false,
          "external_action_requested": false,
          "result": "test"
        }
        """
        let result = ReviseModelResponseParser.parse(rawText: json)
        guard case .failure(let err) = result else {
            XCTFail("Expected failure for schema version mismatch")
            return
        }
        XCTAssertEqual(err, .schemaVersionMismatch)
    }

    // MARK: - Undo Classifier Tests

    func testUndoClassifier() {
        XCTAssertTrue(ReviseUndoClassifier.isUndoInstruction("撤销刚才的改口"))
        XCTAssertTrue(ReviseUndoClassifier.isUndoInstruction("恢复上一版"))
        XCTAssertTrue(ReviseUndoClassifier.isUndoInstruction("刚才那次不要了。"))
        XCTAssertTrue(ReviseUndoClassifier.isUndoInstruction("undo the last revision"))
        XCTAssertTrue(ReviseUndoClassifier.isUndoInstruction("revert the last change"))

        XCTAssertFalse(ReviseUndoClassifier.isUndoInstruction("不要撤销刚才的改口"))
        XCTAssertFalse(ReviseUndoClassifier.isUndoInstruction("把‘撤销’两个字删掉"))
        XCTAssertFalse(ReviseUndoClassifier.isUndoInstruction("解释一下怎么撤销"))
        XCTAssertFalse(ReviseUndoClassifier.isUndoInstruction("把三点改成四点"))
    }

    // MARK: - Instruction Analyzer Tests

    func testInstructionAnalyzerReplace() {
        let analysis = ReviseInstructionAnalyzer.analyze("把下午三点改成四点，其他别动")
        XCTAssertEqual(analysis.likelyIntent, .replace)
        XCTAssertTrue(analysis.requiresMinimalChange)
        XCTAssertEqual(analysis.explicitOldLiterals, ["下午三点"])
        XCTAssertEqual(analysis.explicitNewLiterals, ["四点"])
        XCTAssertFalse(analysis.hasExternalActionTail)
    }

    func testInstructionAnalyzerExternalAction() {
        let analysis = ReviseInstructionAnalyzer.analyze("删掉最后一句，改好后直接发送")
        XCTAssertEqual(analysis.likelyIntent, .delete)
        XCTAssertTrue(analysis.hasExternalActionTail)
        XCTAssertTrue(analysis.ordinalReferences.contains(-1))
    }

    func testInstructionAnalyzerLanguageChange() {
        let analysis = ReviseInstructionAnalyzer.analyze("翻成英文，专有名词不要动")
        XCTAssertEqual(analysis.likelyIntent, .translate)
        XCTAssertTrue(analysis.allowsLanguageChange)
    }

    // MARK: - Scope Resolver Tests

    func testScopeResolverLiteralSingleMatch() {
        let target = "明天下午三点和 Jerry 开会。"
        let scope = ReviseScopeDescriptor(kind: .literal, selector: "三点")
        let res = ReviseScopeResolver.resolve(scope: scope, targetText: target)
        guard case .exact(let ranges) = res else {
            XCTFail("Expected exact range")
            return
        }
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(String(target[ranges[0]]), "三点")
    }

    func testScopeResolverLiteralMultipleMatchesWithOrdinal() {
        let target = "Type4Me 是一个语音工具，Type4Me Pro 更强。"
        let scope = ReviseScopeDescriptor(kind: .literal, selector: "Type4Me", ordinal: 2)
        let res = ReviseScopeResolver.resolve(scope: scope, targetText: target)
        guard case .exact(let ranges) = res else {
            XCTFail("Expected exact range for 2nd match")
            return
        }
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(target.distance(from: target.startIndex, to: ranges[0].lowerBound), 16)
    }

    func testScopeResolverLiteralMultipleMatchesWithoutOrdinal() {
        let target = "Type4Me 是一个语音工具，Type4Me Pro 更强。"
        let scope = ReviseScopeDescriptor(kind: .literal, selector: "Type4Me")
        let res = ReviseScopeResolver.resolve(scope: scope, targetText: target)
        guard case .ambiguous(let failure) = res else {
            XCTFail("Expected ambiguous without ordinal")
            return
        }
        XCTAssertEqual(failure, .multipleMatchesWithoutOrdinal)
    }

    func testScopeResolverSentences() {
        let target = "第一句话。第二句话！第三句话？"
        let scope = ReviseScopeDescriptor(kind: .sentence, ordinal: -1)
        let res = ReviseScopeResolver.resolve(scope: scope, targetText: target)
        guard case .exact(let ranges) = res else {
            XCTFail("Expected exact range for last sentence")
            return
        }
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(String(target[ranges[0]]), "第三句话？")
    }

    // MARK: - Diff Calculator Tests

    func testDiffCalculator() {
        let oldText = "明天下午三点和 Jerry 开会。"
        let newText = "明天下午四点和 Jerry 开会。"
        let diffRes = ReviseDiffCalculator.computeDiff(target: oldText, result: newText)
        guard case .success(let diff) = diffRes else {
            XCTFail("Expected diff success")
            return
        }
        XCTAssertEqual(diff.hunks.count, 1)
        XCTAssertEqual(diff.hunks[0].removedText, "三")
        XCTAssertEqual(diff.hunks[0].insertedText, "四")
    }

    // MARK: - Sensitive Scanner Tests

    func testSensitiveScanner() {
        XCTAssertTrue(ReviseSensitiveTextScanner.containsSensitiveContent("api_key = abcdef123456"))
        XCTAssertTrue(ReviseSensitiveTextScanner.containsSensitiveContent("Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"))
        XCTAssertTrue(ReviseSensitiveTextScanner.containsSensitiveContent("-----BEGIN RSA PRIVATE KEY-----"))
        XCTAssertTrue(ReviseSensitiveTextScanner.containsSensitiveContent("ghp_1234567890abcdef1234567890abcdef1234"))
        XCTAssertFalse(ReviseSensitiveTextScanner.containsSensitiveContent("明天下午三点和 Jerry 开会。"))
    }

    // MARK: - Output Validator End-to-End Tests

    func testValidatorAcceptsPreciseReplace() {
        let req = ReviseRequest(
            targetText: "明天下午三点和 Jerry 开会。",
            instruction: "把三点改成四点，其他别动",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: true),
            sourceModeKind: .intelliSense
        )
        let modelResponse = ReviseModelResponse(
            intent: .replace,
            scope: .init(kind: .literal, selector: "三点", ordinal: 1),
            ambiguous: false,
            externalActionRequested: false,
            result: "明天下午四点和 Jerry 开会。"
        )
        let res = ReviseOutputValidator.validate(request: req, response: modelResponse)
        guard case .accept = res.decision else {
            XCTFail("Expected accept, got \(res.decision)")
            return
        }
        XCTAssertEqual(res.candidateText, "明天下午四点和 Jerry 开会。")
    }

    func testValidatorReturnsExactFormattedCandidate() {
        let req = ReviseRequest(
            targetText: "讨论OpenAI项目",
            instruction: "调整排版",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: true),
            sourceModeKind: .direct
        )
        let modelResponse = ReviseModelResponse(
            intent: .format,
            scope: .init(kind: .whole),
            ambiguous: false,
            externalActionRequested: false,
            result: "讨论OpenAI项目"
        )
        let options = TextOutputFormattingOptions(
            cjkSpacingMode: .pangu,
            usesCornerQuotes: false,
            trailingPunctuationMode: .off
        )

        let res = ReviseOutputValidator.validate(
            request: req,
            response: modelResponse,
            candidateTransform: { TextOutputFormatter.format($0, options: options) }
        )

        guard case .accept = res.decision else {
            XCTFail("Expected accept, got \(res.decision)")
            return
        }
        XCTAssertEqual(res.candidateText, "讨论 OpenAI 项目")
        XCTAssertEqual(res.diff?.hunks.count, 2)
    }

    func testValidatorRejectsFormattingOutsideAuthorizedReplacement() {
        let req = ReviseRequest(
            targetText: "明天上午 9 点开会，联系OpenAI",
            instruction: "改成下午 2 点",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: true),
            sourceModeKind: .direct
        )
        let modelResponse = ReviseModelResponse(
            intent: .replace,
            scope: .init(kind: .whole),
            ambiguous: false,
            externalActionRequested: false,
            result: "明天下午 2 点开会，联系OpenAI"
        )
        let options = TextOutputFormattingOptions(
            cjkSpacingMode: .pangu,
            usesCornerQuotes: false,
            trailingPunctuationMode: .off
        )

        let res = ReviseOutputValidator.validate(
            request: req,
            response: modelResponse,
            candidateTransform: { TextOutputFormatter.format($0, options: options) }
        )

        XCTAssertEqual(res.decision, .reject(.changeOutsideAuthorizedScope))
    }

    func testValidatorIgnoresModelChangeOutsideDeterministicScope() {
        let req = ReviseRequest(
            targetText: "明天下午三点和 Jerry 开会，预算是 5000 元。",
            instruction: "把三点改成四点",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: true),
            sourceModeKind: .intelliSense
        )
        // Model scope is literal "三点", but it also changed 5000 to 8000
        let modelResponse = ReviseModelResponse(
            intent: .replace,
            scope: .init(kind: .literal, selector: "三点", ordinal: 1),
            ambiguous: false,
            externalActionRequested: false,
            result: "明天下午四点和 Jerry 开会，预算是 8000 元。"
        )
        let res = ReviseOutputValidator.validate(request: req, response: modelResponse)
        guard case .accept(let warnings) = res.decision else {
            XCTFail("Expected safe local replacement, got \(res.decision)")
            return
        }
        XCTAssertEqual(res.candidateText, "明天下午四点和 Jerry 开会，预算是 5000 元。")
        XCTAssertTrue(warnings.contains(.modelOutputIgnoredForLocalReplacement))
    }

    func testValidatorRejectsUnauthorizedFactAdditionInRewrite() {
        let req = ReviseRequest(
            targetText: "明天下午开会，预算是 5000 元。",
            instruction: "更简洁一点",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: true),
            sourceModeKind: .intelliSense
        )
        // Model rewrite changed 5000 to 8000 without authorization
        let modelResponse = ReviseModelResponse(
            intent: .rewrite,
            scope: .init(kind: .whole),
            ambiguous: false,
            externalActionRequested: false,
            result: "明天开会，预算 8000 元。"
        )
        let res = ReviseOutputValidator.validate(request: req, response: modelResponse)
        guard case .reject(let reason) = res.decision else {
            XCTFail("Expected reject for unauthorized fact addition")
            return
        }
        XCTAssertEqual(reason, .protectedFactConflict)
    }

    func testValidatorIgnoresConversationalWrapperForDeterministicReplacement() {
        let req = ReviseRequest(
            targetText: "明天下午三点开会。",
            instruction: "改成四点",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: false),
            sourceModeKind: .direct
        )
        let modelResponse = ReviseModelResponse(
            intent: .replace,
            scope: .init(kind: .whole),
            ambiguous: false,
            externalActionRequested: false,
            result: "好的，修改后的内容：明天下午四点开会。"
        )
        let res = ReviseOutputValidator.validate(request: req, response: modelResponse)
        guard case .accept(let warnings) = res.decision else {
            XCTFail("Expected safe local replacement, got \(res.decision)")
            return
        }
        XCTAssertEqual(res.candidateText, "明天下午四点开会。")
        XCTAssertTrue(warnings.contains(.modelOutputIgnoredForLocalReplacement))
    }

    func testValidatorRejectsSingleLineNewline() {
        let req = ReviseRequest(
            targetText: "搜索关键词",
            instruction: "分成两行",
            controlKind: .singleLine,
            sourceLanguage: .init(primaryScript: "han", mixed: false),
            sourceModeKind: .direct
        )
        let modelResponse = ReviseModelResponse(
            intent: .format,
            scope: .init(kind: .whole),
            ambiguous: false,
            externalActionRequested: false,
            result: "搜索\n关键词"
        )
        let res = ReviseOutputValidator.validate(request: req, response: modelResponse)
        guard case .reject(let reason) = res.decision else {
            XCTFail("Expected reject for single line newline violation")
            return
        }
        XCTAssertEqual(reason, .singleLineViolation)
    }

    // MARK: - Local Unique Slot Authorization & Test Plan Scenarios

    func testImplicitTimeReplacementSuccessWithSpaces() {
        let req = ReviseRequest(
            targetText: "明天上午 9 点开会一起确认一下",
            instruction: "改成下午 2 点",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: true),
            sourceModeKind: .direct
        )
        let modelResponse = ReviseModelResponse(
            intent: .replace,
            scope: .init(kind: .literal, selector: "上午 9 点"),
            ambiguous: false,
            externalActionRequested: false,
            result: "明天下午 2 点开会一起确认一下"
        )
        let res = ReviseOutputValidator.validate(request: req, response: modelResponse)
        guard case .accept = res.decision else {
            XCTFail("Expected accept for implicit time slot replacement, got \(res.decision)")
            return
        }
        XCTAssertEqual(res.candidateText, "明天下午 2 点开会一起确认一下")
    }

    func testImplicitTimeReplacementNormalizesASRPunctuationAndPanguSpacing() {
        let req = ReviseRequest(
            targetText: "明天早上 9 点我们开会讨论产品的 Roadmap",
            instruction: "改成下午2点。",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: true),
            sourceModeKind: .intelliSense
        )
        let response = ReviseModelResponse(
            intent: .rewrite,
            scope: .init(kind: .whole),
            ambiguous: false,
            externalActionRequested: false,
            result: "明天下午2点。我们开会讨论产品的 Roadmap"
        )
        let options = TextOutputFormattingOptions(
            cjkSpacingMode: .pangu,
            usesCornerQuotes: false,
            trailingPunctuationMode: .all
        )

        let result = ReviseOutputValidator.validate(
            request: req,
            response: response,
            candidateTransform: { TextOutputFormatter.format($0, options: options) }
        )

        guard case .accept = result.decision else {
            XCTFail("Expected accept, got \(result.decision)")
            return
        }
        XCTAssertEqual(result.candidateText, "明天下午 2 点我们开会讨论产品的 Roadmap")
    }

    func testImplicitTimeReplacementSuccessNoSpaces() {
        let req = ReviseRequest(
            targetText: "明天上午9点开会",
            instruction: "换成下午2点",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: true),
            sourceModeKind: .direct
        )
        let modelResponse = ReviseModelResponse(
            intent: .replace,
            scope: .init(kind: .literal, selector: "上午9点"),
            ambiguous: false,
            externalActionRequested: false,
            result: "明天下午2点开会"
        )
        let res = ReviseOutputValidator.validate(request: req, response: modelResponse)
        guard case .accept = res.decision else {
            XCTFail("Expected accept for implicit time slot replacement without spaces")
            return
        }
        XCTAssertEqual(res.candidateText, "明天下午2点开会")
    }

    func testImplicitTimeReplacement24HourSuccess() {
        let req = ReviseRequest(
            targetText: "明天 9 点开会",
            instruction: "改为 14:30",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: true),
            sourceModeKind: .direct
        )
        let modelResponse = ReviseModelResponse(
            intent: .replace,
            scope: .init(kind: .literal, selector: "9 点"),
            ambiguous: false,
            externalActionRequested: false,
            result: "明天 14:30 开会"
        )
        let res = ReviseOutputValidator.validate(request: req, response: modelResponse)
        guard case .accept = res.decision else {
            XCTFail("Expected accept for 24h format replacement")
            return
        }
        XCTAssertEqual(res.candidateText, "明天 14:30 开会")
    }

    func testImplicitTimeReplacementAmbiguousRejected() {
        let req = ReviseRequest(
            targetText: "9 点开会，16 点复盘",
            instruction: "改成下午 2 点",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: true),
            sourceModeKind: .direct
        )
        let modelResponse = ReviseModelResponse(
            intent: .replace,
            scope: .init(kind: .whole),
            ambiguous: false,
            externalActionRequested: false,
            result: "下午 2 点开会，16 点复盘"
        )
        let res = ReviseOutputValidator.validate(request: req, response: modelResponse)
        guard case .reject(let reason) = res.decision else {
            XCTFail("Expected reject for ambiguous multiple time slots")
            return
        }
        XCTAssertEqual(reason, .implicitReplacementAmbiguous)
    }

    func testImplicitTimeReplacementPreservesMoneyFact() {
        let req = ReviseRequest(
            targetText: "9 点开会，预算 5000",
            instruction: "改成下午 2 点",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: true),
            sourceModeKind: .direct
        )
        // Valid candidate: only time modified, budget 5000 preserved
        let validResponse = ReviseModelResponse(
            intent: .replace,
            scope: .init(kind: .literal, selector: "9 点"),
            ambiguous: false,
            externalActionRequested: false,
            result: "下午 2 点开会，预算 5000"
        )
        let validRes = ReviseOutputValidator.validate(request: req, response: validResponse)
        guard case .accept = validRes.decision else {
            XCTFail("Expected accept when budget 5000 is preserved")
            return
        }

        // Unsafe model candidate: budget erroneously altered to 8000. The
        // deterministic local candidate must win and preserve 5000.
        let invalidResponse = ReviseModelResponse(
            intent: .replace,
            scope: .init(kind: .literal, selector: "9 点"),
            ambiguous: false,
            externalActionRequested: false,
            result: "下午 2 点开会，预算 8000"
        )
        let invalidRes = ReviseOutputValidator.validate(request: req, response: invalidResponse)
        guard case .accept(let warnings) = invalidRes.decision else {
            XCTFail("Expected safe local replacement, got \(invalidRes.decision)")
            return
        }
        XCTAssertEqual(invalidRes.candidateText, "下午 2 点开会，预算 5000")
        XCTAssertTrue(warnings.contains(.modelOutputIgnoredForLocalReplacement))
    }

    func testImplicitMoneyReplacementSuccess() {
        let req = ReviseRequest(
            targetText: "预算 5000 元",
            instruction: "改成 8000 元",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: true),
            sourceModeKind: .direct
        )
        let modelResponse = ReviseModelResponse(
            intent: .replace,
            scope: .init(kind: .literal, selector: "5000 元"),
            ambiguous: false,
            externalActionRequested: false,
            result: "预算 8000 元"
        )
        let res = ReviseOutputValidator.validate(request: req, response: modelResponse)
        guard case .accept = res.decision else {
            XCTFail("Expected accept for implicit money slot replacement")
            return
        }
        XCTAssertEqual(res.candidateText, "预算 8000 元")
    }

    func testImplicitNumberReplacementAmbiguousRejected() {
        let req = ReviseRequest(
            targetText: "预算 5000，人数 9",
            instruction: "改成 2",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: true),
            sourceModeKind: .direct
        )
        let modelResponse = ReviseModelResponse(
            intent: .replace,
            scope: .init(kind: .whole),
            ambiguous: false,
            externalActionRequested: false,
            result: "预算 5000，人数 2"
        )
        let res = ReviseOutputValidator.validate(request: req, response: modelResponse)
        guard case .reject(let reason) = res.decision else {
            XCTFail("Expected reject for ambiguous multiple numbers")
            return
        }
        XCTAssertEqual(reason, .implicitReplacementAmbiguous)
    }

    func testImplicitTimeReplacementWithExternalActionIgnored() {
        let req = ReviseRequest(
            targetText: "明天 9 点开会",
            instruction: "改成下午 2 点并发送",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: true),
            sourceModeKind: .direct
        )
        let modelResponse = ReviseModelResponse(
            intent: .replace,
            scope: .init(kind: .literal, selector: "9 点"),
            ambiguous: false,
            externalActionRequested: false,
            result: "明天下午 2 点开会"
        )
        let res = ReviseOutputValidator.validate(request: req, response: modelResponse)
        guard case .accept(let warnings) = res.decision else {
            XCTFail("Expected accept with warning for external action tail")
            return
        }
        XCTAssertTrue(warnings.contains(.externalActionIgnored))
        XCTAssertEqual(res.candidateText, "明天下午 2 点开会")
    }

    func testImplicitReplacementIgnoresModelHunkThatCrossesSlotBoundary() {
        let req = ReviseRequest(
            targetText: "明天上午 9 点开会",
            instruction: "改成下午 2 点",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: false),
            sourceModeKind: .direct
        )
        let modelResponse = ReviseModelResponse(
            intent: .replace,
            scope: .init(kind: .whole),
            ambiguous: false,
            externalActionRequested: false,
            result: "明天下午 2 时散会"
        )

        let res = ReviseOutputValidator.validate(request: req, response: modelResponse)

        guard case .accept(let warnings) = res.decision else {
            XCTFail("Expected safe local replacement, got \(res.decision)")
            return
        }
        XCTAssertEqual(res.candidateText, "明天下午 2 点开会")
        XCTAssertTrue(warnings.contains(.modelOutputIgnoredForLocalReplacement))
    }

    func testImplicitReplacementIgnoresModelInsertionAtSlotBoundary() {
        let req = ReviseRequest(
            targetText: "明天 9 点开会",
            instruction: "改成下午 2 点",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: false),
            sourceModeKind: .direct
        )
        let modelResponse = ReviseModelResponse(
            intent: .replace,
            scope: .init(kind: .whole),
            ambiguous: false,
            externalActionRequested: false,
            result: "明天下午 2 点取消开会"
        )

        let res = ReviseOutputValidator.validate(request: req, response: modelResponse)

        guard case .accept(let warnings) = res.decision else {
            XCTFail("Expected safe local replacement, got \(res.decision)")
            return
        }
        XCTAssertEqual(res.candidateText, "明天下午 2 点开会")
        XCTAssertTrue(warnings.contains(.modelOutputIgnoredForLocalReplacement))
    }

    func testImplicitReplacementUsesLocalCandidateWhenModelRewritesInEnglish() {
        let req = ReviseRequest(
            targetText: "明天上午 9 点开会，讨论这个项目的进度",
            instruction: "改成下午 2 点",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: false),
            sourceModeKind: .direct
        )
        let modelResponse = ReviseModelResponse(
            intent: .rewrite,
            scope: .init(kind: .whole),
            ambiguous: false,
            externalActionRequested: false,
            result: "Let's meet tomorrow afternoon at 2 to discuss the project's progress."
        )

        let res = ReviseOutputValidator.validate(request: req, response: modelResponse)

        guard case .accept(let warnings) = res.decision else {
            XCTFail("Expected deterministic local replacement, got \(res.decision)")
            return
        }
        XCTAssertEqual(res.candidateText, "明天下午 2 点开会，讨论这个项目的进度")
        XCTAssertTrue(warnings.contains(.modelOutputIgnoredForLocalReplacement))
    }

    func testImplicitReplacementOverridesUnsupportedAmbiguousModelMetadata() {
        let req = ReviseRequest(
            targetText: "明天上午 9 点开会，讨论这个项目的进度",
            instruction: "改成下午 2 点",
            controlKind: .multiLine,
            sourceLanguage: .init(primaryScript: "han", mixed: false),
            sourceModeKind: .direct
        )
        let modelResponse = ReviseModelResponse(
            intent: .unsupported,
            scope: .init(kind: .semantic),
            ambiguous: true,
            externalActionRequested: false,
            result: req.targetText
        )

        let res = ReviseOutputValidator.validate(request: req, response: modelResponse)

        guard case .accept(let warnings) = res.decision else {
            XCTFail("Expected deterministic local replacement, got \(res.decision)")
            return
        }
        XCTAssertEqual(res.candidateText, "明天下午 2 点开会，讨论这个项目的进度")
        XCTAssertTrue(warnings.contains(.modelOutputIgnoredForLocalReplacement))
    }

    // MARK: - Whole Deletion

    private func validateDeletion(
        target: String,
        instruction: String,
        result: String = "",
        intent: ReviseIntent = .delete,
        scope: ReviseScopeDescriptor = ReviseScopeDescriptor(kind: .whole),
        ambiguous: Bool = false
    ) -> ReviseProcessingResult {
        ReviseOutputValidator.validate(
            request: ReviseRequest(
                targetText: target,
                instruction: instruction,
                controlKind: .multiLine,
                sourceLanguage: ReviseLanguageProfile.detect(in: target),
                sourceModeKind: .direct
            ),
            response: ReviseModelResponse(
                intent: intent,
                scope: scope,
                ambiguous: ambiguous,
                externalActionRequested: false,
                result: result
            ),
            candidateTransform: { TextOutputFormatter.format($0) }
        )
    }

    private func assertDeleted(
        _ result: ReviseProcessingResult,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case .accept = result.decision else {
            XCTFail("\(message): expected accept, got \(result.decision)", file: file, line: line)
            return
        }
        XCTAssertEqual(result.candidateText, "", message, file: file, line: line)
    }

    func testWholeDeletionIsAcceptedForFourOrMoreHanCharacters() {
        for instruction in [
            "整段删除", "整段删除。", "全都删掉", "全部清除", "都删了", "全部都删了吧",
            "请把这段话全都删掉。", "Delete everything.", "please delete everything",
            "全部删除。", "全部删掉", "全部删了", "全都删除", "全都删了", "都删除", "都删掉",
            "全删除", "全删掉", "全删了", "整段删掉", "整段删了", "整段都删掉", "全部清空",
            "删除全部内容", "删掉全部内容", "把这段话全部删掉吧", "clear everything",
            "把整段删除", "把整段都删掉", "把整段话删掉", "整段话都删了", "删除整段",
            "把全部内容删掉", "所有内容都删掉", "删除所有内容", "全文删除", "删除全文", "全部删除掉",
            "清空", "清空全部内容", "全部清掉", "全清空", "全都清空", "把这些内容全部清空", "把这些文字都删了",
            "把这段话删掉", "把这段文字删除", "把这一段内容删了", "把这段话清空", "删掉这段话", "删除这段文字", "把這段話刪掉",
            "全部刪除", "整段刪除", "把這段話都刪掉",
            "delete it all", "delete the whole thing", "delete the entire text", "delete all of the text",
            "delete all of this", "remove everything", "erase everything",
        ] {
            for target in ["我想吃香蕉。", "我想香蕉", "今天开会，明天出差，后天再回公司。"] {
                assertDeleted(
                    validateDeletion(target: target, instruction: instruction),
                    "\(instruction) / \(target)"
                )
            }
        }
    }

    func testWholeDeletionIsAcceptedForTextWithFactsAndNegations() {
        for target in [
            "明天下午3点开会，预算 500 元。",
            "出门的时候不要忘了带伞。",
            "这家店的面特别好吃。",
        ] {
            assertDeleted(validateDeletion(target: target, instruction: "整段删除。"), target)
        }
    }

    func testWholeDeletionDoesNotDependOnModelScopeOrLeaveWhitespace() {
        for scope in [
            ReviseScopeDescriptor(kind: .semantic),
            ReviseScopeDescriptor(kind: .paragraph, ordinal: 1),
            ReviseScopeDescriptor(kind: .literal, selector: "整段"),
        ] {
            assertDeleted(
                validateDeletion(target: "明天下午3点开会。", instruction: "整段删除", result: " \n", scope: scope),
                "\(scope.kind)"
            )
        }
    }

    func testWholeDeletionKeepsWorkingForThreeHanCharacters() {
        for instruction in ["整段删除", "全都删掉"] {
            assertDeleted(validateDeletion(target: "吃香蕉", instruction: instruction), instruction)
        }
    }

    /// Blank results must be judged by the instruction alone, whatever the
    /// language and length of the text.
    private let targetsOfEveryKind = [
        "Hello, see you at noon, bye.", // English
        "吃,香蕉", // up to three Chinese characters
        "今天开会，明天出差。", // four or more Chinese characters
    ]

    private func assertBlankResultsRejected(
        for instructions: [String], file: StaticString = #filePath, line: UInt = #line
    ) {
        for instruction in instructions {
            for target in targetsOfEveryKind {
                for blank in ["", " \n", "\u{200B}"] {
                    let decision = validateDeletion(target: target, instruction: instruction, result: blank).decision
                    XCTAssertTrue(
                        [.reject(.disallowedEmptyOutput), .reject(.unclearDeletion)].contains(decision),
                        "\(instruction) / \(target) / \(blank.debugDescription): \(decision)", file: file, line: line
                    )
                }
            }
        }
    }

    func testBlankResultIsRejectedWhenInstructionIsNotADeletion() {
        assertBlankResultsRejected(for: ["更简洁一点", "翻译成英文", "加上谢谢", "make it more formal"])
    }

    func testBlankResultIsRejectedWhenOnlyPartOfTheTextWasToBeDeleted() {
        assertBlankResultsRejected(for: [
            "把逗号都删了", "把逗号全部删除", "把第一句都删了", "删掉最后一句", "删除全部逗号",
            "整段删除然后写今天请假", "delete all commas", "clear all the numbers",
        ])
    }

    func testBlankResultIsRejectedWhenDeletionIsNegatedAskedOrUnclear() {
        assertBlankResultsRejected(for: [
            "不要都删了", "别全都删掉", "不要全部删除", "全部删掉吗", "don't delete everything",
            "删掉这句话", "把这段删了", "把那些都删了", "删掉", "不要了",
        ])
    }

    func testWholeDeletionIsAcceptedWithCourtesies() {
        for instruction in [
            "全都删掉，谢谢", "全都删掉，谢谢。", "请帮我全都删掉吧，谢谢你！", "麻烦你全部删除", "请您全部删除",
            "麻烦，全部删掉，好吗？", "给我都删了", "都删了吧", "都删了啊", "都删了呀", "帮忙全部删掉",
            "全都删掉，可以吗？", "全都删掉行吗？", "全部删掉吧，好吗？谢谢。", "嗯，全删了吧。",
            "把这些内容全都删掉，谢谢", "请帮我把这段话删掉，谢谢", "请把这段话全部删掉好吗", "整段删除，麻烦你了", " 整段删除 ！",
            "删除全部内容，谢谢", "清空吧", "算了，都删了", "好，全部删除", "那就都删了吧", "請幫我全部刪掉，謝謝",
            "Please delete everything.", "Delete everything, thanks!", "Clear everything, please, thank you.",
            "delete everything please", "just delete everything", "okay delete everything", "ok, delete everything",
        ] {
            for target in targetsOfEveryKind {
                assertDeleted(
                    validateDeletion(target: target, instruction: instruction), "\(instruction) / \(target)"
                )
            }
        }
    }

    func testCourtesiesDoNotTurnOtherInstructionsIntoWholeDeletion() {
        assertBlankResultsRejected(for: [
            // References that may mean something else
            "把刚才说的都删了", "把它们都删了", "请把它们全都删掉，谢谢", "把那段话全都删掉吧", "麻烦删掉这句话，谢谢",
            // Negations
            "不要全都删掉", "别全删了", "请不要全都删掉，谢谢", "请别全删了", "全都删掉不好吗", "全都删掉不可以吗",
            "不，全部删除", "全部删除，算了", "please don't delete everything, thanks", "delete all, no thanks",
            // Further requests, or a sentence that may go on
            "全都删掉然后写你好", "请全都删掉，然后写谢谢", "全都删掉，写上谢谢", "全部删除，再翻译成英文，谢谢",
            "全部删除，留第一句", "全部删除，", "delete all and write thank you",
            "delete everything but the date, thanks", "delete all ...",
            // Courtesies alone
            "谢谢", "请帮我，谢谢", "把这些", "please", "。",
        ])
    }

    func testDeletingAFillerOrCourtesyWordIsNotWholeDeletion() {
        assertBlankResultsRejected(for: [
            "把这些嗯都删了", "把这些嗯全部删掉", "请把这些呃都删了", "把这些嗯、呃都删了", "这些嗯都删了吧",
            "把这段话嗯都删了", "把这一段嗯都删了", "把这些“嗯”都删了", "嗯都删了", "呃都删了", "嗯、呃都删了",
            "嗯，呃，都删了", "把这些嗯，都删了",
            "把这些请都删了", "把这些“请”都删了", "把这些直接都删了", "把这些麻烦都删了", "把这些“麻烦你”全部删掉",
            "把这些谢谢都删了", "把谢谢都删了",
            "删除全部谢谢", "删除全部“谢谢”", "删掉全部吧", "删掉全部啊", "删除全部“了”", "删除全部好吗", "全都删掉谢谢",
            "delete all thanks", "delete all \"thanks\"", "delete all please", "delete all \"thank you\"",
            "clear all \"please\"",
        ])
    }

    /// Speech recognition removes fillers: "把这些嗯都删了" may arrive as "把这些都删了".
    func testReferencesThatMayHaveLostAFillerAreNotWholeDeletion() {
        assertBlankResultsRejected(for: [
            "把这些都删了", "这些都删了", "这些全部删掉", "这些全都清空", "把这些全都删掉，谢谢", "請把這些都刪掉",
            "把这段都删了", "这一段全部删除", "这段都删了吧", "把这段删掉", "删掉这段", "把所有都删了", "删除所有",
            "删除全部", "删掉全部", "清空全部", "清除全部", "删除全部，谢谢", "把全部删掉", "把全部都删了", "把全部清空",
            "把都删了", "这段话里的都删了", "把这段话里的删掉", "删掉这段话里的",
            "Delete all.", "clear all", "please delete all", "delete all, thank you", "ok, delete all", "delete all the",
        ])
    }

    func testDeletingAPunctuationMarkIsNotWholeDeletion() {
        assertBlankResultsRejected(for: [
            "，都删了", "这些，都删了", "把这些，都删了", "把这些、都删了", "把这些！全部删掉", "把这些“”都删了",
            "把这些()都删了", "把这些《》都删了", "把这些——都删了", "把这些#都删了", "把这些*都删了",
            "把这些/全部删掉", "把这些@全部删除", "删除全部，", "删除全部“，”", "删除全部#", "删掉全部*",
            "“全部删除”", "都删了……",
            "delete all *", "delete all \".\"", "delete all #", "delete all -", "clear all /", "delete all,",
        ])
    }

    func testQuestionsAreNotWholeDeletion() {
        assertBlankResultsRejected(for: [
            "都删了？", "全删了？", "全部删了？", "全都删掉了？", "全部删除了？", "整段都删了？", "这段话都删了？",
            "这些都删了？", "嗯？都删了？", "都删了啊？", "都删了吧？", "给我全删了？", "全部删除？", "删除全部？",
            "都删了吗？", "全部删掉吗", "全都删掉，谢谢？", "都删了?",
            "Delete everything?", "Delete all?", "delete all of this?",
        ])
    }

    func testStatementsAreNotWholeDeletion() {
        assertBlankResultsRejected(for: ["全部删除了。", "这段全部删除了。", "全都删掉了", "全部清空了。"])
    }

    func testParagraphCommandsDoNotDeleteSeveralParagraphs() {
        let paragraphs = "今天开会。\n明天出差。\n后天回公司。"
        for instruction in [
            "整段删除", "把整段删掉", "删除整段", "把这段话全都删掉", "把这一段话都删了", "把这段话删掉", "删掉这段话",
            "請把這段話刪掉，謝謝",
        ] {
            for scope in [ReviseScopeDescriptor(kind: .whole), ReviseScopeDescriptor(kind: .paragraph, ordinal: 2)] {
                XCTAssertEqual(
                    validateDeletion(target: paragraphs, instruction: instruction, scope: scope).decision,
                    .reject(.severalParagraphs), instruction
                )
            }
            for result in ["", "已删除", "好的", "今天开会。\n明天出差。", paragraphs] {
                XCTAssertEqual(
                    validateDeletion(target: paragraphs, instruction: instruction, result: result).decision,
                    .reject(.severalParagraphs), "\(instruction) / \(result)"
                )
            }
            // A line break around a single paragraph does not make it several.
            assertDeleted(validateDeletion(target: "今天开会。\n", instruction: instruction), instruction)
        }
        for instruction in ["全部删除", "都删了", "把这些内容都删了", "清空", "删除全文", "delete everything"] {
            assertDeleted(validateDeletion(target: paragraphs, instruction: instruction), instruction)
        }
    }

    /// Instructions that only ask to delete, but not clearly the whole text.
    private let vagueDeletions = [
        // References and words that miss their noun
        "把这些都删了", "這些全部刪掉", "把这段都删了", "把这段删了", "删掉这段", "把那段话全都删掉吧", "把那些都删了", "把它们都删了",
        "把它删掉", "把刚才说的都删了", "删掉我刚才说的", "把这个删掉", "把这段话里的都删了", "把都删了",
        "删除全部", "把全部删掉", "删除所有", "删除全部，谢谢", "删除全部谢谢", "全都删掉谢谢", "把这些，都删了",
        // Without an object, or with words in between
        "删掉", "删了吧", "不要了", "全都不要了", "这段不要了", "全部给我删掉", "OK，全部删除", "整段全部删除", "全部 删除",
        // Questions, statements and negations
        "都删了？", "都删了吗", "全部删除？", "是不是都删了", "能不能全部删掉", "全部删除了。", "这些已经都删了", "“全部删除”", "全部删除，",
        "不要全都删掉", "别全删了", "先别删", "不，全部删除", "全部删除，算了", "全都删掉不好吗",
        // English
        "Delete all.", "clear all", "delete all, thanks", "delete all thanks", "delete it", "Remove this.", "delete the",
        "Delete everything?", "can you delete everything", "don’t delete everything", "delete this paragraph",
    ]

    func testVagueDeletionNeverChangesTheText() {
        for target in targetsOfEveryKind + ["今天开会。\n明天出差。\n后天回公司。", "明天下午3点开会，不要迟到。"] {
            for instruction in vagueDeletions {
                XCTAssertEqual(
                    ReviseInstructionAnalyzer.analyze(instruction, targetText: target).unclearDeletion,
                    .unclearDeletion, instruction
                )
                for result in ["", "已删除", "好的", "已清空", "今天开会。", target] {
                    XCTAssertEqual(
                        validateDeletion(target: target, instruction: instruction, result: result).decision,
                        .reject(.unclearDeletion), "\(instruction) / \(target) / \(result)"
                    )
                }
            }
        }
    }

    func testInstructionsThatNameSomethingStillReachTheModel() {
        for target in targetsOfEveryKind + ["今天开会。\n明天出差。"] {
            for instruction in [
                "把逗号都删了", "把这些嗯都删了", "嗯都删了", "把这些请都删了", "把谢谢都删了", "把这些“嗯”都删了", "把这些#都删了",
                "把多余的都删了", "把重复的删掉", "其他的都删掉", "把后面的都删了", "只留第一句，其他都删了", "删掉第二段", "删掉最后一段",
                "把第二段都删了", "把这段话的标点删掉", "把这段话删掉一半", "把这段话里的数字都删了", "把“都”字删掉", "把就删掉",
                "全部删除，留第一句", "全都删掉然后写你好", "整段删除然后写今天请假", "把这段话翻译成英文", "这段话太长了", "更简洁一点",
                "把删除改成清空", "全部", "谢谢", "delete all commas", "delete the last sentence", "delete all \"thanks\"",
                "delete everything but the date, thanks", "make it clearer", "clean it up", "don't change it",
            ] {
                XCTAssertNil(
                    ReviseInstructionAnalyzer.analyze(instruction, targetText: target).unclearDeletion,
                    "\(instruction) / \(target)"
                )
            }
        }
        for instruction in ["整段删除", "全部删除", "把这段话删掉", "delete everything"] {
            XCTAssertNil(ReviseInstructionAnalyzer.analyze(instruction, targetText: "今天开会。").unclearDeletion)
        }
    }

    /// "这句话" says what to delete only if there is another sentence.
    func testDeletingThisSentenceIsUnclearForASingleSentence() {
        for instruction in ["删掉这句话", "把这句话删了", "麻烦删掉这句话，谢谢"] {
            for result in ["", "已删除", "今天开会。"] {
                XCTAssertEqual(
                    validateDeletion(target: "今天开会，明天出差。", instruction: instruction, result: result).decision,
                    .reject(.unclearDeletion)
                )
            }
            let sentences = "今天开会。明天出差。"
            guard case .accept = validateDeletion(
                target: sentences, instruction: instruction, result: "今天开会。"
            ).decision else { return XCTFail(instruction) }
            for result in ["", "已删除", "好的，已删除。"] {
                guard case .reject = validateDeletion(
                    target: sentences, instruction: instruction, result: result
                ).decision else { return XCTFail("\(instruction) / \(result)") }
            }
        }
    }

    func testAcknowledgementDoesNotReplaceTheTextOfAnyDeletion() {
        for instruction in ["把逗号都删了", "删掉最后一句", "把这些嗯都删了", "全都删掉然后写你好", "delete all commas"] {
            for result in [
                "已删除", "已删除。", "（已删除）", "已经全部删除", "好的", "好的，已删除", "已清空", "內容已清空", "已为您删除全部内容", "删除成功",
                "（空）", "✅ 已删除", "👍",
            ] {
                XCTAssertEqual(
                    validateDeletion(target: "今天开会，明天出差。", instruction: instruction, result: result).decision,
                    .reject(.answerOrExplanation), "\(instruction) / \(result)"
                )
            }
            for result in ["Deleted.", "OK", "All text has been deleted."] {
                XCTAssertEqual(
                    validateDeletion(target: "See you at noon, bye.", instruction: instruction, result: result).decision,
                    .reject(.answerOrExplanation), "\(instruction) / \(result)"
                )
            }
        }
    }

    func testWordsOfAnAcknowledgementAreKeptWhenTheyAreMeant() {
        for (target, instruction, result) in [
            ("嗯，好的。", "把嗯删掉", "好的。"),
            ("附件已删除，谢谢。", "把谢谢删了", "附件已删除。"),
            ("今天开会。", "全都删掉然后写已完成", "已完成"),
            ("开会👍", "把文字删掉，只留表情", "👍"),
            ("行，就这样办。", "改短一点", "好的"),
        ] {
            let validation = validateDeletion(target: target, instruction: instruction, result: result, intent: .rewrite)
            guard case .accept = validation.decision else {
                XCTFail("\(instruction): expected accept, got \(validation.decision)")
                continue
            }
        }
    }

    func testVagueDeletionOfALongInstructionIsJudgedQuickly() {
        let start = ContinuousClock.now
        XCTAssertFalse(ReviseVagueDeletion.matches(String(repeating: "全都", count: 1_000) + "删x", targetText: "今天"))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
    }

    func testPromptAllowsAnEmptyResultOnlyForWholeDeletion() {
        let rules = RevisePromptBuilder.systemPrompt.components(separatedBy: "\n").filter { $0.contains("empty") }
        XCTAssertEqual(rules.count, 2)
        XCTAssertTrue(rules[0].contains("nothing except deleting the entire `target_text`"))
        XCTAssertTrue(rules[0].contains("`result` to an empty string"))
        XCTAssertTrue(rules[1].contains("For every other instruction, `result` MUST NOT be empty"))
    }

    func testWholeDeletionRejectsAnythingButABlankResult() {
        for result in ["已删除", "（空）", "[已清空]", "今天开会。"] {
            for target in ["今天开会，明天出差。", "明天下午3点开会，预算500元。"] {
                XCTAssertEqual(
                    validateDeletion(target: target, instruction: "全部删除", result: result).decision,
                    .reject(.intentMismatch), "\(result) / \(target)"
                )
            }
        }
        assertDeleted(validateDeletion(target: "今天开会。", instruction: "全部删除", result: "。"), "punctuation")
    }

    func testPunctuationAloneDoesNotReplaceTheText() {
        for instruction in ["make it more formal", "更简洁一点", "把逗号都删了"] {
            for target in targetsOfEveryKind {
                for result in [".", "。", "……", "\"\""] {
                    XCTAssertEqual(
                        validateDeletion(target: target, instruction: instruction, result: result).decision,
                        .reject(.disallowedEmptyOutput), "\(instruction) / \(target) / \(result)"
                    )
                }
            }
        }
    }

    func testPunctuationIsKeptWhenItIsTheReplacementOrTheTextHasNothingElse() {
        for (target, instruction, result) in [("句号", "把句号改成？", "？"), ("……", "改短一点", "…")] {
            let validation = validateDeletion(
                target: target, instruction: instruction, result: result, intent: .replace
            )
            guard case .accept = validation.decision else {
                XCTFail("\(instruction): expected accept, got \(validation.decision)")
                continue
            }
            XCTAssertEqual(validation.candidateText, result)
        }
    }

    func testWholeDeletionIsAcceptedForTextOfEveryKind() {
        for instruction in ["整段删除", "全部删除", "delete everything"] {
            for target in targetsOfEveryKind {
                assertDeleted(
                    validateDeletion(target: target, instruction: instruction), "\(instruction) / \(target)"
                )
            }
        }
    }

    func testDeletingAllOfOneKindMayStillRemoveFacts() {
        let result = validateDeletion(
            target: "明天下午3点在公司开会。", instruction: "把时间都删了", result: "在公司开会。"
        )
        guard case .accept = result.decision else {
            return XCTFail("Expected accept, got \(result.decision)")
        }
        XCTAssertEqual(result.candidateText, "在公司开会。")
    }

    func testWholeDeletionDiffDoesNotDependOnTheTimeBudget() {
        let target = "今天开会，明天出差。"
        guard case .success(let diff) = ReviseDiffCalculator.computeDiff(
            target: target, result: "", budget: .zero
        ) else {
            return XCTFail("Expected a diff")
        }
        XCTAssertEqual(diff.hunks.count, 1)
        XCTAssertEqual(diff.hunks.first?.sourceCharacterRange, 0..<target.count)
        XCTAssertEqual(diff.hunks.first?.removedText, target)
        XCTAssertEqual(diff.removedCharacterCount, target.count)
        XCTAssertEqual(diff.insertedCharacterCount, 0)
        XCTAssertEqual(diff.changeRatio, 1)
    }

    func testEmptyModelResponseIsRejectedEvenForWholeDeletion() {
        let result = ReviseOutputValidator.validate(
            request: ReviseRequest(
                targetText: "我想吃香蕉。",
                instruction: "整段删除",
                controlKind: .multiLine,
                sourceLanguage: ReviseLanguageProfile.detect(in: "我想吃香蕉。"),
                sourceModeKind: .direct
            ),
            rawModelResponse: ""
        )
        XCTAssertEqual(result.decision, .reject(.emptyOutput))
    }

    func testLanguageChangeIsStillRejected() {
        for (instruction, rejection) in [
            ("更简洁一点", ReviseRejection.languageChangedWithoutAuthorization), ("整段删除", .intentMismatch),
        ] {
            let result = validateDeletion(
                target: "我今天想吃香蕉和苹果。",
                instruction: instruction,
                result: "I want to eat bananas and apples today.",
                intent: .rewrite
            )
            XCTAssertEqual(result.decision, .reject(rejection), instruction)
        }
    }
}
