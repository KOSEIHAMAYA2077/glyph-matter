import Foundation
import NaturalLanguage
import simd

/// Compute newly inserted substring between `prev` and `next`.
/// Returns empty string on pure deletion or identical text.
func computeTextDelta(prev: String, next: String) -> String {
    if prev == next { return "" }
    if next.hasPrefix(prev) {
        return String(next.dropFirst(prev.count))
    }
    let prevChars = Array(prev)
    let nextChars = Array(next)
    let minLen = min(prevChars.count, nextChars.count)

    var prefix = 0
    while prefix < minLen && prevChars[prefix] == nextChars[prefix] {
        prefix += 1
    }

    var suffix = 0
    let maxSuffix = minLen - prefix
    while suffix < maxSuffix && prevChars[prevChars.count - 1 - suffix] == nextChars[nextChars.count - 1 - suffix] {
        suffix += 1
    }

    let endIndex = nextChars.count - suffix
    if prefix >= endIndex { return "" }
    return String(nextChars[prefix..<endIndex])
}

struct AmbientAssociationResult {
    var shape: MetalShape
    var ink: MetalInk
    var switched: Bool
    var topScore: Float
}

/// Rolling-window Japanese ambient association with hysteresis across the 16 Metal shapes.
final class AmbientAssociationEngine {
    private var scores = [Float](repeating: 0, count: MetalShape.allCases.count)
    private(set) var currentShape: MetalShape
    private(set) var currentInk: MetalInk
    private var momentum: Float = 0
    private var lastSwitchTime: Double = -100
    var cooldownSeconds: Double = 4.0

    private static let lexicon: [(MetalShape, MetalInk, [(String, Float)])] = [
        (.jellyfish, .cyan, [("クラゲ", 3.0), ("くらげ", 3.0), ("海月", 3.0), ("深海", 1.8), ("漂う", 1.5), ("触手", 2.0), ("透明", 1.3), ("ゆらゆら", 1.5), ("海", 0.9), ("青い", 0.8), ("水中", 1.4)]),
        (.bird, .white, [("鳥", 2.8), ("羽", 1.6), ("翼", 1.8), ("空", 1.2), ("飛ぶ", 1.8), ("羽ばたく", 2.0), ("風", 1.0), ("ツバメ", 2.2), ("カモメ", 2.2), ("フクロウ", 2.0)]),
        (.fish, .cyan, [("魚", 2.8), ("泳ぐ", 1.8), ("川", 1.1), ("ひれ", 1.5), ("尾びれ", 1.8), ("水槽", 1.5), ("クジラ", 1.7), ("イルカ", 1.8), ("金魚", 2.2)]),
        (.snake, .green, [("蛇", 2.8), ("くねる", 1.8), ("龍", 1.9), ("竜", 1.9), ("うねり", 1.5), ("草むら", 1.2), ("長い", 0.9), ("脱皮", 1.6)]),
        (.butterfly, .pink, [("蝶", 2.8), ("ちょう", 2.5), ("ひらひら", 1.7), ("羽ばたき", 1.5), ("春", 1.1), ("舞う", 1.4), ("花びら", 1.0)]),
        (.flower, .pink, [("花", 2.4), ("桜", 2.4), ("サクラ", 2.4), ("咲く", 1.8), ("花びら", 1.8), ("バラ", 2.2), ("蓮", 2.0), ("蕾", 1.6), ("香り", 1.2)]),
        (.tree, .green, [("木", 2.2), ("森", 2.0), ("樹", 2.2), ("枝", 1.8), ("葉", 1.5), ("木漏れ日", 1.8), ("松", 1.8), ("柳", 1.8), ("自然", 1.0)]),
        (.star, .yellow, [("星", 2.6), ("夜空", 1.6), ("輝き", 1.4), ("光", 1.0), ("花火", 2.0), ("閃き", 1.5), ("結晶", 1.6), ("雪", 1.4)]),
        (.saturn, .yellow, [("土星", 3.0), ("惑星", 2.2), ("宇宙", 1.9), ("軌道", 2.0), ("銀河", 1.9), ("輪", 1.1), ("天体", 1.8)]),
        (.helix, .purple, [("螺旋", 2.8), ("らせん", 2.8), ("渦", 2.0), ("ねじれ", 1.7), ("dna", 2.2), ("記憶", 1.2), ("糸", 1.3), ("竜巻", 1.9)]),
        (.hourglass, .yellow, [("砂時計", 3.0), ("時間", 1.8), ("砂", 1.8), ("時計", 1.7), ("待つ", 1.3), ("夜更け", 1.2), ("過去", 1.2)]),
        (.vase, .blue, [("花瓶", 3.0), ("壺", 2.5), ("器", 2.0), ("茶碗", 2.2), ("抹茶", 2.0), ("窓辺", 1.3), ("部屋", 1.0), ("湯気", 1.4)]),
        (.sword, .red, [("剣", 3.0), ("刀", 2.8), ("鋭い", 1.8), ("刃", 2.4), ("切り裂く", 1.8), ("炎", 1.3), ("雷", 1.4)]),
        (.mobius, .purple, [("メビウス", 3.0), ("永遠", 1.8), ("循環", 1.9), ("裏表", 2.0), ("リボン", 1.6), ("連続", 1.5), ("境界", 1.4)]),
        (.cube, .blue, [("立方体", 3.0), ("箱", 2.5), ("四角", 2.2), ("論理", 1.6), ("コード", 1.5), ("設計", 1.5), ("建築", 1.7), ("塔", 1.6), ("机", 1.3)]),
        (.sphere, .white, [("球", 2.6), ("丸い", 2.0), ("静寂", 1.7), ("眠り", 1.5), ("呼吸", 1.6), ("核", 1.8), ("満月", 2.0), ("静か", 1.2)]),
    ]

