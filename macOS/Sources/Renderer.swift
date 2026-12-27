import Metal
import simd
import CoreGraphics
import os

let lookLog = Logger(subsystem: "local.sunight.GLBLook", category: "render")

final class GPU {
    static let shared = Result { try GPU() }
    static let color: MTLPixelFormat = .bgra8Unorm_srgb
    static let depth: MTLPixelFormat = .depth32Float
    let device: MTLDevice
    let queue: MTLCommandQueue
    let samples: Int
    let opaque, blend, background, shadow: MTLRenderPipelineState
    let read, write: MTLDepthStencilState

    private init() throws {
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue() else {
            throw LookError("无法启动 Metal 渲染器。")
        }
        device = dev
        queue = q
        let count = dev.supportsTextureSampleCount(4) ? 4 : 1
        samples = count
        let library = try dev.makeLibrary(source: Shader.source, options: nil)
        func pipeline(_ name: String, alpha: Bool) throws -> MTLRenderPipelineState {
            let desc = MTLRenderPipelineDescriptor()
            desc.rasterSampleCount = count
            desc.vertexFunction = library.makeFunction(name: name + "Vertex")
            desc.fragmentFunction = library.makeFunction(name: name + "Color")
            desc.depthAttachmentPixelFormat = GPU.depth
            let a = desc.colorAttachments[0]!
            a.pixelFormat = GPU.color
            if alpha {
                a.isBlendingEnabled = true
                a.sourceRGBBlendFactor = .sourceAlpha
                a.destinationRGBBlendFactor = .oneMinusSourceAlpha
                a.sourceAlphaBlendFactor = .one
                a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try dev.makeRenderPipelineState(descriptor: desc)
        }
        opaque = try pipeline("model", alpha: false)
        blend = try pipeline("model", alpha: true)
        background = try pipeline("screen", alpha: false)
        let shadowPass = MTLRenderPipelineDescriptor()
        shadowPass.vertexFunction = library.makeFunction(name: "shadowVertex")
        shadowPass.fragmentFunction = library.makeFunction(name: "shadowCutout")
        shadowPass.depthAttachmentPixelFormat = GPU.depth
        shadow = try dev.makeRenderPipelineState(descriptor: shadowPass)
        let d = MTLDepthStencilDescriptor()
        d.depthCompareFunction = .lessEqual
        d.isDepthWriteEnabled = false
        guard let r = dev.makeDepthStencilState(descriptor: d) else { throw LookError("无法初始化深度测试。") }
        read = r
        d.isDepthWriteEnabled = true
        guard let w = dev.makeDepthStencilState(descriptor: d) else { throw LookError("无法初始化深度写入。") }
        write = w
    }
}

enum Lighting: Int, CaseIterable {
    case soft, warm, rim

    var title: String {
        switch self {
        case .soft: return "柔光"
        case .warm: return "暖光"
        case .rim: return "轮廓光"
        }
    }

    // Vectors point towards the key light in camera space.
    var key: SIMD3<Float> {
        switch self {
        case .soft: return normalize(SIMD3(-0.53, 0.62, 0.92))
        case .warm: return normalize(SIMD3(0.82, 0.54, 0.55))
        case .rim:  return normalize(SIMD3(-0.82, 0.28, 0.51))
        }
    }
}

struct Orbit {
    var yaw: Float = 0
    var pitch: Float = 0
    var zoom: Float = 1
    var pan: SIMD2<Float> = .zero
    var mode = 0
    var light = false
    var lighting: Lighting = .soft

    mutating func magnify(_ multiplier: Float, anchor: SIMD2<Float> = .zero) {
        let next = min(24, max(0.15, zoom * multiplier))
        pan = anchor + (pan - anchor) * (next / zoom)
        zoom = next
    }
    var basis: simd_float3x3 {
        let x = SIMD3<Float>(cos(yaw), 0, -sin(yaw))
        let z = SIMD3<Float>(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch))
        return simd_float3x3(x, cross(z, x), z)
    }
}

