import Foundation

/// Recognizes deletions that do not say what to delete ("把这些都删了", "删除全部",
/// "全部删除？", "delete it") and were not accepted by `ReviseWholeDeletionCommand`.
///
/// The model could only guess, and whatever it answers would replace the text. These
/// instructions are therefore never sent to it. A wrong match only costs the user a
/// more precise instruction, but every edit that names something ("把逗号都删了",
/// "全部删除，留第一句", "把这些嗯都删了") must still reach the model: an instruction
/// matches only if it consists of the words below and nothing else, and does not name
/// a word of the text ("删掉谢谢", "把那个删掉").
enum ReviseVagueDeletion {
    static func matches(_ simplifiedInstruction: String, targetText: String) -> Bool {
        let segments = segments(of: unquoted(simplifiedInstruction))
        guard segments.contains(where: { segment in deletionVerbs.contains { segment.contains($0) } }) else {
            return false
        }
        let target = simplified(targetText)
        guard !segments.contains(where: { namesWord(of: target, in: $0) }) else { return false }
        // "这句话" is a precise reference only if there is another sentence.
        let core = ReviseScopeResolver.hasSeveralSentences(targetText) ? chineseCore : chineseCore.union(sentences)
        return segments.allSatisfy { segment in
            interjections.contains(segment)
                || consists(segment, of: [chineseLead, core, chineseTail])
                || words(of: segment).allSatisfy(englishWords.contains)
        }
    }

