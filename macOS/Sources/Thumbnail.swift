import QuickLookThumbnailing

@objc(ThumbnailProvider)
final class ThumbnailProvider: QLThumbnailProvider {
    // Limit concurrent image decodes when Finder opens a folder full of models.
    private static let queue = DispatchQueue(label: "local.sunight.GLBLook.thumbnails", qos: .userInitiated)
    override func provideThumbnail(for request: QLFileThumbnailRequest, _ handler: @escaping (QLThumbnailReply?, Error?) -> Void) {
        Self.queue.async {
            autoreleasepool {
                do {
                    let size = request.maximumSize
                    let scale = min(request.scale, 1024 / max(1,size.width,size.height))
                    let w = max(1,Int((size.width * scale).rounded()))
                    let h = max(1,Int((size.height * scale).rounded()))
                    var model = try GLB.load(request.fileURL, playback: true)
                    model.preparePoster()
                    let scene = try Scene(model, thumbnail: true)
                    let image = try scene.image(width: w, height: h, pose: scene.home, clear: true)
                    let reply = QLThumbnailReply(contextSize: size, drawing: { context in
                        context.draw(image, in: CGRect(origin: .zero, size: size))
                        return true
                    })
                    lookLog.notice("Thumbnail ready, \(scene.triangles, privacy: .public) triangles")
                    handler(reply, nil)
                } catch {
                    lookLog.error("Thumbnail failed: \(error.localizedDescription, privacy: .private)")
                    handler(nil, error)
                }
            }
        }
    }
}
