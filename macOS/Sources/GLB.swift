import Foundation
import Darwin
import simd

/// Bounded reads on a single open file descriptor. Unlike a memory map, pread
/// reports short reads if a download is replaced or truncated while previewing.
private final class GLBSource {
    private enum Backing {
        case file(FileHandle, stat)
        case memory(Data)
    }
    private let backing: Backing
    let count: Int

    init(_ url: URL) throws {
        guard url.isFileURL else { throw LookError("只支持本地 GLB 文件。") }
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { throw LookError("无法打开模型，请检查文件是否存在且可读。") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0 else {
            throw LookError("请选择普通 GLB 文件。")
        }
        backing = .file(handle, info)
        count = Int(info.st_size)
    }

    init(_ data: Data) {
        backing = .memory(data)
        count = data.count
    }

    func verify() throws {
        guard case let .file(handle, original) = backing else { return }
        var current = stat()
        guard fstat(handle.fileDescriptor, &current) == 0, current.st_size == original.st_size,
              current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec else {
            throw LookError("文件已在预览期间更改，请重新打开。")
        }
    }

    func copy(at offset: Int, into dst: UnsafeMutableRawBufferPointer) throws {
        guard offset >= 0, offset <= count, dst.count <= count - offset else {
            throw LookError("读取范围超出 GLB 文件。")
        }
        guard let base = dst.baseAddress, !dst.isEmpty else { return }
        switch backing {
        case let .file(handle, _):
            var done = 0
            while done < dst.count {
                try Task.checkCancellation()
                let n = pread(handle.fileDescriptor, base.advanced(by: done), min(dst.count - done, 1 << 20), off_t(offset + done))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw LookError("读取 GLB 时文件发生变化或已损坏。") }
                done += n
            }
        case let .memory(data):
            data.withUnsafeBytes { raw in
                dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + dst.count)]))
            }
        }
    }

    func read(at offset: Int, count: Int) throws -> Data {
        try Task.checkCancellation()
        var result = Data(count: count)
        try result.withUnsafeMutableBytes { try copy(at: offset, into: $0) }
        return result
    }

    // Do not allocate a whole bufferView when a mesh references only a small
    // subset of it. Deinterleave in bounded runs, retaining just the used lanes.
    func packed(at offset: Int, elements: Int, size: Int, stride: Int) throws -> Data {
        if stride == size { return try read(at: offset, count: elements * size) }
        let perRead = min(elements, (1 << 20) / stride)
        var scratch = Data(count: perRead * stride)
        var output = Data(count: elements * size)
        try output.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            try scratch.withUnsafeMutableBytes { (src: UnsafeMutableRawBufferPointer) in
                var start = 0
                while start < elements {
                    let n = min(perRead, elements - start)
                    let part = UnsafeMutableRawBufferPointer(rebasing: src[..<((n - 1) * stride + size)])
                    try copy(at: offset + start * stride, into: part)
                    for i in 0..<n {
                        dst.baseAddress!.advanced(by: (start + i) * size)
                            .copyMemory(from: src.baseAddress!.advanced(by: i * stride), byteCount: size)
                    }
                    start += n
                }
            }
        }
        return output
    }
}

/// Each embedded image retains the original descriptor, not a copy of its bytes.
final class EmbeddedImage {
    private let source: GLBSource
    private let range: Range<Int>
    var count: Int { range.count }
    fileprivate init(source: GLBSource, range: Range<Int>) {
        self.source = source
        self.range = range
    }
    func verify() throws { try source.verify() }
    func read(at offset: Int64, to destination: UnsafeMutableRawPointer, count: Int) -> Int {
        guard offset >= 0, offset < range.count, count > 0 else { return 0 }
        let n = min(count, range.count - Int(offset))
        do {
            try source.copy(at: range.lowerBound + Int(offset), into: .init(start: destination, count: n))
            return n
        } catch { return 0 }
    }
}

