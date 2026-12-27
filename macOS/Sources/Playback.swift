import AppKit
import Metal

/// Drive only the visible preview. Loading a different take cancels outstanding
/// work and drops its keyframes. No timers are needed while paused or static.
@MainActor final class Playback {
    let bar: PlaybackBar
    private let scene: Scene
    private let motion: ModelMotion
    private let repaint: () -> Void
    private var loader: Task<Take, Error>?
    private var producer: Task<PosedFrame, Error>?
    private var take: Take?
    private var timer: Timer?
    private var selection = -1
    private var playing = false
    private var seconds: Float = 0
    private var last = 0.0
    private var suspended = false
    private var requested: Float?

    init(_ scene: Scene, _ motion: ModelMotion, repaint: @escaping () -> Void) {
        self.scene = scene
        self.motion = motion
        self.repaint = repaint
        bar = PlaybackBar(names: motion.names)
        bar.select = { [weak self] in self?.select($0) }
        bar.toggle = { [weak self] in self?.toggle() }
        bar.seek = { [weak self] in self?.seek($0) }
    }

    func start() {
        if let index = motion.preferred { select(index) }
    }

    func suspend(_ value: Bool) {
        suspended = value
        syncClock()
    }

    func stop() {
        playing = false
        syncClock()
        loader?.cancel()
        loader = nil
        producer?.cancel()
        producer = nil
        requested = nil
        take = nil
        try? scene.display(nil)
        seconds = 0
    }

    deinit {
        timer?.invalidate()
        loader?.cancel()
        producer?.cancel()
    }

    private func select(_ index: Int) {
        stop()
        selection = index
        repaint()
        guard motion.names.indices.contains(index) else { update(); return }
        update("正在读取动作…")
        let device = scene.gpu.device, basis = scene.home.basis, source = motion
        let job = Task.detached(priority: .userInitiated) {
            try autoreleasepool { try Take(clip: source.load(index), basis: basis, device: device) }
        }
        loader = job
        Task { [weak self] in
            let result = await job.result
            guard let self, !job.isCancelled else { return }
            self.loader = nil
            switch result {
            case .success(let take):
                self.take = take
                self.playing = take.clip.duration > 0
                self.seek(0)
                self.syncClock()
            case .failure(let error): self.failed(error)
            }
        }
    }

    private func failed(_ error: Error) {
        stop()
        repaint()
        update("此动作无法播放，请选择其他片段")
        lookLog.error("Motion: \(error.localizedDescription, privacy: .private)")
    }

    private func update(_ message: String? = nil) {
        bar.update(index: selection, playing: playing, time: seconds, duration: take?.clip.duration ?? 0, message: message)
    }

    private func toggle() {
        guard let take, take.clip.duration > 0 else { return }
        playing.toggle()
        syncClock()
        update()
    }

    private func syncClock() {
        timer?.invalidate()
        timer = nil
        guard playing, !suspended else { return }
        last = ProcessInfo.processInfo.systemUptime
        let tick = Timer(timeInterval: 1.0/30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.advance() }
        }
        timer = tick
        RunLoop.main.add(tick, forMode: .common)
    }

    private func advance() {
        guard let take, playing, take.clip.duration > 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        defer { last = now }
        guard let window = bar.window, !window.isMiniaturized, !bar.isHiddenOrHasHiddenAncestor,
              !bar.isScrubbing else { return }
        seconds = (seconds + Float(min(0.2, now-last))).truncatingRemainder(dividingBy: take.clip.duration)
        request(seconds)
    }

    private func seek(_ value: Float) {
        guard let take else { return }
        last = ProcessInfo.processInfo.systemUptime
        seconds = max(0, min(value,take.clip.duration))
        request(seconds)
    }

    private func request(_ time: Float) {
        guard let take else { return }
        guard producer == nil else { requested = time; return }
        let job = Task.detached(priority: .userInitiated) {
            try autoreleasepool { try take.render(at: time) }
        }
        producer = job
        Task { [weak self] in
            let result = await job.result
            guard let self, !job.isCancelled else { return }
            self.producer = nil
            do {
                try self.scene.display(result.get())
                self.repaint()
                self.update()
                if let pending = self.requested {
                    self.requested = nil
                    self.request(pending)
                }
            } catch { self.failed(error) }
        }
    }
}
