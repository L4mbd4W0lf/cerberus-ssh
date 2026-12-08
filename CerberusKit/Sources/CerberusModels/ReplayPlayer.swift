import Foundation

/// Where a replay draws its output. The viewer's terminal view conforms; tests use a fake.
@MainActor
public protocol ReplaySink: AnyObject {
    func replayFeed(_ bytes: [UInt8])
    /// Clear the screen and all state, ready to replay from the start.
    func replayReset()
    /// The recorded terminal changed size. Optional: a sink that cannot resize ignores it.
    func replayResize(columns: Int, rows: Int)
}

public extension ReplaySink {
    func replayResize(columns: Int, rows: Int) {}
}

/// Plays a recorded session back: at its recorded speed with long pauses shortened,
/// faster, or instantly, with pause and seek.
///
/// Seeking resets the sink and re-feeds everything up to that moment, because a terminal cannot
/// be wound backwards.
@MainActor
public final class ReplayPlayer {
    public weak var sink: (any ReplaySink)?
    /// Called whenever position or play state changes, so a view can refresh.
    public var onChange: (() -> Void)?

    public private(set) var isPlaying = false
    /// Position on the compressed timeline, in milliseconds.
    public private(set) var position: UInt32 = 0
    /// 1 is the recorded speed; larger is faster; 0 plays instantly.
    public var speed: Double = 1

    public let duration: UInt32

    private enum Step {
        case output([UInt8])
        case resize(columns: Int, rows: Int)
    }

    private let steps: [(time: UInt32, step: Step)]
    private let initialSize: (columns: Int, rows: Int)?
    private var index = 0
    private var task: Task<Void, Never>?

    /// `initialSize` is the size the log was started at (its header); a replay returns to it on
    /// every restart or seek, and each recorded resize after that is applied as it is reached.
    public init(events: [RecordingEvent], maxGapMS: UInt32 = 1_500, initialSize: (columns: Int, rows: Int)? = nil) {
        let times = ReplayTimeline.compressed(events, maxGapMS: maxGapMS)
        var steps: [(time: UInt32, step: Step)] = []
        for (event, time) in zip(events, times) {
            switch event {
            case .output(_, let bytes): steps.append((time, .output(bytes)))
            case .resize(_, let columns, let rows): steps.append((time, .resize(columns: columns, rows: rows)))
            case .input, .inputRedacted: break
            }
        }
        self.steps = steps
        self.initialSize = initialSize
        // The replay ends with the last thing it shows, not with an unseen keystroke after it.
        self.duration = steps.last?.time ?? 0
    }

    public var isAtEnd: Bool { index >= steps.count }

    public func play() {
        guard !isPlaying else { return }
        if isAtEnd { restartPosition() }
        isPlaying = true
        onChange?()

        task = Task { [weak self] in
            while let self, self.isPlaying, !self.isAtEnd {
                let next = self.steps[self.index]
                if self.speed > 0 {
                    let wait = Double(next.time &- self.position) / 1000 / self.speed
                    if wait > 0 {
                        try? await Task.sleep(for: .seconds(wait))
                        if Task.isCancelled || !self.isPlaying { return }
                    }
                }
                switch next.step {
                case .output(let bytes): self.sink?.replayFeed(bytes)
                case .resize(let columns, let rows): self.sink?.replayResize(columns: columns, rows: rows)
                }
                self.position = next.time
                self.index += 1
                self.onChange?()
                // Instant playback still has to let the UI breathe.
                if self.speed == 0, self.index % 64 == 0 { await Task.yield() }
            }
            guard let self else { return }
            self.isPlaying = false
            self.onChange?()
        }
    }

    public func pause() {
        isPlaying = false
        task?.cancel()
        task = nil
        onChange?()
    }

    public func restart() {
        pause()
        restartPosition()
        play()
    }

    /// Jumps to `milliseconds` on the compressed timeline, showing everything up to it.
    public func seek(toMS milliseconds: UInt32) {
        let wasPlaying = isPlaying
        pause()
        let target = min(milliseconds, duration)
        resetSink()
        var count = 0
        var batch: [UInt8] = []
        for item in steps where item.time <= target {
            switch item.step {
            case .output(let bytes):
                batch += bytes
            case .resize(let columns, let rows):
                // Output recorded before a resize has to be drawn at the old size.
                if !batch.isEmpty { sink?.replayFeed(batch); batch = [] }
                sink?.replayResize(columns: columns, rows: rows)
            }
            count += 1
        }
        if !batch.isEmpty { sink?.replayFeed(batch) }
        index = count
        position = target
        onChange?()
        if wasPlaying { play() }
    }

    private func resetSink() {
        sink?.replayReset()
        if let initialSize { sink?.replayResize(columns: initialSize.columns, rows: initialSize.rows) }
    }

    private func restartPosition() {
        resetSink()
        index = 0
        position = 0
    }
}
