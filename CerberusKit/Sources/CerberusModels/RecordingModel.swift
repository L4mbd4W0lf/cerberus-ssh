import Foundation

/// One thing that happened in a recorded session.
public enum RecordingEvent: Equatable, Sendable {
    /// Bytes the server sent, escape sequences included.
    case output(offsetMS: UInt32, bytes: [UInt8])
    /// Bytes the user sent. Only recorded when the host's "record input" is on.
    case input(offsetMS: UInt32, bytes: [UInt8])
    /// Input that was typed while a secret was being asked for, and so was not recorded.
    case inputRedacted(offsetMS: UInt32, byteCount: Int)
    case resize(offsetMS: UInt32, columns: Int, rows: Int)

    public var offsetMS: UInt32 {
        switch self {
        case .output(let t, _), .input(let t, _), .inputRedacted(let t, _), .resize(let t, _, _): t
        }
    }
}

/// Who and what a recording is of. Stored (encrypted) in the recording itself.
public struct RecordingMeta: Codable, Equatable, Sendable {
    public var hostName: String
    public var hostname: String
    public var username: String
    public var startedAt: Date
    public var columns: Int
    public var rows: Int
    public var terminalType: String
    public var recordsInput: Bool

    public init(
        hostName: String, hostname: String, username: String, startedAt: Date = Date(),
        columns: Int = 80, rows: Int = 24, terminalType: String = "xterm-256color", recordsInput: Bool = false
    ) {
        self.hostName = hostName
        self.hostname = hostname
        self.username = username
        self.startedAt = startedAt
        self.columns = columns
        self.rows = rows
        self.terminalType = terminalType
        self.recordsInput = recordsInput
    }
}

/// A decoded recording.
public struct RecordingContents: Equatable, Sendable {
    public var meta: RecordingMeta
    public var events: [RecordingEvent]
    /// False when the recording ends without its closing marker: the app quit or crashed mid-session.
    /// What was written before that is still intact and readable.
    public var isComplete: Bool

    public init(meta: RecordingMeta, events: [RecordingEvent], isComplete: Bool) {
        self.meta = meta
        self.events = events
        self.isComplete = isComplete
    }

    public var duration: TimeInterval { Double(events.last?.offsetMS ?? 0) / 1000 }
}

// MARK: - Keeping secrets out of input recordings

/// Decides which typed input may be written to a recording.
///
/// Whether the remote terminal is echoing is not visible to a client, so this watches the
/// *output* for a password-like prompt ("Password:", "[sudo] password for x:", "Verification
/// code:") and withholds everything typed until the next Return. It is a heuristic and errs
/// towards withholding; it cannot catch a secret typed into a prompt that does not look like one.
public struct InputRedactor: Sendable {
    private var recentOutput = ""
    private var isWithholding = false

    public init() {}

    /// Whether input is currently being withheld.
    public var isSuppressing: Bool { isWithholding }

    /// Feed everything the server sends.
    public mutating func observeOutput(_ bytes: [UInt8]) {
        // Only the tail matters, and only its last line.
        recentOutput += ANSIText.plain(from: bytes)
        if recentOutput.count > 400 { recentOutput = String(recentOutput.suffix(400)) }
        let lastLine = recentOutput.split(whereSeparator: \.isNewline).last.map(String.init) ?? recentOutput
        if Self.looksLikeSecretPrompt(lastLine) { isWithholding = true }
    }

    /// Filters typed input: returns what may be recorded, and how many bytes were withheld.
    public mutating func filterInput(_ bytes: [UInt8]) -> (recordable: [UInt8], withheld: Int) {
        guard isWithholding else { return (bytes, 0) }
        // Everything up to and including the first Return is the secret; whatever follows
        // it is ordinary input again.
        if let end = bytes.firstIndex(where: { $0 == 0x0D || $0 == 0x0A }) {
            isWithholding = false
            recentOutput = ""
            return (Array(bytes[(end + 1)...]), end + 1)
        }
        return ([], bytes.count)
    }

    /// A question that is asking for something secret.
    static func looksLikeSecretPrompt(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces).lowercased()
        guard trimmed.hasSuffix(":") || trimmed.hasSuffix("?") else { return false }
        let words = ["password", "passphrase", "passcode", "verification code", "one-time", "otp", "token", "pin"]
        return words.contains { trimmed.contains($0) }
    }
}

// MARK: - Retention

/// Which recordings to delete to respect the retention settings.
public enum RecordingRetention {
    public struct Entry: Equatable, Sendable {
        public var id: String
        public var modified: Date
        public var size: Int
        public init(id: String, modified: Date, size: Int) {
            self.id = id; self.modified = modified; self.size = size
        }
    }

    /// Entries older than `maxAgeDays` (0 keeps forever), then, if the rest still exceed
    /// `maxTotalBytes` (0 means no cap), the oldest until they fit.
    public static func expired(
        _ entries: [Entry], now: Date = Date(), maxAgeDays: Int, maxTotalBytes: Int
    ) -> [String] {
        var doomed: [String] = []
        var remaining = entries

        if maxAgeDays > 0 {
            let cutoff = now.addingTimeInterval(-Double(maxAgeDays) * 86_400)
            doomed += remaining.filter { $0.modified < cutoff }.map(\.id)
            remaining.removeAll { $0.modified < cutoff }
        }
        if maxTotalBytes > 0 {
            var total = remaining.reduce(0) { $0 + $1.size }
            for entry in remaining.sorted(by: { $0.modified < $1.modified }) where total > maxTotalBytes {
                doomed.append(entry.id)
                total -= entry.size
            }
        }
        return doomed
    }
}
