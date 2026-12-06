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

struct FastGateDecision: Equatable {
    let skip: Bool
    let skipReason: String
    let motif: String
    let variant: String
    let accentInk: String
}

final class VertexModelerClient {
    static let defaultModel = "gemini-4-hydrogen"
    static let fastFallbackModel = "gemini-3.8-flash"
    static let ambientHedgeDelaySeconds: TimeInterval = 22.0
    static let manualHedgeDelaySeconds: TimeInterval = 18.0
    static let fastGateMaxOutputTokens: Int = 1024
    static let fastGateTimeoutSeconds: TimeInterval = 20.0
    static let supportedModels = [
        "gemini-4-hydrogen",
        "gemini-3.8-flash",
        "gemini-3.5-flash",
        "gemini-3.5-flash-lite",
        "gemini-3-flash-preview",
    ]

    static func fallbackFastModel(for primaryModel: String) -> String? {
        primaryModel.hasPrefix("gemini-4") ? fastFallbackModel : nil
    }

    static func requestTimeout(for mode: SculpturePromptMode) -> TimeInterval {
        switch mode {
        case .ambientScene: return 120.0
        case .manualTest: return 60.0
        }
    }

    var autoCooldownSeconds: TimeInterval = 15.0
    var maxAutoVariantsPerMotif: Int = 6

