import AppKit
import UniformTypeIdentifiers

@main final class App: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var viewer: Viewer?
    private var openJob: Task<Void, Never>?

    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = App()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 GLBLook", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 GLBLook", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = NSMenu(title: "文件")
        let open = file.addItem(withTitle: "打开模型…", action: #selector(choose), keyEquivalent: "o")
        open.target = self
        file.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        for sub in [appMenu, file] {
            let item = NSMenuItem()
            item.submenu = sub
            menu.addItem(item)
        }
        NSApp.mainMenu = menu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if window == nil { welcome() }
        NSApp.activate()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func application(_ sender: NSApplication, open urls: [URL]) {
        if let url = urls.first { display(url) }
    }

    private func makeWindow(_ size: NSSize) -> NSWindow {
        let frame = NSRect(origin: .zero, size: size)
        let w = NSWindow(contentRect: frame, styleMask: [.titled,.resizable,.closable,.miniaturizable], backing: .buffered, defer: false)
        w.title = "GLBLook"
        w.isReleasedWhenClosed = false
        w.center()
        window = w
        return w
    }

    private func welcome() {
        let w = makeWindow(NSSize(width: 460,height: 316))
        w.styleMask.remove(.resizable)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        let logo = NSImageView(image: NSApp.applicationIconImage)
        logo.imageScaling = .scaleProportionallyUpOrDown
        logo.widthAnchor.constraint(equalToConstant: 90).isActive = true
        logo.heightAnchor.constraint(equalToConstant: 90).isActive = true
        let title = NSTextField(labelWithString: "GLBLook")
        title.font = .systemFont(ofSize: 25, weight: .semibold)
        let body = NSTextField(labelWithString: "在访达中选中 GLB 文件，按空格键预览。\n关闭此窗口后，快速查看扩展仍然可用。")
        body.font = .systemFont(ofSize: 14)
        body.textColor = .secondaryLabelColor
        body.alignment = .center
        let button = NSButton(title: "打开模型…", target: self, action: #selector(choose))
        button.bezelStyle = .rounded
        button.controlSize = .large
        button.keyEquivalent = "\r"
        let stack = NSStackView(views: [logo,title,body,button])
        stack.orientation = .vertical
        stack.spacing = 13
        stack.setCustomSpacing(22, after: body)
        stack.translatesAutoresizingMaskIntoConstraints = false
        if let content = w.contentView {
            content.addSubview(stack)
            stack.centerXAnchor.constraint(equalTo: content.centerXAnchor).isActive = true
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor, constant: -6).isActive = true
        }
        w.makeKeyAndOrderFront(nil)
    }

    @objc private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension:"glb") ?? .data]
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { display(url) }
    }
    private func display(_ url: URL) {
        if viewer == nil {
            let previous = window
            let w = makeWindow(NSSize(width: 720, height: 780))
            w.contentMinSize = NSSize(width: 380,height: 310)
            let view = Viewer(frame: w.contentView!.bounds)
            w.contentView = view
            viewer = view
            w.makeKeyAndOrderFront(nil)
            previous?.close()
        }
        window?.title = url.lastPathComponent
        window?.representedURL = url
        window?.makeKeyAndOrderFront(nil)
        openJob?.cancel()
        openJob = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            await self?.viewer?.load(url)
        }
    }
}
