import Foundation

/// Reduces terminal output to plain text.
public enum ANSIText {
    /// The text a person would have seen: escape sequences removed, backspace and carriage
    /// return honoured (so a progress bar that rewrites its line leaves only its last state),
    /// and trailing spaces trimmed.
    public static func plain(from bytes: [UInt8]) -> String {
        let (lines, _) = scan(bytes)
        var out: [UInt8] = []
        for (index, text) in lines.enumerated() {
            out += text
            if index < lines.count - 1 { out.append(0x0A) }
        }
        // Keep a final newline if the output had one.
        if bytes.last == 0x0A { out.append(0x0A) }
        return String(decoding: out, as: UTF8.self)
    }

    /// The same text a line at a time, with where in `bytes` each line was finished (the count of
    /// bytes read when its newline arrived, or all of them for a last line with none).
    public static func lines(from bytes: [UInt8]) -> [(text: String, endOffset: Int)] {
        let (lines, ends) = scan(bytes)
        return zip(lines, ends).map { (String(decoding: $0, as: UTF8.self), $1) }
    }

    private static func scan(_ bytes: [UInt8]) -> (lines: [[UInt8]], ends: [Int]) {
        var ends: [Int] = []
        var consumed = 0
        var lines: [[UInt8]] = []
        var line: [UInt8] = []
        var column = 0

        enum State { case ground, escape, csi, string, stringEscape, charset }
        var state = State.ground

        func put(_ byte: UInt8) {
            if column < line.count { line[column] = byte } else { line.append(byte) }
            column += 1
        }
        func endLine() {
            while line.last == 0x20 { line.removeLast() }
            lines.append(line)
            ends.append(consumed)
            line = []
            column = 0
        }

        for byte in bytes {
            consumed += 1
            switch state {
            case .ground:
                switch byte {
                case 0x1B: state = .escape
                case 0x0A: endLine()
                case 0x0D: column = 0
                case 0x08: column = max(0, column - 1)
                case 0x09:
                    let next = (column / 8 + 1) * 8
                    while column < next { put(0x20) }
                case 0..<0x20, 0x7F: break
                default: put(byte)
                }
            case .escape:
                switch byte {
                case 0x5B: state = .csi                       // [
                case 0x5D, 0x50, 0x58, 0x5E, 0x5F: state = .string   // ] P X ^ _
                case 0x28, 0x29, 0x2A, 0x2B: state = .charset  // ( ) * +
                default: state = .ground                      // two-byte sequence
                }
            case .csi:
                if (0x40...0x7E).contains(byte) { state = .ground }
            case .charset:
                state = .ground
            case .string:
                if byte == 0x07 { state = .ground } else if byte == 0x1B { state = .stringEscape }
            case .stringEscape:
                state = byte == 0x5C ? .ground : .string
            }
        }
        if !line.isEmpty { endLine() }
        return (lines, ends)
    }

    /// The whole session's output as text.
    public static func plainText(of events: [RecordingEvent]) -> String {
        var bytes: [UInt8] = []
        for case .output(_, let chunk) in events { bytes += chunk }
        return plain(from: bytes)
    }
}

/// Finds text in a recorded session: which lines of what was shown contain it, and
/// the moment on the replay timeline when each appeared.
public enum RecordingSearch {
    public struct Match: Equatable, Sendable {
        public let line: Int
        public let text: String
        /// Position on the compressed replay timeline, in milliseconds: seeking here shows the line.
        public let timeMS: UInt32
    }

    /// Lines of the session's output that contain `query` (case-insensitive unless
    /// `caseSensitive`), in order. An empty query matches nothing. Text is what ``ANSIText``
    /// makes of the output, so colour codes never split a word and a rewritten progress line
    /// counts as its last state.
    public static func find(
        _ query: String, in events: [RecordingEvent], caseSensitive: Bool = false, maxGapMS: UInt32 = 1_500
    ) -> [Match] {
        guard !query.isEmpty else { return [] }
        let times = ReplayTimeline.compressed(events, maxGapMS: maxGapMS)
        var bytes: [UInt8] = []
        var chunkEnds: [(end: Int, time: UInt32)] = []
        for (event, time) in zip(events, times) {
            if case .output(_, let chunk) = event {
                bytes += chunk
                chunkEnds.append((bytes.count, time))
            }
        }
        let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        var matches: [Match] = []
        var chunk = 0
        for (number, line) in ANSIText.lines(from: bytes).enumerated() {
            guard line.text.range(of: query, options: options) != nil else { continue }
            // The line was finished by the first chunk that reaches its end offset.
            while chunk < chunkEnds.count - 1, chunkEnds[chunk].end < line.endOffset { chunk += 1 }
            matches.append(Match(line: number, text: line.text, timeMS: chunkEnds.isEmpty ? 0 : chunkEnds[chunk].time))
        }
        return matches
    }
}

/// Decodes a byte stream to text one chunk at a time without splitting a multi-byte character
/// across two chunks (a recorded read can end in the middle of one).
public struct UTF8Chunker: Sendable {
    private var pending: [UInt8] = []
    public init() {}

    public mutating func feed(_ bytes: [UInt8]) -> String {
        var data = pending + bytes
        pending = []

        // Hold back an incomplete trailing sequence (at most three bytes).
        var cut = data.count
        var back = 0
        while cut > 0, back < 4 {
            let byte = data[cut - 1]
            back += 1
            if byte & 0b1100_0000 == 0b1000_0000 { cut -= 1; continue }       // continuation byte
            let needed = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
            if needed > back { cut -= 1 } else { cut = data.count }
            break
        }
        if cut < data.count {
            pending = Array(data[cut...])
            data = Array(data[..<cut])
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// asciinema's `.cast` v2 format, so a session can be replayed or shared with standard tools.
public enum AsciicastExport {
    public static func render(_ recording: RecordingContents) -> String {
        let header: [String: Any] = [
            "version": 2,
            "width": recording.meta.columns,
            "height": recording.meta.rows,
            "timestamp": Int(recording.meta.startedAt.timeIntervalSince1970),
            "title": "\(recording.meta.username)@\(recording.meta.hostname)",
            "env": ["TERM": recording.meta.terminalType],
        ]

        var lines: [String] = [json(header)]
        var output = UTF8Chunker()
        var input = UTF8Chunker()

        for event in recording.events {
            let time = Double(event.offsetMS) / 1000
            switch event {
            case .output(_, let bytes):
                let text = output.feed(bytes)
                if !text.isEmpty { lines.append(json([time, "o", text])) }
            case .input(_, let bytes):
                let text = input.feed(bytes)
                if !text.isEmpty { lines.append(json([time, "i", text])) }
            case .resize(_, let columns, let rows):
                lines.append(json([time, "r", "\(columns)x\(rows)"]))
            case .inputRedacted:
                break   // withheld on purpose; nothing to export
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func json(_ value: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

/// Compresses long pauses so a replay doesn't sit idle.
public enum ReplayTimeline {
    /// Each event's playback time in milliseconds, with any gap longer than `maxGapMS` cut down
    /// to that length. Order is preserved and times never go backwards.
    public static func compressed(_ events: [RecordingEvent], maxGapMS: UInt32 = 1_500) -> [UInt32] {
        var result: [UInt32] = []
        var previous: UInt32 = 0
        var clock: UInt32 = 0
        for event in events {
            let time = max(event.offsetMS, previous)
            clock &+= min(time - previous, maxGapMS)
            previous = time
            result.append(clock)
        }
        return result
    }
}