/// GLB 2.0, embedded resources only. The preview is a snapshot of the default scene.
enum GLB {
    static func load(_ url: URL) throws -> Model { try decode(GLBSource(url)) }
    static func decode(_ data: Data) throws -> Model { try decode(GLBSource(data)) }

    private static func decode(_ source: GLBSource) throws -> Model {
        guard source.count <= Int(UInt32.max) else { throw LookError("GLB 2.0 的文件长度必须小于 4 GiB。") }
        guard source.count >= 20 else { throw LookError("GLB 文件头不完整。") }
        func word(_ data: Data, _ at: Int) -> Int {
            data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt32.self))) }
        }
        let header = try source.read(at: 0, count: 12)
        guard word(header, 0) == 0x46546C67, word(header, 4) == 2 else {
            throw LookError("无法识别文件，请选择 GLB 2.0 格式。")
        }
        guard word(header, 8) == source.count else { throw LookError("GLB 文件长度不匹配，可能尚未下载完整。") }
        var json: Range<Int>?
        var bin: Range<Int>?
        var cursor = 12
        var chunks = 0
        while cursor < source.count {
            chunks += 1
            guard chunks <= 4096 else { throw LookError("GLB 数据块数量过多。") }
            guard source.count - cursor >= 8 else { throw LookError("GLB 数据块头不完整。") }
            let chunk = try source.read(at: cursor, count: 8)
            let size = word(chunk, 0), type = word(chunk, 4)
            cursor += 8
            guard size % 4 == 0, size <= source.count - cursor else { throw LookError("GLB 数据块长度无效。") }
            let range = cursor..<(cursor + size)
            switch type {
            case 0x4E4F534A:
                guard cursor == 20 else { throw LookError("GLB 场景描述必须在文件头之后。") }
                guard size <= 64 * 1024 * 1024 else { throw LookError("GLB 场景描述超过 64 MiB，请精简场景元数据。") }
                json = range
            case 0x004E4942:
                guard bin == nil else { throw LookError("GLB 含重复二进制数据块。") }
                bin = range
            default: break
            }
            cursor += size
        }
        guard let json else { throw LookError("GLB 缺少场景描述。") }
        let doc = try document(source.read(at: json.lowerBound, count: json.count))
        guard doc.asset.version == "2.0" else { throw LookError("只支持 glTF 2.0。") }
        for ext in doc.extensionsRequired ?? [] {
            switch ext {
            case "KHR_materials_unlit", "KHR_mesh_quantization", "KHR_materials_emissive_strength", "EXT_texture_webp": break
            default: throw LookError("此模型要求尚未支持的扩展 \(ext.prefix(80))。请导出未压缩的标准 GLB。")
            }
        }
        guard let bin, doc.buffers.count == 1, let buffer = doc.buffers.first, buffer.uri == nil else {
            throw LookError("请将模型和贴图全部嵌入 GLB，无法读取外部资源。")
        }
        guard buffer.byteLength > 0, buffer.byteLength <= bin.count, bin.count - buffer.byteLength <= 3 else {
            throw LookError("GLB 的二进制数据长度无效。")
        }
        try source.verify()
        let model = try Reader(doc: doc, source: source, bin: bin.lowerBound..<(bin.lowerBound + buffer.byteLength)).model()
        try source.verify()
        return model
    }

    // Bound decoded collection growth as well as encoded size. Braces in names or
    // other string metadata must not count as structure.
    private static func document(_ data: Data) throws -> Document {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var objects = 0, separators = 0
            var quoted = false, escaped = false
            for i in raw.indices {
                if i & 0xFFFF == 0 { try Task.checkCancellation() }
                let b = raw[i]
                if escaped { escaped = false; continue }
                if quoted && b == 0x5C { escaped = true; continue }
                if b == 0x22 { quoted.toggle(); continue }
                if quoted { continue }
                if b == 0x7B { objects += 1 }
                if b == 0x2C { separators += 1 }
                guard objects <= 100_000, separators <= 2_000_000 else {
                    throw LookError("GLB 描述数据过于复杂。")
                }
            }
        }
        do { return try JSONDecoder().decode(Document.self, from: data) }
        catch { throw LookError("GLB 场景描述无效，无法解析。") }
    }
}

