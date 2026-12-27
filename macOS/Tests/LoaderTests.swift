import Foundation
import simd

@main
enum LoaderTests {
    typealias JSON = [String: Any]

    // Interleaved float positions and unorm8 colors, in the second scene only.
    static func triangle(indexed: Bool = false, edit: (inout JSON) -> Void = { _ in }) throws -> Data {
        var bin = Data()
        for (x, y) in [(0, 0), (1, 0), (0, 1)] {
            for f in [Float(x), Float(y), 0] { bin.appendWord(f.bitPattern) }
            bin.append(contentsOf: [255, 0, 64, 128])
        }
        var views: [JSON] = [["buffer": 0, "byteLength": 48, "byteStride": 16]]
        var accessors: [JSON] = [
            ["bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3",
             "min": [0, 0, 0], "max": [1, 1, 0]],
            ["bufferView": 0, "componentType": 5121, "count": 3, "type": "VEC4",
             "byteOffset": 12, "normalized": true]
        ]
        var primitive: JSON = ["attributes": ["POSITION": 0, "COLOR_0": 1]]
        if indexed {
            // Index 3 is outside a three-vertex buffer.
            bin.append(contentsOf: [0, 1, 3, 0])
            views.append(["buffer": 0, "byteOffset": 48, "byteLength": 3])
            accessors.append(["bufferView": 1, "componentType": 5121, "count": 3, "type": "SCALAR"])
            primitive["indices"] = 2
        }
        let h = sqrt(0.5)
        let nodes: [JSON] = [
            ["mesh": 0],
            ["translation": [3, 4, 5], "children": [2]],
            ["mesh": 0, "rotation": [0, h, 0, h], "scale": [2, 3, 1]]
        ]
        var doc: JSON = [
            "asset": ["version": "2.0"], "scene": 1, "scenes": [["nodes": [0]], ["nodes": [1]]],
            "nodes": nodes, "meshes": [["primitives": [primitive]]],
            "buffers": [["byteLength": bin.count]], "bufferViews": views, "accessors": accessors
        ]
        edit(&doc)
        return try container(doc, bin)
    }

    static func container(_ doc: JSON, _ bin: Data) throws -> Data {
        var json = try JSONSerialization.data(withJSONObject: doc, options: .sortedKeys)
        while !json.count.isMultiple(of: 4) { json.append(0x20) }
        var data = Data()
        for word: UInt32 in [0x46546C67, 2, UInt32(28 + json.count + bin.count),
                             UInt32(json.count), 0x4E4F534A] { data.appendWord(word) }
        data.append(json)
        data.appendWord(UInt32(bin.count))
        data.appendWord(0x004E4942)
        data.append(bin)
        return data
    }

    // A mesh translated independently from its skeleton. Using only joint transforms,
    // skipping the inverse bind, or applying the mesh transform twice all fail this case.
    static func checkSkin() throws {
        var bin = Data()
        var views = [JSON](), accessors = [JSON]()
        func floats(_ values: [Float], _ type: String, _ count: Int = 3) {
            let start = bin.count
            for f in values { bin.appendWord(f.bitPattern) }
            accessors.append(["bufferView": views.count, "count": count, "type": type, "componentType": 5126])
            views.append(["buffer": 0, "byteOffset": start, "byteLength": bin.count - start])
        }
        floats([0,0,0, 1,0,0, 0,1,0], "VEC3")
        floats([0,0, 1,0, 0,1], "VEC2")
        floats(Array(repeating: [Float(0.25),0.75,0,0], count: 3).flatMap { $0 }, "VEC4")
        floats([1,0,0,0, 0,1,0,0, 0,0,1,0, 0,-1,0,1,
                1,0,0,0, 0,1,0,0, 0,0,1,0, 0,-3,0,1], "MAT4", 2)
        accessors.append(["bufferView": views.count, "count": 3, "type": "VEC4", "componentType": 5121])
        views.append(["buffer": 0, "byteOffset": bin.count, "byteLength": 12])
        for _ in 0..<3 { bin.append(contentsOf: [0,1,0,0]) }
        // The parser exposes compressed data unchanged. Image decoding belongs to the renderer.
        views.append(["buffer": 0, "byteOffset": bin.count, "byteLength": 4])
        bin.appendWord(0x474E5089)
        let primitive: JSON = ["material": 0, "attributes": ["POSITION": 0, "TEXCOORD_0": 1, "WEIGHTS_0": 2, "JOINTS_0": 4]]
        let nodes: [JSON] = [["mesh": 0, "skin": 0, "translation": [0,100,0]],
                             ["translation": [0,2,0], "children": [2]], ["translation": [0,4,0]]]
        let doc: JSON = [
            "asset": ["version": "2.0"], "scenes": [["nodes": [0,1]]], "nodes": nodes,
            "meshes": [["primitives": [primitive]]], "skins": [["joints": [1,2], "inverseBindMatrices": 3] as JSON],
            "materials": [["normalTexture": ["index": 0]]], "textures": [["source": 0]],
            "images": [["bufferView": 5, "mimeType": "image/png"] as JSON],
            "buffers": [["byteLength": bin.count]], "bufferViews": views, "accessors": accessors
        ]
        let model = try GLB.decode(container(doc, bin))
        let v = model.parts[0].vertices[0]
        precondition(simd_distance(v.position, [0, 2.5, 0]) < 0.0001, "混合蒙皮或逆绑定矩阵错误")
        precondition(simd_distance(v.tangent, [1, 0, 0, 1]) < 0.0001, "缺失切线生成错误")
    }