    /// The model answers a deletion instead of performing it: "已删除", "好的", "All cleared."
    static func isAcknowledgement(_ candidate: String, instruction: String, targetText: String) -> Bool {
        let answer = candidate.trimmingCharacters(in: ignoredAroundAnswers).lowercased()
        let instruction = simplified(instruction)
        guard deletionVerbs.contains(where: instruction.contains) else { return false }
        guard !answer.isEmpty else { // Only symbols, such as "👍"
            return !targetText.contains(candidate.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        // The text or the instruction may really be about these words: deleting "嗯" from
        // "好的，嗯，没问题。" leaves "好的，没问题。".
        let target = withoutSymbols(targetText)
        guard !instruction.contains(answer),
              !segments(of: answer).allSatisfy({ target.contains(withoutSymbols($0)) })
        else { return false }
        return segments(of: simplified(answer)).allSatisfy { segment in
            consists(segment, of: [answerWords]) || words(of: segment).allSatisfy(englishAnswerWords.contains)
        }
    }

    /// Lowercased, and in Simplified Chinese since speech recognition may return Traditional.
    static func simplified(_ text: String) -> String {
        (text.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? text).lowercased()
    }

    // MARK: - Words of the text

    /// Whether the instruction is "把 X 删掉", "删掉 X" or "remove X" and X is in the text.
    private static func namesWord(of target: String, in instruction: String) -> Bool {
        let verb = "(?>(?:删除掉?|删掉|删|去掉|清掉|清除)(?:了|一下)?)"
        let courtesy = "(?:请[你您]?|帮我|帮忙|给我|麻烦[你您]?|那就|再|直接)*"
        let particle = "(?:吧|啊|呀|啦|好吗|可以吗|行吗)?"
        let chinese = [
            "^\(courtesy)(?:把|将)(.+?)(?:都|全都|全部)?\(verb)\(particle)$",
            "^\(courtesy)\(verb)(.+?)\(particle)$",
        ]
        let english = #"^(?:please\s+)?(?:delete|remove|erase|clear)\s+(?:the\s+)?(.+)$"#
        for pattern in chinese + [english] {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(
                      in: instruction, range: NSRange(instruction.startIndex..., in: instruction)
                  ),
                  let range = Range(match.range(at: 1), in: instruction)
            else { continue }
            let word = instruction[range].trimmingCharacters(in: .whitespaces)
            guard !word.isEmpty, !neverNamesWord.contains(word) else { continue }
            let found = pattern == english
                ? target.range(
                    of: "\\b\(NSRegularExpression.escapedPattern(for: word))\\b", options: .regularExpression
                ) != nil
                : target.contains(word)
            if found { return true }
        }
        return false
    }

    /// These mean the text itself, even if it happens to contain them.
    private static let neverNamesWord: Set<String> = [
        "这些", "那些", "这一些", "那一些", "这段", "那段", "这一段", "那一段", "整段", "全", "都", "全都", "全部", "所有",
        "all", "everything", "it", "this", "that", "these", "those",
    ]

    // MARK: - Vocabulary

    private static let deletionVerbs = [
        "删", "清空", "清除", "清掉", "去掉", "不要了", "delete", "clear", "remove", "erase",
    ]

    private static let interjections: Set<String> = ["嗯", "呃", "啊", "哦", "不", "不对", "不是", "对", "好", "好的"]

    private static let chineseLead: Set<String> = [
        "请", "你", "您", "我", "麻烦", "麻烦你", "麻烦您", "帮我", "帮忙", "给我", "想", "要", "想要", "那", "就", "那就",
        "先", "再", "也", "直接", "已经", "是不是", "有没有", "算了", "能不能", "可不可以", "可以", "能", "ok", "okay",
    ]

    private static let chineseTail: Set<String> = [
        "吧", "啊", "呀", "啦", "嘛", "呗", "哈", "哦", "吗", "么", "呢", "好吗", "可以吗", "行吗", "对吗", "是吗", "不好吗",
        "不可以吗", "不行吗", "好不好", "行不行", "可不可以", "算了", "谢谢", "谢谢你", "谢谢您", "麻烦你", "麻烦您", "麻烦你了", "麻烦您了",
    ]

    /// No fillers, courtesies or single adverbs: "把这些请都删了" is about the word "请".
    private static let chineseCore: Set<String> = {
        var words: Set<String> = [
            // 全部
            "全", "都", "全都", "全部", "全部都", "全部的", "整段", "整个", "整篇", "所有", "所有的", "全文", "一切", "统统", "通通",
            // What it is called without saying which
            "段", "话", "文字", "内容", "东西", "文本", "原文", "它", "它们", "他们", "刚才", "刚刚", "里", "里的",
            // Around the verb
            "把", "将", "帮我", "给我", "也都", "先都", "就都", "都已经", "已经都", "是不是都",
            "不", "别", "不要", "不用", "不能", "没", "没有", "不要了", "不用了",
        ]
        for pointer in ["这", "那"] {
            words.insert(pointer)
            for count in ["", "一", "两", "三", "几", "整"] {
                for unit in ["段", "个", "条", "篇", "部分"] { words.insert(pointer + count + unit) }
            }
            words.formUnion([pointer + "些", pointer + "一些", pointer + "里", pointer + "里的"])
        }
        for count in ["一", "两", "三", "几", "每"] { words.insert(count + "段") }
        for when in ["", "我", "刚才", "刚刚", "之前", "刚才我", "刚刚我", "之前我", "我刚才", "我刚刚", "我之前"] {
            for verb in ["说", "讲", "写", "输入", "听写"] { words.insert(when + verb + "的") }
        }
        for verb in ["删", "删除", "删掉", "删除掉", "清空", "清除", "清除掉", "清掉", "去掉"] {
            words.formUnion([verb, verb + "了", verb + "一下"])
        }
        return words
    }()

    private static let sentences: Set<String> = [
        "句", "这句", "那句", "这一句", "那一句", "一句", "整句", "句话", "这句话", "那句话", "这一句话", "那一句话", "整句话",
    ]

    private static let englishWords: Set<String> = [
        "delete", "deleted", "clear", "cleared", "remove", "removed", "erase", "erased",
        "all", "everything", "it", "this", "that", "these", "those", "them", "of", "the", "whole", "entire", "text",
        "thing", "things", "stuff", "content", "contents", "paragraph", "paragraphs", "message",
        "ok", "okay", "please", "just", "now", "then", "for", "me", "can", "could", "would", "will", "you", "i", "want", "to",
        "let's", "is", "was", "are", "did", "do", "don't", "not", "no", "never", "thanks", "thank",
    ]

    private static let answerWords: Set<String> = [
        "好", "好的", "好了", "是的", "可以", "没问题", "收到", "明白", "明白了", "行", "嗯", "ok",
        "已", "已经", "都", "全", "全都", "全部", "整段", "所有", "这段", "这些", "你的", "您的", "的", "了", "把", "将",
        "话", "文字", "内容", "文本", "原文", "全文", "段落", "为你", "为您", "帮你", "帮您", "给你", "给您", "按要求", "按您的要求", "按你的要求",
        "删", "删除", "删掉", "删去", "清空", "清除", "清掉", "移除", "去掉", "处理", "操作", "成功", "完成", "完毕",
        "空", "空白", "为空", "无", "无内容", "没有", "结果", "现在", "请查看",
    ]

    private static let englishAnswerWords: Set<String> = [
        "ok", "okay", "done", "sure", "deleted", "removed", "cleared", "erased", "all", "everything", "text", "content", "the", "it",
        "your", "this", "has", "have", "been", "is", "was", "i", "i've", "now", "empty", "successfully", "blank", "none",
    ]

    private static let ignoredAroundAnswers = CharacterSet.whitespacesAndNewlines
        .union(.punctuationCharacters).union(.symbols).union(.controlCharacters)

    // MARK: - Matching

    private static func withoutSymbols(_ text: String) -> String {
        String(String.UnicodeScalarView(text.lowercased().unicodeScalars.filter { !ignoredAroundAnswers.contains($0) }))
    }

    private static func unquoted(_ text: String) -> String {
        for (open, close) in [("“", "”"), ("\"", "\""), ("「", "」")]
        where text.count > 2 && text.hasPrefix(open) && text.hasSuffix(close) {
            return String(text.dropFirst().dropLast())
        }
        return text
    }

    /// The parts between pauses and line breaks. Other symbols stay, they may be what is to be deleted.
    private static func segments(of text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: "，,。.、；;：:！!？?…").union(.newlines))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static func words(of segment: String) -> [String] {
        segment.replacingOccurrences(of: "’", with: "'").components(separatedBy: .whitespaces).filter { !$0.isEmpty }
    }

    /// Whether the text is any number of words of the first vocabulary, then of the second, and so on.
    private static func consists(_ text: String, of vocabularies: [Set<String>]) -> Bool {
        let characters = Array(text.filter { !$0.isWhitespace })
        var reached: Set<Int> = [0]
        for vocabulary in vocabularies {
            let longest = vocabulary.map(\.count).max() ?? 0
            for start in characters.indices where reached.contains(start) {
                for end in (start + 1)...min(start + longest, characters.count)
                where vocabulary.contains(String(characters[start..<end])) {
                    reached.insert(end)
                }
            }
        }
        return reached.contains(characters.count)
    }
}
