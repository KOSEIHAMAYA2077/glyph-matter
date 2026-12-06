import Foundation

struct VertexConfig: Codable {
    var apiKey: String
    var projectId: String?
    var model: String
    var enabled: Bool
}

struct SavedSculptureEntry: Codable, Equatable {
    var id: String
    var motif: String
    var variant: String
    var sourceKey: String
    var createdAt: Double
    var blueprint: SDFBlueprint
}

enum VertexModelerError: Error, LocalizedError {
    case missingAPIKey
    case invalidResponse
    case httpError(Int, String)
    case emptyBlueprint
    case truncatedMaxTokens(thoughtTokens: Int?, outputTokens: Int?)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey: return "Vertex AI APIキーが未設定です"
        case .invalidResponse: return "Vertex AI 応答の解析に失敗しました"
        case .httpError(let code, let detail): return "Vertex AI HTTP \(code): \(detail)"
        case .emptyBlueprint: return "3D設計図が空でした"
        case .truncatedMaxTokens(let thought, let out):
            return "Vertex AI 応答が上限(MAX_TOKENS)で途中切断されました (thought=\(thought ?? -1), out=\(out ?? -1))"
        }
    }
}

enum SculpturePromptMode {
    case ambientScene
    case manualTest
}

final class VertexModelerClient {
    static let defaultModel = "gemini-4-hydrogen"
    static let supportedModels = [
        "gemini-4-hydrogen",
        "gemini-3.8-flash",
        "gemini-3.5-flash",
        "gemini-3.5-flash-lite",
        "gemini-3-flash-preview",
    ]

    var autoCooldownSeconds: TimeInterval = 15.0
    var maxAutoVariantsPerMotif: Int = 6

    private var config: VertexConfig
    private var library: [SavedSculptureEntry] = []
    private var skipKeys: Set<String> = []
    private var lastRemoteRequestAt: TimeInterval = -1000
    private var passiveCycleCursor: Int = 0
    private let queue = DispatchQueue(label: "org.glyphmatter.mascot.vertex", qos: .userInitiated)

