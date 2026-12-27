import Metal
import ImageIO
import Accelerate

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
    private let images: [Data]
    private let thumbnail: Bool
    private let white: MTLTexture

    init(_ gpu: GPU, images: [Data], thumbnail: Bool) throws {
        self.device = gpu.device
        self.images = images
        self.thumbnail = thumbnail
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
        guard images.indices.contains(map.image) else { throw LookError("模型缺少贴图。") }
        let result = try autoreleasepool { try decode(images[map.image], srgb: srgb) }
        cache[key] = result
        return result
    }

    private func decode(_ bytes: Data, srgb: Bool) throws -> MTLTexture {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              ["public.png","public.jpeg","org.webmproject.webp"].contains(type),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let w = props[kCGImagePropertyPixelWidth as String] as? Int,
              let h = props[kCGImagePropertyPixelHeight as String] as? Int,
              (1...16384).contains(w), (1...16384).contains(h), w * h <= 67_108_864
        else { throw LookError("无法读取贴图，请使用正常尺寸的内嵌 PNG、JPEG 或 WebP。") }
        let maxSide = thumbnail ? 512 : 4096
        let limit = thumbnail ? 8_388_608 : 50_331_648
        let factor = min(1, Double(maxSide) / Double(max(w,h)))
        guard pixels + Int(ceil(factor * Double(w)) * ceil(factor * Double(h))) <= limit else {
            throw LookError("模型的贴图总尺寸超过预览上限。")
        }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceThumbnailMaxPixelSize: maxSide,
                       kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            throw LookError("无法解码内嵌贴图。")
        }
        let width = image.width, height = image.height
        pixels += width * height
        guard pixels <= limit, width <= maxSide, height <= maxSide,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let rgba = ctx.data else { throw LookError("贴图过大，无法预览。") }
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
