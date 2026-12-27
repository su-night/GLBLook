import Foundation
import simd

/// Keep the bind pose for subsequent selections. Keyframes belong exclusively to
/// the currently selected clip, so changing the selection releases old samples.
final class ModelMotion {
    let names: [String]
    var preferred: Int? {
        names.firstIndex { $0.lowercased().hasSuffix("idle_loop") }
            ?? names.firstIndex { $0.localizedCaseInsensitiveContains("idle") } ?? names.indices.first
    }
    private let lock = NSLock()
    private var rig: MotionRig?
    private let prepare: () throws -> MotionRig
    private let read: (Int, MotionRig) throws -> MotionClip

    init(names: [String], prepare: @escaping () throws -> MotionRig, read: @escaping (Int, MotionRig) throws -> MotionClip) {
        self.names = names
        self.prepare = prepare
        self.read = read
    }

    func load(_ index: Int) throws -> MotionClip {
        guard names.indices.contains(index) else { throw LookError("未找到所选动作。") }
        lock.lock()
        defer { lock.unlock() }
        try Task.checkCancellation()
        let state = try rig ?? prepare()
        rig = state
        return try read(index, state)
    }
}

struct MotionRig {
    struct Pose {
        var translation: SIMD3<Float> = .zero
        var rotation: SIMD4<Float> = [0,0,0,1]
        var scale: SIMD3<Float> = .one
        var weights = [Float]()
        var matrix: simd_float4x4?

        func transform() -> simd_float4x4 {
            if let matrix { return matrix }
            var local = simd_float4x4(simd_quatf(vector: rotation))
            for i in 0..<3 { local[i] *= scale[i] }
            local[3] = SIMD4(translation, 1)
            return local
        }
    }
    struct Joint {
        let node: Int
        let inverseBind: simd_float4x4
    }
    struct Influence {
        var joints: SIMD4<UInt16> = .zero
        var weights: SIMD4<Float> = .zero
    }
    struct Morph {
        let positions, normals, tangents: [SIMD3<Float>]?
    }
    struct Mesh {
        let node: Int
        let vertices: [Vertex]
        let skin: Int?
        let influences: [[Influence]]
        let morphs: [Morph]
    }

    let rest: [Pose]
    let order: [(node: Int, parent: Int?)]
    let skins: [Int: [Joint]]
    let meshes: [Mesh]
}

final class MotionClip {
    let duration: Float
    private let rig: MotionRig
    private let tracks: [MotionTrack]

    init(rig: MotionRig, tracks: [MotionTrack], duration: Float) {
        self.rig = rig
        self.tracks = tracks
        self.duration = duration
    }

    // Models in this viewer are already in world space. Compute every frame
    // from the local bind mesh, never from the previous frame's deformed data.
    func frame(at time: Float) throws -> [[Vertex]] {
        guard time.isFinite else { throw LookError("播放时间无效。") }
        try Task.checkCancellation()
        var pose = rig.rest
        for track in tracks {
            let i = track.node
            switch track.property {
            case .translation: pose[i].translation = xyz(track.sample(at: time))
            case .rotation: pose[i].rotation = track.sample(at: time)
            case .scale: pose[i].scale = xyz(track.sample(at: time))
            case .weights: pose[i].weights = track.weights(at: time)
            }
        }
        var world = [simd_float4x4](repeating: matrix_identity_float4x4, count: pose.count)
        for (node, parent) in rig.order {
            let local = pose[node].transform()
            world[node] = parent.map { world[$0] * local } ?? local
        }
        let palettes = rig.skins.mapValues { joints in
            joints.map { world[$0.node] * $0.inverseBind }
        }
        return try rig.meshes.map { mesh in
            try Task.checkCancellation()
            var vertices = mesh.vertices
            for (morph, weight) in zip(mesh.morphs, pose[mesh.node].weights) where weight != 0 {
                try Task.checkCancellation()
                if let offsets = morph.positions {
                    for i in vertices.indices { vertices[i].position += offsets[i] * weight }
                }
                if let offsets = morph.normals {
                    for i in vertices.indices { vertices[i].normal += offsets[i] * weight }
                }
                if let offsets = morph.tangents {
                    for i in vertices.indices { vertices[i].tangent += SIMD4(offsets[i] * weight, 0) }
                }
            }

            let palette = mesh.skin.flatMap { palettes[$0] }
            for i in vertices.indices {
                if i & 0xFFF == 0 { try Task.checkCancellation() }
                var transform = world[mesh.node]
                if let palette {
                    var total: Float = 0
                    var blend = simd_float4x4(diagonal: .zero)
                    for group in mesh.influences {
                        let influences = group[i]
                        for lane in 0..<4 {
                            let w = influences.weights[lane]
                            if w > 0 {
                                blend += palette[Int(influences.joints[lane])] * w
                                total += w
                            }
                        }
                    }
                    if total > 0 { transform = blend * (1 / total) }
                }
                let p = xyz(transform * SIMD4(vertices[i].position, 1))
                guard simd_length_squared(p).isFinite else { throw LookError("动作包含无效坐标。") }
                vertices[i].position = p
                let linear = simd_float3x3(columns: (xyz(transform[0]), xyz(transform[1]), xyz(transform[2])))
                let det = simd_determinant(linear)
                let n = (det == 0 ? linear : linear.inverse.transpose) * vertices[i].normal
                vertices[i].normal = unit(n)
                let t = vertices[i].tangent
                if t.w != 0 {
                    vertices[i].tangent = SIMD4(unit(linear * xyz(t)), det < 0 ? -t.w : t.w)
                }
            }
            return vertices
        }
    }

