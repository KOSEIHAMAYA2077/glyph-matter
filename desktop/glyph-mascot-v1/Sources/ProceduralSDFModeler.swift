import Foundation
import simd

enum MascotAtmosphere: UInt32, Codable, CaseIterable {
    case none = 0
    case rain = 1
    case snow = 2
    case meteor = 3
    case petals = 4
    case steam = 5

    static func parse(_ raw: String?) -> MascotAtmosphere {
        switch (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "rain", "drizzle", "storm": return .rain
        case "snow", "blizzard": return .snow
        case "meteor", "embers", "fire", "comet", "sparks": return .meteor
        case "petals", "leaves", "blossom", "sakura": return .petals
        case "steam", "smoke", "bubbles": return .steam
        default: return .none
        }
    }
}

struct SDFPrimitive: Codable, Equatable {
    var kind: String
    var op: String?
    var smoothness: Float?
    var pos: [Float]
    var rot: [Float]?
    var size: [Float]
    var mirrorX: Bool?
    var points: [Float]? = nil
    var repeatRadial: Int? = nil
    var repeatLinear: [Float]? = nil
    var shell: Float? = nil
}

struct SDFBlueprint: Codable, Equatable {
    var motif: String
    var englishName: String
    var variant: String?
    var accentInk: String?
    var primitives: [SDFPrimitive]
    var skip: Bool?
    var skipReason: String? = nil
    var poseRot: [Float]? = nil
    var atmosphere: String? = nil

    var displayTitle: String {
        let v = (variant ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? motif : "\(motif)（\(v)）"
    }
}

struct MascotMeshVertex {
    var position: SIMD4<Float>
    var normal: SIMD4<Float>
}

struct MascotSurfaceSample {
    var position: SIMD4<Float>
    var normal: SIMD4<Float>
    var tangentU: SIMD4<Float>
    var tangentV: SIMD4<Float>
}

struct SculptedMeshModel {
    let motif: String
    let englishName: String
    let variant: String?
    let accentInk: MetalInk
    let atmosphere: MascotAtmosphere
    let vertices: [MascotMeshVertex]
    let samples: [MascotSurfaceSample]

    var displayTitle: String {
        let v = (variant ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? motif : "\(motif)（\(v)）"
    }
}

enum ProceduralSDFModeler {
    static let gridResolution = 64
    static let gridBound: Float = 1.55
    static let targetMaxRadius: Float = 1.32
    static let sampleTargetCount = 1400

    // MARK: - Compiled SDF Primitives

    private enum CompiledPrimitiveKind: UInt8 {
        case sphere, ellipsoid, box, capsule, cylinder, torus, cone, prism, lathe, tube
    }

    private enum CompiledCSGOp: UInt8 {
        case union, smoothUnion, subtract, smoothSubtract
    }

    private struct CompiledPrimitive {
        let kind: CompiledPrimitiveKind
        let op: CompiledCSGOp
        let smoothness: Float
        let pos: SIMD3<Float>
        let invRot: simd_float3x3
        let hasRot: Bool
        let size: SIMD3<Float>
        let coneTopR: Float
        let mirrorX: Bool
        let lathePts: [SIMD2<Float>]
        let tubeSegs: [(SIMD3<Float>, Float, SIMD3<Float>, Float)]
        let repeatRadial: Int
        let repeatLinearCount: Int
        let repeatLinearStep: SIMD3<Float>
        let repeatLinearUnit: SIMD3<Float>
        let repeatLinearStepLen: Float
        let shell: Float
    }

    private static func makeForwardRotation(_ deg: [Float]?) -> (simd_float3x3, Bool) {
        guard let deg, !deg.isEmpty else { return (matrix_identity_float3x3, false) }
        let rx = (deg.count > 0 ? deg[0] : 0) * .pi / 180
        let ry = (deg.count > 1 ? deg[1] : 0) * .pi / 180
        let rz = (deg.count > 2 ? deg[2] : 0) * .pi / 180
        guard abs(rx) > 0.001 || abs(ry) > 0.001 || abs(rz) > 0.001 else {
            return (matrix_identity_float3x3, false)
        }
        var mat = matrix_identity_float3x3
        if rx != 0 {
            let c = cos(rx), s = sin(rx)
            mat = simd_float3x3(columns: ([1, 0, 0], [0, c, s], [0, -s, c])) * mat
        }
        if ry != 0 {
            let c = cos(ry), s = sin(ry)
            mat = simd_float3x3(columns: ([c, 0, -s], [0, 1, 0], [s, 0, c])) * mat
        }
        if rz != 0 {
            let c = cos(rz), s = sin(rz)
            mat = simd_float3x3(columns: ([c, s, 0], [-s, c, 0], [0, 0, 1])) * mat
        }
        return (mat, true)
    }

