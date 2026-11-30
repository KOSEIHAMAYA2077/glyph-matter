import Foundation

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

        print("Mascot Swift unit tests passed!")
    }
}