private struct Document: Decodable {
    struct Asset: Decodable { let version: String, generator: String? }
    struct Buffer: Decodable { let byteLength: Int, uri: String? }
    struct View: Decodable { let buffer: Int, byteLength: Int, byteOffset: Int?, byteStride: Int? }
    struct Accessor: Decodable {
        let bufferView: Int?, byteOffset: Int?, componentType: Int, count: Int, type: String, normalized: Bool?
        let sparse: Marker?
    }
    struct Node: Decodable {
        let children: [Int]?, mesh: Int?, skin: Int?
        let translation: [Float]?, rotation: [Float]?, scale: [Float]?, matrix: [Float]?, weights: [Float]?

        func transform() throws -> simd_float4x4 {
            if let matrix {
                guard matrix.count == 16 else { throw LookError("节点矩阵长度无效。") }
                return simd_float4x4(columns: (vec4(matrix, 0), vec4(matrix, 4), vec4(matrix, 8), vec4(matrix, 12)))
            }
            var result = matrix_identity_float4x4
            if let rotation {
                guard rotation.count == 4 else { throw LookError("节点旋转参数无效。") }
                let q = vec4(rotation, 0)
                guard simd_length_squared(q) > 0 else { throw LookError("节点旋转四元数无效。") }
                result = simd_float4x4(simd_quatf(vector: simd_normalize(q)))
            }
            if let scale {
                guard scale.count == 3 else { throw LookError("节点缩放参数无效。") }
                for i in 0..<3 { result[i] *= scale[i] }
            }
            if let translation {
                guard translation.count == 3 else { throw LookError("节点位移参数无效。") }
                result.columns.3 = SIMD4(translation[0], translation[1], translation[2], 1)
            }
            return result
        }
    }
    struct Scene: Decodable { let nodes: [Int]? }
    struct Skin: Decodable { let joints: [Int], inverseBindMatrices: Int? }
    struct Mesh: Decodable { let primitives: [Primitive], weights: [Float]? }
    struct Primitive: Decodable {
        let attributes: [String: Int], material: Int?, indices: Int?, mode: Int?
        let targets: [[String: Int]]?
    }
    struct Image: Decodable { let bufferView: Int?, uri: String?, mimeType: String? }
    struct Texture: Decodable {
        struct WebP: Decodable { let source: Int }
        struct Extensions: Decodable { let EXT_texture_webp: WebP? }
        let source: Int?, sampler: Int?, extensions: Extensions?
    }
    struct Sampler: Decodable { let wrapS: Int?, wrapT: Int? }
    struct Map: Decodable { let index: Int, texCoord: Int?, scale: Float?, strength: Float? }
    struct PBR: Decodable {
        let baseColorTexture: Map?, metallicRoughnessTexture: Map?
        let baseColorFactor: [Float]?, roughnessFactor: Float?, metallicFactor: Float?
    }
    struct Marker: Decodable {}
    struct Strength: Decodable { let emissiveStrength: Float? }
    struct MaterialExtensions: Decodable {
        let KHR_materials_unlit: Marker?
        let KHR_materials_emissive_strength: Strength?
    }
    struct Surface: Decodable {
        let name: String?, pbrMetallicRoughness: PBR?, normalTexture: Map?, occlusionTexture: Map?
        let emissiveTexture: Map?, emissiveFactor: [Float]?, alphaMode: String?, alphaCutoff: Float?
        let doubleSided: Bool?, extensions: MaterialExtensions?
    }

    let asset: Asset, extensionsRequired: [String]?
    let buffers: [Buffer], bufferViews: [View], accessors: [Accessor]
    let nodes: [Node], scenes: [Scene]?, scene: Int?, meshes: [Mesh], skins: [Skin]?
    let images: [Image]?, textures: [Texture]?, samplers: [Sampler]?, materials: [Surface]?
}

private extension Array {
    func checked(_ index: Int) throws -> Element {
        guard indices.contains(index) else { throw LookError("模型中的资源索引超出范围。") }
        return self[index]
    }
}

