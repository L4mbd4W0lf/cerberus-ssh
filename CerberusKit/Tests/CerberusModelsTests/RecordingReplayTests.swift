import Testing
import Foundation
@testable import CerberusModels

@MainActor
private final class ResizingSink: ReplaySink {
    /// Everything that happened, in order: "feed:abc", "resize:80x24", "reset".
    var calls: [String] = []
    func replayFeed(_ bytes: [UInt8]) { calls.append("feed:" + String(decoding: bytes, as: UTF8.self)) }
    func replayReset() { calls.append("reset") }
    func replayResize(columns: Int, rows: Int) { calls.append("resize:\(columns)x\(rows)") }
}

@MainActor
@Suite("Replay: a recorded resize")
struct ReplayResizeTests {
    private func events() -> [RecordingEvent] {
        [
            .resize(offsetMS: 0, columns: 80, rows: 24),
            .output(offsetMS: 0, bytes: Array("a".utf8)),
            .output(offsetMS: 100, bytes: Array("b".utf8)),
            .resize(offsetMS: 200, columns: 120, rows: 40),
            .output(offsetMS: 300, bytes: Array("c".utf8)),
        ]
    }

    @Test("Seeking replays the screen at the size it had, and resizes where the log did")
    func seekResizesInOrder() {
        let sink = ResizingSink()
        let player = ReplayPlayer(events: events(), initialSize: (80, 24))
        player.sink = sink
        player.seek(toMS: player.duration)
        #expect(sink.calls == ["reset", "resize:80x24", "resize:80x24", "feed:ab", "resize:120x40", "feed:c"],
                "output before the resize is drawn first, at the old size")
    }

    @Test("Seeking back to before the resize goes back to the old size")
    func seekBack() {
        let sink = ResizingSink()
        let player = ReplayPlayer(events: events(), initialSize: (80, 24))
        player.sink = sink
        player.seek(toMS: player.duration)
        sink.calls = []
        player.seek(toMS: 100)
        #expect(sink.calls.first == "reset" && sink.calls[1] == "resize:80x24")
        #expect(!sink.calls.contains("resize:120x40"))
    }

    @Test("Playing applies the resize when it is reached")
    func playResizes() async throws {
        let sink = ResizingSink()
        let player = ReplayPlayer(events: events(), initialSize: (80, 24))
        player.sink = sink
        player.speed = 0
        player.play()
        try await Task.sleep(for: .milliseconds(100))
        let order = sink.calls.filter { $0.hasPrefix("resize") || $0 == "feed:c" }
        #expect(order.last == "feed:c" && order.contains("resize:120x40"))
        #expect(sink.calls.firstIndex(of: "resize:120x40")! < sink.calls.firstIndex(of: "feed:c")!)
    }

    @Test("A log with only a resize still has the size, and a sink that cannot resize is fine")
    func defaultSink() {
        let sink = RecordingSink()
        let player = ReplayPlayer(events: events())
        player.sink = sink
        player.seek(toMS: player.duration)
        #expect(sink.text == "abc")
    }
}

@Suite("Searching a recorded session")
struct RecordingSearchTests {
    private func out(_ ms: UInt32, _ text: String) -> RecordingEvent { .output(offsetMS: ms, bytes: Array(text.utf8)) }

    @Test("Finds lines case-insensitively, with the moment each appeared")
    func finds() {
        let events = [
            out(0, "login: ok\r\n"),
            out(2_000, "Error: disk full\r\n"),
            out(2_100, "retrying\r\n"),
            out(9_000, "ERROR again\r\n"),
        ]
        let matches = RecordingSearch.find("error", in: events)
        #expect(matches.map(\.text) == ["Error: disk full", "ERROR again"])
        #expect(matches.map(\.line) == [1, 3])
        // The 7 s gap before the last line is cut to 1.5 s: 1.5 + 0.1 + 1.5.
        #expect(matches.map(\.timeMS) == [1_500, 3_100])
    }

    @Test("Case-sensitive search tells them apart")
    func caseSensitive() {
        let events = [out(0, "Error one\r\nerror two\r\n")]
        #expect(RecordingSearch.find("Error", in: events, caseSensitive: true).map(\.text) == ["Error one"])
    }

    @Test("Colour codes do not split a word, and a rewritten line counts as its last state")
    func ignoresEscapes() {
        let events = [
            out(0, "\u{1B}[31mfa\u{1B}[0mil\r\n"),
            out(100, "progress 10%\rprogress 99%\r\n"),
        ]
        #expect(RecordingSearch.find("fail", in: events).count == 1)
        #expect(RecordingSearch.find("99%", in: events).count == 1)
        #expect(RecordingSearch.find("10%", in: events).isEmpty)
    }

    @Test("A line split across two reads is found at the read that finished it")
    func splitAcrossReads() {
        let events = [out(0, "hello wor"), out(1_000, "ld\r\nnext\r\n")]
        let matches = RecordingSearch.find("world", in: events)
        #expect(matches.count == 1 && matches[0].timeMS == 1_000)
    }

    @Test("An empty query, input and no output find nothing")
    func nothing() {
        #expect(RecordingSearch.find("", in: [out(0, "x\r\n")]).isEmpty)
        #expect(RecordingSearch.find("x", in: [.input(offsetMS: 0, bytes: Array("x".utf8))]).isEmpty)
        #expect(RecordingSearch.find("x", in: []).isEmpty)
    }

    @Test("The line-by-line text agrees with the whole-text version")
    func linesAgree() {
        let bytes = Array("a\r\nb  \r\n\u{1B}[1mc\u{1B}[0m".utf8)
        let lines = ANSIText.lines(from: bytes)
        #expect(lines.map(\.text).joined(separator: "\n") == ANSIText.plain(from: bytes))
        #expect(lines.last?.endOffset == bytes.count)
    }
}