    private static func compile(_ blueprint: SDFBlueprint) -> [CompiledPrimitive] {
        blueprint.primitives.map { prim in
            let kind: CompiledPrimitiveKind
            switch prim.kind.lowercased() {
            case "ellipsoid", "el": kind = .ellipsoid
            case "box", "bx": kind = .box
            case "capsule", "ca": kind = .capsule
            case "cylinder", "cy": kind = .cylinder
            case "torus", "to": kind = .torus
            case "cone", "co": kind = .cone
            case "prism", "pr": kind = .prism
            case "lathe", "lv": kind = .lathe
            case "tube", "tb": kind = .tube
            default: kind = .sphere
            }

            let op: CompiledCSGOp
            switch (prim.op ?? "smoothUnion").lowercased() {
            case "union", "u": op = .union
            case "subtract", "sub": op = .subtract
            case "smoothsubtract", "ss": op = .smoothSubtract
            default: op = .smoothUnion
            }

            let smoothness = max(0, min(0.6, prim.smoothness ?? 0.08))
            let pos = SIMD3<Float>(
                safeFloat(prim.pos, 0, default: 0),
                safeFloat(prim.pos, 1, default: 0),
                safeFloat(prim.pos, 2, default: 0)
            )

            var invRot = matrix_identity_float3x3
            var hasRot = false
            if let deg = prim.rot, !deg.isEmpty {
                let rx = -(deg.count > 0 ? deg[0] : 0) * .pi / 180
                let ry = -(deg.count > 1 ? deg[1] : 0) * .pi / 180
                let rz = -(deg.count > 2 ? deg[2] : 0) * .pi / 180
                if rx != 0 || ry != 0 || rz != 0 {
                    hasRot = true
                    var mat = matrix_identity_float3x3
                    if rz != 0 {
                        let c = cos(rz), s = sin(rz)
                        mat = simd_float3x3(columns: ([c, s, 0], [-s, c, 0], [0, 0, 1])) * mat
                    }
                    if ry != 0 {
                        let c = cos(ry), s = sin(ry)
                        mat = simd_float3x3(columns: ([c, 0, -s], [0, 1, 0], [s, 0, c])) * mat
                    }
                    if rx != 0 {
                        let c = cos(rx), s = sin(rx)
                        mat = simd_float3x3(columns: ([1, 0, 0], [0, c, s], [0, -s, c])) * mat
                    }
                    invRot = mat
                }
            }

            let s0 = max(0.015, abs(safeFloat(prim.size, 0, default: 0.3)))
            let s1 = max(0.015, abs(safeFloat(prim.size, 1, default: s0)))
            let s2 = max(0.015, abs(safeFloat(prim.size, 2, default: s1)))
            let coneTopR = prim.size.count >= 3 ? max(0.015, abs(prim.size[2])) : 0.02

            var lathePts: [SIMD2<Float>] = []
            if kind == .lathe {
                if let pts = prim.points, pts.count >= 4 {
                    let count = min(12, pts.count / 2)
                    lathePts.reserveCapacity(count)
                    for i in 0..<count {
                        let rr = max(0.0, pts[i * 2].isFinite ? pts[i * 2] : s0)
                        let yy = pts[i * 2 + 1].isFinite ? pts[i * 2 + 1] : 0
                        lathePts.append(SIMD2<Float>(rr, yy))
                    }
                }
                if lathePts.count < 2 {
                    lathePts = [SIMD2<Float>(s0, -s1), SIMD2<Float>(s0, s1)]
                }
            }

            var tubeSegs: [(SIMD3<Float>, Float, SIMD3<Float>, Float)] = []
            if kind == .tube {
                let rStart = s0
                let rEnd = prim.size.count >= 2 ? max(0.012, abs(safeFloat(prim.size, 1, default: rStart))) : rStart
                let p0: SIMD3<Float>
                let p1: SIMD3<Float>
                let p2: SIMD3<Float>
                if let pts = prim.points, pts.count >= 9 {
                    p0 = SIMD3<Float>(pts[0], pts[1], pts[2])
                    p1 = SIMD3<Float>(pts[3], pts[4], pts[5])
                    p2 = SIMD3<Float>(pts[6], pts[7], pts[8])
                } else if let pts = prim.points, pts.count >= 6 {
                    p0 = SIMD3<Float>(pts[0], pts[1], pts[2])
                    p2 = SIMD3<Float>(pts[3], pts[4], pts[5])
                    p1 = (p0 + p2) * 0.5
                } else {
                    p0 = SIMD3<Float>(0, -s1, 0)
                    p1 = SIMD3<Float>(0, 0, 0)
                    p2 = SIMD3<Float>(0, s1, 0)
                }
                let segCount = 8
                tubeSegs.reserveCapacity(segCount)
                @inline(__always)
                func bez(_ t: Float) -> SIMD3<Float> {
                    let u = 1.0 - t
                    return p0 * (u * u) + p1 * (2.0 * u * t) + p2 * (t * t)
                }
                var prevP = p0
                var prevR = rStart
                for i in 1...segCount {
                    let t = Float(i) / Float(segCount)
                    let curP = bez(t)
                    let curR = rStart + (rEnd - rStart) * t
                    tubeSegs.append((prevP, prevR, curP, curR))
                    prevP = curP
                    prevR = curR
                }
            }

            let repRadial = (prim.repeatRadial ?? 0) >= 2 ? min(24, max(2, prim.repeatRadial!)) : 0
            var repLinCount = 0
            var repLinStep = SIMD3<Float>.zero
            var repLinUnit = SIMD3<Float>.zero
            var repLinLen: Float = 0
            if let rl = prim.repeatLinear, rl.count >= 4 {
                let c = Int(rl[0].rounded())
                let st = SIMD3<Float>(rl[1], rl[2], rl[3])
                let len = simd_length(st)
                if c >= 2 && len > 1e-4 {
                    repLinCount = min(16, c)
                    repLinStep = st
                    repLinLen = len
                    repLinUnit = st / len
                }
            }
            let shellVal = (prim.shell ?? 0) > 0.002 ? max(0.004, min(0.25, prim.shell!)) : 0

            return CompiledPrimitive(
                kind: kind,
                op: op,
                smoothness: smoothness,
                pos: pos,
                invRot: invRot,
                hasRot: hasRot,
                size: SIMD3<Float>(s0, s1, s2),
                coneTopR: coneTopR,
                mirrorX: prim.mirrorX == true,
                lathePts: lathePts,
                tubeSegs: tubeSegs,
                repeatRadial: repRadial,
                repeatLinearCount: repLinCount,
                repeatLinearStep: repLinStep,
                repeatLinearUnit: repLinUnit,
                repeatLinearStepLen: repLinLen,
                shell: shellVal
            )
        }
    }

    // MARK: - SDF Math

    private static func safeFloat(_ arr: [Float], _ idx: Int, default def: Float) -> Float {
        guard idx >= 0, idx < arr.count, arr[idx].isFinite else { return def }
        return arr[idx]
    }