private func vec4(_ values: [Float], _ i: Int) -> SIMD4<Float> {
    SIMD4(values[i], values[i + 1], values[i + 2], values[i + 3])
}

private func xyz(_ v: SIMD4<Float>) -> SIMD3<Float> { SIMD3(v.x, v.y, v.z) }

private func unit(_ v: SIMD3<Float>) -> SIMD3<Float> {
    let length = simd_length_squared(v)
    return length.isFinite && length > 0 ? v / sqrt(length) : .zero
}

/// Range, stride, shape and scalar type are validated once, before any vertex is read.
private struct Stream {
    let data: Data
    let count: Int, lanes: Int, stride: Int, scalar: Int, width: Int, normalized: Bool

    init(_ reader: Reader, _ index: Int, lanes allowed: [Int], count expected: Int? = nil, prefix: Int? = nil) throws {
        let a = try reader.doc.accessors.checked(index)
        guard let view = a.bufferView, a.sparse == nil else { throw LookError("暂不支持稀疏或无数据的访问器。") }
        switch a.type {
        case "SCALAR": lanes = 1
        case "VEC2": lanes = 2
        case "VEC3": lanes = 3
        case "VEC4": lanes = 4
        case "MAT4": lanes = 16
        default: throw LookError("不支持此顶点属性格式。")
        }
        count = prefix ?? a.count
        let maximum = lanes == 1 ? 6_000_000 : (lanes == 16 ? 100_000 : 1_500_000)
        guard allowed.contains(lanes), a.count > 0, a.count <= 6_000_000, count > 0, count <= maximum,
              count <= a.count, expected == nil || expected == count else {
            throw LookError("顶点属性维数或数量无效。")
        }
        scalar = a.componentType
        switch scalar {
        case 5120, 5121: width = 1
        case 5122, 5123: width = 2
        case 5125, 5126: width = 4
        default: throw LookError("不支持此顶点数据类型。")
        }
        normalized = a.normalized ?? false
        let raw = try reader.view(view)
        let size = width * lanes
        let step = reader.doc.bufferViews[view].byteStride ?? size
        stride = size
        let start = a.byteOffset ?? 0
        guard step >= size, step <= 252, start >= 0, start <= raw.count,
              (a.count - 1) * step + size <= raw.count - start else {
            throw LookError("顶点数据超出缓冲区范围。")
        }
        data = try reader.source.packed(at: raw.lowerBound + start, elements: count, size: size, stride: step)
    }

    func unsigned(_ i: Int, _ lane: Int = 0) -> Int {
        let offset = i * stride + lane * width
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            switch width {
            case 1: return Int(bytes[offset])
            case 2: return Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            default: return Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
        }
    }

    func value(_ i: Int, _ lane: Int) -> Float {
        let offset = i * stride + lane * width
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            switch scalar {
            case 5126: return bytes.loadUnaligned(fromByteOffset: offset, as: Float.self)
            case 5120:
                let n = Float(Int8(bitPattern: bytes[offset]))
                return normalized ? max(-1, n / 127) : n
            case 5121: return Float(bytes[offset]) / (normalized ? 255 : 1)
            case 5122:
                let n = Float(bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self))
                return normalized ? max(-1, n / 32767) : n
            case 5123: return Float(bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self)) / (normalized ? 65535 : 1)
            default: return Float(bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
        }
    }

    func v2(_ i: Int) -> SIMD2<Float> { SIMD2(value(i, 0), value(i, 1)) }
    func v3(_ i: Int) -> SIMD3<Float> { SIMD3(value(i, 0), value(i, 1), value(i, 2)) }
    func v4(_ i: Int, _ c: Int = 0) -> SIMD4<Float> {
        SIMD4(value(i, c), value(i, c+1), value(i, c+2), lanes == 3 ? 1 : value(i, c+3))
    }
}

private struct Reader {
    let doc: Document
    let source: GLBSource
    let bin: Range<Int>

