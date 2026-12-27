import Foundation
import simd

@main
enum LoaderTests {
    typealias JSON = [String: Any]

    // Interleaved float positions and unorm8 colors, in the second scene only.
    static func triangleParts(indexed: Bool = false) -> (JSON, Data) {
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
        let doc: JSON = [
            "asset": ["version": "2.0"], "scene": 1, "scenes": [["nodes": [0]], ["nodes": [1]]],
            "nodes": nodes, "meshes": [["primitives": [primitive]]],
            "buffers": [["byteLength": bin.count]], "bufferViews": views, "accessors": accessors
        ]
        return (doc, bin)
    }

    static func triangle(indexed: Bool = false, edit: (inout JSON) -> Void = { _ in }) throws -> Data {
        var (doc, bin) = triangleParts(indexed: indexed)
        edit(&doc)
        return try container(doc, bin)
    }

    static func containerHeader(_ doc: JSON, binLength: Int) throws -> Data {
        let json = try JSONSerialization.data(withJSONObject: doc, options: .sortedKeys)
        return containerHeader(json, binLength: binLength)
    }

    static func containerHeader(_ raw: Data, binLength: Int) -> Data {
        var json = raw
        while !json.count.isMultiple(of: 4) { json.append(0x20) }
        var data = Data()
        for word: UInt32 in [0x46546C67, 2, UInt32(28 + json.count + binLength),
                             UInt32(json.count), 0x4E4F534A] { data.appendWord(word) }
        data.append(json)
        data.appendWord(UInt32(binLength))
        data.appendWord(0x004E4942)
        return data
    }

    static func container(_ doc: JSON, _ bin: Data) throws -> Data {
        var data = try containerHeader(doc, binLength: bin.count)
        data.append(bin)
        return data
    }