    @inline(__always)
    private static func evalCompiled(_ prim: CompiledPrimitive, at worldPoint: SIMD3<Float>) -> Float {
        var p = worldPoint
        if prim.mirrorX {
            p.x = abs(p.x)
        }
        p -= prim.pos
        if prim.hasRot {
            p = prim.invRot * p
        }
        if prim.repeatRadial >= 2 {
            let sector = (2.0 * .pi) / Float(prim.repeatRadial)
            let ang = atan2(p.z, p.x)
            let a = ang - (ang / sector).rounded() * sector
            let r = hypot(p.x, p.z)
            p.x = r * cos(a)
            p.z = r * sin(a)
        }
        if prim.repeatLinearCount >= 2 {
            let proj = simd_dot(p, prim.repeatLinearUnit) / prim.repeatLinearStepLen
            let half = Float(prim.repeatLinearCount - 1) * 0.5
            let idx = (proj + half).rounded() - half
            let clampedIdx = max(-half, min(half, idx))
            p -= prim.repeatLinearStep * clampedIdx
        }

        let s0 = prim.size.x
        let s1 = prim.size.y
        let s2 = prim.size.z

        var dist: Float
        switch prim.kind {
        case .sphere:
            dist = simd_length(p) - s0

        case .ellipsoid:
            let r = prim.size
            let k0 = simd_length(p / r)
            let k1 = simd_length(p / (r * r))
            if k1 < 1e-5 {
                dist = -min(s0, min(s1, s2))
            } else {
                dist = k0 * (k0 - 1.0) / k1
            }

        case .box:
            let bevel: Float = min(min(s0, s1), s2) * 0.14
            let b = SIMD3<Float>(max(0.01, s0 - bevel), max(0.01, s1 - bevel), max(0.01, s2 - bevel))
            let q = simd_abs(p) - b
            dist = simd_length(simd_max(q, .zero)) + min(max(q.x, max(q.y, q.z)), 0) - bevel

        case .capsule:
            let halfH = s1
            let pyClamped = p.y - min(halfH, max(-halfH, p.y))
            dist = simd_length(SIMD3<Float>(p.x, pyClamped, p.z)) - s0

        case .cylinder:
            let dx = hypot(p.x, p.z) - s0
            let dy = abs(p.y) - s1
            let outside = hypot(max(dx, 0), max(dy, 0))
            let inside = min(max(dx, dy), 0)
            dist = outside + inside

        case .torus:
            let q = SIMD2<Float>(hypot(p.x, p.z) - s0, p.y)
            dist = simd_length(q) - s1

        case .cone:
            let h = s1
            let r1 = s0
            let r2 = prim.coneTopR
            let q = SIMD2<Float>(hypot(p.x, p.z), p.y)
            let k1 = SIMD2<Float>(r2, h)
            let k2 = SIMD2<Float>(r2 - r1, 2.0 * h)
            let ca = SIMD2<Float>(q.x - min(q.x, q.y < 0 ? r1 : r2), abs(q.y) - h)
            let denom = max(1e-5, simd_dot(k2, k2))
            let t = min(1.0, max(0.0, simd_dot(k1 - q, k2) / denom))
            let cb = q - k1 + k2 * t
            let s: Float = (cb.x < 0 && ca.y < 0) ? -1.0 : 1.0
            dist = s * sqrt(min(simd_dot(ca, ca), simd_dot(cb, cb)))

        case .prism:
            let q = SIMD2<Float>(s0, 2.0 * s1)
            let pt = SIMD2<Float>(abs(p.x), s1 - p.y)
            let k = min(simd_dot(pt, q) / max(1e-6, simd_dot(q, q)), 1.0)
            let a = pt - q * max(k, 0.0)
            let b = pt - q * SIMD2<Float>(min(pt.x / max(1e-6, q.x), 1.0), 1.0)
            let inside2D = (pt.y <= q.y) && (pt.x * q.y <= pt.y * q.x)
            let d2d = (inside2D ? -1.0 : 1.0) * sqrt(min(simd_dot(a, a), simd_dot(b, b)))
            let w = SIMD2<Float>(d2d, abs(p.z) - s2)
            dist = hypot(max(w.x, 0), max(w.y, 0)) + min(max(w.x, w.y), 0)

        case .lathe:
            let pts = prim.lathePts
            let q = SIMD2<Float>(hypot(p.x, p.z), p.y)
            var minDistSq: Float = 1e9
            var crossings = 0

            @inline(__always)
            func segDistSq(_ a: SIMD2<Float>, _ b: SIMD2<Float>) {
                let pa = q - a
                let ba = b - a
                let denom = simd_dot(ba, ba)
                let h = denom > 1e-8 ? min(1.0, max(0.0, simd_dot(pa, ba) / denom)) : 0.0
                let diff = pa - ba * h
                minDistSq = min(minDistSq, simd_dot(diff, diff))
            }

            if pts[0].x > 1e-4 {
                segDistSq(SIMD2<Float>(0, pts[0].y), pts[0])
            }
            for i in 0..<(pts.count - 1) {
                let a = pts[i]
                let b = pts[i + 1]
                segDistSq(a, b)
                if (a.y > q.y) != (b.y > q.y) {
                    let rx = a.x + (q.y - a.y) * (b.x - a.x) / (b.y - a.y)
                    if rx > q.x {
                        crossings += 1
                    }
                }
            }
            let last = pts[pts.count - 1]
            if last.x > 1e-4 {
                segDistSq(last, SIMD2<Float>(0, last.y))
            }
            let sign: Float = (crossings & 1) == 1 ? -1.0 : 1.0
            dist = sign * sqrt(max(0.0, minDistSq))

        case .tube:
            var minD: Float = 1e4
            for (a, ra, b, rb) in prim.tubeSegs {
                let pa = p - a
                let ba = b - a
                let denom = simd_dot(ba, ba)
                let h = denom > 1e-8 ? min(1.0, max(0.0, simd_dot(pa, ba) / denom)) : 0.0
                let d = simd_length(pa - ba * h) - (ra + (rb - ra) * h)
                minD = min(minD, d)
            }
            dist = minD
        }

        if prim.shell > 0.002 {
            dist = abs(dist) - prim.shell
        }
        return dist
    }

