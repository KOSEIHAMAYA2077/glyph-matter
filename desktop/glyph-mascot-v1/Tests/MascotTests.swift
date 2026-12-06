import CoreText
import Foundation
import simd

func assertTrue(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("Assertion failed: \(msg)\n", stderr)
        exit(1)
    }
}

@main
enum MascotTestRunner {
    static func main() {
        // 1. Delta extraction
        assertTrue(computeTextDelta(prev: "はじめ", next: "はじめまして") == "まして", "append delta")
        assertTrue(computeTextDelta(prev: "alpha omega", next: "alpha beta omega") == "beta ", "mid insert delta")
        assertTrue(computeTextDelta(prev: "削る文章", next: "文章") == "", "pure deletion returns empty")
        assertTrue(computeTextDelta(prev: "同じ", next: "同じ") == "", "identical returns empty")

        // 2. Ambient association hysteresis
        let engine = AmbientAssociationEngine(initialShape: .jellyfish, initialInk: .cyan)
        let neg = engine.ingest("これは鳥ではない", now: 1.0)
        assertTrue(neg.shape == .jellyfish, "single negated line should not switch immediately")

        _ = engine.ingest("森の上を鳥が翼を広げて飛ぶ", now: 3.0)
        let sustained = engine.ingest("ツバメが空高く羽ばたく風", now: 6.0)
        assertTrue(sustained.shape == .bird && sustained.switched, "sustained theme past cooldown should switch to bird")

        // 3. Unique silhouette parts
        assertTrue(MascotRenderer.uniqueParts(for: .jellyfish).count == 9, "jellyfish has 1 bell + 8 tentacles")
        assertTrue(MascotRenderer.uniqueParts(for: .butterfly).count == 3, "butterfly has 1 body + 2 wings")

        // 4. GlobalEnterBridge safety & delta extraction
        assertTrue(isSecureAXElement(role: "AXSecureTextField", subrole: nil), "secure role blocked")
        assertTrue(isSecureAXElement(role: "AXTextField", subrole: "AXSecureTextField"), "secure subrole blocked")
        assertTrue(!isSecureAXElement(role: "AXTextArea", subrole: nil), "normal text area allowed")
        assertTrue(isExcludedAppBundle("com.1password.1password"), "1password excluded")
        assertTrue(isExcludedAppBundle("org.glyphmatter.mascot.v1"), "self excluded")
        assertTrue(!isExcludedAppBundle("com.apple.Notes"), "Notes allowed")

        let chatSubmit = extractEnterText(baseline: "", cachedBefore: "クラゲが海を漂う", nowVal: "クラゲが海を漂う", afterVal: "")
        assertTrue(chatSubmit.emit == "クラゲが海を漂う" && chatSubmit.nextBaseline == "", "chat clear emits submitted message")

        let preCleared = extractEnterText(baseline: "", cachedBefore: "夜空の花火", nowVal: "", afterVal: "")
        assertTrue(preCleared.emit == "夜空の花火", "pre-cleared submit uses cached text")

        let editorNewline = extractEnterText(baseline: "一行目", cachedBefore: "一行目\n二行目の鳥", nowVal: "一行目\n二行目の鳥", afterVal: "一行目\n二行目の鳥\n")
        assertTrue(editorNewline.emit == "二行目の鳥", "multiline newline emits newly added line")

        let unchanged = extractEnterText(baseline: "既存の文章", cachedBefore: "既存の文章", nowVal: "既存の文章", afterVal: "既存の文章")
        assertTrue(unchanged.emit == "", "unchanged focus does not emit pre-existing text")

        // 5. Font styles & procedural ASMR sound synthesizer
        assertTrue(MascotFontStyle.allCases.count == 3, "three mascot font styles defined")
        for fs in MascotFontStyle.allCases {
            let ct = fs.createCTFont(size: 32)
            assertTrue(CTFontGetSize(ct) == 32, "font size matches for \(fs.rawValue)")
        }

        let tone = MascotSoundEngine.synthesizeToneSamples(frequency: 523.25, duration: 0.14, gain: 0.34)
        let expectedCount = Int(0.14 * MascotSoundEngine.defaultSampleRate)
        assertTrue(tone.count == expectedCount, "synthesized sample count matches duration")
        let maxAbs = tone.map { abs($0) }.max() ?? 0
        assertTrue(maxAbs > 0.05 && maxAbs <= 1.0, "synthesized tone amplitude stays in valid normalized bounds")

        // 6. Procedural SDF Surface Nets Modeler & Vertex JSON parser
        assertTrue(ProceduralSDFModeler.builtinBlueprints.count == 4, "four builtin SDF showcase blueprints defined")
        for bp in ProceduralSDFModeler.builtinBlueprints {
            guard let model = ProceduralSDFModeler.buildModel(from: bp) else {
                assertTrue(false, "failed to mesh SDF blueprint \(bp.englishName)")
                return
            }
            assertTrue(model.vertices.count >= 300, "mesh vertex count sufficient for \(bp.englishName)")
            assertTrue(model.samples.count >= 400 && model.samples.count <= ProceduralSDFModeler.sampleTargetCount, "flow sample count within bounds for \(bp.englishName)")
            for s in model.samples {
                let bStart = Int(s.position.w + 0.5)
                let bLen = Int(s.normal.w + 0.5)
                assertTrue(bStart >= 0 && bLen >= 1 && bStart + bLen <= model.samples.count, "valid elevation flow band metadata for \(bp.englishName)")
            }
            var maxRad: Float = 0
            for v in model.vertices {
                let p = SIMD3<Float>(v.position.x, v.position.y, v.position.z)
                assertTrue(p.x.isFinite && p.y.isFinite && p.z.isFinite, "mesh vertex finite for \(bp.englishName)")
                maxRad = max(maxRad, simd_length(p))
            }
            assertTrue(maxRad >= 1.1 && maxRad <= 1.5, "mesh normalized radius within bounds for \(bp.englishName): \(maxRad)")
        }

        assertTrue(ProceduralSDFModeler.matchBuiltinBlueprint(for: "コーヒー飲みたい")?.motif == "コーヒーカップ", "offline SDF keyword matches coffee")
        assertTrue(ProceduralSDFModeler.matchBuiltinBlueprint(for: "猫が丸くなってる")?.motif == "猫", "offline SDF keyword matches cat")

        let fencedJSON = """
        ```json
        {"motif":"テストカップ","englishName":"test_cup","accentInk":"cyan","skip":false,"primitives":[{"kind":"cylinder","op":"union","pos":[0,0,0],"size":[0.5,0.5]}]}
        ```
        """
        guard let parsed = try? VertexModelerClient.parseBlueprintJSON(fencedJSON) else {
            assertTrue(false, "VertexModelerClient should parse fenced JSON")
            return
        }
        assertTrue(parsed.motif == "テストカップ" && parsed.primitives.count == 1, "parsed motif & primitive count")

        let skipJSON = #"{"motif":"","englishName":"none","primitives":[],"skip":true}"#
        guard let parsedSkip = try? VertexModelerClient.parseBlueprintJSON(skipJSON) else {
            assertTrue(false, "VertexModelerClient should parse skip JSON")
            return
        }
        assertTrue(parsedSkip.skip == true, "skip flag decoded")

        assertTrue(VertexModelerClient.defaultModel == "gemini-4-hydrogen", "default model is gemini-4-hydrogen")
        assertTrue(VertexModelerClient.supportedModels.contains("gemini-4-hydrogen"), "hydrogen in supportedModels")
        assertTrue(
            VertexModelerClient.buildEndpointURL(model: "gemini-4-hydrogen", projectId: "sample-proj")?.absoluteString
                == "https://aiplatform.googleapis.com/v1/projects/sample-proj/locations/global/publishers/google/models/gemini-4-hydrogen:generateContent",
            "global project endpoint URL built cleanly for hydrogen"
        )
        assertTrue(
            VertexModelerClient.buildEndpointURL(model: "gemini-3.8-flash", projectId: "")?.absoluteString
                == "https://aiplatform.googleapis.com/v1/publishers/google/models/gemini-3.8-flash:generateContent",
            "fallback express URL without projectId"
        )

        let thoughtResponse = #"{"candidates":[{"content":{"parts":[{"thought":true,"text":"thinking about coordinates..."},{"text":"{\"motif\":\"塔\",\"englishName\":\"tower\",\"accentInk\":\"cyan\",\"skip\":false,\"primitives\":[{\"kind\":\"cone\",\"pos\":[0,0,0],\"size\":[0.5,0.9,0.05]}]}"}]}}]}"#
        guard let extracted = try? VertexModelerClient.extractCandidateText(from: Data(thoughtResponse.utf8)),
              let parsedThought = try? VertexModelerClient.parseBlueprintJSON(extracted) else {
            assertTrue(false, "should ignore thought:true parts and decode JSON payload")
            return
        }
        assertTrue(parsedThought.motif == "塔" && parsedThought.primitives.count == 1, "decoded payload without thought pollution")

        // 7. Multi-variant sculpture blueprints & motif grouping
        let catCurled = SDFBlueprint(
            motif: "猫",
            englishName: "cat_curled",
            variant: "丸まる",
            accentInk: "yellow",
            primitives: [SDFPrimitive(kind: "sphere", pos: [0, 0, 0], size: [0.6])],
            skip: false
        )
        let catJumping = SDFBlueprint(
            motif: "猫",
            englishName: "cat_jumping",
            variant: "ジャンプ",
            accentInk: "cyan",
            primitives: [SDFPrimitive(kind: "capsule", pos: [0, 0.2, 0], size: [0.3, 0.6])],
            skip: false
        )
        assertTrue(catCurled.displayTitle == "猫（丸まる）", "displayTitle includes variant")
        if let catMesh = ProceduralSDFModeler.buildModel(from: catJumping) {
            assertTrue(catMesh.displayTitle == "猫（ジャンプ）", "SculptedMeshModel preserves variant displayTitle")
        } else {
            assertTrue(false, "catJumping mesh build failed")
        }
        let entries = [
            SavedSculptureEntry(id: "1", motif: "猫", variant: "丸まる", sourceKey: "猫が丸まる", createdAt: 100, blueprint: catCurled),
            SavedSculptureEntry(id: "2", motif: "猫", variant: "ジャンプ", sourceKey: "猫がジャンプ", createdAt: 200, blueprint: catJumping),
        ]
        let groups = VertexModelerClient.groupByMotif(entries)
        assertTrue(groups.count == 1 && groups[0].motif == "猫" && groups[0].entries.count == 2, "multi-variant entries grouped under same motif")

        let variantJSON = #"{"motif":"コーヒー","variant":"アイス","englishName":"iced_coffee","accentInk":"cyan","skip":false,"primitives":[{"kind":"cylinder","pos":[0,0,0],"size":[0.35,0.7]}]}"#
        guard let parsedVar = try? VertexModelerClient.parseBlueprintJSON(variantJSON) else {
            assertTrue(false, "should decode variant JSON")
            return
        }
        assertTrue(parsedVar.variant == "アイス" && parsedVar.displayTitle == "コーヒー（アイス）", "decoded variant field")

        // 8. On-device privacy keyword distillation & scene writing buffer
        let prose = "雨の駅で傘をさして待っていた。雨音が傘を叩き、改札の向こうに黒い猫がいた。"
        let distilled = LocalKeywordDistiller.distill(prose)
        assertTrue(!distilled.isLikelyDialogueOnly, "descriptive prose should not be flagged as dialogue-only")
        let topWords = distilled.keywords.prefix(6).map(\.word)
        assertTrue(topWords.contains("傘") && (topWords.contains("雨") || topWords.contains("雨音")), "repeated sensory nouns prioritized: \(topWords)")
        assertTrue(!distilled.formattedPayload.contains("待っていた。雨音が"), "formatted keyword payload must not embed raw prose sentence verbatim")

        let dialogueOnly = "「おはよう」\n「うん、元気？」\n「そうだね、じゃあまた」"
        let distilledDialogue = LocalKeywordDistiller.distill(dialogueOnly)
        assertTrue(distilledDialogue.isLikelyDialogueOnly, "conversational dialogue lines flagged to skip")

        let buffer = SceneWritingBuffer()
        assertTrue(buffer.append("短い一行だけ", now: 10.0) == nil, "short single append stays buffered")
        let paragraph = "夜の改札を抜けると、白い息と遠い踏切の音だけが冷たい空気に残っていた。\n\n"
        let flushedParagraph = buffer.append(paragraph, now: 12.0)
        assertTrue(flushedParagraph != nil && flushedParagraph!.contains("改札"), "paragraph break after enough chars flushes scene")

        let partial = "街灯の下で濡れたアスファルトが静かに光り続けている。"
        assertTrue(buffer.append(partial, now: 20.0) == nil, "single paragraph without blank line waits")
        assertTrue(buffer.checkIdleFlush(now: 22.0) == nil, "before idle timeout stays buffered")
        let idleFlushed = buffer.checkIdleFlush(now: 26.0)
        assertTrue(idleFlushed != nil && idleFlushed!.contains("街灯"), "past idle timeout flushes buffered scene")

        // 9. Compound Kanji merging, chapter/numeral/speaker noise filtering, scene-break isolation, and skipReason decoding
        let chapterSample = "第一章 雨の駅\n信号機の赤い光と自販機の缶コーヒー、傘。"
        let chapterWords = LocalKeywordDistiller.distill(chapterSample).keywords.map(\.word)
        assertTrue(chapterWords.contains("信号機") && chapterWords.contains("自販機"), "adjacent Kanji nouns merged cleanly: \(chapterWords)")
        assertTrue(!chapterWords.contains("機") && !chapterWords.contains("第") && !chapterWords.contains("章") && !chapterWords.contains("一") && !chapterWords.contains("第一章"), "structural chapter/numeral/fragment noise filtered: \(chapterWords)")

        let speakerSample = "湊は「すごいね」と言った。灯台と波頭と霧笛。"
        let speakerKeywords = LocalKeywordDistiller.distill(speakerSample).keywords
        let speakerWords = speakerKeywords.map(\.word)
        if let minatoIdx = speakerWords.firstIndex(of: "湊"),
           let lighthouseIdx = speakerWords.firstIndex(of: "灯台") {
            assertTrue(lighthouseIdx < minatoIdx, "concrete motif灯台 outranks damped speaker 湊: \(speakerWords)")
        }
        assertTrue(speakerWords.contains("灯台") && speakerWords.contains("波頭") && speakerWords.contains("霧笛"), "lighthouse scene nouns preserved: \(speakerWords)")

        let isolatedBuf = SceneWritingBuffer()
        let ch1 = isolatedBuf.append("雨の駅で赤い傘をさして待っていた。冷たい雨がホームの端まで降り続いていた。\n\n", now: 100.0)
        assertTrue(ch1 != nil && ch1!.contains("傘"), "chapter 1 flushes cleanly")
        let ch2 = isolatedBuf.append("## 第二章 岬\n\n夜の灯台が暗い波頭を照らし、遠い沖から霧笛が静かに鳴り響いていた。\n\n", now: 110.0)
        assertTrue(ch2 != nil && ch2!.contains("灯台") && !ch2!.contains("雨の駅") && !ch2!.contains("傘"), "chapter 2 has no carryover from chapter 1: \(ch2 ?? "")")

        let skipReasonJSON = #"{"motif":"","englishName":"none","variant":"","primitives":[],"skip":true,"skipReason":"現在のモチーフと変化なし"}"#
        guard let decodedSkipReason = try? VertexModelerClient.parseBlueprintJSON(skipReasonJSON) else {
            assertTrue(false, "should decode skipReason JSON")
            return
        }
        assertTrue(decodedSkipReason.skip == true && decodedSkipReason.skipReason == "現在のモチーフと変化なし", "skipReason decoded cleanly")

        // 10. Baked SDF AO & cooldown pending-scene retention
        if let cupModel = ProceduralSDFModeler.buildModel(from: ProceduralSDFModeler.builtinBlueprints[0]) {
            var minVertexAO: Float = 2.0
            var maxVertexAO: Float = -1.0
            for v in cupModel.vertices {
                let ao = v.normal.w
                assertTrue(ao.isFinite && ao >= 0.22 && ao <= 1.0, "vertex AO in valid range: \(ao)")
                minVertexAO = min(minVertexAO, ao)
                maxVertexAO = max(maxVertexAO, ao)
            }
            assertTrue((maxVertexAO - minVertexAO) > 0.15, "SDF AO differentiates concave interior from exterior: \(minVertexAO)..\(maxVertexAO)")
            for s in cupModel.samples {
                let ao = s.tangentU.w
                assertTrue(ao.isFinite && ao >= 0.22 && ao <= 1.0, "sample AO in valid range: \(ao)")
            }
        } else {
            assertTrue(false, "coffee cup model failed to build for AO test")
        }

        let cdQueue = AmbientSceneCooldownQueue()
        cdQueue.enqueue("古書店の棚に埃をかぶった洋書が並び、真鍮のランプが点いていた。")
        assertTrue(cdQueue.dequeueIfReady(cooldownRemaining: 8.0) == nil, "deferred scene waits during cooldown")
        cdQueue.enqueue("奥のカウンターの上では三毛猫が丸くなって眠っていた。")
        assertTrue(cdQueue.dequeueIfReady(cooldownRemaining: 3.0) == nil, "still buffered before cooldown expires")
        let flushedDeferred = cdQueue.dequeueIfReady(cooldownRemaining: 0.0)
        assertTrue(flushedDeferred != nil && flushedDeferred!.contains("ランプ") && flushedDeferred!.contains("三毛猫"), "merged scene dequeued when cooldown expires: \(flushedDeferred ?? "")")
        assertTrue(cdQueue.dequeueIfReady(cooldownRemaining: 0.0) == nil, "queue cleared after dequeue")

        cdQueue.enqueue("前の場面の古い描写")
        cdQueue.enqueue("## 第四章 夏祭り\n\n赤い提灯が参道に揺れていた。")
        let chapterDeferred = cdQueue.dequeueIfReady(cooldownRemaining: 0.0)
        assertTrue(chapterDeferred != nil && chapterDeferred!.contains("提灯") && !chapterDeferred!.contains("古い描写"), "chapter break replaces stale queued scene")

        // 11. Intra-chapter cumulative context vs cross-chapter hard reset & cooldown deduplication
        let chapterBuf = SceneWritingBuffer()
        let ch5Part1 = chapterBuf.append("## 第五章 冬の港\n\n古い漁船が白い息を吐きながら朝の港に停泊していた。漁船の甲板には薄い雪が積もっている。\n\n", now: 200.0)
        assertTrue(ch5Part1 != nil && ch5Part1!.contains("漁船"), "chapter 5 part 1 flushes fishing boat")
        let ch5Part2 = chapterBuf.append("海風が帆柱を揺らし、遠くの波止場に灯台とカモメが見えた。雪が静かに降っている。\n\n", now: 210.0)
        assertTrue(ch5Part2 != nil && ch5Part2!.contains("漁船") && ch5Part2!.contains("灯台"), "chapter 5 part 2 preserves earlier intra-chapter subject 漁船: \(ch5Part2 ?? "")")
        let ch6 = chapterBuf.append("## 第六章 夜の列車\n\n夜行列車が暗い鉄橋を渡り、窓の外に星の光が静かに流れていった。\n\n", now: 220.0)
        assertTrue(ch6 != nil && ch6!.contains("夜行列車") && !ch6!.contains("漁船") && !ch6!.contains("灯台"), "chapter 6 hard-resets chapter 5 context: \(ch6 ?? "")")

        let dedupQueue = AmbientSceneCooldownQueue()
        dedupQueue.enqueue("漁船が港に泊まる。")
        dedupQueue.enqueue("漁船が港に泊まる。\n灯台が遠く光る。")
        let dedupOut = dedupQueue.dequeueIfReady(cooldownRemaining: 0.0) ?? ""
        assertTrue(dedupOut == "漁船が港に泊まる。\n灯台が遠く光る。", "cumulative snapshot deduplicates previous part cleanly: \(dedupOut)")

        // 12. Vertex response finishReason & usageMetadata extraction
        let maxTokensPayload = #"{"candidates":[{"finishReason":"MAX_TOKENS","content":{"parts":[{"text":"{\"motif\":\"自転車\","}]}}],"usageMetadata":{"thoughtsTokenCount":989,"candidatesTokenCount":1059}}"#
        let meta = VertexModelerClient.extractResponseMeta(from: Data(maxTokensPayload.utf8))
        assertTrue(meta.finishReason == "MAX_TOKENS" && meta.thoughtTokens == 989 && meta.outputTokens == 1059, "extracts MAX_TOKENS and token counts cleanly")

        // 13. Ambient 120s timeout & strict single-flight in-flight serialization
        assertTrue(VertexModelerClient.requestTimeout(for: .ambientScene) == 120.0, "ambient scene uses 120s timeout")
        assertTrue(VertexModelerClient.requestTimeout(for: .manualTest) == 60.0, "manual test uses 60s timeout")

        let inflightQueue = AmbientSceneCooldownQueue()
        inflightQueue.enqueue("丘の上の自転車と風車")
        assertTrue(inflightQueue.dequeueIfReady(cooldownRemaining: 0.0, isInFlight: true) == nil, "deferred scene must wait while request 1 is in flight")
        let dequeuedAfterDone = inflightQueue.dequeueIfReady(cooldownRemaining: 0.0, isInFlight: false)
        assertTrue(dequeuedAfterDone == "丘の上の自転車と風車", "deferred scene dequeues cleanly once in-flight clears")

        // 14. Full 3D optimization pack: compact SDF tuple JSON, 2-stage fast gate, hedged fallback, & parallel mesher timing
        let compactJSON = #"{"m":"自転車","v":"レトロ","e":"bicycle","c":"cyan","s":false,"r":"","p":[["to","u",0.04,0.55,-0.35,0,90,0,0,0.34,0.05,0,1],["ca","su",0.05,0,0.05,0,0,0,28,0.04,0.55,0,0]]}"#
        guard let compactBP = try? VertexModelerClient.parseBlueprintJSON(compactJSON) else {
            assertTrue(false, "should parse compact SDF tuple JSON")
            return
        }
        assertTrue(compactBP.motif == "自転車" && compactBP.variant == "レトロ", "compact JSON motif & variant decoded")
        assertTrue(compactBP.primitives.count == 2 && compactBP.primitives[0].kind == "torus" && compactBP.primitives[0].mirrorX == true, "compact tuple 0 mapped to torus mirrorX=true")
        assertTrue(compactBP.primitives[1].kind == "capsule" && compactBP.primitives[1].op == "smoothUnion", "compact tuple 1 mapped to capsule smoothUnion")
        assertTrue(ProceduralSDFModeler.buildModel(from: compactBP) != nil, "compact JSON blueprint meshes cleanly")

        let gateSkipJSON = #"{"s":true,"r":"現在のモチーフが章の主題に適合"}"#
        guard let gateSkip = try? VertexModelerClient.parseFastGateJSON(gateSkipJSON) else {
            assertTrue(false, "should decode fast gate skip JSON")
            return
        }
        assertTrue(gateSkip.skip && gateSkip.skipReason == "現在のモチーフが章の主題に適合", "fast gate skip decoded")

        let gateMorphJSON = #"{"s":false,"m":"自転車","v":"レトロ","c":"cyan"}"#
        guard let gateMorph = try? VertexModelerClient.parseFastGateJSON(gateMorphJSON) else {
            assertTrue(false, "should decode fast gate morph JSON")
            return
        }
        assertTrue(!gateMorph.skip && gateMorph.motif == "自転車" && gateMorph.variant == "レトロ", "fast gate morph decoded")
        assertTrue(VertexModelerClient.fallbackFastModel(for: "gemini-4-hydrogen") == "gemini-3.8-flash", "hydrogen hedges to gemini-3.8-flash")
        assertTrue(VertexModelerClient.fallbackFastModel(for: "gemini-3.8-flash") == nil, "fast model does not self-hedge")

        let meshStart = ProcessInfo.processInfo.systemUptime
        let builtCup = ProceduralSDFModeler.buildModel(from: ProceduralSDFModeler.builtinBlueprints[0])
        let cupMs = (ProcessInfo.processInfo.systemUptime - meshStart) * 1000.0
        let catStart = ProcessInfo.processInfo.systemUptime
        let builtCat = ProceduralSDFModeler.buildModel(from: ProceduralSDFModeler.builtinBlueprints[1])
        let catMs = (ProcessInfo.processInfo.systemUptime - catStart) * 1000.0
        assertTrue(builtCup != nil && builtCat != nil, "64^3 showcase cup & cat built cleanly")
        print(String(format: "64^3 Coarse-to-fine SDF build benchmark: coffee_cup=%.1f ms, cat=%.1f ms", cupMs, catMs))

        // 15. Expressive SDF grammar (lathe, tube, prism, repeatRadial, repeatLinear, shell, poseRot, atmosphere)
        let tiltedUmbrellaJSON = #"{"m":"傘","v":"斜め雨","e":"tilted_umbrella","c":"cyan","s":false,"r":"","pr":[8,0,-24],"at":"rain","p":[["lv","u",0.04,0,0.2,0,0,0,0,0.82,0.42,0,0,{"pts":[0.01,0.42,0.52,0.34,0.82,0.05],"sh":0.03}],["tb","u",0.02,0,0.2,0,0,0,0,0.02,0.015,0,0,{"pts":[0.02,0.42,0,0.48,0.35,0,0.80,0.05,0],"rr":8}],["tb","su",0.03,0,0,0,0,0,0,0.026,0.03,0,0,{"pts":[0,0.42,0,0,-0.45,0,0.18,-0.66,0]}]]}"#
        guard let umbBP = try? VertexModelerClient.parseBlueprintJSON(tiltedUmbrellaJSON) else {
            assertTrue(false, "should parse expressive 14-element tuple JSON with poseRot & atmosphere")
            return
        }
        assertTrue(umbBP.poseRot == [8, 0, -24] && umbBP.atmosphere == "rain", "decoded poseRot & atmosphere")
        assertTrue(umbBP.primitives.count == 3, "decoded 3 umbrella primitives")
        assertTrue(umbBP.primitives[0].kind == "lathe" && umbBP.primitives[0].shell == 0.03 && umbBP.primitives[0].points?.count == 6, "lathe + shell + pts decoded")
        assertTrue(umbBP.primitives[1].kind == "tube" && umbBP.primitives[1].repeatRadial == 8 && umbBP.primitives[1].points?.count == 9, "tube + repeatRadial decoded")
        guard let umbModel = ProceduralSDFModeler.buildModel(from: umbBP) else {
            assertTrue(false, "tilted umbrella model failed to build")
            return
        }
        assertTrue(umbModel.atmosphere == .rain && umbModel.vertices.count >= 400, "umbrella meshes with rain atmosphere: \(umbModel.vertices.count) verts")
        for v in umbModel.vertices {
            assertTrue(v.position.x.isFinite && v.normal.w >= 0.22 && v.normal.w <= 1.0, "umbrella vertex finite & valid AO")
        }

        let gableHouseJSON = #"{"m":"古書店","v":"軒先","e":"bookstore","c":"yellow","s":false,"r":"","p":[["bx","u",0.03,0,-0.25,0,0,0,0,0.55,0.42,0.45,0],["pr","su",0.03,0,0.40,0,0,0,0,0.68,0.34,0.52,0],["bx","sub",0.02,0,-0.20,0.45,0,0,0,0.08,0.12,0.06,0,{"rl":[3,0.28,0,0]}],["lv","u",0.03,0,-0.72,0,0,0,0,0.52,0.50,0,0,{"pts":[0.18,-0.5,0.48,-0.15,0.52,0.0,0.46,0.2,0.18,0.5],"sh":0.04}]]}"#
        guard let houseBP = try? VertexModelerClient.parseBlueprintJSON(gableHouseJSON) else {
            assertTrue(false, "should parse prism + repeatLinear + lathe JSON")
            return
        }
        assertTrue(houseBP.primitives[1].kind == "prism", "prism decoded")
        assertTrue(houseBP.primitives[2].repeatLinear?.count == 4, "repeatLinear decoded")
        assertTrue(houseBP.primitives[3].points?.count == 10 && houseBP.primitives[3].shell == 0.04, "lathe 10-float pts & shell decoded")
        assertTrue(ProceduralSDFModeler.buildModel(from: houseBP) != nil, "gable house + repeatLinear + hollow lathe meshes cleanly")

        // 16. 360° inertial orbit, custom SDF anti-clipping framing, & fast gate resilience
        let shaderURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/MascotGlyphs.metal")
        var orbitMatter = MetalMatter()
        _ = orbitMatter.add("霧の駅で傘を回すテスト文章を長く書いています。")
        if let orbitRenderer = try? MascotRenderer(view: nil, matter: orbitMatter, shaderURL: shaderURL) {
            assertTrue(abs(orbitRenderer.zoom - 1.0) < 0.001, "default zoom is 1.0 so meshes never start over-zoomed")
            orbitRenderer.beginManualOrbit(now: 100.0)
            orbitRenderer.applyManualOrbit(dy: 0.65, dx: 2.25, now: 100.0)
            assertTrue(orbitRenderer.turnX > 2.0, "pitch turnX is unclamped for full 360 inspection (got \(orbitRenderer.turnX))")
            assertTrue(orbitRenderer.manualOrbitHoldUntil >= 108.0, "manual orbit pauses auto-sway for 8s")
            let yBeforeInertia = orbitRenderer.turnY
            orbitRenderer.endManualOrbit(velY: 3.0, velX: -2.0, now: 100.0)
            orbitRenderer.stepManualOrbit(dt: 0.05, now: 100.05)
            assertTrue(orbitRenderer.turnY > yBeforeInertia && orbitRenderer.orbitVelY < 3.0 && orbitRenderer.orbitVelY > 0.0, "inertia advances angle and damps smoothly")
        } else {
            assertTrue(false, "MascotRenderer should initialize for orbit tests")
        }

        let safeCustomDist = MetalCameraFraming.minimumDistanceForRadius(
            1.54, count: 200, scale: 1.4, formation: 0.9, seedFocus: 0, width: 640, height: 640
        )
        let rawSphereBound = (1.32 * 1.4) / sin(Float.pi * 43 / 360)
        assertTrue(safeCustomDist > rawSphereBound, "custom SDF framing distance (\(safeCustomDist)) must enclose bounding sphere (\(rawSphereBound)) without clipping")
        assertTrue(VertexModelerClient.fastGateMaxOutputTokens >= 1024, "fast gate token ceiling covers thinking + JSON")
        assertTrue(VertexModelerClient.fastGateTimeoutSeconds >= 20.0, "fast gate timeout allows >= 20s")

        print("Mascot Swift unit tests passed!")
    }
}