    init(initialShape: MetalShape = .jellyfish, initialInk: MetalInk = .cyan) {
        self.currentShape = initialShape
        self.currentInk = initialInk
        self.scores[initialShape.rawValue] = 1.0
    }

    func setManualShape(_ shape: MetalShape, now: Double) {
        currentShape = shape
        lastSwitchTime = now
        momentum = 0
        for i in scores.indices { scores[i] *= 0.35 }
        scores[shape.rawValue] = max(scores[shape.rawValue], 1.5)
    }

    func ingest(_ text: String, now: Double) -> AmbientAssociationResult {
        let normalized = text.lowercased()
        // Decay existing rolling window context
        for i in scores.indices {
            scores[i] *= 0.72
        }

        // Ignore direct negative phrases softly without clearing whole context
        let negated = ["ではない", "じゃない", "しない", "ない"].contains(where: normalized.contains)
        let weight: Float = negated ? 0.25 : 1.0

        var matchedAny = false
        for (shape, _, terms) in Self.lexicon {
            for (word, w) in terms where normalized.contains(word) {
                scores[shape.rawValue] += w * weight
                matchedAny = true
            }
        }

        if let explicitInk = MetalInk.inText(text) {
            currentInk = explicitInk
        }

        var bestIdx = currentShape.rawValue
        var bestScore = scores[bestIdx]
        for (i, s) in scores.enumerated() {
            if s > bestScore {
                bestScore = s
                bestIdx = i
            }
        }

        var switched = false
        let currentScore = scores[currentShape.rawValue]
        if matchedAny && bestIdx != currentShape.rawValue && bestScore > currentScore + 0.55 {
            momentum = min(1.0, momentum + 0.52)
            if momentum >= 0.99 && (now - lastSwitchTime) >= cooldownSeconds {
                currentShape = MetalShape(rawValue: bestIdx) ?? currentShape
                if let shapeInk = Self.lexicon.first(where: { $0.0 == currentShape })?.1 {
                    currentInk = shapeInk
                }
                lastSwitchTime = now
                momentum = 0
                switched = true
            }
        } else {
            momentum = max(0, momentum - 0.2)
        }

        return AmbientAssociationResult(shape: currentShape, ink: currentInk, switched: switched, topScore: bestScore)
    }
}