// These two value layouts mirror the constants in Shader.swift.
private struct Camera {
    var right, up, back, center, scalePan, style: SIMD4<Float>
    var key, shadowX, shadowY, shadowZ: SIMD4<Float>
}

private struct Surface {
    var color, emission, parameters, alpha: SIMD4<Float>
    var uvSets: SIMD4<Int32>
}

private struct Draw {
    let slot: Int
    let vertices, indices: MTLBuffer
    let count: Int
    let surface: Surface
    let maps: [MTLTexture]
    let samplers: [MTLSamplerState]
    let doubleSided: Bool
    let middle: SIMD3<Float>

    init(_ part: Part, _ gpu: GPU, _ textures: Textures, slot: Int, special: Bool, small: Bool) throws {
        self.slot = slot
        let m = part.material
        guard !part.vertices.isEmpty, !part.indices.isEmpty,
              let vb = gpu.device.makeBuffer(bytes: part.vertices, length: MemoryLayout<Vertex>.stride * part.vertices.count),
              let ib = gpu.device.makeBuffer(bytes: part.indices, length: MemoryLayout<UInt32>.stride * part.indices.count)
        else { throw LookError("无法载入几何数据。") }
        vertices = vb
        indices = ib
        count = part.indices.count
        doubleSided = m.doubleSided
        var lo = part.vertices[0].position, hi = lo
        for v in part.vertices {
            lo = simd_min(lo,v.position)
            hi = simd_max(hi,v.position)
        }
        middle = (lo + hi) * 0.5
        let normal = m.normalMap.flatMap { !small && textures.plan.sides[$0.image] != nil ? $0 : nil }
        let refs = [m.colorMap, normal, m.metalRoughMap, m.emissionMap, m.occlusionMap]
        maps = try refs.enumerated().map { try textures.texture($1, srgb: $0 == 0 || $0 == 3) }
        samplers = try refs.map { try textures.sampler($0) }
        // The UE exporter labels solid hair shells as BLEND alongside actual shadow decals.
        let hair = special && m.name.lowercased().contains("_hair") && !m.name.lowercased().contains("shadow")
        // This exporter also mislabels one sheer overlay. Keep the repair local to that
        // material, since other body02 meshes really are cutouts.
        let sheer = special && m.name == "girl007_body02_inst" && m.alphaMode == "MASK"
        let mask = (!sheer && m.alphaMode == "MASK") || (hair && m.alphaMode == "BLEND")
        let blend = sheer || (!mask && m.alphaMode == "BLEND")
        surface = Surface(color: m.color, emission: SIMD4(m.emission, Float(m.occlusionMap?.uvSet ?? 0)),
                          parameters: SIMD4(m.metallic, m.roughness, refs[1] == nil ? 0 : m.normalScale, m.occlusionStrength),
                          alpha: SIMD4(mask ? m.cutoff : -1, blend ? 1 : 0, m.unlit ? 1 : 0, special ? 1 : 0),
                          uvSets: SIMD4(Int32(m.colorMap?.uvSet ?? 0), Int32(m.normalMap?.uvSet ?? 0),
                                        Int32(m.metalRoughMap?.uvSet ?? 0), Int32(m.emissionMap?.uvSet ?? 0)))
    }
}

// Immutable vertex buffers keep frames in flight separate. Textures, indices,
// samplers and pipelines remain shared with the original static scene.
struct PosedFrame {
    let buffers: [MTLBuffer]
    let center, boundsCenter, size: SIMD3<Float>
    let framing: SIMD2<Float>

    struct Bounds {
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        var projected = SIMD3<Float>.zero
        var extent: SIMD2<Float> = .zero
        init(_ parts: [[Vertex]], _ axes: simd_float3x3) throws {
            var a = lo, b = hi
            for part in parts {
                try Task.checkCancellation()
                for vertex in part {
                    let p = vertex.position
                    lo = simd_min(lo,p)
                    hi = simd_max(hi,p)
                    let q = p * axes
                    a = simd_min(a,q)
                    b = simd_max(b,q)
                }
            }
            guard length(hi - lo).isFinite else { throw LookError("动画坐标无效。") }
            projected = axes * ((a + b) * 0.5)
            extent = SIMD2(b.x - a.x, b.y - a.y)
        }
    }
}

