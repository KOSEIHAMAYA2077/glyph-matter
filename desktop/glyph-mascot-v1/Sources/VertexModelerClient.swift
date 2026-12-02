import Foundation

struct VertexConfig: Codable {
    var apiKey: String
    var model: String
    var enabled: Bool
}

enum VertexModelerError: Error, LocalizedError {
    case missingAPIKey
    case invalidResponse
    case httpError(Int, String)
    case emptyBlueprint

    var errorDescription: String? {
        switch self {
        case .missingAPIKey: return "Vertex AI APIキーが未設定です"
        case .invalidResponse: return "Vertex AI 応答の解析に失敗しました"
        case .httpError(let code, let detail): return "Vertex AI HTTP \(code): \(detail)"
        case .emptyBlueprint: return "3D設計図が空でした"
        }
    }
}

final class VertexModelerClient {
    static let defaultModel = "gemini-4-hydrogen"
    static let supportedModels = [
        "gemini-4-hydrogen",
        "gemini-3.8-flash",
        "gemini-3.5-flash",
        "gemini-3.5-flash-lite",
    ]

    var autoCooldownSeconds: TimeInterval = 15.0
    private var config: VertexConfig
    private var cache: [String: SDFBlueprint] = [:]
    private var lastRemoteRequestAt: TimeInterval = -1000
    private let queue = DispatchQueue(label: "org.glyphmatter.mascot.vertex", qos: .userInitiated)

    private static var supportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("org.glyphmatter.mascot.v1", isDirectory: true)
    }

    private static var configURL: URL {
        supportDir.appendingPathComponent("vertex-config.json")
    }

    private static var cacheURL: URL {
        supportDir.appendingPathComponent("blueprint-cache.json")
    }

    init() {
        self.config = Self.loadConfig()
        self.cache = Self.loadCache()
    }

    var effectiveApiKey: String {
        let stored = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stored.isEmpty { return stored }
        return (ProcessInfo.processInfo.environment["VERTEX_API_KEY"] ?? "")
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
            return Self.defaultModel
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

    func saveConfig(apiKey: String?, model: String, enabled: Bool) {
        if let apiKey {
            config.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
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

    private static func loadConfig() -> VertexConfig {
        if let data = try? Data(contentsOf: configURL),
           var decoded = try? JSONDecoder().decode(VertexConfig.self, from: data) {
            if decoded.model.hasPrefix("gemini-2.5") || decoded.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                decoded.model = defaultModel
            }
            return decoded
        }
        let envKey = ProcessInfo.processInfo.environment["VERTEX_API_KEY"] ?? ""
        return VertexConfig(apiKey: "", model: defaultModel, enabled: !envKey.isEmpty)
    }

    private static func loadCache() -> [String: SDFBlueprint] {
        guard let data = try? Data(contentsOf: cacheURL),
              let decoded = try? JSONDecoder().decode([String: SDFBlueprint].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveCache() {
        do {
            try FileManager.default.createDirectory(at: Self.supportDir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(cache)
            try data.write(to: Self.cacheURL, options: [.atomic])
        } catch {
            // Non-fatal
        }
    }

    private func normalizedKey(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var savedBlueprints: [SDFBlueprint] {
        var uniqueByMotif: [String: SDFBlueprint] = [:]
        for bp in cache.values where bp.skip != true && !bp.motif.isEmpty && !bp.primitives.isEmpty {
            uniqueByMotif[bp.motif] = bp
        }
        return uniqueByMotif.values.sorted { $0.motif < $1.motif }
    }

    func requestBlueprint(
        for text: String,
        bypassCooldown: Bool,
        onRemoteStart: (() -> Void)? = nil,
        completion: @escaping (Result<SDFBlueprint?, Error>) -> Void
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            completion(.success(nil))
            return
        }

        let key = normalizedKey(trimmed)
        if let cached = cache[key] {
            completion(.success(cached.skip == true ? nil : cached))
            return
        }

        if let motifHit = savedBlueprints.first(where: { $0.motif.count >= 2 && trimmed.localizedCaseInsensitiveContains($0.motif) }) {
            completion(.success(motifHit))
            return
        }

        let apiKey = effectiveApiKey
        guard !apiKey.isEmpty else {
            completion(.failure(VertexModelerError.missingAPIKey))
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        if !bypassCooldown && (now - lastRemoteRequestAt) < autoCooldownSeconds {
            completion(.success(nil))
            return
        }
        lastRemoteRequestAt = now
        onRemoteStart?()

        let model = effectiveModel
        queue.async { [weak self] in
            self?.performRemoteRequest(text: trimmed, cacheKey: key, apiKey: apiKey, model: model, completion: completion)
        }
    }

    private func performRemoteRequest(
        text: String,
        cacheKey: String,
        apiKey: String,
        model: String,
        completion: @escaping (Result<SDFBlueprint?, Error>) -> Void
    ) {
        guard let url = URL(string: "https://aiplatform.googleapis.com/v1/publishers/google/models/\(model):generateContent") else {
            completion(.failure(VertexModelerError.invalidResponse))
            return
        }

        let prompt = """
        You are the 3D silhouette sculptor for a poetic desktop glyph creature ("Design-Ah" minimalist dark sculpture covered in Japanese characters).
        Analyze the user text below and extract ONE most distinctive, concrete visual object, animal, food, instrument, or landmark.
        If the text is only conversational filler (e.g. "了解", "ありがとう", "おけ", "ok", "www", short greetings with no visual image), return {"motif":"","englishName":"none","primitives":[],"skip":true}.

        Otherwise design a bold, instantly recognizable 3D SDF sculpture centered near [0, 0, 0] inside [-1.0, 1.0]^3 using 5 to 15 primitives.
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

        Output ONLY valid JSON matching:
        {
          "motif": "日本語のモチーフ名（2〜10文字）",
          "englishName": "snake_case_english_name",
          "accentInk": "cyan" | "yellow" | "pink" | "red" | "green" | "blue" | "purple" | "white",
          "skip": false,
          "primitives": [ ... ]
        }

        User text:
        \(text)
        """

        var genConfig: [String: Any] = [
            "temperature": 0.35,
            "maxOutputTokens": 2048,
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

        var req = URLRequest(url: url, timeoutInterval: 20.0)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = httpBody

        URLSession.shared.dataTask(with: req) { [weak self] data, response, err in
            if let err {
                completion(.failure(err))
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let data else {
                completion(.failure(VertexModelerError.invalidResponse))
                return
            }
            guard (200..<300).contains(status) else {
                let msg = String(data: data, encoding: .utf8) ?? ""
                completion(.failure(VertexModelerError.httpError(status, String(msg.prefix(240)))))
                return
            }
            do {
                let rawText = try Self.extractCandidateText(from: data)
                let bp = try Self.parseBlueprintJSON(rawText)
                if bp.skip == true {
                    completion(.success(nil))
                    return
                }
                guard !bp.primitives.isEmpty else {
                    completion(.failure(VertexModelerError.emptyBlueprint))
                    return
                }
                self?.cache[cacheKey] = bp
                if !bp.motif.isEmpty {
                    self?.cache[bp.motif.lowercased()] = bp
                }
                self?.saveCache()
                completion(.success(bp))
            } catch {
                completion(.failure(error))
            }
        }.resume()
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
