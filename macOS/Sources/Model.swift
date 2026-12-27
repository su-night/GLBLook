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
    var images: [Data]
    var generator: String = ""
    var triangleCount: Int { parts.reduce(0) { $0 + $1.indices.count / 3 } }
    var isSnowbreak: Bool { generator.contains("Snowbreak UE Viewer") }
}

struct LookError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