struct Take {
    let clip: MotionClip
    private let basis: simd_float3x3
    private let device: MTLDevice
    private let anchor, size: SIMD3<Float>
    private let framing: SIMD2<Float>

    init(clip: MotionClip, basis: simd_float3x3, device: MTLDevice) throws {
        self.clip = clip
        self.basis = basis
        self.device = device
        // Use one scale across the loop. Follow root motion only beyond a
        // small margin, keeping the camera still for subtle idle movements.
        var extent = SIMD2<Float>.zero, maximum = SIMD3<Float>.zero
        var start = SIMD3<Float>.zero
        for i in 0..<6 {
            let bounds = try PosedFrame.Bounds(clip.frame(at: clip.duration * (Float(i)/6)), basis)
            if i == 0 { start = bounds.projected }
            extent = simd_max(extent,bounds.extent)
            maximum = simd_max(maximum,bounds.hi - bounds.lo)
        }
        guard max(extent.x,extent.y) > 1e-9 else { throw LookError("动画中没有可见网格。") }
        anchor = start
        size = maximum * 1.06
        framing = extent * 1.06
    }

    func render(at time: Float) throws -> PosedFrame {
        let parts = try clip.frame(at: time)
        let bounds = try PosedFrame.Bounds(parts, basis)
        let slack = SIMD3<Float>(repeating: length(size)*0.02)
        let target = simd_clamp(anchor, bounds.projected-slack, bounds.projected+slack)
        let buffers: [MTLBuffer] = try parts.map { part in
            guard !part.isEmpty, let buffer = device.makeBuffer(bytes: part,
                     length: MemoryLayout<Vertex>.stride * part.count) else { throw LookError("动画显存不足。") }
            return buffer
        }
        return PosedFrame(buffers: buffers, center: target, boundsCenter: (bounds.lo+bounds.hi)*0.5,
                           size: simd_max(size,bounds.hi-bounds.lo), framing: framing)
    }
}

final class Scene {
    let motion: ModelMotion?
    private var frame: PosedFrame?

    func display(_ pose: PosedFrame?) throws {
        if let pose {
            for d in opaque + transparent {
                guard pose.buffers.indices.contains(d.slot), pose.buffers[d.slot].length == d.vertices.length
                else { throw LookError("动画和网格不匹配。") }
            }
        }
        frame = pose
    }

    let gpu: GPU
    let home: Orbit
    let triangles, images: Int
    let reducedTextures, skippedTextures: Int
    let size: SIMD3<Float>
    private let center, boundsCenter: SIMD3<Float>
    private let shadowMap: MTLTexture
    private let framing: SIMD2<Float>
    private let opaque, transparent: [Draw]

    init(_ model: Model, thumbnail: Bool = false) throws {
        let device = try GPU.shared.get()
        gpu = device
        motion = thumbnail ? nil : model.motion
        triangles = model.triangleCount
        images = model.images.count
        let pose = model.isSnowbreak ? Orbit(yaw: .pi / 2) : Orbit(yaw: 0.24, pitch: 0.12)
        home = pose
        let axes = pose.basis
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
        var minView = lo, maxView = hi
        let textures = try Textures(device, model: model, thumbnail: thumbnail)
        reducedTextures = textures.plan.reduced
        skippedTextures = textures.plan.skipped
        var solid: [Draw] = [], alpha: [Draw] = []
        for (slot, part) in model.parts.enumerated() {
            try Task.checkCancellation()
            for vertex in part.vertices {
                let p = vertex.position
                lo = simd_min(lo,p)
                hi = simd_max(hi,p)
                let q = p * axes
                minView = simd_min(minView,q)
                maxView = simd_max(maxView,q)
            }
            let draw = try Draw(part, device, textures, slot: slot, special: model.isSnowbreak, small: thumbnail)
            if draw.surface.alpha.y > 0 { alpha.append(draw) } else { solid.append(draw) }
        }
        let extent = maxView - minView
        guard length(extent).isFinite, max(extent.x, extent.y) > 1e-9 else { throw LookError("模型中没有可显示的几何体。") }
        center = axes * ((minView + maxView) * 0.5)
        size = hi - lo
        boundsCenter = (lo + hi) * 0.5
        // One depth target per scene, reused for interactive draws on the same Metal queue.
        let side = thumbnail ? 512 : 1536
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: GPU.depth, width: side, height: side, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        guard let depth = device.device.makeTexture(descriptor: desc) else { throw LookError("无法初始化光照深度图。") }
        shadowMap = depth
        framing = SIMD2(extent.x, extent.y)
        opaque = solid
        transparent = alpha
        try textures.generateMipmaps(on: device)
    }