    static func checkFixtures() throws {
        try checkSkin()
        let valid = try triangle()
        let model = try GLB.decode(valid)
        precondition(model.parts.count == 1 && model.triangleCount == 1, "默认场景错误")
        let part = model.parts[0]
        precondition(part.indices == [0, 1, 2] && part.vertices.count == 3)
        let points: [SIMD3<Float>] = [[3, 4, 5], [3, 4, 3], [3, 7, 5]]
        for (v, p) in zip(part.vertices, points) {
            precondition(simd_distance(v.position, p) < 0.0001, "节点变换错误")
            precondition(simd_distance(v.normal, [1, 0, 0]) < 0.0001, "缺失法线生成错误")
            let rgba = SIMD4<Float>(255, 0, 64, 128) / 255
            precondition(simd_distance(v.color, rgba) < 0.0001, "普通 GLB 顶点颜色错误")
        }

        func reject(_ name: String, _ data: Data) {
            do {
                _ = try GLB.decode(data)
                preconditionFailure("错误接受了无效输入「\(name)」")
            } catch { precondition(!error.localizedDescription.isEmpty) }
        }
        reject("截断文件头", valid.prefix(10))
        reject("截断二进制块", valid.dropLast(4))
        reject("索引越界", try triangle(indexed: true))
        for (field, value) in [("byteOffset", -1), ("byteOffset", Int.max), ("count", Int.max)] {
            reject("\(field) = \(value)", try triangle { doc in
                var items = doc["accessors"] as! [JSON]
                items[0][field] = value
                doc["accessors"] = items
            })
        }
        reject("节点循环", try triangle { doc in
            var nodes = doc["nodes"] as! [JSON]
            nodes[2]["children"] = [1]
            doc["nodes"] = nodes
        })
        reject("外部缓冲区", try triangle { doc in
            doc["buffers"] = [["uri": "../other.bin", "byteLength": 48] as JSON]
        })
        reject("Draco 压缩", try triangle { doc in
            doc["extensionsRequired"] = ["KHR_draco_mesh_compression"]
            doc["extensionsUsed"] = ["KHR_draco_mesh_compression"]
        })
        print("合成场景与异常文件检查通过")
    }

    static func checkSample(_ url: URL) throws {
        let model = try GLB.load(url)
        precondition(model.triangleCount > 0)
        for part in model.parts {
            precondition(part.indices.count.isMultiple(of: 3))
            precondition(part.indices.allSatisfy { Int($0) < part.vertices.count })
            precondition(part.vertices.allSatisfy { simd_length_squared($0.position).isFinite })
        }
        print("\(url.lastPathComponent)  \(model.parts.count) 个图元，\(model.triangleCount) 个三角形，\(model.images.count) 张贴图")

        // Match the original samples by their material names, even after renaming the files.
        let cases: [String: (parts: Int, triangles: Int, images: Int, eyeY: Float)] = [
            "girl001": (11, 43356, 9, 1.44), "girl007": (11, 36225, 8, 1.50),
            "girl018": (14, 58034, 13, 1.56)
        ]
        let name = model.parts.first?.material.name.split(separator: "_").first.map(String.init)
        guard let sample = cases[name ?? ""] ?? cases[url.deletingPathExtension().lastPathComponent] else { return }
        precondition(model.isSnowbreak, "未识别源模型的导出器")
        precondition(model.parts.count == sample.parts && model.triangleCount == sample.triangles)
        precondition(model.images.count == sample.images)
        let materials = model.parts.map(\.material)
        precondition(Set(materials.map(\.alphaMode)) == ["OPAQUE", "MASK", "BLEND"])
        precondition(materials.contains { $0.normalMap != nil })
        for part in model.parts {
            let m = part.material
            precondition(m.doubleSided && m.colorMap.map { model.images.indices.contains($0.image) } == true)
            precondition(part.vertices.allSatisfy { $0.color == .one }, "导出器的非颜色数据被当作顶点颜色")
            if m.name.contains("_face") {
                precondition(part.vertices.allSatisfy { $0.position.y > 1.3 }, "面部蒙皮位置错误")
            }
        }
        guard let eye = model.parts.first(where: { $0.material.name.hasSuffix("_eye01_inst") }) else {
            preconditionFailure("未找到眼睛材质")
        }
        let y = eye.vertices.reduce(Float.zero) { $0 + $1.position.y } / Float(eye.vertices.count)
        precondition(abs(y - sample.eyeY) < 0.035, "眼睛蒙皮位置错误")
    }

    static func main() throws {
        try checkFixtures()
        for path in CommandLine.arguments.dropFirst() { try checkSample(URL(fileURLWithPath: path)) }
    }
}

private extension Data {
    mutating func appendWord(_ word: UInt32) {
        Swift.withUnsafeBytes(of: word.littleEndian) { append(contentsOf: $0) }
    }
}