    @inline(__always)
    private static func smoothUnion(_ d1: Float, _ d2: Float, k: Float) -> Float {
        if k <= 1e-4 { return min(d1, d2) }
        let h = max(k - abs(d1 - d2), 0) / k
        return min(d1, d2) - h * h * k * 0.25
    }

    @inline(__always)
    private static func smoothSubtract(_ dSub: Float, _ dBase: Float, k: Float) -> Float {
        if k <= 1e-4 { return max(-dSub, dBase) }
        let h = max(k - abs(-dSub - dBase), 0) / k
        return max(-dSub, dBase) + h * h * k * 0.25
    }

    @inline(__always)
    private static func evaluateCompiled(_ compiled: [CompiledPrimitive], at p: SIMD3<Float>) -> Float {
        guard !compiled.isEmpty else { return 10.0 }
        var d: Float = 1e4
        var initialized = false
        for prim in compiled {
            let pd = evalCompiled(prim, at: p)
            if !initialized {
                if prim.op == .subtract || prim.op == .smoothSubtract { continue }
                d = pd
                initialized = true
                continue
            }
            switch prim.op {
            case .union:
                d = min(d, pd)
            case .subtract:
                d = max(-pd, d)
            case .smoothSubtract:
                d = smoothSubtract(pd, d, k: max(0.02, prim.smoothness))
            case .smoothUnion:
                d = smoothUnion(d, pd, k: prim.smoothness)
            }
        }
        return initialized ? d : 10.0
    }

    @inline(__always)
    private static func gradientNormalCompiled(_ compiled: [CompiledPrimitive], at p: SIMD3<Float>, eps: Float = 0.015) -> SIMD3<Float> {
        let dx = evaluateCompiled(compiled, at: p + SIMD3<Float>(eps, 0, 0)) - evaluateCompiled(compiled, at: p - SIMD3<Float>(eps, 0, 0))
        let dy = evaluateCompiled(compiled, at: p + SIMD3<Float>(0, eps, 0)) - evaluateCompiled(compiled, at: p - SIMD3<Float>(0, eps, 0))
        let dz = evaluateCompiled(compiled, at: p + SIMD3<Float>(0, 0, eps)) - evaluateCompiled(compiled, at: p - SIMD3<Float>(0, 0, eps))
        let n = SIMD3<Float>(dx, dy, dz)
        let len = simd_length(n)
        return len > 1e-6 ? n / len : SIMD3<Float>(0, 1, 0)
    }

    @inline(__always)
    private static func computeSDFOcclusionCompiled(_ compiled: [CompiledPrimitive], at pos: SIMD3<Float>, normal: SIMD3<Float>) -> Float {
        let steps: (Float, Float, Float, Float) = (0.06, 0.14, 0.26, 0.42)
        var occ: Float = 0.0
        var weight: Float = 1.0
        for h in [steps.0, steps.1, steps.2, steps.3] {
            let d = evaluateCompiled(compiled, at: pos + normal * h)
            occ += max(0.0, h - d) * weight
            weight *= 0.55
        }
        return max(0.22, min(1.0, 1.0 - occ * 2.1))
    }

    static func evaluateSDF(_ blueprint: SDFBlueprint, at p: SIMD3<Float>) -> Float {
        evaluateCompiled(compile(blueprint), at: p)
    }

    static func computeSDFOcclusion(_ blueprint: SDFBlueprint, at pos: SIMD3<Float>, normal: SIMD3<Float>) -> Float {
        computeSDFOcclusionCompiled(compile(blueprint), at: pos, normal: normal)
    }

    // MARK: - Naive Surface Nets Mesher