    private func drawShadows(_ command: MTLCommandBuffer, camera: inout Camera) throws {
        let pass = MTLRenderPassDescriptor()
        pass.depthAttachment.texture = shadowMap
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { throw LookError("无法创建光照绘制指令。") }
        defer { encoder.endEncoding() }
        encoder.setRenderPipelineState(gpu.shadow)
        encoder.setDepthStencilState(gpu.write)
        // Account for actual triangle slope, including meshes with hand-edited normals.
        encoder.setDepthBias(2, slopeScale: 2.1, clamp: 5 * camera.key.w)
        encoder.setVertexBytes(&camera, length: MemoryLayout<Camera>.stride, index: 1)
        // Exclude blended decals and veils, preserve holes in cutout textures.
        for d in opaque {
            encoder.setVertexBuffer(frame?.buffers[d.slot] ?? d.vertices, offset: 0, index: 0)
            var surface = d.surface
            encoder.setFragmentBytes(&surface, length: MemoryLayout<Surface>.stride, index: 1)
            encoder.setFragmentTexture(d.maps[0], index: 0)
            encoder.setFragmentSamplerState(d.samplers[0], index: 0)
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: d.count, indexType: .uint32,
                                          indexBuffer: d.indices, indexBufferOffset: 0)
        }
    }

    func encode(_ command: MTLCommandBuffer, pass: MTLRenderPassDescriptor, aspect: Float, pose: Orbit,
                transparentBackground: Bool = false) throws {
        let basis = pose.basis
        let size = frame?.size ?? self.size
        let center = frame?.center ?? self.center
        let framing = frame?.framing ?? self.framing
        let boundsCenter = frame?.boundsCenter ?? self.boundsCenter
        // Fit a light-space orthographic projection to the mesh bounds. It is independent
        // of pan and zoom, so small camera movements do not cause shadow swimming.
        let key = pose.lighting.key
        let lightZ = basis * key
        let lightX = normalize(cross(basis[1], lightZ))
        let lightY = cross(lightZ, lightX)
        func axis(_ v: SIMD3<Float>) -> SIMD4<Float> {
            let scaled = v * (1.96 / length(size))
            return SIMD4(scaled, -dot(scaled, boundsCenter))
        }
        let scale = (transparentBackground ? 1.94 : 1.84) * pose.zoom / max(framing.x / aspect, framing.y)
        var camera = Camera(right: SIMD4(basis[0],0), up: SIMD4(basis[1],0), back: SIMD4(basis[2],0),
                            center: SIMD4(center, 0.47 / length(size)),
                            scalePan: SIMD4(scale/aspect, scale, pose.pan.x, pose.pan.y),
                            style: SIMD4(Float(pose.mode), pose.light ? 1 : 0, aspect, Float(pose.lighting.rawValue)),
                            key: SIMD4(key, 1 / Float(shadowMap.width)),
                            shadowX: axis(lightX), shadowY: axis(lightY), shadowZ: axis(lightZ))
        let shaded = pose.mode == 0 || pose.mode == 2
        if shaded { try drawShadows(command, camera: &camera) }

        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { throw LookError("无法开始绘制。") }
        defer { encoder.endEncoding() }
        encoder.setFragmentTexture(shadowMap, index: 5)
        let cameraBytes = MemoryLayout<Camera>.stride
        encoder.setVertexBytes(&camera, length: cameraBytes, index: 1)
        encoder.setFragmentBytes(&camera, length: cameraBytes, index: 0)
        if !transparentBackground {
            encoder.setRenderPipelineState(gpu.background)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        encoder.setFrontFacing(.counterClockwise)
        func draw(_ d: Draw) {
            encoder.setCullMode(d.doubleSided ? .none : .back)
            encoder.setVertexBuffer(frame?.buffers[d.slot] ?? d.vertices, offset: 0, index: 0)
            var surface = d.surface
            encoder.setFragmentBytes(&surface, length: MemoryLayout<Surface>.stride, index: 1)
            for i in d.maps.indices {
                encoder.setFragmentTexture(d.maps[i], index: i)
                encoder.setFragmentSamplerState(d.samplers[i], index: i)
            }
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: d.count, indexType: .uint32,
                                          indexBuffer: d.indices, indexBufferOffset: 0)
        }
        encoder.setDepthStencilState(gpu.write)
        encoder.setRenderPipelineState(gpu.opaque)
        if pose.mode == 3 {
            // A dark/light solid pass hides triangles behind the visible surface.
            var underlay = camera
            underlay.style.x = 4
            encoder.setFragmentBytes(&underlay, length: cameraBytes, index: 0)
            opaque.forEach(draw)
            encoder.setTriangleFillMode(.lines)
            encoder.setDepthBias(-1, slopeScale: -0.8, clamp: -0.0002)
            encoder.setFragmentBytes(&camera, length: cameraBytes, index: 0)
        }
        opaque.forEach(draw)
        if !transparent.isEmpty {
            encoder.setDepthStencilState(gpu.read)
            encoder.setRenderPipelineState(gpu.blend)
            transparent.sorted { dot($0.middle - $1.middle, basis[2]) < 0 }.forEach(draw)
        }
    }

    func image(width: Int, height: Int, pose: Orbit, clear: Bool = false) throws -> CGImage {
        guard (1...4096).contains(width), (1...4096).contains(height) else { throw LookError("预览尺寸无效。") }
        func texture(_ format: MTLPixelFormat, samples: Int, storage: MTLStorageMode) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            d.textureType = samples > 1 ? .type2DMultisample : .type2D
            d.sampleCount = samples
            d.storageMode = storage
            d.usage = .renderTarget
            guard let t = gpu.device.makeTexture(descriptor: d) else { throw LookError("渲染尺寸过大。") }
            return t
        }
        let target = try texture(GPU.color, samples: 1, storage: .shared)
        let pass = MTLRenderPassDescriptor()
        let color = pass.colorAttachments[0]!
        let storage: MTLStorageMode = gpu.device.hasUnifiedMemory ? .memoryless : .private
        if gpu.samples > 1 {
            color.texture = try texture(GPU.color, samples: gpu.samples, storage: storage)
            color.resolveTexture = target
            color.storeAction = .multisampleResolve
        } else {
            color.texture = target
            color.storeAction = .store
        }
        color.loadAction = .clear
        color.clearColor = MTLClearColorMake(0,0,0,0)
        pass.depthAttachment.texture = try texture(GPU.depth, samples: gpu.samples, storage: storage)
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        guard let buffer = gpu.queue.makeCommandBuffer() else { throw LookError("无法提交绘制任务。") }
        try encode(buffer, pass: pass, aspect: Float(width)/Float(height), pose: pose, transparentBackground: clear)
        buffer.commit()
        buffer.waitUntilCompleted()
        if let error = buffer.error { throw error }
        var pixels = Data(count: width * height * 4)
        pixels.withUnsafeMutableBytes { p in
            target.getBytes(p.baseAddress!, bytesPerRow: width * 4, from: MTLRegionMake2D(0,0,width,height), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: pixels as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width*4,
                                  space: space, bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)],
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
            throw LookError("无法生成缩略图。")
        }
        return image
    }
}