    private func xyz(_ v: SIMD4<Float>) -> SIMD3<Float> { SIMD3(v.x,v.y,v.z) }
    private func unit(_ v: SIMD3<Float>) -> SIMD3<Float> {
        let length = simd_length_squared(v)
        return length > 0 && length.isFinite ? v / sqrt(length) : .zero
    }
}

struct MotionTrack {
    enum Property: String { case translation, rotation, scale, weights }
    private enum Mode: String { case linear = "LINEAR", step = "STEP", cubic = "CUBICSPLINE" }
    let node: Int
    let property: Property
    private let times: [Float], values: [Float], mode: Mode, width: Int

    init(node: Int, property: Property, times: [Float], values: [Float], interpolation: String, width: Int) throws {
        guard let mode = Mode(rawValue: interpolation) else { throw LookError("不支持此动画插值方式。") }
        guard node >= 0, (1...256).contains(width),
              property == .weights || width == (property == .rotation ? 4 : 3) else {
            throw LookError("动画节点或通道维度无效。")
        }
        let stride = mode == .cubic ? 3 * width : width
        guard !times.isEmpty, mode != .cubic || times.count >= 2,
              values.count % stride == 0, values.count / stride == times.count else {
            throw LookError("动画关键帧与采样数据长度不匹配。")
        }
        for i in times.indices {
            guard times[i].isFinite, times[i] >= 0, i == 0 || times[i] > times[i - 1] else {
                throw LookError("动画时间必须为非负有限值且严格递增。")
            }
            if property == .rotation {
                let j = stride * i + (mode == .cubic ? width : 0)
                guard values[j..<(j+4)].contains(where: { $0 != 0 }) else { throw LookError("旋转关键帧的四元数不能为零。") }
            }
        }
        guard values.allSatisfy(\.isFinite) else { throw LookError("动画数据包含非有限数值。") }
        self.node = node
        self.property = property
        self.times = times
        self.values = values
        self.mode = mode
        self.width = width
    }

    private typealias Segment = (a: Int, b: Int, t: Float, dt: Float)

    // Find the last key at or before time. Clamp past both ends and hold STEP.
    private func segment(_ time: Float) -> Segment {
        var lo = 0, hi = times.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if times[mid] <= time { lo = mid + 1 } else { hi = mid }
        }
        let i = max(0, lo - 1)
        let a = (mode == .cubic ? 3 * i + 1 : i) * width
        guard mode != .step, lo > 0, lo < times.count, time > times[i] else { return (a,a,0,0) }
        let dt = times[lo] - times[i]
        return (a, a + (mode == .cubic ? 3 : 1) * width, (time - times[i]) / dt, dt)
    }

    private func lane(_ k: Int, _ s: Segment) -> Float {
        let a = s.a + k, b = s.b + k
        if a == b { return values[a] }
        let t = Double(s.t), u = 1 - t
        if mode == .linear { return Float(u * Double(values[a]) + t * Double(values[b])) }
        // Hermite tangents are derivatives per second, not per interval.
        let p = (1 + 2*t) * u*u * Double(values[a]) + (1 + 2*u) * t*t * Double(values[b])
        let m = (u * Double(values[a+width]) - t * Double(values[b-width])) * (u*t*Double(s.dt))
        let result = Float(p + m)
        return result.isFinite ? result : values[a]
    }

    private func rotation(_ index: Int) -> SIMD4<Float> {
        let q = SIMD4(values[index], values[index+1], values[index+2], values[index+3])
        return simd_normalize(q / simd_abs(q).max())
    }

    func sample(at time: Float) -> SIMD4<Float> {
        let s = segment(time)
        if property == .rotation {
            let a = rotation(s.a)
            if s.a == s.b { return a }
            if mode == .linear {
                let b = rotation(s.b)
                return simd_slerp(simd_quatf(vector: a), simd_quatf(vector: b), s.t).normalized.vector
            }
            let q = SIMD4(lane(0,s), lane(1,s), lane(2,s), lane(3,s))
            let peak = simd_abs(q).max()
            return peak > 0 ? simd_normalize(q / peak) : a
        }
        var result = SIMD4<Float>.zero
        for k in 0..<min(width,4) { result[k] = lane(k,s) }
        return result
    }

    func weights(at time: Float) -> [Float] {
        let s = segment(time)
        return (0..<width).map { lane($0,s) }
    }
}

// Finder accepts a single bitmap. Sample one frame for the icon, then drop the
// rig and keyframes before creating textures. Broken clips keep the rest pose.
extension Model {
    mutating func preparePoster() {
        defer { motion = nil }
        guard let source = motion, let index = source.preferred,
              let vertices = try? source.load(index).frame(at: 0), vertices.count == parts.count,
              zip(vertices, parts).allSatisfy({ $0.count == $1.vertices.count }) else { return }
        for i in parts.indices { parts[i].vertices = vertices[i] }
    }
}