final class FileDeltaWatcher {
    let fileURL: URL
    private let queue = DispatchQueue(label: "org.glyphmatter.mascot.filewatcher", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var lastText: String = ""
    private var lastMtime: Date?
    private var lastSize: UInt64 = 0
    private let onDelta: (String) -> Void

    init(fileURL: URL, onDelta: @escaping (String) -> Void) {
        self.fileURL = fileURL
        self.onDelta = onDelta
    }

    func start() {
        stop()
        ensureStarterFile()
        if let initial = try? String(contentsOf: fileURL, encoding: .utf8) {
            lastText = initial
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path) {
            lastMtime = attrs[.modificationDate] as? Date
            lastSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        }

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.45, repeating: 0.45, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in
            self?.poll()
        }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func ensureStarterFile() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: fileURL.path) {
            let dir = fileURL.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let starter = "<!-- Glyph Matter Scratchpad: ここに書いた言葉がデスクトップのマスコットへ流れます -->\n\n"
            try? starter.write(to: fileURL, atomically: true, encoding: .utf8)
        }
    }

    private func poll() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path) else { return }
        let mtime = attrs[.modificationDate] as? Date
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        if mtime == lastMtime && size == lastSize { return }
        lastMtime = mtime
        lastSize = size

        guard let nextText = try? String(contentsOf: fileURL, encoding: .utf8) else { return }
        let delta = computeTextDelta(prev: lastText, next: nextText)
        lastText = nextText
        if !delta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            DispatchQueue.main.async { [onDelta] in
                onDelta(delta)
            }
        }
    }

    deinit {
        stop()
    }
}

struct DistilledKeywords {
    let keywords: [(word: String, weight: Double)]
    let isLikelyDialogueOnly: Bool

    var formattedPayload: String {
        guard !keywords.isEmpty else { return "" }
        let items = keywords.map { "\($0.word)(\(Int($0.weight.rounded())))" }.joined(separator: ", ")
        return "場面キーワード(重み順): \(items)"
    }
}

enum LocalKeywordDistiller {
    private static let stopwords: Set<String> = [
        "こと", "もの", "それ", "これ", "あれ", "ここ", "そこ", "私", "僕", "俺",
        "彼", "彼女", "人", "方", "時", "今", "前", "後", "中", "上", "下",
        "よう", "そう", "ため", "ところ", "自分", "気", "感じ", "思う", "言う",
        "する", "ある", "いる", "なる", "できる", "ない", "られる", "しまう",
        "くる", "いく", "見る", "聞く", "知る", "持つ", "出る", "入る", "行く",
        "来る", "話す", "うん", "じゃあ", "また",
        "第", "章", "節", "話", "部", "幕",
        "一", "二", "三", "四", "五", "六", "七", "八", "九", "十", "百", "千", "万",
        "数", "回", "度", "個", "頃", "先", "側", "間", "奥", "端", "辺り", "辺",
        "向こう", "気配", "様子"
    ]

    private static let sensoryAnchors: Set<String> = [
        "光", "影", "雨", "雪", "風", "霧", "夜", "朝", "夕", "空", "海", "星", "月",
        "火", "炎", "煙", "湯気", "匂い", "香り", "音", "声", "冷たい", "暖かい", "濡れた",
        "赤い", "青い", "白い", "黒い", "静か", "透明", "猫", "鳥", "魚", "花", "木", "森",
        "駅", "窓", "傘", "時計", "コーヒー", "珈琲", "紅茶", "本", "手紙", "鍵", "鏡",
        "階段", "橋", "船", "電車", "塔",
        "犬", "鹿", "鯨", "蝶", "蛇", "剣", "刀", "壺", "器", "箱", "雲", "波",
        "山", "川", "島", "岬", "鐘", "扉", "靴", "杯", "皿", "瓶", "杖", "羽",
        "翼", "涙", "灯", "灯台", "波頭", "霧笛", "信号機", "自販機"
    ]

