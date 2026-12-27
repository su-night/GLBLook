import AppKit
import MetalKit

/// Event-driven drawing. No display link or animation loop runs while the preview is idle.
private final class Canvas: MTKView {
    var scene: Scene?
    var pose = Orbit() { didSet { needsDisplay = true } }
    var didZoom: (() -> Void)?
    var onError: ((Error) -> Void)?
    private var firstFrame = true

    init(_ scene: Scene) {
        self.scene = scene
        self.pose = scene.home
        super.init(frame: NSRect(x: 0, y: 0, width: 640, height: 680), device: scene.gpu.device)
        isPaused = true
        enableSetNeedsDisplay = true
        colorPixelFormat = GPU.color
        depthStencilPixelFormat = GPU.depth
        sampleCount = scene.gpu.samples
        colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        clearColor = MTLClearColorMake(0.018,0.023,0.032,1)
        if scene.gpu.device.hasUnifiedMemory {
            depthStencilStorageMode = .memoryless
            multisampleColorAttachmentTextureUsage = .renderTarget
        }
        toolTip = "拖动旋转，滚动或捏合缩放，按住 ⇧ 拖动平移，点取景框复位"
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("三维模型")
        setAccessibilityHelp(toolTip)
    }
    required init(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        guard let scene, drawableSize.height > 0, drawableSize.width > 0,
              let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
              let buffer = scene.gpu.queue.makeCommandBuffer() else { return }
        do {
            try scene.encode(buffer, pass: pass, aspect: Float(drawableSize.width / drawableSize.height), pose: pose)
            if firstFrame {
                firstFrame = false
                let n = scene.triangles
                buffer.addCompletedHandler { [weak self] command in
                    if let error = command.error {
                        lookLog.error("Metal: \(error.localizedDescription, privacy: .public)")
                        DispatchQueue.main.async { [weak self] in self?.onError?(error) }
                    } else {
                        lookLog.notice("First frame completed, \(n, privacy: .public) triangles")
                    }
                }
            }
            buffer.present(drawable)
            buffer.commit()
        } catch { onError?(error) }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    func reset() {
        guard var next = scene?.home else { return }
        next.mode = pose.mode
        next.light = pose.light
        next.lighting = pose.lighting
        pose = next
        didZoom?()
    }
    // Remote AppKit hosts and some input devices send zero event.deltaX/Y.
    // Use consecutive window-space positions (positive Y is up) for all buttons.
    private var lastDrag: NSPoint?
    override func mouseDown(with event: NSEvent) {
        lastDrag = event.locationInWindow
        if event.clickCount == 2 && Bundle.main.bundleURL.pathExtension != "appex" { reset() }
        else { NSCursor.closedHand.set() }
    }
    override func mouseUp(with event: NSEvent) {
        lastDrag = nil
        NSCursor.openHand.set()
    }
    override func mouseDragged(with event: NSEvent) {
        drag(event, pan: event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.option))
    }
    private func drag(_ event: NSEvent, pan: Bool) {
        let current = event.locationInWindow
        defer { lastDrag = current }
        guard let previous = lastDrag else { return }
        let dx = Float(current.x - previous.x), dy = Float(current.y - previous.y)
        if pan {
            pose.pan += SIMD2(2 * dx / Float(max(1,bounds.width)), 2 * dy / Float(max(1,bounds.height)))
        } else {
            pose.yaw -= dx * 0.009
            pose.pitch = max(-1.57, min(1.57, pose.pitch - dy * 0.009))
        }
    }
    override func rightMouseDown(with event: NSEvent) { lastDrag = event.locationInWindow }
    override func rightMouseDragged(with event: NSEvent) { drag(event, pan: true) }
    override func rightMouseUp(with event: NSEvent) { lastDrag = nil }
    override func otherMouseDown(with event: NSEvent) { lastDrag = event.locationInWindow }
    override func otherMouseDragged(with event: NSEvent) { drag(event, pan: true) }
    override func otherMouseUp(with event: NSEvent) { lastDrag = nil }
    private func zoom(_ factor: Float, _ event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let xy = SIMD2(Float(2*p.x/max(1,bounds.width)-1), Float(2*p.y/max(1,bounds.height)-1))
        pose.magnify(factor, anchor: SIMD2(xy.x, isFlipped ? -xy.y : xy.y))
        didZoom?()
    }
    private var lastScroll: TimeInterval = 0
    private var scrollAllowance: Float = 0
    override func scrollWheel(with event: NSEvent) {
        guard event.momentumPhase.isEmpty else { return }
        let delta = Float(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.0026 : 0.10)
        // Preserve small steps, while bounding a high-velocity burst from a trackpad.
        let elapsed = max(0, event.timestamp - lastScroll)
        lastScroll = event.timestamp
        scrollAllowance = min(0.44, scrollAllowance + Float(elapsed) * 3.1)
        let step = max(-scrollAllowance, min(scrollAllowance, delta))
        scrollAllowance -= abs(step)
        if step != 0 { zoom(exp(step), event) }
    }
    override func magnify(with event: NSEvent) { zoom(max(0.1,1+Float(event.magnification)),event) }
    override func smartMagnify(with event: NSEvent) {
        if pose.zoom > 1.05 { reset() } else { zoom(2, event) }
    }
}