    func view(_ index: Int) throws -> Range<Int> {
        let v = try doc.bufferViews.checked(index)
        let start = v.byteOffset ?? 0
        guard v.buffer == 0, start >= 0, start <= bin.count, v.byteLength > 0,
              v.byteLength <= bin.count - start else { throw LookError("缓冲区范围无效。") }
        let offset = bin.lowerBound + start
        return offset..<(offset + v.byteLength)
    }

    func images() throws -> [EmbeddedImage] {
        let images = doc.images ?? []
        guard images.count <= 256 else { throw LookError("贴图数量超过预览上限。") }
        return try images.map { image in
            guard let index = image.bufferView, image.uri == nil else {
                throw LookError("请将所有贴图嵌入 GLB，无法读取外部图片。")
            }
            guard ["image/png", "image/jpeg", "image/webp"].contains(image.mimeType ?? "") else {
                throw LookError("暂不支持此贴图格式，请使用 PNG 或 JPEG。")
            }
            return EmbeddedImage(source: source, range: try view(index))
        }
    }

    func mapRef(_ map: Document.Map?) throws -> MapRef? {
        guard let map else { return nil }
        let texture = try (doc.textures ?? []).checked(map.index)
        guard let image = texture.extensions?.EXT_texture_webp?.source ?? texture.source,
              (doc.images ?? []).indices.contains(image) else {
            throw LookError("材质引用了无效或不支持的图片。")
        }
        let uv = map.texCoord ?? 0
        guard uv == 0 || uv == 1 else { throw LookError("仅支持前两组纹理坐标。") }
        let sampler = try texture.sampler.map { try (doc.samplers ?? []).checked($0) }
        return MapRef(image: image, uvSet: uv, wrapS: sampler?.wrapS ?? 10497, wrapT: sampler?.wrapT ?? 10497)
    }

    func surface(_ item: Document.Surface) throws -> Material {
        let pbr = item.pbrMetallicRoughness
        var material = Material()
        material.name = item.name ?? ""
        if let color = pbr?.baseColorFactor {
            guard color.count == 4 else { throw LookError("材质颜色分量数量无效。") }
            material.color = vec4(color, 0)
        }
        if let e = item.emissiveFactor {
            guard e.count == 3 else { throw LookError("材质自发光分量数量无效。") }
            let strength = item.extensions?.KHR_materials_emissive_strength?.emissiveStrength ?? 1
            material.emission = SIMD3(e[0], e[1], e[2]) * strength
        }
        material.colorMap = try mapRef(pbr?.baseColorTexture)
        material.metalRoughMap = try mapRef(pbr?.metallicRoughnessTexture)
        material.metallic = pbr?.metallicFactor ?? 1
        material.roughness = pbr?.roughnessFactor ?? 1
        material.emissionMap = try mapRef(item.emissiveTexture)
        material.normalMap = try mapRef(item.normalTexture)
        material.normalScale = item.normalTexture?.scale ?? 1
        material.occlusionMap = try mapRef(item.occlusionTexture)
        material.occlusionStrength = item.occlusionTexture?.strength ?? 1
        material.alphaMode = item.alphaMode ?? "OPAQUE"
        material.cutoff = item.alphaCutoff ?? 0.5
        material.doubleSided = item.doubleSided ?? false
        material.unlit = item.extensions?.KHR_materials_unlit != nil
        return material
    }