    static func checkAnimationTables() throws {
        // Put the tables before the mesh, and cross-reference their first and
        // last entries. All the filler is valid JSON; only two accessors draw.
        let (_, bin) = triangleParts()
        func fixture(_ n: Int, positionDelta: Int = 0, viewDelta: Int = 0, extra: String = "") -> Data {
            let interleaved = #"{"buffer":0,"byteLength":48,"byteStride":16}"#
            let frame = #"{"buffer":0,"byteLength":12},"#
            let sample = #"{"bufferView":1,"componentType":5126,"count":1,"type":"VEC3"},"#
            let clip = #"{"channels":[{"sampler":0,"target":{"node":0,"path":"translation"}}],"samplers":[{"input":1,"output":2}]}"#
            let text = #"""
            {"buff\u0065rViews":[\#(interleaved),\#(String(repeating: frame, count: n))\#(interleaved)],
             "anim\u0061tions":[\#(String(repeating: clip + ",", count: n))\#(clip)],
             "extras":{"name":"escaped \"},] \\ {","extra":[\#(String(repeating: "{},", count: n)){}]},
             "\u0061ccessors":[
               {"bufferView":\#(n + 1 + viewDelta),"componentType":5121,"count":3,"type":"VEC4","byteOffset":12,"normalized":true},
               {"bufferView":1,"componentType":5126,"count":1,"type":"SCALAR","min":[0],"max":[0]},
               \#(String(repeating: sample, count: n))
               {"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]}],
             "meshes":[{"primitives":[{"attributes":{"POSI\u0054ION":\#(n + 2 + positionDelta),"COLOR_0":0}}]}],
             "buffers":[{"byteLength":48}],"nodes":[{"mesh":0}],"scenes":[{"nodes":[0]}],
             \#(extra)"asset":{"version":"2.0"}}
            """#
            var data = containerHeader(Data(text.utf8), binLength: bin.count)
            data.append(bin)
            return data
        }

        let model = try GLB.decode(fixture(100_001))
        precondition(model.parts.count == 1 && model.triangleCount == 1)
        let vertices = model.parts[0].vertices
        precondition(vertices.map(\.position) == [[0,0,0], [1,0,0], [0,1,0]])
        precondition(simd_distance(vertices[2].color, SIMD4<Float>(255,0,64,128) / 255) < 0.0001)
        for invalid in [fixture(1, positionDelta: 1), fixture(1, viewDelta: 1),
                        fixture(1, extra: #""accessors":[],"#), fixture(1, extra: #""ignored":[},"#)] {
            do {
                _ = try GLB.decode(invalid)
                preconditionFailure("未能拒绝越界引用、重复键或损坏的 JSON")
            } catch { precondition(!error.localizedDescription.isEmpty) }
        }
        print("大型动画表、乱序静态资源与损坏 JSON 检查通过")
    }

    static func checkLargeFiles() throws {
        let mib = 1024 * 1024
        let manager = FileManager.default
        let dir = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: dir) }
        let sparse = try dir.resourceValues(forKeys: [.volumeSupportsSparseFilesKey]).volumeSupportsSparseFiles == true
        // Never materialize a multi-GiB test file on a volume without sparse support.
        let gap = sparse ? 2048 * mib : 0
        let url = dir.appendingPathComponent("large.glb")
        let (base, bin) = triangleParts()
        var doc = base
        doc["extras"] = ["notes": String(repeating: "x", count: 9 * mib)]
        doc["buffers"] = [["byteLength": gap + bin.count]]
        var views: [JSON] = [["buffer": 0, "byteOffset": gap, "byteLength": bin.count, "byteStride": 16]]
        if sparse {
            // No material uses this large image. Loading geometry must not copy or decode it.
            views.append(["buffer": 0, "byteLength": 160 * mib])
            doc["images"] = [["bufferView": 1, "mimeType": "image/png"] as JSON]
        }
        doc["bufferViews"] = views
        let header = try containerHeader(doc, binLength: gap + bin.count)
        try header.write(to: url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seek(toOffset: UInt64(header.count + gap))
        try file.write(contentsOf: bin)
        let model = try GLB.load(url)
        precondition(model.triangleCount == 1 && model.images.count == (sparse ? 1 : 0))
        precondition(simd_distance(model.parts[0].vertices[1].position, [3, 4, 3]) < 0.0001, "文件尾部几何读取错误")
        precondition(model.parts[0].vertices[2].color.x == 1)

        func reject(_ reason: String, containing expected: String = "") {
            do {
                _ = try GLB.load(url)
                preconditionFailure("错误接受了无效输入「\(reason)」")
            } catch {
                precondition(expected.isEmpty || error.localizedDescription.contains(expected), error.localizedDescription)
            }
        }
        try file.truncate(atOffset: UInt64(header.count + gap + bin.count - 4))
        reject("文件长度与文件头不符")
        if sparse {
            do {
                try model.images[0].verify()
                preconditionFailure("贴图加载前没有发现文件被截断")
            } catch { precondition(!error.localizedDescription.isEmpty) }
            // Over-limit chunks must fail before the decoder touches the sparse body.
            let jsonSize = UInt32(64 * mib + 4)
            var oversized = Data()
            for word: UInt32 in [0x46546C67, 2, 20 + jsonSize, jsonSize, 0x4E4F534A] {
                oversized.appendWord(word)
            }
            try file.truncate(atOffset: 0)
            try file.seek(toOffset: 0)
            try file.write(contentsOf: oversized)
            try file.truncate(atOffset: UInt64(20 + jsonSize))
            reject("场景描述超过 64 MiB", containing: "64")
            try file.truncate(atOffset: UInt64(UInt32.max) + 1)
            reject("文件长度超过 UInt32", containing: "4 GiB")
        }
        print(sparse ? "9 MiB 场景描述、2 GiB 尾部几何、未用贴图及长度边界检查通过" : "9 MiB 场景描述检查通过，当前磁盘不支持稀疏文件")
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
        // A single morph target is sampled concurrently with a joint translation.
        floats([2,0,0, 2,0,0, 2,0,0], "VEC3")
        floats([0,1], "SCALAR", 2)
        floats([0,2,0, 0,6,0], "VEC3", 2)
        floats([0,1], "SCALAR", 2)
        let primitive: JSON = ["material": 0, "targets": [["POSITION": 5]],
                               "attributes": ["POSITION": 0, "TEXCOORD_0": 1, "WEIGHTS_0": 2, "JOINTS_0": 4]]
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
        precondition(model.motion == nil)
        // The input Data has gone out of scope. Its lazily loaded image must still
        // be valid, with reads clipped to the image's own declared range.
        var bytes = [UInt8](repeating: 0, count: 8)
        let copied = bytes.withUnsafeMutableBytes { raw in
            model.images[0].read(at: 1, to: raw.baseAddress!, count: raw.count)
        }
        precondition(copied == 3 && bytes == [0x50,0x4E,0x47,0,0,0,0,0])
        let v = model.parts[0].vertices[0]
        precondition(simd_distance(v.position, [0, 2.5, 0]) < 0.0001, "混合蒙皮或逆绑定矩阵错误")
        precondition(simd_distance(v.tangent, [1, 0, 0, 1]) < 0.0001, "缺失切线生成错误")

        var animated = doc
        let clip: JSON = ["name": "动作一", "channels": [
            ["sampler": 0, "target": ["node": 1, "path": "translation"] as JSON] as JSON,
            ["sampler": 1, "target": ["node": 0, "path": "weights"] as JSON] as JSON],
            "samplers": [["input": 6, "output": 7], ["input": 6, "output": 8]]]
        var invalid = clip
        invalid["samplers"] = [["input": 6, "output": Int.max], ["input": 6, "output": 8]]
        animated["animations"] = [clip, invalid]
        let file = try container(animated, bin)
        let still = try GLB.decode(file)
        precondition(still.motion == nil)
        guard let motion = try GLB.decode(file, playback: true).motion else { preconditionFailure("动作目录缺失") }
        precondition(motion.names == ["动作一", "动作一"])
        let action = try motion.load(0)
        precondition(action.duration == 1)
        let halfway = try action.frame(at: 0.5)
        precondition(simd_distance(halfway[0][0].position, [1,4.5,0]) < 1e-5, "骨骼及形态目标混合错误")
        let start = try action.frame(at: 0)
        precondition(simd_distance(start[0][0].position, v.position) < 1e-5, "回到首帧应重用绑定姿态")
        for i in [-1,1,2] {
            do {
                _ = try motion.load(i)
                preconditionFailure("无效动作未被拒绝")
            } catch { precondition(!error.localizedDescription.isEmpty) }
        }
        print("按需读取动作、混合蒙皮、形态目标和异常动作检查通过")
    }

    static func checkMotionTracks() throws {
        let turn = try MotionTrack(node: 0, property: .rotation, times: [0,1],
                                   values: [0,0,0,1, 0,0,-0.70710677,-0.70710677], interpolation: "LINEAR", width: 4)
        let direction = simd_quatf(vector: turn.sample(at: 0.5)).act(SIMD3(1,0,0))
        precondition(simd_distance(direction, [0.70710677,0.70710677,0]) < 1e-5)
        let step = try MotionTrack(node: 0, property: .scale, times: [0,1],
                                   values: [1,1,1, 2,2,2], interpolation: "STEP", width: 3)
        precondition(step.sample(at: 0.99).x == 1 && step.sample(at: 1).x == 2)
        let curve = try MotionTrack(node: 0, property: .weights, times: [0,2],
                                    values: [0,0,1, 0,1,0], interpolation: "CUBICSPLINE", width: 1)
        precondition(curve.weights(at: 1) == [0.75])
        do {
            _ = try MotionTrack(node: 0, property: .weights, times: [1,1],
                                values: [0,1], interpolation: "LINEAR", width: 1)
            preconditionFailure("重复关键帧时间未被拒绝")
        } catch { precondition(!error.localizedDescription.isEmpty) }
    }

    static func checkTextureBudget() {
        typealias Input = TexturePlan.Input
        let mixed: [Int: Input] = [0: .init(width: 2048, height: 2048, variants: 2),
                                   1: .init(width: 64, height: 16, variants: 1)]
        let ordinary = TexturePlan(mixed, thumbnail: false)
        precondition(ordinary.reduced == 0 && ordinary.skipped == 0)
        var large = mixed
        for id in 2..<62 { large[id] = .init(width: 4096, height: 3072, variants: id % 2 + 1) }
        large[62] = .init(width: 8193, height: 8193, variants: 1)
        large[63] = .init(width: Int.max, height: Int.max, variants: 1)
        for thumbnail in [true,false] {
            let plan = TexturePlan(large, thumbnail: thumbnail)
            let pixels = plan.sides.reduce(0) { $0 + large[$1.key]!.pixels(at: $1.value) }
            precondition(plan.sides[1] == 64 && plan.reduced > 0 && plan.skipped == 2)
            precondition(pixels <= plan.limit && plan.sides.values.allSatisfy { $0 > 0 && $0 <= (thumbnail ? 512 : 4096) })
        }
        print("贴图自动降采样和超大源图跳过检查通过")
    }

    static func checkFixtures() throws {
        checkTextureBudget()
        try checkSkin()
        try checkMotionTracks()
        try checkLargeFiles()
        try checkAnimationTables()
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
        reject("缓冲区偏移溢出", try triangle { doc in
            doc["bufferViews"] = [["buffer": 0, "byteOffset": Int.max, "byteLength": 48, "byteStride": 16]]
        })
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
