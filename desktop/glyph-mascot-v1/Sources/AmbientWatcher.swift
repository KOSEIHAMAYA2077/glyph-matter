import Foundation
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
        let trimmed = delta.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            DispatchQueue.main.async { [onDelta] in
                onDelta(trimmed)
            }
        }
    }

    deinit {
        stop()
    }
}