    private static let chapterTokenRegex = try? NSRegularExpression(pattern: "^第[一二三四五六七八九十百0-9０-９]+[章節話部幕]$")
    private static let numeralOnlyRegex = try? NSRegularExpression(pattern: "^[一二三四五六七八九十百千万0-9０-９]+$")

    static func distill(_ text: String, maxKeywords: Int = 16) -> DistilledKeywords {
        let nonEmptyLines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let dialogueLines = nonEmptyLines.filter { line in
            line.hasPrefix("「") || line.hasPrefix("『") || line.hasPrefix("\"") || line.hasPrefix("“")
        }.count
        let dialogueLineRatio = nonEmptyLines.isEmpty ? 0.0 : Double(dialogueLines) / Double(nonEmptyLines.count)

        var scores: [String: Double] = [:]

        let englishStopwords: Set<String> = [
            "the", "and", "for", "that", "this", "with", "from", "are", "was",
            "were", "have", "has", "had", "not", "but", "you", "your", "they",
            "them", "she", "her", "his", "him", "its"
        ]

        func isKanji(_ s: UnicodeScalar) -> Bool {
            (0x4E00...0x9FFF).contains(s.value) || (0x3400...0x4DBF).contains(s.value)
        }
        func isKatakana(_ s: UnicodeScalar) -> Bool {
            (0x30A0...0x30FF).contains(s.value)
        }
        func isHiragana(_ s: UnicodeScalar) -> Bool {
            (0x3040...0x309F).contains(s.value)
        }
        func isASCIIAlpha(_ s: UnicodeScalar) -> Bool {
            (0x41...0x5A).contains(s.value) || (0x61...0x7A).contains(s.value)
        }
        func isPureKanji(_ s: String) -> Bool {
            let scalars = Array(s.unicodeScalars)
            return !scalars.isEmpty && scalars.allSatisfy { isKanji($0) }
        }
        func isSingleHiragana(_ s: String) -> Bool {
            let scalars = Array(s.unicodeScalars)
            return scalars.count == 1 && isHiragana(scalars[0])
        }
        func isNoiseToken(_ s: String) -> Bool {
            if stopwords.contains(s) || isSingleHiragana(s) || s.hasSuffix("っ") {
                return true
            }
            let fullRange = NSRange(location: 0, length: (s as NSString).length)
            if let chapterTokenRegex, chapterTokenRegex.firstMatch(in: s, range: fullRange) != nil {
                return true
            }
            if let numeralOnlyRegex, numeralOnlyRegex.firstMatch(in: s, range: fullRange) != nil {
                return true
            }
            return false
        }

        func addScore(_ word: String, _ delta: Double) {
            let clean = word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, !isNoiseToken(clean) else { return }
            scores[clean, default: 0] += delta
        }

        var rawTokens: [(token: String, range: Range<String.Index>)] = []
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { tokenRange, _ in
            let token = String(text[tokenRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                rawTokens.append((token, tokenRange))
            }
            return true
        }

        var mergedTokens: [(token: String, range: Range<String.Index>)] = []
        for entry in rawTokens {
            if let last = mergedTokens.last,
               isPureKanji(last.token),
               isPureKanji(entry.token),
               last.range.upperBound == entry.range.lowerBound {
                mergedTokens[mergedTokens.count - 1] = (last.token + entry.token, last.range.lowerBound..<entry.range.upperBound)
            } else {
                mergedTokens.append(entry)
            }
        }

        let speakerOrHonorificPrefixes = [
            "さん", "くん", "ちゃん", "様", "氏",
            "は「", "が「", "「", "は『", "が『", "『"
        ]

        for (token, range) in mergedTokens {
            guard !isNoiseToken(token) else { continue }
            let scalars = Array(token.unicodeScalars)
            let hasKanjiOrKatakana = scalars.contains { isKanji($0) || isKatakana($0) }
            let allKanjiOrKatakana = !scalars.isEmpty && scalars.allSatisfy { isKanji($0) || isKatakana($0) || $0.value == 0x30FC }
            let allHiragana = !scalars.isEmpty && scalars.allSatisfy { isHiragana($0) }
            let allASCIIAlpha = !scalars.isEmpty && scalars.allSatisfy { isASCIIAlpha($0) }

            let baseScore: Double
            if allKanjiOrKatakana {
                baseScore = (token.count >= 2 || sensoryAnchors.contains(token)) ? 2.0 : 0.7
            } else if hasKanjiOrKatakana && token.hasSuffix("い") {
                baseScore = 1.2
            } else if hasKanjiOrKatakana {
                baseScore = 0.6
            } else if allHiragana {
                baseScore = sensoryAnchors.contains(token) ? 1.2 : 0.0
            } else if allASCIIAlpha {
                let lower = token.lowercased()
                baseScore = (lower.count >= 3 && !englishStopwords.contains(lower)) ? 1.5 : 0.0
            } else {
                baseScore = 0.0
            }

            if baseScore > 0 {
                let anchorBonus = sensoryAnchors.contains(token) ? 1.4 : 0.0
                let trailing = String(text[range.upperBound...])
                let speakerMultiplier = speakerOrHonorificPrefixes.contains(where: trailing.hasPrefix) ? 0.25 : 1.0
                addScore(token, (baseScore + anchorBonus) * speakerMultiplier)
            }
        }

        let sorted = scores
            .map { (word: $0.key, weight: $0.value) }
            .sorted { lhs, rhs in
                if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
                return lhs.word < rhs.word
            }
        let topKeywords = Array(sorted.prefix(maxKeywords))
        let isLikelyDialogueOnly = (dialogueLineRatio >= 0.72 && topKeywords.count < 2)
        return DistilledKeywords(keywords: topKeywords, isLikelyDialogueOnly: isLikelyDialogueOnly)
    }
}

final class SceneWritingBuffer {
    var idleFlushSeconds: TimeInterval = 5.5
    var minParagraphChars: Int = 35
    var minIdleChars: Int = 24
    var maxPendingChars: Int = 180

