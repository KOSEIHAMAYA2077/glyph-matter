import Foundation
import simd

struct SDFPrimitive: Codable, Equatable {
    var kind: String
    var op: String?
    var smoothness: Float?
    var pos: [Float]
    var rot: [Float]?
    var size: [Float]
    var mirrorX: Bool?
}

struct SDFBlueprint: Codable, Equatable {
    var motif: String
    var englishName: String
    var variant: String?
    var accentInk: String?
    var primitives: [SDFPrimitive]
    var skip: Bool?
    var skipReason: String? = nil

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
    let vertices: [MascotMeshVertex]
    let samples: [MascotSurfaceSample]

    var displayTitle: String {
        let v = (variant ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? motif : "\(motif)（\(v)）"
    }
}

enum ProceduralSDFModeler {
    static let gridResolution = 40
    static let gridBound: Float = 1.55
    static let targetMaxRadius: Float = 1.32
    static let sampleTargetCount = 1400

    // MARK: - Compiled SDF Primitives

    private enum CompiledPrimitiveKind: UInt8 {
        case sphere, ellipsoid, box, capsule, cylinder, torus, cone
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

            let s0 = max(0.02, abs(safeFloat(prim.size, 0, default: 0.3)))
            let s1 = max(0.02, abs(safeFloat(prim.size, 1, default: s0)))
            let s2 = max(0.02, abs(safeFloat(prim.size, 2, default: s1)))
            let coneTopR = prim.size.count >= 3 ? max(0.015, abs(prim.size[2])) : 0.02

            return CompiledPrimitive(
                kind: kind,
                op: op,
                smoothness: smoothness,
                pos: pos,
                invRot: invRot,
                hasRot: hasRot,
                size: SIMD3<Float>(s0, s1, s2),
                coneTopR: coneTopR,
                mirrorX: prim.mirrorX == true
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

        let s0 = prim.size.x
        let s1 = prim.size.y
        let s2 = prim.size.z

        switch prim.kind {
        case .sphere:
            return simd_length(p) - s0

        case .ellipsoid:
            let r = prim.size
            let k0 = simd_length(p / r)
            let k1 = simd_length(p / (r * r))
            if k1 < 1e-5 { return -min(s0, min(s1, s2)) }
            return k0 * (k0 - 1.0) / k1

        case .box:
            let bevel: Float = min(min(s0, s1), s2) * 0.14
            let b = SIMD3<Float>(max(0.01, s0 - bevel), max(0.01, s1 - bevel), max(0.01, s2 - bevel))
            let q = simd_abs(p) - b
            return simd_length(simd_max(q, .zero)) + min(max(q.x, max(q.y, q.z)), 0) - bevel

        case .capsule:
            let halfH = s1
            let pyClamped = p.y - min(halfH, max(-halfH, p.y))
            return simd_length(SIMD3<Float>(p.x, pyClamped, p.z)) - s0

        case .cylinder:
            let dx = hypot(p.x, p.z) - s0
            let dy = abs(p.y) - s1
            let outside = hypot(max(dx, 0), max(dy, 0))
            let inside = min(max(dx, dy), 0)
            return outside + inside

        case .torus:
            let q = SIMD2<Float>(hypot(p.x, p.z) - s0, p.y)
            return simd_length(q) - s1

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
            return s * sqrt(min(simd_dot(ca, ca), simd_dot(cb, cb)))
        }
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

        var sdfValues = [Float](repeating: 0, count: strideGrid * strideGrid * strideGrid)
        sdfValues.withUnsafeMutableBufferPointer { buf in
            guard let baseAddr = buf.baseAddress else { return }
            DispatchQueue.concurrentPerform(iterations: strideGrid) { z in
                let fz = origin.z + Float(z) * step
                let zOffset = z * strideGrid * strideGrid
                for y in 0...n {
                    let fy = origin.y + Float(y) * step
                    let rowOffset = zOffset + y * strideGrid
                    for x in 0...n {
                        let fx = origin.x + Float(x) * step
                        baseAddr[rowOffset + x] = evaluateCompiled(compiled, at: SIMD3<Float>(fx, fy, fz))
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
            meshPositions.withUnsafeBufferPointer { posBuf in
                meshNormals.withUnsafeMutableBufferPointer { nrmBuf in
                    meshAO.withUnsafeMutableBufferPointer { aoBuf in
                        guard let pBase = posBuf.baseAddress,
                              let nBase = nrmBuf.baseAddress,
                              let aBase = aoBuf.baseAddress else { return }
                        DispatchQueue.concurrentPerform(iterations: vertCount) { idx in
                            let pos = pBase[idx]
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
        return SculptedMeshModel(
            motif: blueprint.motif,
            englishName: blueprint.englishName,
            variant: blueprint.variant,
            accentInk: ink,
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
                SDFPrimitive(kind: "cylinder", op: "union", smoothness: 0.05, pos: [0, -0.05, 0], rot: nil, size: [0.56, 0.54], mirrorX: false),
                SDFPrimitive(kind: "cylinder", op: "smoothSubtract", smoothness: 0.04, pos: [0, 0.14, 0], rot: nil, size: [0.44, 0.48], mirrorX: false),
                SDFPrimitive(kind: "torus", op: "smoothUnion", smoothness: 0.07, pos: [0.64, -0.02, 0], rot: [90, 0, 0], size: [0.27, 0.085], mirrorX: false),
                SDFPrimitive(kind: "cylinder", op: "smoothUnion", smoothness: 0.06, pos: [0, -0.62, 0], rot: nil, size: [0.88, 0.07], mirrorX: false),
                SDFPrimitive(kind: "sphere", op: "union", smoothness: 0.08, pos: [-0.14, 0.78, 0], rot: nil, size: [0.10], mirrorX: false),
                SDFPrimitive(kind: "sphere", op: "union", smoothness: 0.08, pos: [0.12, 1.02, 0.05], rot: nil, size: [0.12], mirrorX: false),
            ],
            skip: false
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
                SDFPrimitive(kind: "capsule", op: "smoothUnion", smoothness: 0.08, pos: [0.36, -0.35, -0.44], rot: [32, -25, 22], size: [0.08, 0.42], mirrorX: false),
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
