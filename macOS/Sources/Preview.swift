import Quartz

@objc(PreviewViewController)
final class PreviewViewController: NSViewController, QLPreviewingController {
    private let viewer = Viewer(frame: NSRect(x:0, y:0, width:720, height:780))

    override func loadView() {
        view = viewer
        preferredContentSize = viewer.frame.size
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        viewer.suspendPlayback(false)
    }

    override func viewWillDisappear() {
        viewer.suspendPlayback(true)
        super.viewWillDisappear()
    }

    func preparePreviewOfFile(at url: URL) async throws {
        _ = view
        await viewer.load(url)
    }
}
