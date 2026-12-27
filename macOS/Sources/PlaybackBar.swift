import AppKit

// Quick Look hosts our controls in another process. Accept pointer events
// even when the containing application, rather than this view, is active.
final class PreviewButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
final class PreviewMenu: NSPopUpButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
final class PreviewModes: NSSegmentedControl {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor private final class PlaybackSlider: NSSlider {
    private(set) var trackingThumb = false
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    // Use the actual pointer location. Remote tracking loops can miss the
    // final event when the mouse leaves the thin native track.
    private func sample(_ event: NSEvent) {
        guard isEnabled, trackingThumb else { return }
        let x = convert(event.locationInWindow, from: nil).x
        let inset = max(1, (cell as? NSSliderCell)?.knobThickness ?? 16) / 2
        let unit = min(1, max(0, (x - inset) / max(1, bounds.width - 2*inset)))
        doubleValue = minValue + Double(unit) * (maxValue - minValue)
        _ = sendAction(action, to: target)
    }
    override func mouseDown(with event: NSEvent) {
        trackingThumb = isEnabled
        sample(event)
    }
    override func mouseDragged(with event: NSEvent) { sample(event) }
    override func mouseUp(with event: NSEvent) {
        sample(event)
        trackingThumb = false
    }
}

@MainActor final class PlaybackBar: NSView {
    var select: ((Int) -> Void)?
    var toggle: (() -> Void)?
    var seek: ((Float) -> Void)?

    var isScrubbing: Bool { slider.trackingThumb }
    private let play = PreviewButton()
    private let clips = PreviewMenu(frame: .zero, pullsDown: false)
    private let slider = PlaybackSlider()
    private let clock = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private var showingPause: Bool?
    private var lastTime = -1
    private var lastDuration = -1

    init(names: [String]) {
        super.init(frame: NSRect(x: 0, y: 0, width: 720, height: 44))
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.10, green: 0.115, blue: 0.14, alpha: 1).cgColor

        play.title = ""
        play.imagePosition = .imageOnly
        play.isBordered = false
        play.target = self
        play.action = #selector(togglePlayback)

        clips.target = self
        clips.action = #selector(selectClip)
        clips.setAccessibilityLabel("动画片段")
        clips.cell?.lineBreakMode = .byTruncatingMiddle
        clips.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        clips.addItem(withTitle: "初始姿态")
        let prefix = Self.sharedPrefix(names)
        for (i, name) in names.enumerated() {
            let suffix: Substring
            if let delimiter = name.range(of: "_Ani_", options: .caseInsensitive), delimiter.upperBound < name.endIndex {
                suffix = name[delimiter.upperBound...]
            } else { suffix = name.dropFirst(prefix.count) }
            let brief = suffix.count <= 64 ? String(suffix) : "\(suffix.prefix(42))…\(suffix.suffix(21))"
            let text = brief.split { $0.isWhitespace || $0 == "_" }.joined(separator: " ")
            let title = text.isEmpty ? "动作 \(i + 1)" : "\(i + 1). \(text)"
            clips.addItem(withTitle: title)
            clips.lastItem?.toolTip = name.isEmpty ? title : String(name.prefix(512))
        }