    static func buildModel(from blueprint: SDFBlueprint) -> SculptedMeshModel? {
        guard blueprint.skip != true, !blueprint.primitives.isEmpty else { return nil }

        let compiled = compile(blueprint)
        let n = gridResolution
        let strideGrid = n + 1
        let step = (2.0 * gridBound) / Float(n)
        let origin = SIMD3<Float>(-gridBound, -gridBound, -gridBound)

        @inline(__always)
        func cornerIdx(_ x: Int, _ y: Int, _ z: Int) -> Int {
            (z * strideGrid + y) * strideGrid + x
        }

        @inline(__always)
        func cellIdx(_ x: Int, _ y: Int, _ z: Int) -> Int {
            (z * n + y) * n + x
        }

        // Coarse-to-fine 8x8x8 block pruning for 64^3 Surface Nets
        let blockRes = 8 // gridResolution (64) / 8 = 8 cells per block
        let blockCountPerAxis = n / blockRes // 8
        let blockSize = Float(blockRes) * step
        let blockThreshold = blockSize * 0.8660254 + step * 2.5
        var blockActive = [Bool](repeating: false, count: blockCountPerAxis * blockCountPerAxis * blockCountPerAxis)
        let blockCount = blockActive.count
        blockActive.withUnsafeMutableBufferPointer { bBuf in
            guard let bBase = bBuf.baseAddress else { return }
            DispatchQueue.concurrentPerform(iterations: blockCount) { bIdx in
                let bx = bIdx % blockCountPerAxis
                let by = (bIdx / blockCountPerAxis) % blockCountPerAxis
                let bz = bIdx / (blockCountPerAxis * blockCountPerAxis)
                let center = origin + SIMD3<Float>(
                    (Float(bx) + 0.5) * blockSize,
                    (Float(by) + 0.5) * blockSize,
                    (Float(bz) + 0.5) * blockSize
                )
                let d = evaluateCompiled(compiled, at: center)
                bBase[bIdx] = abs(d) <= blockThreshold
            }
        }

        var sdfValues = [Float](repeating: 10.0, count: strideGrid * strideGrid * strideGrid)
        sdfValues.withUnsafeMutableBufferPointer { buf in
            blockActive.withUnsafeBufferPointer { bBuf in
                guard let baseAddr = buf.baseAddress, let bBase = bBuf.baseAddress else { return }
                DispatchQueue.concurrentPerform(iterations: strideGrid) { z in
                    let fz = origin.z + Float(z) * step
                    let zOffset = z * strideGrid * strideGrid
                    let bz0 = max(0, (z - 1) / blockRes)
                    let bz1 = min(blockCountPerAxis - 1, z / blockRes)
                    for y in 0...n {
                        let fy = origin.y + Float(y) * step
                        let rowOffset = zOffset + y * strideGrid
                        let by0 = max(0, (y - 1) / blockRes)
                        let by1 = min(blockCountPerAxis - 1, y / blockRes)
                        for x in 0...n {
                            let bx0 = max(0, (x - 1) / blockRes)
                            let bx1 = min(blockCountPerAxis - 1, x / blockRes)
                            var anyActive = false
                            for bz in bz0...bz1 where !anyActive {
                                for by in by0...by1 where !anyActive {
                                    let rowB = (bz * blockCountPerAxis + by) * blockCountPerAxis
                                    for bx in bx0...bx1 {
                                        if bBase[rowB + bx] {
                                            anyActive = true
                                            break
                                        }
                                    }
                                }
                            }
                            guard anyActive else { continue }
                            let fx = origin.x + Float(x) * step
                            baseAddr[rowOffset + x] = evaluateCompiled(compiled, at: SIMD3<Float>(fx, fy, fz))
                        }
                    }
                }
            }
        }

        let edgePairs: [(Int, Int)] = [
            (0, 1), (2, 3), (4, 5), (6, 7),
            (0, 2), (1, 3), (4, 6), (5, 7),
            (0, 4), (1, 5), (2, 6), (3, 7),
        ]
        let cornerOffsets: [SIMD3<Float>] = [
            [0,0,0], [1,0,0], [0,1,0], [1,1,0],
            [0,0,1], [1,0,1], [0,1,1], [1,1,1],
        ]

        var cellVertexMap = [Int](repeating: -1, count: n * n * n)
        var meshPositions: [SIMD3<Float>] = []
        meshPositions.reserveCapacity(n * n * 4)

        for z in 0..<n {
            for y in 0..<n {
                for x in 0..<n {
                    let vals: [Float] = [
                        sdfValues[cornerIdx(x,   y,   z)],
                        sdfValues[cornerIdx(x+1, y,   z)],
                        sdfValues[cornerIdx(x,   y+1, z)],
                        sdfValues[cornerIdx(x+1, y+1, z)],
                        sdfValues[cornerIdx(x,   y,   z+1)],
                        sdfValues[cornerIdx(x+1, y,   z+1)],
                        sdfValues[cornerIdx(x,   y+1, z+1)],
                        sdfValues[cornerIdx(x+1, y+1, z+1)],
                    ]
                    var mask = 0
                    for i in 0..<8 where vals[i] < 0 { mask |= (1 << i) }
                    if mask == 0 || mask == 255 { continue }

                    var sum = SIMD3<Float>.zero
                    var crossings = 0
                    let base = origin + SIMD3<Float>(Float(x), Float(y), Float(z)) * step
                    for (a, b) in edgePairs {
                        let va = vals[a], vb = vals[b]
                        if (va < 0) == (vb < 0) { continue }
                        let denom = va - vb
                        let t: Float = abs(denom) > 1e-6 ? va / denom : 0.5
                        let pa = base + cornerOffsets[a] * step
                        let pb = base + cornerOffsets[b] * step
                        sum += pa + (pb - pa) * max(0, min(1, t))
                        crossings += 1
                    }
                    guard crossings > 0 else { continue }
                    let pos = sum / Float(crossings)
                    cellVertexMap[cellIdx(x, y, z)] = meshPositions.count
                    meshPositions.append(pos)
                }
            }
        }

        var meshNormals = [SIMD3<Float>](repeating: SIMD3<Float>(0, 1, 0), count: meshPositions.count)
        var meshAO = [Float](repeating: 1.0, count: meshPositions.count)
        let vertCount = meshPositions.count
        if vertCount > 0 {
            meshPositions.withUnsafeMutableBufferPointer { posBuf in
                meshNormals.withUnsafeMutableBufferPointer { nrmBuf in
                    meshAO.withUnsafeMutableBufferPointer { aoBuf in
                        guard let pBase = posBuf.baseAddress,
                              let nBase = nrmBuf.baseAddress,
                              let aBase = aoBuf.baseAddress else { return }
                        let maxSnap = step * 0.65
                        DispatchQueue.concurrentPerform(iterations: vertCount) { idx in
                            var pos = pBase[idx]
                            for _ in 0..<2 {
                                let d = evaluateCompiled(compiled, at: pos)
                                if abs(d) <= 1e-4 { break }
                                let g = gradientNormalCompiled(compiled, at: pos, eps: 0.008)
                                pos -= g * max(-maxSnap, min(maxSnap, d))
                            }
                            pBase[idx] = pos
                            let norm = gradientNormalCompiled(compiled, at: pos)
                            nBase[idx] = norm
                            aBase[idx] = computeSDFOcclusionCompiled(compiled, at: pos, normal: norm)
                        }
                    }
                }
            }
        }

        var triIndices: [Int] = []
        triIndices.reserveCapacity(meshPositions.count * 6)

        func emitQuad(_ i0: Int, _ i1: Int, _ i2: Int, _ i3: Int) {
            guard i0 >= 0, i1 >= 0, i2 >= 0, i3 >= 0 else { return }
            let p0 = meshPositions[i0], p1 = meshPositions[i1], p2 = meshPositions[i2], p3 = meshPositions[i3]
            let avgNormal = simd_normalize(meshNormals[i0] + meshNormals[i1] + meshNormals[i2] + meshNormals[i3])

            func pushTri(_ a: Int, _ b: Int, _ c: Int) {
                let pa = meshPositions[a], pb = meshPositions[b], pc = meshPositions[c]
                let fn = simd_cross(pb - pa, pc - pa)
                if simd_dot(fn, avgNormal) >= 0 {
                    triIndices.append(contentsOf: [a, b, c])
                } else {
                    triIndices.append(contentsOf: [a, c, b])
                }
            }
            let d02 = simd_length_squared(p0 - p2)
            let d13 = simd_length_squared(p1 - p3)
            if d02 <= d13 {
                pushTri(i0, i1, i2)
                pushTri(i0, i2, i3)
            } else {
                pushTri(i0, i1, i3)
                pushTri(i1, i2, i3)
            }
        }

        // Interior edges along X, Y, Z
        for z in 1..<n {
            for y in 1..<n {
                for x in 0..<n {
                    let v0 = sdfValues[cornerIdx(x, y, z)]
                    let v1 = sdfValues[cornerIdx(x + 1, y, z)]
                    if (v0 < 0) != (v1 < 0) {
                        emitQuad(
                            cellVertexMap[cellIdx(x, y - 1, z - 1)],
                            cellVertexMap[cellIdx(x, y,     z - 1)],
                            cellVertexMap[cellIdx(x, y,     z)],
                            cellVertexMap[cellIdx(x, y - 1, z)]
                        )
                    }
                }
            }
        }
        for z in 1..<n {
            for y in 0..<n {
                for x in 1..<n {
                    let v0 = sdfValues[cornerIdx(x, y, z)]
                    let v1 = sdfValues[cornerIdx(x, y + 1, z)]
                    if (v0 < 0) != (v1 < 0) {
                        emitQuad(
                            cellVertexMap[cellIdx(x - 1, y, z - 1)],
                            cellVertexMap[cellIdx(x - 1, y, z)],
                            cellVertexMap[cellIdx(x,     y, z)],
                            cellVertexMap[cellIdx(x,     y, z - 1)]
                        )
                    }
                }
            }
        }
        for z in 0..<n {
            for y in 1..<n {
                for x in 1..<n {
                    let v0 = sdfValues[cornerIdx(x, y, z)]
                    let v1 = sdfValues[cornerIdx(x, y, z + 1)]
                    if (v0 < 0) != (v1 < 0) {
                        emitQuad(
                            cellVertexMap[cellIdx(x - 1, y - 1, z)],
                            cellVertexMap[cellIdx(x,     y - 1, z)],
                            cellVertexMap[cellIdx(x,     y,     z)],
                            cellVertexMap[cellIdx(x - 1, y,     z)]
                        )
                    }
                }
            }
        }

        let triCount = triIndices.count / 3
        guard triCount >= 12, !meshPositions.isEmpty else { return nil }

        // Center and normalize radius
        var minP = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxP = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for p in meshPositions {
            minP = simd_min(minP, p)
            maxP = simd_max(maxP, p)
        }
        let mid = (minP + maxP) * 0.5
        var maxRadius: Float = 0.001
        for i in meshPositions.indices {
            meshPositions[i] -= mid
            maxRadius = max(maxRadius, simd_length(meshPositions[i]))
        }
        let normScale = targetMaxRadius / maxRadius
        for i in meshPositions.indices {
            meshPositions[i] *= normScale
        }

        let (poseMat, hasPoseRot) = makeForwardRotation(blueprint.poseRot)
        if hasPoseRot {
            for i in meshPositions.indices {
                meshPositions[i] = poseMat * meshPositions[i]
                meshNormals[i] = simd_normalize(poseMat * meshNormals[i])
            }
        }

        var outVertices: [MascotMeshVertex] = []
        outVertices.reserveCapacity(triIndices.count)
        var areas: [Double] = []
        areas.reserveCapacity(triCount)
        var totalArea = 0.0

        for t in 0..<triCount {
            let ia = triIndices[t * 3]
            let ib = triIndices[t * 3 + 1]
            let ic = triIndices[t * 3 + 2]
            let pa = meshPositions[ia], pb = meshPositions[ib], pc = meshPositions[ic]
            let na = meshNormals[ia], nb = meshNormals[ib], nc = meshNormals[ic]
            outVertices.append(MascotMeshVertex(position: SIMD4<Float>(pa, 1), normal: SIMD4<Float>(na, meshAO[ia])))
            outVertices.append(MascotMeshVertex(position: SIMD4<Float>(pb, 1), normal: SIMD4<Float>(nb, meshAO[ib])))
            outVertices.append(MascotMeshVertex(position: SIMD4<Float>(pc, 1), normal: SIMD4<Float>(nc, meshAO[ic])))

            let area = Double(simd_length(simd_cross(pb - pa, pc - pa))) * 0.5
            totalArea += area
            areas.append(totalArea)
        }
        guard totalArea > 1e-6 else { return nil }

        // Step A: Draw dense area-weighted candidate points across triangles
        let candidateCount = 6500
        var candidates: [MascotSurfaceSample] = []
        candidates.reserveCapacity(candidateCount)
        var triCursor = 0
        for s in 0..<candidateCount {
            let frac = (Double(s) + 0.5) / Double(candidateCount) * totalArea
            while triCursor + 1 < areas.count && areas[triCursor] < frac {
                triCursor += 1
            }
            let baseIdx = triCursor * 3
            let a = meshPositions[triIndices[baseIdx]]
            let b = meshPositions[triIndices[baseIdx + 1]]
            let c = meshPositions[triIndices[baseIdx + 2]]
            let na = meshNormals[triIndices[baseIdx]]
            let nb = meshNormals[triIndices[baseIdx + 1]]
            let nc = meshNormals[triIndices[baseIdx + 2]]

            let u1 = Double(metalUnit(UInt32(s) &* 2_654_435_761 &+ 17))
            let u2 = Double(metalUnit(UInt32(s) &* 1_597_334_677 &+ 313))
            let su = Float(sqrt(u1))
            let b0 = 1.0 - su
            let b1 = Float(u2) * su
            let b2 = su - b1

            let pos = a * b0 + b * b1 + c * b2
            let rawN = na * b0 + nb * b1 + nc * b2
            let ao = meshAO[triIndices[baseIdx]] * b0 + meshAO[triIndices[baseIdx + 1]] * b1 + meshAO[triIndices[baseIdx + 2]] * b2
            let norm = simd_length(rawN) > 1e-5 ? simd_normalize(rawN) : SIMD3<Float>(0, 1, 0)
            let refAxis: SIMD3<Float> = abs(norm.y) < 0.85 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
            let tangU = simd_normalize(simd_cross(refAxis, norm))
            let tangV = simd_normalize(simd_cross(norm, tangU))

            candidates.append(MascotSurfaceSample(
                position: SIMD4<Float>(pos, 1),
                normal: SIMD4<Float>(norm, 0),
                tangentU: SIMD4<Float>(tangU, ao),
                tangentV: SIMD4<Float>(tangV, 0)
            ))
        }

        // Step B: Permutation for spatially even candidate order, then fine 3D Poisson-Disk spacing
        var orderedIndices = Array(0..<candidates.count)
        orderedIndices.sort { lhs, rhs in
            metalHash(UInt32(lhs) &* 2_654_435_761 &+ 97) < metalHash(UInt32(rhs) &* 2_654_435_761 &+ 97)
        }

        var acceptedIndices: [Int] = []
        acceptedIndices.reserveCapacity(sampleTargetCount)
        var usedMask = [Bool](repeating: false, count: candidates.count)
        var minDist: Float = 0.088
        let desiredMin = min(1050, sampleTargetCount)

        for pass in 0..<7 {
            let minDistSq = minDist * minDist
            for idx in orderedIndices where !usedMask[idx] {
                let cp = candidates[idx].position
                let c3 = SIMD3<Float>(cp.x, cp.y, cp.z)
                var tooClose = false
                for accIdx in acceptedIndices {
                    let ap = candidates[accIdx].position
                    let dSq = simd_length_squared(c3 - SIMD3<Float>(ap.x, ap.y, ap.z))
                    if dSq < minDistSq {
                        tooClose = true
                        break
                    }
                }
                if !tooClose {
                    acceptedIndices.append(idx)
                    usedMask[idx] = true
                    if acceptedIndices.count >= sampleTargetCount { break }
                }
            }
            if acceptedIndices.count >= desiredMin || pass == 6 { break }
            minDist *= 0.90
        }

        // Fallback if tiny mesh still needs points
        if acceptedIndices.count < 240 {
            for idx in orderedIndices where !usedMask[idx] {
                acceptedIndices.append(idx)
                if acceptedIndices.count >= min(sampleTargetCount, candidates.count) { break }
            }
        }

        // Step C: Bucket into 20 horizontal elevation flow bands sorted by azimuth around Y,
        // packing (bandStart, bandLen) into (position.w, normal.w) for O(1) GPU streamline drift.
        var accepted = acceptedIndices.map { candidates[$0] }
        var minY: Float = .greatestFiniteMagnitude
        var maxY: Float = -.greatestFiniteMagnitude
        for s in accepted {
            minY = min(minY, s.position.y)
            maxY = max(maxY, s.position.y)
        }
        let spanY = max(0.001, maxY - minY)
        let bandCount = 20
        var bands = [[MascotSurfaceSample]](repeating: [], count: bandCount)
        for s in accepted {
            let b = min(bandCount - 1, max(0, Int(((s.position.y - minY) / spanY) * Float(bandCount))))
            bands[b].append(s)
        }

        var samples: [MascotSurfaceSample] = []
        samples.reserveCapacity(accepted.count)
        for b in 0..<bandCount {
            guard !bands[b].isEmpty else { continue }
            var ring = bands[b].sorted { lhs, rhs in
                atan2(lhs.position.z, lhs.position.x) < atan2(rhs.position.z, rhs.position.x)
            }
            let bandStart = Float(samples.count)
            let bandLen = Float(ring.count)
            for i in ring.indices {
                ring[i].position.w = bandStart
                ring[i].normal.w = bandLen
            }
            samples.append(contentsOf: ring)
        }
        accepted.removeAll(keepingCapacity: false)

        let ink = parseAccentInk(blueprint.accentInk)
        let atmo = MascotAtmosphere.parse(blueprint.atmosphere)
        return SculptedMeshModel(
            motif: blueprint.motif,
            englishName: blueprint.englishName,
            variant: blueprint.variant,
            accentInk: ink,
            atmosphere: atmo,
            vertices: outVertices,
            samples: samples
        )
    }