    private static var supportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("org.glyphmatter.mascot.v1", isDirectory: true)
    }

    private static var configURL: URL {
        supportDir.appendingPathComponent("vertex-config.json")
    }

    private static var legacyCacheURL: URL {
        supportDir.appendingPathComponent("blueprint-cache.json")
    }

    private static var libraryURL: URL {
        supportDir.appendingPathComponent("sculpture-library.json")
    }

    init() {
        let (loaded, migrated) = Self.loadConfig()
        self.config = loaded
        self.library = Self.loadLibrary()
        if migrated {
            persistConfig()
        }
    }

    var effectiveApiKey: String {
        let stored = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stored.isEmpty { return stored }
        return (ProcessInfo.processInfo.environment["VERTEX_API_KEY"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var effectiveProjectId: String {
        let stored = (config.projectId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !stored.isEmpty { return stored }
        return (ProcessInfo.processInfo.environment["VERTEX_PROJECT_ID"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var effectiveModel: String {
        if let envModel = ProcessInfo.processInfo.environment["VERTEX_MODEL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envModel.isEmpty {
            return envModel
        }
        let m = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        if m.isEmpty || m.hasPrefix("gemini-2.5") {
            return effectiveProjectId.isEmpty ? "gemini-3.8-flash" : Self.defaultModel
        }
        if m.hasPrefix("gemini-4") && effectiveProjectId.isEmpty {
            return "gemini-3.8-flash"
        }
        return m
    }

    var isConfigured: Bool { !effectiveApiKey.isEmpty }
    var isEnabled: Bool {
        get { config.enabled }
        set {
            config.enabled = newValue
            persistConfig()
        }
    }

    var storedModel: String { effectiveModel }

    var savedCount: Int { library.count }

    var groupedLibrary: [(motif: String, entries: [SavedSculptureEntry])] {
        Self.groupByMotif(library)
    }

    static func groupByMotif(_ entries: [SavedSculptureEntry]) -> [(motif: String, entries: [SavedSculptureEntry])] {
        var buckets: [String: [SavedSculptureEntry]] = [:]
        for entry in entries where !entry.motif.isEmpty && !entry.blueprint.primitives.isEmpty {
            buckets[entry.motif, default: []].append(entry)
        }
        return buckets
            .map { (motif: $0.key, entries: $0.value.sorted { $0.createdAt < $1.createdAt }) }
            .sorted { $0.motif < $1.motif }
    }

    func existingVariants(matching text: String) -> [SavedSculptureEntry] {
        let key = normalizedKey(text)
        guard !key.isEmpty else { return [] }
        return library.filter { entry in
            let m = entry.motif.trimmingCharacters(in: .whitespacesAndNewlines)
            return m.count >= 2 && (key.contains(m.lowercased()) || m.lowercased() == key)
        }
    }

    func saveConfig(apiKey: String?, projectId: String? = nil, model: String, enabled: Bool) {
        if let apiKey {
            config.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let projectId {
            let trimmedProj = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
            config.projectId = trimmedProj.isEmpty ? nil : trimmedProj
        }
        config.model = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Self.defaultModel : model
        config.enabled = enabled
        persistConfig()
    }

    private func persistConfig() {
        do {
            try FileManager.default.createDirectory(at: Self.supportDir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(config)
            try data.write(to: Self.configURL, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.configURL.path)
        } catch {
            // Keep silent in UI; disk errors shouldn't crash mascot
        }
    }

    private static func loadConfig() -> (VertexConfig, Bool) {
        if let data = try? Data(contentsOf: configURL),
           var decoded = try? JSONDecoder().decode(VertexConfig.self, from: data) {
            let trimmed = decoded.model.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("gemini-2.5") || trimmed.isEmpty {
                decoded.model = defaultModel
                return (decoded, true)
            }
            return (decoded, false)
        }
        let envKey = ProcessInfo.processInfo.environment["VERTEX_API_KEY"] ?? ""
        let envProject = ProcessInfo.processInfo.environment["VERTEX_PROJECT_ID"] ?? ""
        return (VertexConfig(apiKey: "", projectId: envProject.isEmpty ? nil : envProject, model: defaultModel, enabled: !envKey.isEmpty), false)
    }

    private static func loadLibrary() -> [SavedSculptureEntry] {
        if let data = try? Data(contentsOf: libraryURL),
           let decoded = try? JSONDecoder().decode([SavedSculptureEntry].self, from: data) {
            return decoded
        }
        // Migrate legacy blueprint-cache.json once if present
        guard let legacyData = try? Data(contentsOf: legacyCacheURL),
              let legacy = try? JSONDecoder().decode([String: SDFBlueprint].self, from: legacyData) else {
            return []
        }
        var migrated: [SavedSculptureEntry] = []
        var seenMotifs: Set<String> = []
        for (sourceKey, bp) in legacy where bp.skip != true && !bp.motif.isEmpty && !bp.primitives.isEmpty {
            let sig = "\(bp.motif)::\(bp.variant ?? "")::\(bp.primitives.count)"
            if seenMotifs.contains(sig) { continue }
            seenMotifs.insert(sig)
            var updatedBp = bp
            let v = (bp.variant ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if v.isEmpty {
                updatedBp.variant = nil
            }
            migrated.append(SavedSculptureEntry(
                id: UUID().uuidString,
                motif: bp.motif,
                variant: v,
                sourceKey: sourceKey,
                createdAt: Date().timeIntervalSince1970,
                blueprint: updatedBp
            ))
        }
        if !migrated.isEmpty {
            saveLibraryStatic(migrated)
        }
        return migrated
    }

    private static func saveLibraryStatic(_ entries: [SavedSculptureEntry]) {
        do {
            try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(entries)
            try data.write(to: libraryURL, options: [.atomic])
        } catch {
            // Non-fatal
        }
    }

    private func saveLibrary() {
        Self.saveLibraryStatic(library)
    }

    private func normalizedKey(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func remainingAutoCooldown(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval {
        max(0, autoCooldownSeconds - (now - lastRemoteRequestAt))
    }

    func requestBlueprint(
        for text: String,
        bypassCooldown: Bool,
        forceNewVariant: Bool = false,
        mode: SculpturePromptMode = .manualTest,
        privacyKeywordsOnly: Bool = false,
        currentMotif: String? = nil,
        onRemoteStart: (() -> Void)? = nil,
        completion: @escaping (Result<SDFBlueprint?, Error>) -> Void
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            completion(.success(nil))
            return
        }

        let effectiveInputText: String
        if mode == .ambientScene && privacyKeywordsOnly {
            let distilled = LocalKeywordDistiller.distill(trimmed)
            if distilled.keywords.isEmpty || distilled.isLikelyDialogueOnly {
                AmbientDiagnosticLogger.log(event: "local_skip", fields: [
                    "reason": distilled.isLikelyDialogueOnly ? "dialogue_only" : "empty_keywords",
                    "currentMotif": currentMotif ?? "",
                    "keywords": distilled.formattedPayload
                ])
                completion(.success(nil))
                return
            }
            effectiveInputText = distilled.formattedPayload
        } else {
            effectiveInputText = trimmed
        }

        let key = normalizedKey(effectiveInputText)
        let related = existingVariants(matching: effectiveInputText)

        if !forceNewVariant {
            if skipKeys.contains(key) {
                AmbientDiagnosticLogger.log(event: "local_skip", fields: [
                    "reason": "cached_skip",
                    "currentMotif": currentMotif ?? "",
                    "keywords": privacyKeywordsOnly ? effectiveInputText : ""
                ])
                completion(.success(nil))
                return
            }
            if let exactHit = library.first(where: { $0.sourceKey == key }) {
                AmbientDiagnosticLogger.log(event: "ai_cache_hit", fields: [
                    "motif": exactHit.blueprint.motif,
                    "variant": exactHit.variant,
                    "currentMotif": currentMotif ?? ""
                ])
                completion(.success(exactHit.blueprint))
                return
            }
            if !bypassCooldown && related.count >= maxAutoVariantsPerMotif {
                let pick = related[passiveCycleCursor % related.count]
                passiveCycleCursor += 1
                completion(.success(pick.blueprint))
                return
            }
        }

        let apiKey = effectiveApiKey
        guard !apiKey.isEmpty else {
            completion(.failure(VertexModelerError.missingAPIKey))
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        if !bypassCooldown && !forceNewVariant && (now - lastRemoteRequestAt) < autoCooldownSeconds {
            AmbientDiagnosticLogger.log(event: "local_skip", fields: [
                "reason": "cooldown",
                "relatedCount": related.count,
                "currentMotif": currentMotif ?? ""
            ])
            if !related.isEmpty {
                let pick = related[passiveCycleCursor % related.count]
                passiveCycleCursor += 1
                completion(.success(pick.blueprint))
            } else {
                completion(.success(nil))
            }
            return
        }
        lastRemoteRequestAt = now
        onRemoteStart?()

        let existingVariantsList = related.map { entry in
            entry.variant.isEmpty ? entry.motif : "\(entry.motif)（\(entry.variant)）"
        }
        let model = effectiveModel
        let projectId = effectiveProjectId

        var reqFields: [String: Any] = [
            "model": model,
            "mode": mode == .ambientScene ? "ambient" : "manual",
            "privacyKeywordsOnly": privacyKeywordsOnly,
            "currentMotif": currentMotif ?? ""
        ]
        if privacyKeywordsOnly {
            reqFields["keywords"] = effectiveInputText
        } else {
            reqFields["charCount"] = effectiveInputText.count
        }
        AmbientDiagnosticLogger.log(event: "ai_request", fields: reqFields)
        queue.async { [weak self] in
            self?.performRemoteRequest(
                text: effectiveInputText,
                cacheKey: key,
                existingVariants: existingVariantsList,
                forceNewVariant: forceNewVariant,
                mode: mode,
                currentMotif: currentMotif,
                apiKey: apiKey,
                projectId: projectId,
                model: model,
                completion: completion
            )
        }
    }

    static func buildEndpointURL(model: String, projectId: String) -> URL? {
        let cleanProject = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanProject.isEmpty {
            return URL(string: "https://aiplatform.googleapis.com/v1/projects/\(cleanProject)/locations/global/publishers/google/models/\(model):generateContent")
        }
        return URL(string: "https://aiplatform.googleapis.com/v1/publishers/google/models/\(model):generateContent")
    }

    private func performRemoteRequest(
        text: String,
        cacheKey: String,
        existingVariants: [String],
        forceNewVariant: Bool,
        mode: SculpturePromptMode,
        currentMotif: String?,
        apiKey: String,
        projectId: String,
        model: String,
        completion: @escaping (Result<SDFBlueprint?, Error>) -> Void
    ) {
        guard let url = Self.buildEndpointURL(model: model, projectId: projectId) else {
            completion(.failure(VertexModelerError.invalidResponse))
            return
        }

        let variantDirective: String
        if existingVariants.isEmpty && !forceNewVariant {
            variantDirective = """
            Set "variant" to a short Japanese nuance/pose/style label (2 to 8 characters, e.g. "丸まる", "湯気マグ", "飛行", "夜景") matching the context of the text.
            """
        } else {
            let listText = existingVariants.isEmpty ? "(none yet)" : existingVariants.joined(separator: ", ")
            variantDirective = """
            The user ALREADY owns these variants in their collection: \(listText).
            You MUST invent a NOTICEABLY DIFFERENT silhouette, pose, action, proportion, or subtype that captures the nuance of the new text (for example: curling vs jumping vs stretching, hot mug vs iced tall glass, side view vs soaring open-wing pose). Give it a distinct "variant" label (2 to 8 Japanese chars) that does not repeat the existing labels.
            """
        }

        let taskLead: String
        switch mode {
        case .ambientScene:
            let motifContext = currentMotif.map { "The creature is currently shaped like \"\($0)\"." } ?? ""
            taskLead = """
            You are the 3D silhouette sculptor for an ambient desktop glyph creature accompanying an author while they write.
            The input below is either a short passage from their draft OR weighted keywords distilled from it (with sensory/repeated terms weighted higher).
            \(motifContext)
            Choose ONE concrete, memorable visual object, animal, plant, weather/scene element, or artifact that best symbolizes the mood or motif of this scene.
            IMPORTANT: Return {"motif":"","englishName":"none","variant":"","primitives":[],"skip":true,"skipReason":"..."} if:
            - the input is mostly conversational chatter/dialogue with no clear visual anchor,
            - there is no strong concrete visual image yet, OR
            - PRIORITY FOR CONTINUITY: the current motif ("\(currentMotif ?? "")") is still relevant to the chapter's main subject (even if a new secondary/background detail like a lighthouse or bird is briefly mentioned once) — keep the current motif with skipReason "現在のモチーフが章の主題に適合".
            Only switch to a new motif when a DIFFERENT concrete subject clearly dominates the passage (higher weight / repeated focus) or the chapter/setting has clearly changed.
            """
        case .manualTest:
            taskLead = """
            You are the 3D silhouette sculptor for a poetic desktop glyph creature ("Design-Ah" minimalist dark sculpture covered in Japanese characters).
            Analyze the user text below and extract ONE most distinctive, concrete visual object, animal, food, instrument, scene element, or landmark.
            If the text is only conversational filler (e.g. "了解", "ありがとう", "おけ", "ok", "www", short greetings with no visual image), return {"motif":"","englishName":"none","variant":"","primitives":[],"skip":true}.
            """
        }

        let prompt = """
        \(taskLead)

        \(variantDirective)

        Design a bold, instantly recognizable 3D SDF sculpture centered near [0, 0, 0] inside [-1.0, 1.0]^3 using 5 to 15 primitives.
        Silhouette readability guidelines:
        - Prioritize unmistakable iconic physical anatomy over disembodied effects: do NOT model light beams, wind, or steam as thick horizontal arms sticking out of a tower/body (which makes landmarks look like people or scarecrows).
        - For architectural landmarks like a lighthouse ("灯台"), emphasize the tapered cylindrical/conical tower shaft, gallery balcony ring, glass lantern room, and domed/conical roof cap (omit wide light beams or keep them razor-thin).
        - For animals and everyday objects, exaggerate distinctive silhouette hooks (ears, tail, curved umbrella J-handle, mug handle, spout, brim, wings) so the outline reads instantly at small desktop scale.

        Available primitive kinds and exact `size` semantics:
        - "sphere": [radius]
        - "ellipsoid": [rx, ry, rz]
        - "box": [halfX, halfY, halfZ]
        - "capsule": [radius, halfHeightY]
        - "cylinder": [radius, halfHeightY]
        - "torus": [majorRadius, minorRadius] (lies in XZ plane unless rotated)
        - "cone": [bottomRadius, halfHeightY, topRadius]
        Fields per primitive:
        - kind: one of above
        - op: "union" | "smoothUnion" | "subtract" | "smoothSubtract"
        - smoothness: 0.02..0.18
        - pos: [x, y, z]
        - rot: [degX, degY, degZ] (optional)
        - size: float array as specified above
        - mirrorX: true for symmetric left/right ears, legs, wings, eyes, wheels, handles (use positive X when mirrorX=true)

        Output ONLY valid, compact single-line JSON (no pretty-printing indentation or markdown) matching:
        {
          "motif": "日本語の基本名詞カテゴリ（2〜6文字。修飾語はvariantへ。例: 猫, コーヒー, 東京タワー, タイプライター）",
          "variant": "姿勢・状態・文脈（2〜8文字、例: 丸まる, ジャンプ, ホット, アイス, 夜, レトロ）",
          "englishName": "snake_case_english_name",
          "accentInk": "cyan" | "yellow" | "pink" | "red" | "green" | "blue" | "purple" | "white",
          "skip": false,
          "skipReason": "skip=trueの時の短い理由（例: 会話のみ / 現在のモチーフと変化なし / 具象物なし）。skip=falseなら空文字",
          "primitives": [ ... ]
        }

        User text:
        \(text)
        """

        var genConfig: [String: Any] = [
            "temperature": forceNewVariant ? 0.55 : 0.42,
            "maxOutputTokens": 8192,
            "responseMimeType": "application/json",
        ]
        if model.hasPrefix("gemini-4") {
            genConfig["thinkingConfig"] = [
                "thinkingLevel": "low",
            ]
        }

        let body: [String: Any] = [
            "contents": [
                [
                    "role": "user",
                    "parts": [["text": prompt]],
                ]
            ],
            "generationConfig": genConfig,
        ]

        guard let httpBody = try? JSONSerialization.data(withJSONObject: body) else {
            completion(.failure(VertexModelerError.invalidResponse))
            return
        }

        var req = URLRequest(url: url, timeoutInterval: 45.0)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = httpBody

        let startedAt = ProcessInfo.processInfo.systemUptime
        URLSession.shared.dataTask(with: req) { [weak self] data, response, err in
            let latencyMs = Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1000).rounded())
            if let err {
                AmbientDiagnosticLogger.log(event: "ai_error", fields: [
                    "error": err.localizedDescription,
                    "latencyMs": latencyMs
                ])
                completion(.failure(err))
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let data else {
                AmbientDiagnosticLogger.log(event: "ai_error", fields: [
                    "error": "missing_data",
                    "status": status,
                    "latencyMs": latencyMs
                ])
                completion(.failure(VertexModelerError.invalidResponse))
                return
            }
            guard (200..<300).contains(status) else {
                let msg = String(data: data, encoding: .utf8) ?? ""
                AmbientDiagnosticLogger.log(event: "ai_error", fields: [
                    "status": status,
                    "error": String(msg.prefix(240)),
                    "latencyMs": latencyMs
                ])
                completion(.failure(VertexModelerError.httpError(status, String(msg.prefix(240)))))
                return
            }
            let meta = Self.extractResponseMeta(from: data)
            if meta.finishReason == "MAX_TOKENS" {
                AmbientDiagnosticLogger.log(event: "ai_error", fields: [
                    "error": "MAX_TOKENS",
                    "finishReason": "MAX_TOKENS",
                    "thoughtTokens": meta.thoughtTokens ?? -1,
                    "outputTokens": meta.outputTokens ?? -1,
                    "latencyMs": latencyMs
                ])
                completion(.failure(VertexModelerError.truncatedMaxTokens(thoughtTokens: meta.thoughtTokens, outputTokens: meta.outputTokens)))
                return
            }
            do {
                let rawText = try Self.extractCandidateText(from: data)
                var bp = try Self.parseBlueprintJSON(rawText)
                if bp.skip == true {
                    self?.skipKeys.insert(cacheKey)
                    AmbientDiagnosticLogger.log(event: "ai_skip", fields: [
                        "skipReason": bp.skipReason ?? "",
                        "currentMotif": currentMotif ?? "",
                        "thoughtTokens": meta.thoughtTokens ?? -1,
                        "outputTokens": meta.outputTokens ?? -1,
                        "latencyMs": latencyMs
                    ])
                    completion(.success(nil))
                    return
                }
                guard !bp.primitives.isEmpty else {
                    AmbientDiagnosticLogger.log(event: "ai_error", fields: [
                        "error": "empty_blueprint",
                        "finishReason": meta.finishReason ?? "",
                        "thoughtTokens": meta.thoughtTokens ?? -1,
                        "outputTokens": meta.outputTokens ?? -1,
                        "latencyMs": latencyMs
                    ])
                    completion(.failure(VertexModelerError.emptyBlueprint))
                    return
                }
                var loggedVariant = (bp.variant ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if let self {
                    let sameMotifCount = self.library.filter { $0.motif == bp.motif }.count
                    var resolvedVariant = loggedVariant
                    if resolvedVariant.isEmpty && sameMotifCount > 0 {
                        resolvedVariant = "案\(sameMotifCount + 1)"
                    }
                    loggedVariant = resolvedVariant
                    bp.variant = resolvedVariant.isEmpty ? nil : resolvedVariant
                    let entry = SavedSculptureEntry(
                        id: UUID().uuidString,
                        motif: bp.motif,
                        variant: resolvedVariant,
                        sourceKey: forceNewVariant ? "\(cacheKey)#\(UUID().uuidString.prefix(6))" : cacheKey,
                        createdAt: Date().timeIntervalSince1970,
                        blueprint: bp
                    )
                    self.library.append(entry)
                    self.saveLibrary()
                }
                AmbientDiagnosticLogger.log(event: "ai_sculpted", fields: [
                    "motif": bp.motif,
                    "variant": loggedVariant,
                    "primitives": bp.primitives.count,
                    "thoughtTokens": meta.thoughtTokens ?? -1,
                    "outputTokens": meta.outputTokens ?? -1,
                    "latencyMs": latencyMs
                ])
                completion(.success(bp))
            } catch {
                AmbientDiagnosticLogger.log(event: "ai_error", fields: [
                    "error": error.localizedDescription,
                    "finishReason": meta.finishReason ?? "",
                    "thoughtTokens": meta.thoughtTokens ?? -1,
                    "outputTokens": meta.outputTokens ?? -1,
                    "latencyMs": latencyMs
                ])
                completion(.failure(error))
            }
        }.resume()
    }

    static func extractResponseMeta(from responseData: Data) -> (finishReason: String?, thoughtTokens: Int?, outputTokens: Int?) {
        guard let root = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            return (nil, nil, nil)
        }
        let finishReason = ((root["candidates"] as? [[String: Any]])?.first?["finishReason"]) as? String
        let usage = root["usageMetadata"] as? [String: Any]
        let thoughtTokens = usage?["thoughtsTokenCount"] as? Int
        let outputTokens = usage?["candidatesTokenCount"] as? Int
        return (finishReason, thoughtTokens, outputTokens)
    }

    static func extractCandidateText(from responseData: Data) throws -> String {
        guard let root = try JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              let candidates = root["candidates"] as? [[String: Any]],
              let first = candidates.first,
              let content = first["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw VertexModelerError.invalidResponse
        }
        let nonThoughtTexts = parts.compactMap { part -> String? in
            if (part["thought"] as? Bool) == true { return nil }
            return part["text"] as? String
        }
        let joined = nonThoughtTexts.joined(separator: "\n")
        guard !joined.isEmpty else { throw VertexModelerError.invalidResponse }
        return joined
    }

    static func parseBlueprintJSON(_ raw: String) throws -> SDFBlueprint {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            let lines = cleaned.components(separatedBy: .newlines)
            let filtered = lines.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
            cleaned = filtered.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let start = cleaned.firstIndex(of: "{"), let end = cleaned.lastIndex(of: "}"), start <= end {
            cleaned = String(cleaned[start...end])
        }
        guard let data = cleaned.data(using: .utf8) else {
            throw VertexModelerError.invalidResponse
        }
        return try JSONDecoder().decode(SDFBlueprint.self, from: data)
    }
}