        slider.target = self
        slider.action = #selector(scrub)
        slider.isContinuous = true
        slider.minValue = 0
        slider.toolTip = "拖动查看动作"
        slider.setAccessibilityLabel("播放进度（秒）")
        slider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        clock.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        clock.textColor = .secondaryLabelColor
        clock.alignment = .right
        clock.setAccessibilityLabel("已播放时间和总时长")
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for control in [play, clips, slider, clock, status] {
            control.translatesAutoresizingMaskIntoConstraints = false
            addSubview(control)
            control.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        let ideal = clips.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.34)
        ideal.priority = .defaultHigh
        NSLayoutConstraint.activate([
            play.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            play.widthAnchor.constraint(equalToConstant: 32),
            play.heightAnchor.constraint(equalToConstant: 32),
            clips.leadingAnchor.constraint(equalTo: play.trailingAnchor, constant: 4),
            clips.widthAnchor.constraint(lessThanOrEqualToConstant: 280), ideal,
            slider.leadingAnchor.constraint(equalTo: clips.trailingAnchor, constant: 12),
            slider.widthAnchor.constraint(greaterThanOrEqualToConstant: 36),
            clock.leadingAnchor.constraint(equalTo: slider.trailingAnchor, constant: 8),
            clock.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            status.leadingAnchor.constraint(equalTo: slider.leadingAnchor),
            status.trailingAnchor.constraint(equalTo: clock.trailingAnchor)
        ])
        update(index: -1, playing: false, time: 0, duration: 0)
    }

    required init?(coder: NSCoder) { fatalError() }

    // Trim shared namespaces, but never remove a partial word or an entire name.
    private static func sharedPrefix(_ names: [String]) -> String {
        guard names.count > 1, var prefix = names.first else { return "" }
        for name in names.dropFirst() {
            prefix = prefix.commonPrefix(with: name, options: .literal)
            if prefix.isEmpty { return "" }
        }
        guard let end = prefix.lastIndex(where: { "_-/\\.:|".contains($0) || $0.isWhitespace }) else { return "" }
        let shared = String(prefix[...end])
        return names.contains(shared) ? "" : shared
    }

    func update(index: Int, playing: Bool, time: Float, duration: Float, message: String? = nil) {
        let selected = (0..<(clips.numberOfItems - 1)).contains(index) ? index + 1 : 0
        if clips.indexOfSelectedItem != selected {
            clips.selectItem(at: selected)
        }
        let tip = clips.selectedItem?.toolTip ?? "选择动画片段"
        if clips.toolTip != tip { clips.toolTip = tip }
        let seconds = duration.isFinite && duration > 0 ? Double(duration) : 0
        let note = message ?? ""
        let enabled = selected != 0 && seconds > 0 && note.isEmpty
        let pause = playing && enabled
        if showingPause != pause {
            showingPause = pause
            let title = pause ? "暂停动画" : "播放动画"
            play.image = NSImage(systemSymbolName: pause ? "pause.fill" : "play.fill", accessibilityDescription: title)
            play.toolTip = title
            play.setAccessibilityLabel(title)
        }
        if play.isEnabled != enabled {
            play.isEnabled = enabled
            slider.isEnabled = enabled
        }
        if status.stringValue != note || status.isHidden != note.isEmpty {
            status.stringValue = note
            status.toolTip = note.isEmpty ? nil : note
            status.isHidden = note.isEmpty
            slider.isHidden = !note.isEmpty
            clock.isHidden = !note.isEmpty
        }
        if !slider.trackingThumb {
            let upper = seconds > 0 ? seconds : 1
            if slider.maxValue != upper { slider.maxValue = upper }
            slider.doubleValue = time.isFinite ? min(seconds, max(0, Double(time))) : 0
        }
        display(time: slider.doubleValue, duration: seconds)
    }

    private func display(time: Double, duration: Double) {
        // Quantize both values together to avoid rounding short clips down to zero.
        let current = Int((min(time, 359999.99) * 100).rounded())
        let total = Int((min(duration, 359999.99) * 100).rounded())
        guard current != lastTime || total != lastDuration else { return }
        lastTime = current
        lastDuration = total
        func stamp(_ ticks: Int) -> String {
            String(format: "%d:%02d.%02d", ticks / 6000, ticks / 100 % 60, ticks % 100)
        }
        clock.stringValue = "\(stamp(current)) / \(stamp(total))"
    }

    @objc private func selectClip() { select?(clips.indexOfSelectedItem - 1) }
    @objc private func togglePlayback() { toggle?() }
    @objc private func scrub() {
        display(time: slider.doubleValue, duration: slider.maxValue)
        seek?(slider.floatValue)
    }
}
