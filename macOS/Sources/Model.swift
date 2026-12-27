import Foundation
import simd

struct Vertex {
    var position: SIMD3<Float>
    var normal: SIMD3<Float>
    var tangent: SIMD4<Float> = .zero
    var color: SIMD4<Float> = .one
    var uv: SIMD2<Float> = .zero
    var uv1: SIMD2<Float> = .zero
}

struct MapRef {
    var image: Int
    var uvSet: Int = 0
    var wrapS: Int = 10497
    var wrapT: Int = 10497
}

struct Material {
    var name: String = ""
    var color: SIMD4<Float> = .one
    var colorMap: MapRef?
    var normalMap: MapRef?
    var normalScale: Float = 1
    var metalRoughMap: MapRef?
    var metallic: Float = 1
    var roughness: Float = 1
    var emission: SIMD3<Float> = .zero
    var emissionMap: MapRef?
    var occlusionMap: MapRef?
    var occlusionStrength: Float = 1
    var alphaMode: String = "OPAQUE"
    var cutoff: Float = 0.5
    var doubleSided = false
    var unlit = false
}

struct Part {
    var vertices: [Vertex]
    var indices: [UInt32]
    var material: Material
}

struct Model {
    var parts: [Part]
    var images: [EmbeddedImage]
    var generator: String = ""
    var motion: ModelMotion? = nil
    var triangleCount: Int { parts.reduce(0) { $0 + $1.indices.count / 3 } }
    var isSnowbreak: Bool { generator.contains("Snowbreak UE Viewer") }
}

struct LookError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Size only the texture variants used by the rendered scene. Scale down the
/// largest allocation first, leaving small images at their native resolution.
struct TexturePlan {
    struct Input {
        let width, height, variants: Int
        var side: Int { max(width, height) }
        func pixels(at size: Int) -> Int {
            let w = (width * size + side - 1) / side
            let h = (height * size + side - 1) / side
            return w * h * variants
        }
    }

    let sides: [Int: Int]
    let reduced: Int
    let skipped: Int
    let limit: Int

    init(_ inputs: [Int: Input], thumbnail: Bool) {
        let maxSide = thumbnail ? 512 : 4096
        limit = thumbnail ? 8_388_608 : 50_331_648
        var planned = [Int: Int]()
        var costs = [Int: Int]()
        for (i, input) in inputs where (1...16384).contains(input.width)
            && (1...16384).contains(input.height) && input.width * input.height <= 67_108_864 {
            let side = min(maxSide, input.side)
            planned[i] = side
            costs[i] = input.pixels(at: side)
        }
        var total = costs.values.reduce(0, +)
        let ids = costs.keys.sorted()
        while total > limit, let i = ids.max(by: { costs[$0]! < costs[$1]! }) {
            let size = max(1, planned[i]! / 2)
            let next = inputs[i]!.pixels(at: size)
            total -= costs[i]! - next
            costs[i] = next
            planned[i] = size
        }
        sides = planned
        reduced = planned.filter { $0.value < inputs[$0.key]!.side }.count
        skipped = inputs.count - planned.count
    }
}
