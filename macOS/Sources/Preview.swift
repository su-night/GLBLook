import Quartz

@objc(PreviewViewController)
final class PreviewViewController: NSViewController, QLPreviewingController {
    private let viewer = Viewer(frame: NSRect(x:0, y:0, width:720, height:780))

    override func loadView() {
        view = viewer
        preferredContentSize = viewer.frame.size
    }

    func preparePreviewOfFile(at url: URL) async throws {
        _ = view
        await viewer.load(url)
    }
}
