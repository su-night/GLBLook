import Foundation
import ImageIO

@main struct RenderTests {
    static func checkLighting(_ scene: Scene, pose: Orbit, expectChange: Bool) throws {
        // Exclude the backdrop. Compare every pair to catch duplicate lighting presets.
        var frames = [Data]()
        for preset in Lighting.allCases {
            var view = pose
            view.lighting = preset
            let image = try scene.image(width: 192, height: 192, pose: view, clear: true)
            let pixels = image.dataProvider!.data! as Data
            let visible = stride(from: 0, to: pixels.count, by: 4).filter { pixels[$0+3] > 127 }
            for other in frames {
                if !expectChange {
                    precondition(pixels == other, "光照改变了无光照材质、原色或线框")
                    continue
                }
                var difference = 0
                for i in visible {
                    for j in i..<(i+3) { difference += abs(Int(pixels[j]) - Int(other[j])) }
                }
                precondition(!visible.isEmpty && difference >= 2 * 3 * visible.count, "光照预设缺乏可见差异")
            }
            frames.append(pixels)
        }
    }

    static func checkGPU() throws {
        precondition(Lighting.allCases == [.soft, .warm, .rim] && Orbit().lighting == .soft)
        // A single, front-facing triangle verifies winding, color space, depth and alpha.
        let vertices: [Vertex] = [SIMD3<Float>(-1,-1,0), SIMD3(1,-1,0), SIMD3(0,1,0)].map {
            Vertex(position: $0, normal: [0,0,1], color: [1,0,0,1])
        }
        var part = Part(vertices: vertices, indices: [0,1,2], material: Material())
        let scene = try Scene(Model(parts: [part], images: []))
        let img = try scene.image(width: 96, height: 96, pose: Orbit(mode: 1), clear: true)
        let bytes = img.dataProvider!.data! as Data
        let center = 48 * img.bytesPerRow + 48 * 4
        precondition(bytes[center+2] == 255 && bytes[center+1] == 0 && bytes[center+3] == 255)
        precondition(bytes[3] == 0)
        part.material = Material(color: [0.35,1,1,1], unlit: true)
        let unlit = try Scene(Model(parts: [part], images: []))
        try checkLighting(unlit, pose: Orbit(), expectChange: false)
        var pose = Orbit()
        pose.magnify(2,anchor: [0.4,0.6])
        precondition(pose.pan == [-0.4,-0.6])
        pose.magnify(0.5,anchor: [0.4,0.6])
        precondition(pose.pan == .zero && pose.zoom == 1)
        print("Metal 单面网格、顶点色、透明背景、缩放锚点检查通过")
    }
    static func main() throws {
        try checkGPU()
        let output = URL(fileURLWithPath: ".build/check", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for argument in CommandLine.arguments.dropFirst() {
            try autoreleasepool {
                let url = URL(fileURLWithPath: argument)
                let start = Date()
                var model = try GLB.load(url, playback: true)
                let parsed = Date()
                let scene = try Scene(model)
                let ready = Date()
                func save(_ name: String, _ image: CGImage) throws {
                    let path = output.appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-" + name + ".png")
                    guard let writer = CGImageDestinationCreateWithURL(path as CFURL, "public.png" as CFString, 1, nil) else { throw LookError("无法保存测试图片") }
                    CGImageDestinationAddImage(writer, image, nil)
                    guard CGImageDestinationFinalize(writer) else { throw LookError("测试图片写入失败") }
                }
                let first = try scene.image(width: 780, height: 960, pose: scene.home)
                print(url.lastPathComponent, model.triangleCount, "triangles, parse / upload / total ms:",
                      Int(parsed.timeIntervalSince(start)*1000), Int(ready.timeIntervalSince(parsed)*1000), Int(Date().timeIntervalSince(start)*1000))
                try save("front", first)
                precondition(scene.home.lighting == .soft)
                for preset in Lighting.allCases {
                    var front = scene.home
                    front.lighting = preset
                    let image = try preset == .soft ? first : scene.image(width: 780, height: 960, pose: front)
                    try save("light-\(preset)", image)
                }
                // Unlit or uniformly black user-provided assets may legitimately match.
                if model.isSnowbreak {
                    try checkLighting(scene, pose: scene.home, expectChange: true)
                }
                var detail = scene.home
                detail.magnify(4, anchor: SIMD2(0,0.93))
                detail.light = true
                try save("detail", scene.image(width: 640, height: 640, pose: detail))
                detail = scene.home
                detail.yaw += 0.7
                detail.pitch += 0.35
                for mode in 0...3 {
                    detail.mode = mode
                    try save("mode-\(mode)", scene.image(width: 384, height: 512, pose: detail))
                    if mode == 1 || mode == 3 {
                        try checkLighting(scene, pose: detail, expectChange: false)
                    }
                }
                if let motion = scene.motion, let index = motion.preferred {
                    let take = try Take(clip: motion.load(index), basis: scene.home.basis, device: scene.gpu.device)
                    for i in 0...1 {
                        try scene.display(take.render(at: Float(i) * take.clip.duration * 0.5))
                        try save("motion-\(i)", scene.image(width: 640, height: 680, pose: scene.home))
                    }
                    try scene.display(nil)
                    print("Selectable clips:",motion.names.count,"default:",index+1)
                }
                model.preparePoster()
                let thumb = try Scene(model, thumbnail: true)
                try save("thumb", thumb.image(width: 256, height: 256, pose: thumb.home, clear: true))
            }
        }
    }
}