    static func parseAccentInk(_ name: String?) -> MetalInk {
        guard let raw = name?.lowercased() else { return .cyan }
        switch raw {
        case "red": return .red
        case "blue": return .blue
        case "yellow": return .yellow
        case "green": return .green
        case "pink": return .pink
        case "purple": return .purple
        case "white": return .white
        default: return .cyan
        }
    }

    // MARK: - Built-in Showcase & Keyword Matcher

    static let builtinBlueprints: [SDFBlueprint] = [
        SDFBlueprint(
            motif: "コーヒーカップ",
            englishName: "coffee_cup",
            accentInk: "cyan",
            primitives: [
                SDFPrimitive(kind: "lathe", op: "union", smoothness: 0.04, pos: [0, 0.0, 0], rot: nil, size: [0.56, 0.52], mirrorX: false, points: [0.34, -0.50, 0.44, -0.32, 0.54, 0.14, 0.56, 0.46, 0.47, 0.46, 0.44, 0.12, 0.32, -0.34]),
                SDFPrimitive(kind: "tube", op: "smoothUnion", smoothness: 0.06, pos: [0, 0.0, 0], rot: nil, size: [0.065, 0.062], mirrorX: false, points: [0.46, 0.25, 0.0, 0.96, 0.20, 0.0, 0.42, -0.26, 0.0]),
                SDFPrimitive(kind: "lathe", op: "smoothUnion", smoothness: 0.05, pos: [0, 0.0, 0], rot: nil, size: [0.88, 0.08], mirrorX: false, points: [0.42, -0.60, 0.86, -0.49, 0.88, -0.45, 0.40, -0.53]),
            ],
            skip: false,
            poseRot: [0, 0, -5],
            atmosphere: "steam"
        ),
        SDFBlueprint(
            motif: "猫",
            englishName: "cat",
            accentInk: "yellow",
            primitives: [
                SDFPrimitive(kind: "ellipsoid", op: "union", smoothness: 0.10, pos: [0, -0.30, 0], rot: [10, 0, 0], size: [0.46, 0.56, 0.42], mirrorX: false),
                SDFPrimitive(kind: "sphere", op: "smoothUnion", smoothness: 0.12, pos: [0, 0.42, 0.10], rot: nil, size: [0.38], mirrorX: false),
                SDFPrimitive(kind: "cone", op: "smoothUnion", smoothness: 0.06, pos: [0.24, 0.84, 0.08], rot: [0, 0, -16], size: [0.16, 0.24, 0.02], mirrorX: true),
                SDFPrimitive(kind: "capsule", op: "smoothUnion", smoothness: 0.08, pos: [0.18, -0.78, 0.30], rot: [75, 0, 0], size: [0.10, 0.14], mirrorX: true),
                SDFPrimitive(kind: "tube", op: "smoothUnion", smoothness: 0.07, pos: [0, 0, 0], rot: nil, size: [0.085, 0.048], mirrorX: false, points: [0.0, -0.64, -0.30, 0.55, -0.58, -0.58, 0.46, 0.05, -0.36]),
            ],
            skip: false
        ),
        SDFBlueprint(
            motif: "エレキギター",
            englishName: "guitar",
            accentInk: "pink",
            primitives: [
                SDFPrimitive(kind: "ellipsoid", op: "union", smoothness: 0.12, pos: [0, -0.58, 0], rot: nil, size: [0.56, 0.46, 0.11], mirrorX: false),
                SDFPrimitive(kind: "ellipsoid", op: "smoothUnion", smoothness: 0.14, pos: [0, -0.18, 0], rot: nil, size: [0.40, 0.36, 0.11], mirrorX: false),
                SDFPrimitive(kind: "sphere", op: "smoothSubtract", smoothness: 0.08, pos: [0.38, -0.02, 0], rot: nil, size: [0.18], mirrorX: true),
                SDFPrimitive(kind: "box", op: "smoothUnion", smoothness: 0.04, pos: [0, 0.48, 0], rot: nil, size: [0.09, 0.65, 0.06], mirrorX: false),
                SDFPrimitive(kind: "box", op: "smoothUnion", smoothness: 0.04, pos: [0.04, 1.15, -0.02], rot: [0, 0, -8], size: [0.13, 0.19, 0.05], mirrorX: false),
                SDFPrimitive(kind: "box", op: "union", smoothness: 0.02, pos: [0, -0.52, 0.11], rot: nil, size: [0.18, 0.05, 0.04], mirrorX: false),
            ],
            skip: false
        ),
        SDFBlueprint(
            motif: "ラーメン",
            englishName: "ramen",
            accentInk: "red",
            primitives: [
                SDFPrimitive(kind: "cone", op: "union", smoothness: 0.05, pos: [0, -0.25, 0], rot: [180, 0, 0], size: [0.85, 0.46, 0.36], mirrorX: false),
                SDFPrimitive(kind: "cone", op: "smoothSubtract", smoothness: 0.04, pos: [0, -0.08, 0], rot: [180, 0, 0], size: [0.73, 0.40, 0.28], mirrorX: false),
                SDFPrimitive(kind: "torus", op: "smoothUnion", smoothness: 0.04, pos: [0, 0.21, 0], rot: nil, size: [0.81, 0.055], mirrorX: false),
                SDFPrimitive(kind: "capsule", op: "union", smoothness: 0.02, pos: [0.18, 0.30, 0.06], rot: [0, 0, 74], size: [0.032, 0.92], mirrorX: false),
                SDFPrimitive(kind: "capsule", op: "union", smoothness: 0.02, pos: [0.18, 0.34, -0.08], rot: [0, 6, 70], size: [0.032, 0.92], mirrorX: false),
                SDFPrimitive(kind: "ellipsoid", op: "union", smoothness: 0.04, pos: [-0.24, 0.14, 0.12], rot: nil, size: [0.18, 0.11, 0.15], mirrorX: false),
            ],
            skip: false
        ),
    ]

    static func matchBuiltinBlueprint(for text: String) -> SDFBlueprint? {
        let s = text.lowercased()
        if ["コーヒー", "珈琲", "カフェ", "マグ", "coffee", "espresso", "cafe", "latte"].contains(where: s.contains) {
            return builtinBlueprints[0]
        }
        if ["猫", "ねこ", "ネコ", "にゃ", "cat", "kitty"].contains(where: s.contains) {
            return builtinBlueprints[1]
        }
        if ["ギター", "エレキ", "音楽", "バンド", "guitar", "music", "rock"].contains(where: s.contains) {
            return builtinBlueprints[2]
        }
        if ["ラーメン", "らーめん", "麺", "中華そば", "ramen", "noodle"].contains(where: s.contains) {
            return builtinBlueprints[3]
        }
        return nil
    }
}