    func model() throws -> Model {
        guard doc.nodes.count <= 50_000,
              doc.nodes.reduce(0, { $0 + ($1.children?.count ?? 0) }) <= doc.nodes.count else {
            throw LookError("模型节点过多或节点关系无效。")
        }
        let roots: [Int]
        if let scenes = doc.scenes {
            roots = try scenes.checked(doc.scene ?? 0).nodes ?? []
            guard roots.count <= doc.nodes.count else { throw LookError("场景根节点数量无效。") }
        } else {
            let children = Set(doc.nodes.flatMap { $0.children ?? [] })
            roots = doc.nodes.indices.filter { !children.contains($0) }
        }

        // Resolve the full hierarchy before reading meshes; joints can live under other roots.
        var world = [simd_float4x4?](repeating: nil, count: doc.nodes.count)
        var stack = roots.reversed().map { ($0, matrix_identity_float4x4) }
        var visible = [Int]()
        while let (index, parent) = stack.popLast() {
            let node = try doc.nodes.checked(index)
            guard world[index] == nil else { throw LookError("GLB 节点存在循环或重复引用。") }
            let transform = try parent * node.transform()
            world[index] = transform
            if node.mesh != nil { visible.append(index) }
            if let children = node.children {
                for child in children.reversed() { stack.append((child, transform)) }
            }
        }

        let surfaces = try (doc.materials ?? []).map(surface)
        var result = Model(parts: [], images: try images(), generator: doc.asset.generator ?? "")
        var budget = Budget()
        var palettes = [Int: [simd_float4x4]]()
        let skipColor = result.isSnowbreak // This exporter stores shader control data in COLOR_0.
        for index in visible {
            try Task.checkCancellation()
            let node = doc.nodes[index]
            guard let meshIndex = node.mesh, let transform = world[index] else { continue }
            let mesh = try doc.meshes.checked(meshIndex)
            var palette: [simd_float4x4]?
            if let skinIndex = node.skin {
                if palettes[skinIndex] == nil {
                    let skin = try (doc.skins ?? []).checked(skinIndex)
                    budget.joints -= skin.joints.count
                    guard budget.joints >= 0, !skin.joints.isEmpty else { throw LookError("骨骼数量无效。") }
                    let bind = try skin.inverseBindMatrices.map { try Stream(self, $0, lanes: [16], prefix: skin.joints.count) }
                    if let bind, bind.scalar != 5126 || bind.count < skin.joints.count {
                        throw LookError("逆绑定矩阵格式错误。")
                    }
                    palettes[skinIndex] = try skin.joints.enumerated().map { i, joint in
                        guard let jointWorld = try world.checked(joint) else { throw LookError("骨骼不在当前场景中。") }
                        guard let bind else { return jointWorld }
                        let inverse = simd_float4x4(columns: (bind.v4(i), bind.v4(i, 4), bind.v4(i, 8), bind.v4(i, 12)))
                        return jointWorld * inverse
                    }
                }
                palette = palettes[skinIndex]
            }

            for primitive in mesh.primitives {
                budget.parts -= 1
                guard budget.parts >= 0 else { throw LookError("模型图元数量超过预览上限。") }
                guard (4...6).contains(primitive.mode ?? 4) else { continue }
                let material = try primitive.material.map(surfaces.checked) ?? Material()
                let part = try geometry(primitive, material: material, transform: transform,
                                        palette: palette, skipColor: skipColor,
                                        weights: node.weights ?? mesh.weights ?? [], budget: &budget)
                result.parts.append(part)
            }
        }
        guard !result.parts.isEmpty else { throw LookError("默认场景中没有可预览的三角网格。") }
        return result
    }

    private struct Budget {
        var parts = 4096, vertices = 1_500_000, indices = 6_000_000
        var joints = 100_000, morphs = 4_000_000
    }

    private func triangles(_ primitive: Document.Primitive, count: Int, mirrored: Bool, budget: inout Budget) throws -> [UInt32] {
        let stream = try primitive.indices.map { try Stream(self, $0, lanes: [1]) }
        if let stream, ![5121, 5123, 5125].contains(stream.scalar) || stream.normalized {
            throw LookError("三角索引格式无效。")
        }
        let mode = primitive.mode ?? 4
        let n = stream?.count ?? count
        guard n >= 3, mode != 4 || n % 3 == 0 else { throw LookError("三角索引数量无效。") }
        let total = mode == 4 ? n : (n - 2) * 3
        budget.indices -= total
        guard budget.indices >= 0 else { throw LookError("三角形超过 200 万个，无法快速预览。") }
        var indices = [UInt32]()
        indices.reserveCapacity(total)
        func read(_ i: Int) throws -> UInt32 {
            let value = stream?.unsigned(i) ?? i
            guard value < count else { throw LookError("三角索引超出顶点范围。") }
            return UInt32(value)
        }
        for face in 0..<(total / 3) {
            if face & 0x3FFF == 0 { try Task.checkCancellation() }
            let start = mode == 4 ? face * 3 : face
            let flip = mirrored != (mode == 5 && face % 2 == 1)
            indices.append(try read(mode == 6 ? 0 : start))
            indices.append(try read(start + (flip ? 2 : 1)))
            indices.append(try read(start + (flip ? 1 : 2)))
        }
        return indices
    }