    private var config: VertexConfig
    private var library: [SavedSculptureEntry] = []
    private var skipKeys: Set<String> = []
    private var lastRemoteRequestAt: TimeInterval = -1000
    private var passiveCycleCursor: Int = 0
    private let queue = DispatchQueue(label: "org.glyphmatter.mascot.vertex", qos: .userInitiated)
    private let urlSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 130.0
        cfg.timeoutIntervalForResource = 150.0
        return URLSession(configuration: cfg)
    }()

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

        if mode == .ambientScene && !forceNewVariant {
            performAmbientFastGate(
                text: effectiveInputText,
                cacheKey: key,
                currentMotif: currentMotif,
                apiKey: apiKey,
                projectId: projectId
            ) { [weak self] gateResult in
                guard let self else { return }
                switch gateResult {
                case .success(let gate):
                    if gate.skip {
                        self.skipKeys.insert(key)
                        completion(.success(nil))
                        return
                    }
                    if !gate.motif.isEmpty,
                       !gate.variant.isEmpty,
                       let exactVariantHit = self.library.first(where: { $0.motif == gate.motif && $0.variant == gate.variant }) {
                        AmbientDiagnosticLogger.log(event: "ai_cache_hit", fields: [
                            "stage": "fast_gate_library",
                            "motif": exactVariantHit.blueprint.motif,
                            "variant": exactVariantHit.variant,
                            "currentMotif": currentMotif ?? ""
                        ])
                        completion(.success(exactVariantHit.blueprint))
                        return
                    }
                    let gateVariants = gate.motif.isEmpty ? existingVariantsList : self.existingVariants(matching: gate.motif).map {
                        $0.variant.isEmpty ? $0.motif : "\($0.motif)（\($0.variant)）"
                    }
                    self.queue.async { [weak self] in
                        self?.performHedgedSculptRequest(
                            text: effectiveInputText,
                            cacheKey: key,
                            existingVariants: gateVariants.isEmpty ? existingVariantsList : gateVariants,
                            forceNewVariant: forceNewVariant,
                            mode: mode,
                            currentMotif: currentMotif,
                            forcedMotif: gate.motif.isEmpty ? nil : gate.motif,
                            forcedVariant: gate.variant.isEmpty ? nil : gate.variant,
                            forcedInk: gate.accentInk.isEmpty ? nil : gate.accentInk,
                            apiKey: apiKey,
                            projectId: projectId,
                            primaryModel: model,
                            completion: completion
                        )
                    }
                case .failure(let gateErr):
                    AmbientDiagnosticLogger.log(event: "fast_gate_fallback", fields: [
                        "error": gateErr.localizedDescription,
                        "currentMotif": currentMotif ?? ""
                    ])
                    self.queue.async { [weak self] in
                        self?.performHedgedSculptRequest(
                            text: effectiveInputText,
                            cacheKey: key,
                            existingVariants: existingVariantsList,
                            forceNewVariant: forceNewVariant,
                            mode: mode,
                            currentMotif: currentMotif,
                            forcedMotif: nil,
                            forcedVariant: nil,
                            forcedInk: nil,
                            apiKey: apiKey,
                            projectId: projectId,
                            primaryModel: model,
                            completion: completion
                        )
                    }
                }
            }
            return
        }

        queue.async { [weak self] in
            self?.performHedgedSculptRequest(
                text: effectiveInputText,
                cacheKey: key,
                existingVariants: existingVariantsList,
                forceNewVariant: forceNewVariant,
                mode: mode,
                currentMotif: currentMotif,
                forcedMotif: nil,
                forcedVariant: nil,
                forcedInk: nil,
                apiKey: apiKey,
                projectId: projectId,
                primaryModel: model,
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

    private func performAmbientFastGate(
        text: String,
        cacheKey: String,
        currentMotif: String?,
        apiKey: String,
        projectId: String,
        completion: @escaping (Result<FastGateDecision, Error>) -> Void
    ) {
        let gateModel = Self.fastFallbackModel
        guard let url = Self.buildEndpointURL(model: gateModel, projectId: projectId) else {
            completion(.failure(VertexModelerError.invalidResponse))
            return
        }
        let motifNow = currentMotif ?? ""
        let gatePrompt = """
        Decide rapidly whether an ambient desktop glyph creature currently shaped like "\(motifNow)" should morph for this author's scene or stay unchanged.
        Return {"s":true,"r":"reason"} if: (a) mostly dialogue/filler without concrete imagery, (b) no clear physical object/animal/landmark/element, OR (c) "\(motifNow)" already fits the chapter's main subject even if secondary background words appear once.
        Otherwise pick ONE iconic concrete noun category ("m", 2-6 Japanese chars) and nuance ("v", 2-6 Japanese chars).
        Output ONLY compact single-line JSON: {"s":bool,"r":"reason","m":"モチーフ","v":"ニュアンス","c":"cyan|yellow|pink|red|green|blue|purple|white"}
        Input: \(text)
        """
        let body: [String: Any] = [
            "contents": [["role": "user", "parts": [["text": gatePrompt]]]],
            "generationConfig": [
                "temperature": 0.25,
                "maxOutputTokens": Self.fastGateMaxOutputTokens,
                "responseMimeType": "application/json",
            ]
        ]
        guard let httpBody = try? JSONSerialization.data(withJSONObject: body) else {
            completion(.failure(VertexModelerError.invalidResponse))
            return
        }
        var req = URLRequest(url: url, timeoutInterval: Self.fastGateTimeoutSeconds)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = httpBody

        let startedAt = ProcessInfo.processInfo.systemUptime
        urlSession.dataTask(with: req) { data, response, err in
            let latencyMs = Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1000).rounded())
            if let err {
                completion(.failure(err))
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let data, (200..<300).contains(status) else {
                completion(.failure(VertexModelerError.httpError(status, "fast_gate")))
                return
            }
            do {
                let rawText = try Self.extractCandidateText(from: data)
                let gate = try Self.parseFastGateJSON(rawText)
                if gate.skip {
                    let meta = Self.extractResponseMeta(from: data)
                    AmbientDiagnosticLogger.log(event: "ai_skip", fields: [
                        "stage": "fast_gate",
                        "model": gateModel,
                        "skipReason": gate.skipReason,
                        "currentMotif": motifNow,
                        "thoughtTokens": meta.thoughtTokens ?? -1,
                        "outputTokens": meta.outputTokens ?? -1,
                        "latencyMs": latencyMs
                    ])
                }
                completion(.success(gate))
            } catch {
                let meta = Self.extractResponseMeta(from: data)
                AmbientDiagnosticLogger.log(event: "fast_gate_parse_error", fields: [
                    "model": gateModel,
                    "finishReason": meta.finishReason ?? "unknown",
                    "thoughtTokens": meta.thoughtTokens ?? -1,
                    "outputTokens": meta.outputTokens ?? -1,
                    "latencyMs": latencyMs,
                    "error": error.localizedDescription
                ])
                completion(.failure(error))
            }
        }.resume()
    }

    private func buildSculptPrompt(
        text: String,
        existingVariants: [String],
        forceNewVariant: Bool,
        mode: SculpturePromptMode,
        currentMotif: String?,
        forcedMotif: String?,
        forcedVariant: String?,
        forcedInk: String?
    ) -> String {
        let variantDirective: String
        if existingVariants.isEmpty && !forceNewVariant {
            variantDirective = "Set \"v\" to a short Japanese nuance/pose/style label (2 to 8 chars, e.g. \"丸まる\", \"夜景\")."
        } else {
            let listText = existingVariants.isEmpty ? "(none yet)" : existingVariants.joined(separator: ", ")
            variantDirective = """
            The user ALREADY owns these variants: \(listText).
            Invent a NOTICEABLY DIFFERENT silhouette/pose/proportion and give it a distinct "v" label that does not repeat existing labels.
            """
        }

        let targetDirective: String
        if let forcedMotif, !forcedMotif.isEmpty {
            let vHint = forcedVariant.map { " (nuance: \"\($0)\", accent: \"\(forcedInk ?? "cyan")\")" } ?? ""
            targetDirective = "Sculpt the concrete motif \"\(forcedMotif)\"\(vHint) directly with \"s\":false."
        } else {
            switch mode {
            case .ambientScene:
                let motifContext = currentMotif.map { "Current shape: \"\($0)\"." } ?? ""
                targetDirective = """
                \(motifContext)
                Choose ONE iconic visual motif symbolizing this scene, OR return {"s":true,"r":"reason","m":"","e":"none","v":"","p":[]} if pure dialogue/no visual anchor or if "\(currentMotif ?? "")" still fits the chapter's main subject.
                """
            case .manualTest:
                targetDirective = """
                Extract ONE concrete visual object/animal/landmark from the user text, or return {"s":true,"r":"filler","m":"","e":"none","v":"","p":[]} for pure conversational filler.
                """
            }
        }

        return """
        3D SDF sculptor for a desktop glyph creature. \(targetDirective)
        \(variantDirective)
        Design 8 to 16 bold, expressive primitives centered near [0,0,0] inside [-1.0,1.0]^3.
        Silhouette & pose rules:
        - Sculpt the object cleanly upright in local coords, then use top-level `"pr":[degX,degY,degZ]` to give dynamic natural tilt/pose instead of stiff vertical 0° (e.g. tilted umbrella `[8,0,-24]`, diving meteor `[12,-15,-38]`, leaning pen/guitar `[0,0,-16]`, upright building `[0,0,0]`).
        - Use top-level `"at"` for living glyph atmosphere around the object when fitting: `"rain"` (umbrellas/rainy scenes), `"snow"` (winter), `"meteor"` (meteors/comets/fire), `"petals"` (blossoms/wind), `"steam"` (coffee/ramen/onsen), else `"none"`.
        - Prioritize unmistakable physical anatomy (curved J-handles, spoked wheels, pitched gable roofs, gallery/lantern-room/domed lighthouses, graceful S-tails); never model steam/light beams as stiff side arms.
        Compact primitive tuple (13 or 14 elements):
        [kind, op, smoothness, x, y, z, rx, ry, rz, s0, s1, s2, mirrorX] or with optional 14th modifier dict {"pts":[...],"rr":N,"rl":[N,dx,dy,dz],"sh":t}
        - kind: "sp"(sphere:[r,0,0]), "el"(ellipsoid:[rx,ry,rz]), "bx"(box:[hx,hy,hz]), "ca"(capsule:[r,hh,0]), "cy"(cylinder:[r,hh,0]), "to"(torus:[maj,min,0] in XZ), "co"(cone:[botR,hh,topR]), "pr"(triangular gable prism:[hx,hy,hz]), "lv"(360 lathe:[maxR,hh,0] + pts:[r0,y0,r1,y1,...]), "tb"(tapered 3D Bezier tube:[rStart,rEnd,0] + pts:[x0,y0,z0,x1,y1,z1,x2,y2,z2])
        - op: "u"(union), "su"(smoothUnion), "sub"(subtract), "ss"(smoothSubtract); mirrorX: 1 for L/R symmetry (pos x>=0) else 0.
        - modifiers: "rr":2..24 radial repeat around local Y (ribs/spokes/petals), "rl":[N,dx,dy,dz] linear repeat (books/keys/windows), "sh":0.02..0.12 hollow shell.
        Output ONLY compact single-line JSON (no whitespace/markdown):
        {"m":"基本名詞2-6字","v":"状態2-8字","e":"snake_case","c":"cyan|yellow|pink|red|green|blue|purple|white","s":false,"r":"","pr":[8,0,-24],"at":"rain","p":[["lv","u",0.04,0,0.2,0,0,0,0,0.8,0.4,0,0,{"pts":[0.01,0.42,0.52,0.34,0.80,0.05],"sh":0.03}],["tb","su",0.03,0,0,0,0,0,0,0.025,0.03,0,0,{"pts":[0,0.42,0,0,-0.45,0,0.18,-0.65,0]}]]}
        Input: \(text)
        """
    }

    private func makeSculptURLRequest(
        targetModel: String,
        projectId: String,
        apiKey: String,
        prompt: String,
        forceNewVariant: Bool,
        timeout: TimeInterval
    ) -> URLRequest? {
        guard let url = Self.buildEndpointURL(model: targetModel, projectId: projectId) else { return nil }
        var genConfig: [String: Any] = [
            "temperature": forceNewVariant ? 0.55 : 0.42,
            "maxOutputTokens": targetModel.hasPrefix("gemini-4") ? 8192 : 2048,
            "responseMimeType": "application/json",
        ]
        if targetModel.hasPrefix("gemini-4") {
            genConfig["thinkingConfig"] = ["thinkingLevel": "low"]
        }
        let body: [String: Any] = [
            "contents": [["role": "user", "parts": [["text": prompt]]]],
            "generationConfig": genConfig,
        ]
        guard let httpBody = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = httpBody
        return req
    }

    private func performHedgedSculptRequest(
        text: String,
        cacheKey: String,
        existingVariants: [String],
        forceNewVariant: Bool,
        mode: SculpturePromptMode,
        currentMotif: String?,
        forcedMotif: String?,
        forcedVariant: String?,
        forcedInk: String?,
        apiKey: String,
        projectId: String,
        primaryModel: String,
        completion: @escaping (Result<SDFBlueprint?, Error>) -> Void
    ) {
        let prompt = buildSculptPrompt(
            text: text,
            existingVariants: existingVariants,
            forceNewVariant: forceNewVariant,
            mode: mode,
            currentMotif: currentMotif,
            forcedMotif: forcedMotif,
            forcedVariant: forcedVariant,
            forcedInk: forcedInk
        )
        let primaryTimeout = Self.requestTimeout(for: mode)
        guard let primaryReq = makeSculptURLRequest(
            targetModel: primaryModel,
            projectId: projectId,
            apiKey: apiKey,
            prompt: prompt,
            forceNewVariant: forceNewVariant,
            timeout: primaryTimeout
        ) else {
            completion(.failure(VertexModelerError.invalidResponse))
            return
        }

        let backupModel = Self.fallbackFastModel(for: primaryModel)
        let raceQueue = DispatchQueue(label: "org.glyphmatter.mascot.race")
        let startedAt = ProcessInfo.processInfo.systemUptime
        var settled = false
        var primaryTask: URLSessionDataTask?
        var backupTask: URLSessionDataTask?
        var hedgeTimer: DispatchWorkItem?
        var backupStarted = (backupModel == nil)
        var primaryDone = false
        var backupDone = (backupModel == nil)

        func finishSuccess(bp: SDFBlueprint?, winningModel: String, isHedgedFallback: Bool, meta: (finishReason: String?, thoughtTokens: Int?, outputTokens: Int?)) {
            let latencyMs = Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1000).rounded())
            if var bp {
                if bp.skip == true {
                    skipKeys.insert(cacheKey)
                    AmbientDiagnosticLogger.log(event: "ai_skip", fields: [
                        "stage": "sculpt",
                        "winningModel": winningModel,
                        "hedgedFallback": isHedgedFallback,
                        "skipReason": bp.skipReason ?? "",
                        "currentMotif": currentMotif ?? "",
                        "thoughtTokens": meta.thoughtTokens ?? -1,
                        "outputTokens": meta.outputTokens ?? -1,
                        "latencyMs": latencyMs
                    ])
                    completion(.success(nil))
                    return
                }
                let sameMotifCount = library.filter { $0.motif == bp.motif }.count
                var resolvedVariant = (bp.variant ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if resolvedVariant.isEmpty && sameMotifCount > 0 {
                    resolvedVariant = "案\(sameMotifCount + 1)"
                }
                bp.variant = resolvedVariant.isEmpty ? nil : resolvedVariant
                let entry = SavedSculptureEntry(
                    id: UUID().uuidString,
                    motif: bp.motif,
                    variant: resolvedVariant,
                    sourceKey: forceNewVariant ? "\(cacheKey)#\(UUID().uuidString.prefix(6))" : cacheKey,
                    createdAt: Date().timeIntervalSince1970,
                    blueprint: bp
                )
                library.append(entry)
                saveLibrary()
                AmbientDiagnosticLogger.log(event: "ai_sculpted", fields: [
                    "winningModel": winningModel,
                    "hedgedFallback": isHedgedFallback,
                    "motif": bp.motif,
                    "variant": resolvedVariant,
                    "primitives": bp.primitives.count,
                    "thoughtTokens": meta.thoughtTokens ?? -1,
                    "outputTokens": meta.outputTokens ?? -1,
                    "latencyMs": latencyMs
                ])
                completion(.success(bp))
            } else {
                completion(.success(nil))
            }
        }

        func evaluateResponse(data: Data?, response: URLResponse?, err: Error?) -> Result<(SDFBlueprint, (finishReason: String?, thoughtTokens: Int?, outputTokens: Int?)), Error> {
            if let err { return .failure(err) }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let data else { return .failure(VertexModelerError.invalidResponse) }
            guard (200..<300).contains(status) else {
                let msg = String(data: data, encoding: .utf8) ?? ""
                return .failure(VertexModelerError.httpError(status, String(msg.prefix(240))))
            }
            let meta = Self.extractResponseMeta(from: data)
            if meta.finishReason == "MAX_TOKENS" {
                return .failure(VertexModelerError.truncatedMaxTokens(thoughtTokens: meta.thoughtTokens, outputTokens: meta.outputTokens))
            }
            do {
                let rawText = try Self.extractCandidateText(from: data)
                let bp = try Self.parseBlueprintJSON(rawText)
                if bp.skip != true && bp.primitives.isEmpty {
                    return .failure(VertexModelerError.emptyBlueprint)
                }
                return .success((bp, meta))
            } catch {
                return .failure(error)
            }
        }

        func startBackupIfNeeded(trigger: String) {
            guard !settled, !backupStarted, let bModel = backupModel else { return }
            backupStarted = true
            backupDone = false
            guard let backupReq = makeSculptURLRequest(
                targetModel: bModel,
                projectId: projectId,
                apiKey: apiKey,
                prompt: prompt,
                forceNewVariant: forceNewVariant,
                timeout: 30.0
            ) else {
                backupDone = true
                return
            }
            AmbientDiagnosticLogger.log(event: "ai_hedge_started", fields: [
                "trigger": trigger,
                "primaryModel": primaryModel,
                "backupModel": bModel,
                "currentMotif": currentMotif ?? ""
            ])
            let task = urlSession.dataTask(with: backupReq) { data, response, err in
                let outcome = evaluateResponse(data: data, response: response, err: err)
                raceQueue.async {
                    guard !settled else { return }
                    backupDone = true
                    switch outcome {
                    case .success(let (bp, meta)):
                        settled = true
                        hedgeTimer?.cancel()
                        primaryTask?.cancel()
                        finishSuccess(bp: bp, winningModel: bModel, isHedgedFallback: true, meta: meta)
                    case .failure(let bErr):
                        if primaryDone {
                            settled = true
                            let latencyMs = Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1000).rounded())
                            AmbientDiagnosticLogger.log(event: "ai_error", fields: [
                                "error": bErr.localizedDescription,
                                "model": bModel,
                                "latencyMs": latencyMs
                            ])
                            completion(.failure(bErr))
                        }
                    }
                }
            }
            backupTask = task
            task.resume()
        }

        let pTask = urlSession.dataTask(with: primaryReq) { data, response, err in
            let outcome = evaluateResponse(data: data, response: response, err: err)
            raceQueue.async {
                guard !settled else { return }
                primaryDone = true
                switch outcome {
                case .success(let (bp, meta)):
                    settled = true
                    hedgeTimer?.cancel()
                    backupTask?.cancel()
                    finishSuccess(bp: bp, winningModel: primaryModel, isHedgedFallback: false, meta: meta)
                case .failure(let pErr):
                    if backupModel != nil && !backupStarted {
                        hedgeTimer?.cancel()
                        startBackupIfNeeded(trigger: "primary_early_error")
                    } else if backupDone {
                        settled = true
                        let latencyMs = Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1000).rounded())
                        AmbientDiagnosticLogger.log(event: "ai_error", fields: [
                            "error": pErr.localizedDescription,
                            "model": primaryModel,
                            "latencyMs": latencyMs
                        ])
                        completion(.failure(pErr))
                    }
                }
            }
        }

        raceQueue.sync {
            primaryTask = pTask
            if backupModel != nil {
                let delay = (mode == .ambientScene) ? Self.ambientHedgeDelaySeconds : Self.manualHedgeDelaySeconds
                let work = DispatchWorkItem {
                    startBackupIfNeeded(trigger: "hedge_timer_\(Int(delay))s")
                }
                hedgeTimer = work
                raceQueue.asyncAfter(deadline: .now() + delay, execute: work)
            }
        }
        pTask.resume()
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

    private static func stripJSONWrapper(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            let lines = cleaned.components(separatedBy: .newlines)
            let filtered = lines.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
            cleaned = filtered.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let start = cleaned.firstIndex(of: "{"), let end = cleaned.lastIndex(of: "}"), start <= end {
            cleaned = String(cleaned[start...end])
        }
        return cleaned
    }

    static func parseFastGateJSON(_ raw: String) throws -> FastGateDecision {
        let cleaned = stripJSONWrapper(raw)
        guard let data = cleaned.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw VertexModelerError.invalidResponse
        }
        let skip = (dict["s"] as? Bool) ?? (dict["skip"] as? Bool) ?? false
        let skipReason = (dict["r"] as? String) ?? (dict["skipReason"] as? String) ?? (dict["reason"] as? String) ?? ""
        let motif = (dict["m"] as? String) ?? (dict["motif"] as? String) ?? ""
        let variant = (dict["v"] as? String) ?? (dict["variant"] as? String) ?? ""
        let ink = (dict["c"] as? String) ?? (dict["accentInk"] as? String) ?? (dict["ink"] as? String) ?? "cyan"
        return FastGateDecision(skip: skip, skipReason: skipReason, motif: motif, variant: variant, accentInk: ink)
    }

    static func parseBlueprintJSON(_ raw: String) throws -> SDFBlueprint {
        let cleaned = stripJSONWrapper(raw)
        guard let data = cleaned.data(using: .utf8) else {
            throw VertexModelerError.invalidResponse
        }
        if let decoded = try? JSONDecoder().decode(SDFBlueprint.self, from: data) {
            return decoded
        }
        guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw VertexModelerError.invalidResponse
        }

        let kindMap: [String: String] = [
            "sp": "sphere", "sphere": "sphere",
            "el": "ellipsoid", "ellipsoid": "ellipsoid",
            "bx": "box", "box": "box",
            "ca": "capsule", "capsule": "capsule",
            "cy": "cylinder", "cylinder": "cylinder",
            "to": "torus", "torus": "torus",
            "co": "cone", "cone": "cone",
            "pr": "prism", "prism": "prism",
            "lv": "lathe", "lathe": "lathe",
            "tb": "tube", "tube": "tube"
        ]
        let opMap: [String: String] = [
            "u": "union", "union": "union",
            "su": "smoothUnion", "smoothunion": "smoothUnion",
            "sub": "subtract", "subtract": "subtract",
            "ss": "smoothSubtract", "smoothsubtract": "smoothSubtract"
        ]

        func num(_ arr: [Any], _ idx: Int, _ def: Float = 0) -> Float {
            guard idx >= 0, idx < arr.count else { return def }
            if let v = arr[idx] as? NSNumber { return v.floatValue }
            if let d = arr[idx] as? Double { return Float(d) }
            if let i = arr[idx] as? Int { return Float(i) }
            return def
        }

        func floatArray(_ rawVal: Any?) -> [Float]? {
            guard let anyArr = rawVal as? [Any], !anyArr.isEmpty else { return nil }
            return anyArr.compactMap { elem -> Float? in
                if let n = elem as? NSNumber { return n.floatValue }
                if let d = elem as? Double { return Float(d) }
                if let i = elem as? Int { return Float(i) }
                return nil
            }
        }

        let motif = (dict["m"] as? String) ?? (dict["motif"] as? String) ?? ""
        let variant = (dict["v"] as? String) ?? (dict["variant"] as? String)
        let english = (dict["e"] as? String) ?? (dict["englishName"] as? String) ?? "sculpture"
        let ink = (dict["c"] as? String) ?? (dict["accentInk"] as? String) ?? "cyan"
        let skip = (dict["s"] as? Bool) ?? (dict["skip"] as? Bool) ?? false
        let skipReason = (dict["r"] as? String) ?? (dict["skipReason"] as? String)
        let poseRot = floatArray(dict["pr"] ?? dict["poseRot"])
        let atmosphere = (dict["at"] as? String) ?? (dict["atmosphere"] as? String)

        let rawTuples = (dict["p"] as? [[Any]]) ?? []
        var primitives: [SDFPrimitive] = []
        primitives.reserveCapacity(rawTuples.count)

        for arr in rawTuples {
            guard arr.count >= 10 else { continue }
            let kRaw = (arr[0] as? String)?.lowercased() ?? "sp"
            let oRaw = (arr[1] as? String)?.lowercased() ?? "su"
            let kind = kindMap[kRaw] ?? kRaw
            let op = opMap[oRaw] ?? oRaw
            let smooth = num(arr, 2, 0.06)
            let pos: [Float] = [num(arr, 3), num(arr, 4), num(arr, 5)]
            let rx = num(arr, 6), ry = num(arr, 7), rz = num(arr, 8)
            let rot: [Float]? = (abs(rx) > 0.01 || abs(ry) > 0.01 || abs(rz) > 0.01) ? [rx, ry, rz] : nil
            let s0 = num(arr, 9, 0.3), s1 = num(arr, 10, 0.3), s2 = num(arr, 11, 0.3)
            let size: [Float]
            switch kind {
            case "sphere": size = [s0]
            case "capsule", "cylinder", "torus", "lathe", "tube": size = [s0, s1]
            default: size = [s0, s1, s2]
            }
            let mirrorX = num(arr, 12, 0) != 0

            var points: [Float]? = nil
            var repeatRadial: Int? = nil
            var repeatLinear: [Float]? = nil
            var shell: Float? = nil
            if arr.count >= 14, let mods = arr[13] as? [String: Any] {
                points = floatArray(mods["pts"] ?? mods["points"])
                if let rrNum = (mods["rr"] ?? mods["repeatRadial"]) as? NSNumber {
                    repeatRadial = rrNum.intValue
                }
                repeatLinear = floatArray(mods["rl"] ?? mods["repeatLinear"])
                if let shNum = (mods["sh"] ?? mods["shell"]) as? NSNumber {
                    shell = shNum.floatValue
                }
            }

            primitives.append(SDFPrimitive(
                kind: kind,
                op: op,
                smoothness: smooth,
                pos: pos,
                rot: rot,
                size: size,
                mirrorX: mirrorX,
                points: points,
                repeatRadial: repeatRadial,
                repeatLinear: repeatLinear,
                shell: shell
            ))
        }

        return SDFBlueprint(
            motif: motif,
            englishName: english,
            variant: variant,
            accentInk: ink,
            primitives: primitives,
            skip: skip,
            skipReason: skipReason,
            poseRot: poseRot,
            atmosphere: atmosphere
        )
    }
}
