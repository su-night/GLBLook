import Metal
import ImageIO
import Accelerate

/// Let Image I/O fetch just the embedded range. No model directory, external
/// resource or full-file copy is exposed to the image decoder.
private extension EmbeddedImage {
    func imageSource() throws -> CGImageSource {
        try Task.checkCancellation()
        try verify()
        var callbacks = CGDataProviderDirectCallbacks(
            version: 0, getBytePointer: nil, releaseBytePointer: nil,
            getBytesAtPosition: { info, destination, offset, count in
                guard let info else { return 0 }
                return Unmanaged<EmbeddedImage>.fromOpaque(info).takeUnretainedValue()
                    .read(at: offset, to: destination, count: count)
            },
            releaseInfo: { info in
                if let info { Unmanaged<EmbeddedImage>.fromOpaque(info).release() }
            })
        let retained = Unmanaged.passRetained(self)
        guard let provider = CGDataProvider(directInfo: retained.toOpaque(), size: Int64(count), callbacks: &callbacks) else {
            retained.release()
            throw LookError("无法读取内嵌贴图。")
        }
        guard let source = CGImageSourceCreateWithDataProvider(provider, nil),
              let type = CGImageSourceGetType(source) as String?,
              ["public.png","public.jpeg","org.webmproject.webp"].contains(type)
        else { throw LookError("无法读取贴图，请使用内嵌 PNG、JPEG 或 WebP。") }
        return source
    }

    func metadata(variants: Int) throws -> TexturePlan.Input {
        // A single enormous texture is optional. Draw the rest of the scene
        // instead of aborting or handing an unbounded stream to Image I/O.
        if count > 256 * 1024 * 1024 { return .init(width: 0, height: 0, variants: variants) }
        let source = try imageSource()
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let w = props[kCGImagePropertyPixelWidth as String] as? Int,
              let h = props[kCGImagePropertyPixelHeight as String] as? Int, w > 0, h > 0 else {
            throw LookError("内嵌贴图的尺寸无效。")
        }
        return .init(width: w, height: h, variants: variants)
    }
}

/// Only decodes embedded image bytes. Never dereferences glTF paths or network URIs.
final class Textures {
    private struct Key: Hashable {
        let image: Int
        let srgb: Bool
    }
    private var cache: [Key: MTLTexture] = [:]
    private var samplers: [Int: MTLSamplerState] = [:]
    private var pixels = 0
    private let device: MTLDevice
    private let images: [EmbeddedImage]
    private let thumbnail: Bool
    let plan: TexturePlan
    private let white: MTLTexture

    init(_ gpu: GPU, model: Model, thumbnail: Bool) throws {
        self.device = gpu.device
        self.images = model.images
        self.thumbnail = thumbnail
        var keys = Set<Key>()
        for part in model.parts {
            let m = part.material
            for ref in [m.colorMap, m.emissionMap].compactMap({ $0 }) {
                keys.insert(Key(image: ref.image, srgb: true))
            }
            for ref in [thumbnail ? nil : m.normalMap, m.metalRoughMap, m.occlusionMap].compactMap({ $0 }) {
                keys.insert(Key(image: ref.image, srgb: false))
            }
        }
        var inputs = [Int: TexturePlan.Input]()
        for (i, variants) in Dictionary(grouping: keys, by: \.image) {
            guard model.images.indices.contains(i) else { throw LookError("模型缺少贴图。") }
            inputs[i] = try autoreleasepool { try model.images[i].metadata(variants: variants.count) }
        }
        plan = TexturePlan(inputs, thumbnail: thumbnail)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        guard let t = device.makeTexture(descriptor: desc) else { throw LookError("无法创建纹理。") }
        var pixel = UInt32.max
        t.replace(region: MTLRegionMake2D(0,0,1,1), mipmapLevel: 0, withBytes: &pixel, bytesPerRow: 4)
        white = t
    }

    private func address(_ wrap: Int) -> MTLSamplerAddressMode {
        switch wrap {
        case 33071: return .clampToEdge
        case 33648: return .mirrorRepeat
        default: return .repeat
        }
    }

    func sampler(_ map: MapRef?) throws -> MTLSamplerState {
        let s = address(map?.wrapS ?? 10497)
        let t = address(map?.wrapT ?? 10497)
        let key = Int(s.rawValue * 16 + t.rawValue)
        if let cached = samplers[key] { return cached }
        let desc = MTLSamplerDescriptor()
        desc.minFilter = .linear
        desc.magFilter = .linear
        desc.mipFilter = .linear
        desc.maxAnisotropy = thumbnail ? 1 : 4
        desc.sAddressMode = s
        desc.tAddressMode = t
        guard let result = device.makeSamplerState(descriptor: desc) else { throw LookError("无法创建纹理采样器。") }
        samplers[key] = result
        return result
    }

    func texture(_ map: MapRef?, srgb: Bool) throws -> MTLTexture {
        guard let map else { return white }
        let key = Key(image: map.image, srgb: srgb)
        if let cached = cache[key] { return cached }
        guard let maxSide = plan.sides[map.image] else { return white }
        let image = images[map.image]
        let result = try autoreleasepool { try decode(image, maxSide: maxSide, srgb: srgb) }
        try image.verify()
        cache[key] = result
        return result
    }

    private func decode(_ data: EmbeddedImage, maxSide: Int, srgb: Bool) throws -> MTLTexture {
        let source = try data.imageSource()
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceThumbnailMaxPixelSize: maxSide,
                       kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            throw LookError("无法解码内嵌贴图。")
        }
        let width = image.width, height = image.height
        try Task.checkCancellation()
        guard width <= maxSide, height <= maxSide, width * height <= plan.limit - pixels,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let rgba = ctx.data else { throw LookError("贴图过大，无法预览。") }
        pixels += width * height
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        // glTF uses straight alpha in base color textures.
        if image.alphaInfo != .none && image.alphaInfo != .noneSkipFirst && image.alphaInfo != .noneSkipLast {
            var src = vImage_Buffer(data: rgba, height: UInt(height), width: UInt(width), rowBytes: width*4)
            var dst = src
            guard vImageUnpremultiplyData_RGBA8888(&src, &dst, 0) == kvImageNoError else {
                throw LookError("无法读取透明贴图。")
            }
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: srgb ? .rgba8Unorm_srgb : .rgba8Unorm,
                                                            width: width, height: height, mipmapped: true)
        desc.usage = .shaderRead
        guard let result = device.makeTexture(descriptor: desc) else { throw LookError("无法分配贴图显存。") }
        result.replace(region: MTLRegionMake2D(0,0,width,height), mipmapLevel: 0, withBytes: rgba, bytesPerRow: width*4)
        return result
    }

    func generateMipmaps(on gpu: GPU) throws {
        guard !cache.isEmpty else { return }
        guard let buffer = gpu.queue.makeCommandBuffer(), let encoder = buffer.makeBlitCommandEncoder() else {
            throw LookError("无法创建纹理命令。")
        }
        for texture in cache.values where texture.mipmapLevelCount > 1 {
            encoder.generateMipmaps(for: texture)
        }
        encoder.endEncoding()
        buffer.commit()
    }
}