    private func geometry(_ p: Document.Primitive, material: Material, transform: simd_float4x4,
                          palette: [simd_float4x4]?, skipColor: Bool, weights: [Float], budget: inout Budget) throws -> Part {
        guard let posID = p.attributes["POSITION"] else { throw LookError("网格缺少顶点坐标。") }
        let positions = try Stream(self, posID, lanes: [3])
        let count = positions.count
        budget.vertices -= count
        guard budget.vertices >= 0 else { throw LookError("顶点超过 150 万个，无法快速预览。") }
        func attribute(_ name: String, _ lanes: [Int]) throws -> Stream? {
            try p.attributes[name].map { try Stream(self, $0, lanes: lanes, count: count) }
        }
        let normals = try attribute("NORMAL", [3])
        let tangents = try attribute("TANGENT", [4])
        let uv = try attribute("TEXCOORD_0", [2]), uv1 = try attribute("TEXCOORD_1", [2])
        let colors = skipColor ? nil : try attribute("COLOR_0", [3, 4])
        var influences = [(Stream, Stream)]()
        if palette != nil {
            for set in 0..<4 {
                let joints = try attribute("JOINTS_\(set)", [4])
                let weights = try attribute("WEIGHTS_\(set)", [4])
                if set > 0 && joints == nil && weights == nil { break }
                guard let joints, let weights, [5121, 5123].contains(joints.scalar), !joints.normalized else {
                    throw LookError("骨骼与权重格式无效。")
                }
                influences.append((joints, weights))
            }
        }

        // Apply nonzero default morph weights before skinning.
        var morphs = [(Float, Stream?, Stream?, Stream?)]()
        if let targets = p.targets, !weights.isEmpty {
            guard weights.count == targets.count, targets.count <= 256 else { throw LookError("形态目标权重数量无效。") }
            for (weight, target) in zip(weights, targets) where weight != 0 {
                budget.morphs -= count
                guard budget.morphs >= 0 else { throw LookError("形态目标数据超过预览上限。") }
                func delta(_ name: String) throws -> Stream? {
                    try target[name].map { try Stream(self, $0, lanes: [3], count: count) }
                }
                morphs.append(try (weight, delta("POSITION"), delta("NORMAL"), delta("TANGENT")))
            }
        }

        let mirrored = palette == nil && simd_determinant(transform) < 0
        let indices = try triangles(p, count: count, mirrored: mirrored, budget: &budget)
        var vertices = [Vertex]()
        vertices.reserveCapacity(count)
        for i in 0..<count {
            if i & 0xFFF == 0 { try Task.checkCancellation() }
            var point = positions.v3(i)
            var normal = normals?.v3(i) ?? .zero
            var tangent = tangents?.v4(i) ?? .zero
            for (weight, dp, dn, dt) in morphs {
                if let dp { point += weight * dp.v3(i) }
                if let dn { normal += weight * dn.v3(i) }
                if let dt { tangent += SIMD4(weight * dt.v3(i), 0) }
            }
            var world = transform
            if let palette {
                // Skin matrices already operate in world space. Multiplying the mesh node
                // a second time would displace separately rigged heads and accessories.
                var sum: Float = 0
                var mixed = simd_float4x4(diagonal: .zero)
                for (joints, weights) in influences {
                    for lane in 0..<4 {
                        let weight = weights.value(i, lane)
                        guard weight >= 0 && weight.isFinite else { throw LookError("骨骼权重无效。") }
                        if weight == 0 { continue }
                        let index = joints.unsigned(i, lane)
                        guard palette.indices.contains(index) else { throw LookError("骨骼索引越界。") }
                        mixed += palette[index] * weight
                        sum += weight
                    }
                }
                if sum > 0 { world = mixed * (1 / sum) }
            }
            point = xyz(world * SIMD4(point, 1))
            guard simd_length_squared(point).isFinite else { throw LookError("顶点坐标或骨骼变换无效。") }
            if normals != nil || tangents != nil {
                let linear = simd_float3x3(columns: (xyz(world[0]), xyz(world[1]), xyz(world[2])))
                let det = simd_determinant(linear)
                if normals != nil {
                    let rotation = det != 0 ? linear.inverse.transpose : linear
                    normal = unit(rotation * normal)
                }
                if tangents != nil {
                    let direction = unit(linear * xyz(tangent))
                    tangent = SIMD4(direction, tangent.w * (det < 0 ? -1 : 1))
                }
            }
            let color = colors?.v4(i) ?? .one
            let tex = uv?.v2(i) ?? .zero
            let tex1 = uv1?.v2(i) ?? .zero
            guard simd_length_squared(tex).isFinite, simd_length_squared(tex1).isFinite,
                  simd_length_squared(color).isFinite, tangent.w.isFinite else {
                throw LookError("顶点属性包含无效数值。")
            }
            vertices.append(Vertex(position: point, normal: normal, tangent: tangent, color: color, uv: tex, uv1: tex1))
        }
        if normals == nil {
            for i in stride(from: 0, to: indices.count, by: 3) {
                if i & 0x3FFF == 0 { try Task.checkCancellation() }
                let a = Int(indices[i]), b = Int(indices[i + 1]), c = Int(indices[i + 2])
                let edge1 = vertices[b].position - vertices[a].position
                let edge2 = vertices[c].position - vertices[a].position
                let n = simd_cross(edge1, edge2)
                vertices[a].normal += n
                vertices[b].normal += n
                vertices[c].normal += n
            }
            for i in vertices.indices { vertices[i].normal = unit(vertices[i].normal) }
        }
        if tangents == nil, let map = material.normalMap {
            try generateTangents(&vertices, indices: indices, uvSet: map.uvSet)
        }
        return Part(vertices: vertices, indices: indices, material: material)
    }