    private var pendingText: String = ""
    private var chapterContext: String = ""
    private var lastAppendTime: TimeInterval = 0

    private static let chapterLineRegex = try? NSRegularExpression(pattern: "^第[一二三四五六七八九十百0-9０-９]+[章節話部幕]")

    var pendingNonWhitespaceCount: Int {
        pendingText.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.count
    }

    private static func isHeadingOrDividerLine(_ trimmedLine: String) -> Bool {
        if trimmedLine.hasPrefix("# ") || trimmedLine.hasPrefix("## ") || trimmedLine.hasPrefix("### ") {
            return true
        }
        if trimmedLine.hasPrefix("プロローグ") || trimmedLine.hasPrefix("エピローグ") {
            return true
        }
        if trimmedLine == "---" || trimmedLine == "***" || trimmedLine == "＊＊＊" || trimmedLine == "◇◇◇" {
            return true
        }
        if let chapterLineRegex {
            let range = NSRange(location: 0, length: (trimmedLine as NSString).length)
            if chapterLineRegex.firstMatch(in: trimmedLine, range: range) != nil {
                return true
            }
        }
        return false
    }

    static func containsSceneBreak(_ text: String) -> Bool {
        if text.contains("\n\n\n") || text.contains("\r\n\r\n\r\n") {
            return true
        }
        return text.components(separatedBy: .newlines).contains {
            isHeadingOrDividerLine($0.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private static func sliceFromLastSceneBreak(_ text: String) -> String {
        var cutIndex = text.startIndex
        if let r = text.range(of: "\n\n\n", options: .backwards) {
            cutIndex = max(cutIndex, r.upperBound)
        }
        if let r = text.range(of: "\r\n\r\n\r\n", options: .backwards) {
            cutIndex = max(cutIndex, r.upperBound)
        }
        var lineStart = text.startIndex
        while lineStart < text.endIndex {
            let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
            let trimmed = String(text[lineStart..<lineEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            if isHeadingOrDividerLine(trimmed) {
                cutIndex = max(cutIndex, lineStart)
            }
            if lineEnd == text.endIndex { break }
            lineStart = text.index(after: lineEnd)
        }
        return String(text[cutIndex...])
    }

    func append(_ delta: String, now: TimeInterval) -> String? {
        if Self.containsSceneBreak(delta) {
            chapterContext = ""
            pendingText = Self.sliceFromLastSceneBreak(delta)
        } else {
            let hadTrailingNewline = pendingText.hasSuffix("\n") || pendingText.hasSuffix("\r\n")
            pendingText += delta
            if delta.hasPrefix("\n\n") && hadTrailingNewline {
                chapterContext = ""
                pendingText = delta
            }
        }
        lastAppendTime = now

        let hasParagraphBreak = pendingText.contains("\n\n") || pendingText.contains("\r\n\r\n")
        if hasParagraphBreak && pendingNonWhitespaceCount >= minParagraphChars {
            return flush()
        }
        if pendingNonWhitespaceCount >= maxPendingChars {
            return flush()
        }
        return nil
    }

    func checkIdleFlush(now: TimeInterval) -> String? {
        guard pendingNonWhitespaceCount >= minIdleChars,
              (now - lastAppendTime) >= idleFlushSeconds else {
            return nil
        }
        return flush()
    }

    private func flush() -> String {
        let trimmed = pendingText.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingText = ""
        if !trimmed.isEmpty {
            let combined = chapterContext.isEmpty ? trimmed : "\(chapterContext)\n\(trimmed)"
            chapterContext = String(combined.suffix(700))
        }
        return chapterContext
    }

    func reset() {
        pendingText = ""
        chapterContext = ""
        lastAppendTime = 0
    }
}

final class AmbientSceneCooldownQueue {
    private(set) var pendingScene: String?

    func enqueue(_ scene: String) {
        let trimmed = scene.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if SceneWritingBuffer.containsSceneBreak(trimmed) {
            pendingScene = String(trimmed.suffix(700))
            return
        }
        if let existing = pendingScene, !existing.isEmpty {
            if trimmed.contains(existing) {
                pendingScene = String(trimmed.suffix(700))
            } else {
                let combined = "\(existing)\n\(trimmed)"
                pendingScene = String(combined.suffix(700))
            }
        } else {
            pendingScene = String(trimmed.suffix(700))
        }
    }

    func dequeueIfReady(cooldownRemaining: TimeInterval, isInFlight: Bool = false) -> String? {
        guard !isInFlight, cooldownRemaining <= 0, let scene = pendingScene else { return nil }
        pendingScene = nil
        return scene
    }

    func clear() {
        pendingScene = nil
    }
}

enum AmbientDiagnosticLogger {
    private static let queue = DispatchQueue(label: "org.glyphmatter.mascot.diaglog", qos: .utility)
    private static let maxBytes: UInt64 = 512 * 1024

    private static var logURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base
            .appendingPathComponent("org.glyphmatter.mascot.v1", isDirectory: true)
            .appendingPathComponent("ambient-log.jsonl")
    }

    static func log(event: String, fields: [String: Any] = [:]) {
        let iso = ISO8601DateFormatter().string(from: Date())
        var payload = fields
        payload["ts"] = iso
        payload["event"] = event
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              var line = String(data: data, encoding: .utf8) else {
            return
        }
        line.append("\n")
        queue.async {
            let fm = FileManager.default
            let url = logURL
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = (attrs[.size] as? NSNumber)?.uint64Value,
               size > maxBytes {
                try? fm.removeItem(at: url)
            }
            if !fm.fileExists(atPath: url.path) {
                try? line.data(using: .utf8)?.write(to: url, options: .atomic)
            } else if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                if let bytes = line.data(using: .utf8) {
                    try? handle.write(contentsOf: bytes)
                }
            }
        }
    }
}