final class Viewer: NSView {
    private var canvas: Canvas?
    private var playback: Playback?

    func suspendPlayback(_ paused: Bool) { playback?.suspend(paused) }

    private func closePlayback() {
        playback?.stop()
        playback?.bar.removeFromSuperview()
        playback = nil
    }
    private let bar = NSView()
    private let choices = PreviewModes(labels: ["材质", "原色", "素模", "线框"], trackingMode: .selectOne, target: nil, action: nil)
    private let lighting = PreviewMenu(frame: .zero, pullsDown: false)
    private let zoomLabel = NSTextField(labelWithString: "100%")
    private let message = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let info = NSTextField(labelWithString: "")
    private let reset = PreviewButton()
    private let rotateLeft = PreviewButton()
    private let rotateRight = PreviewButton()
    private let background = PreviewButton()
    private let details = PreviewButton()
    private let minus = PreviewButton()
    private let plus = PreviewButton()
    private var current: Task<Scene, Error>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.13, green: 0.15, blue: 0.18, alpha: 1).cgColor
        message.textColor = .secondaryLabelColor
        message.alignment = .center
        message.font = .systemFont(ofSize: 14)
        addSubview(message)
        spinner.style = .spinning
        spinner.isDisplayedWhenStopped = false
        addSubview(spinner)
        addSubview(bar)
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor(srgbRed: 0.10, green: 0.115, blue: 0.14, alpha: 1).cgColor
        bar.isHidden = true
        choices.target = self
        choices.action = #selector(changeShading)
        choices.selectedSegment = 0
        choices.segmentStyle = .rounded
        choices.setAccessibilityLabel("显示模式")
        for (i, tip) in ["光照与材质", "原始贴图颜色", "关闭贴图，检查形状", "查看三角网格"].enumerated() {
            choices.setToolTip(tip, forSegment: i)
        }
        bar.addSubview(choices)
        lighting.target = self
        lighting.action = #selector(changeLighting)
        lighting.setAccessibilityLabel("光照预设")
        for preset in Lighting.allCases {
            lighting.addItem(withTitle: preset.title)
            lighting.lastItem?.tag = preset.rawValue
            lighting.lastItem?.image = NSImage(systemSymbolName: "sun.max", accessibilityDescription: nil)
        }
        bar.addSubview(lighting)
        zoomLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        zoomLabel.textColor = .secondaryLabelColor
        zoomLabel.alignment = .center
        bar.addSubview(zoomLabel)
        button(rotateLeft,"rotate.left","向左旋转 45°",#selector(turnLeft))
        button(reset,"viewfinder","恢复初始视角",#selector(recenter))
        button(rotateRight,"rotate.right","向右旋转 45°",#selector(turnRight))
        button(background,"circle.lefthalf.filled","切换深浅背景",#selector(switchLight))
        button(details,"info.circle","模型信息与操作提示",#selector(toggleInfo))
        button(minus,"minus.magnifyingglass","缩小",#selector(zoomOut))
        button(plus,"plus.magnifyingglass","放大",#selector(zoomIn))
        info.font = .systemFont(ofSize: 12, weight: .medium)
        info.textColor = .white
        info.maximumNumberOfLines = 0
        info.alignment = .center
        info.wantsLayer = true
        info.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.64).cgColor
        info.layer?.cornerRadius = 10
        info.isHidden = true
        addSubview(info)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func button(_ b: NSButton, _ symbol: String, _ title: String, _ action: Selector) {
        b.title = ""
        b.isBordered = false
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        b.imagePosition = .imageOnly
        b.imageScaling = .scaleNone
        b.target = self
        b.action = action
        b.toolTip = title
        b.setAccessibilityLabel(title)
        bar.addSubview(b)
    }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        let stacked = w < 420
        let bottom: CGFloat = bar.isHidden ? 0 : (stacked ? 86 : 50)
        let controls = bottom + (playback == nil ? 0 : 44)
        playback?.bar.frame = NSRect(x: 0, y: bottom, width: w, height: 44)
        let area = NSRect(x: 0, y: controls, width: w, height: max(1,h-controls))
        if canvas?.frame != area {
            canvas?.frame = area
            canvas?.needsDisplay = true
        }
        message.frame = NSRect(x: 18, y: h/2-48, width: max(1,w-36), height: 70)
        spinner.frame = NSRect(x: w/2-14, y: h/2+38, width: 28, height: 28)
        bar.frame = NSRect(x: 0,y: 0,width: w,height: bottom)
        let large = w >= 494
        let wide = w >= 576
        // Keep the zoom buttons usable at intermediate widths by dropping only the percentage.
        let left: CGFloat = wide ? 181 : (large || stacked ? 109 : 75)
        let showPercent = large && w - left - 124 >= 303
        let right: CGFloat = large ? (showPercent ? 124 : 76) : 42
        let available = w - left - right
        let compact = !stacked && available < 337
        let controlSize: NSControl.ControlSize = compact ? .small : .regular
        if lighting.controlSize != controlSize {
            lighting.controlSize = controlSize
            choices.controlSize = controlSize
        }
        let presetWidth: CGFloat = compact ? 100 : 110
        let gap: CGFloat = compact ? 8 : 12
        let choiceWidth: CGFloat = stacked ? min(212,max(1,w-16)) : min(212,available-presetWidth-gap-8)
        let start = stacked ? (w-choiceWidth)/2 : left+(available-choiceWidth-gap-presetWidth)/2
        choices.frame = NSRect(x: start, y: stacked ? 48 : 10, width: choiceWidth, height: 30)
        lighting.frame = NSRect(x: stacked ? w-presetWidth-10 : start+choiceWidth+gap, y: 10, width: presetWidth, height: 30)
        lighting.isHidden = w < 235
        rotateLeft.isHidden = !wide
        rotateRight.isHidden = !wide
        rotateLeft.frame = NSRect(x: 9, y: 9, width: 32, height: 32)
        reset.frame = NSRect(x: wide ? 43 : 9, y: 9, width: 32, height: 32)
        rotateRight.frame = NSRect(x: 77, y: 9, width: 32, height: 32)
        background.frame = NSRect(x: wide ? 115 : 43, y: 9, width: 32, height: 32)
        details.frame = NSRect(x: wide ? 149 : (large || stacked ? 77 : w-42), y: 9, width: 32, height: 32)
        minus.frame = NSRect(x: w-right,y: 9,width: 32,height: 32)
        zoomLabel.frame = NSRect(x: w-92, y: 16, width: 50, height: 18)
        plus.frame = NSRect(x: w-42,y: 9,width: 32,height: 32)
        minus.isHidden = !large
        plus.isHidden = !large
        zoomLabel.isHidden = !showPercent
        background.isHidden = w < 310
        choices.isHidden = w < 250
        let infoHeight = CGFloat(32 + 17 * info.stringValue.components(separatedBy: "\n").count)
        info.frame = NSRect(x: 16, y: h-infoHeight-16, width: min(190,max(1,w-32)), height: infoHeight)
    }

    func load(_ url: URL) async {
        current?.cancel()
        closePlayback()
        canvas?.removeFromSuperview()
        canvas = nil
        bar.isHidden = true
        info.isHidden = true
        message.stringValue = "正在读取模型…"
        spinner.startAnimation(nil)
        lookLog.notice("Preparing GLB")
        let job = Task.detached(priority: .userInitiated) {
            try autoreleasepool { try Scene(GLB.load(url, playback: true)) }
        }
        current = job
        let result = await withTaskCancellationHandler(operation: { await job.result }, onCancel: { job.cancel() })
        guard !job.isCancelled else { return }
        current = nil
        spinner.stopAnimation(nil)
        switch result {
        case let .success(scene):
            let viewport = Canvas(scene)
            canvas = viewport
            addSubview(viewport, positioned: .below, relativeTo: message)
            viewport.didZoom = { [weak self] in self?.updateZoom() }
            viewport.onError = { [weak self] e in self?.showError(e) }
            message.stringValue = ""
            bar.isHidden = false
            choices.selectedSegment = 0
            lighting.selectItem(withTag: viewport.pose.lighting.rawValue)
            updateLightingControl()
            var lines = ["", "\(scene.triangles.formatted()) 个三角形", "\(scene.images) 张贴图"]
            if scene.reducedTextures > 0 { lines.append("已缩小 \(scene.reducedTextures) 张贴图") }
            if scene.skippedTextures > 0 { lines.append("已跳过 \(scene.skippedTextures) 张超大贴图") }
            lines += ["", "拖动旋转   ·   滚动缩放", "⇧ 拖动平移   ·   点取景框复位"]
            info.stringValue = lines.joined(separator: "\n")
            info.isHidden = scene.skippedTextures == 0
            updateZoom()
            needsLayout = true
            layoutSubtreeIfNeeded()
            viewport.needsDisplay = true
            if let motion = scene.motion, !motion.names.isEmpty {
                let player = Playback(scene, motion) { [weak viewport] in viewport?.needsDisplay = true }
                playback = player
                addSubview(player.bar)
                needsLayout = true
                player.start()
            }
        case let .failure(error): showError(error)
        }
    }

    private func showError(_ error: Error) {
        closePlayback()
        canvas?.removeFromSuperview()
        canvas = nil
        bar.isHidden = true
        info.isHidden = true
        message.stringValue = "无法预览此模型\n\n" + error.localizedDescription
        lookLog.error("Preview failed: \(error.localizedDescription, privacy: .private)")
    }
    private func updateZoom() { zoomLabel.stringValue = "\(Int(((canvas?.pose.zoom ?? 1)*100).rounded()))%" }
    @objc private func zoomIn() { canvas?.pose.magnify(1.25); updateZoom() }
    @objc private func zoomOut() { canvas?.pose.magnify(0.8); updateZoom() }
    private func updateLightingControl() {
        lighting.isEnabled = choices.selectedSegment == 0 || choices.selectedSegment == 2
        lighting.toolTip = lighting.isEnabled ? "选择光照预设" : "材质和素模模式支持光照"
    }
    @objc private func changeShading() {
        canvas?.pose.mode = choices.selectedSegment
        updateLightingControl()
    }
    @objc private func changeLighting() {
        guard let preset = Lighting(rawValue: lighting.selectedTag()) else { return }
        canvas?.pose.lighting = preset
    }
    @objc private func switchLight() { canvas?.pose.light.toggle() }
    @objc private func turnLeft() { canvas?.pose.yaw += .pi / 4 }
    @objc private func turnRight() { canvas?.pose.yaw -= .pi / 4 }
    @objc private func recenter() { canvas?.reset() }
    @objc private func toggleInfo() { info.isHidden.toggle() }
}