    // Approximate a tangent frame for assets that supply a normal map but no TANGENT.
    // Degenerate UV triangles contribute nothing and fall back to geometric normals.
    private func generateTangents(_ vertices: inout [Vertex], indices: [UInt32], uvSet: Int) throws {
        var bitangents = [SIMD3<Float>](repeating: .zero, count: vertices.count)
        func coord(_ v: Vertex) -> SIMD2<Float> { uvSet == 1 ? v.uv1 : v.uv }
        for i in stride(from: 0, to: indices.count, by: 3) {
            if i & 0x3FFF == 0 { try Task.checkCancellation() }
            let a = vertices[Int(indices[i])], b = vertices[Int(indices[i+1])], c = vertices[Int(indices[i+2])]
            let ab = b.position - a.position, ac = c.position - a.position
            let du = coord(b) - coord(a), dv = coord(c) - coord(a)
            let det = du.x * dv.y - du.y * dv.x
            guard abs(det) > 1e-12 else { continue }
            let t = (ab * dv.y - ac * du.y) / det
            let bt = (ac * du.x - ab * dv.x) / det
            for lane in 0..<3 {
                let j = Int(indices[i + lane])
                vertices[j].tangent += SIMD4(t, 0)
                bitangents[j] += bt
            }
        }
        for i in vertices.indices {
            let n = vertices[i].normal, t = xyz(vertices[i].tangent)
            let tangent = unit(t - n * simd_dot(n, t))
            let sign: Float = simd_dot(simd_cross(n, tangent), bitangents[i]) < 0 ? -1 : 1
            vertices[i].tangent = SIMD4(tangent, sign)
        }
    }
}
