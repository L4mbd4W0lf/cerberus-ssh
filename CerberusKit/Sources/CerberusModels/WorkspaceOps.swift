import Foundation

/// Reordering a tab bar by drag and drop.
public enum TabOrder {
    /// `ids` with `moved` taken out and put immediately before `target`, or at the end
    /// when `target` is nil or not present. Unknown `moved` leaves the order alone, and
    /// dropping a tab onto itself changes nothing.
    public static func moving<ID: Hashable>(_ ids: [ID], _ moved: ID, before target: ID?) -> [ID] {
        guard ids.contains(moved), moved != target else { return ids }
        var result = ids.filter { $0 != moved }
        if let target, let index = result.firstIndex(of: target) {
            result.insert(moved, at: index)
        } else {
            result.append(moved)
        }
        return result
    }
}

/// ⌘1…⌘9 tab switching, following the browser convention.
public enum TabShortcut {
    /// The tab index for ⌘`digit`: 1–8 select that tab, 9 always selects the last tab.
    /// `nil` when there is no such tab.
    public static func index(forDigit digit: Int, tabCount: Int) -> Int? {
        guard tabCount > 0, (1...9).contains(digit) else { return nil }
        if digit == 9 { return tabCount - 1 }
        return digit <= tabCount ? digit - 1 : nil
    }
}

/// Editing the tags of many hosts at once.
public enum TagEdit {
    /// Splits "a, b ,c" into trimmed, non-empty, de-duplicated tags (order kept).
    public static func parse(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// `existing` with `remove` taken out and `add` appended, without duplicates.
    /// Matching is case-insensitive, so "EU" removes "eu", and adding "eu" to a host
    /// that already has "EU" does nothing.
    public static func apply(to existing: [String], add: [String], remove: [String]) -> [String] {
        let removed = Set(remove.map { $0.lowercased() })
        var result = existing.filter { !removed.contains($0.lowercased()) }
        for tag in add where !result.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
            result.append(tag)
        }
        return result
    }
}

/// What to do when a tab that was being dragged is let go.
public enum TabDragOutcome: Equatable, Sendable {
    case nothing
    /// Give the tab a window of its own, where it was dropped.
    case openInNewWindow

    /// A tab dropped on one of our own views was handled by that view. Let go anywhere
    /// else outside the app it becomes a window. Let go over our own windows but not on
    /// something that takes it, it stays put. The one exception is a terminal window's only
    /// tab: moving it to a new window would just replace the window with an identical
    /// one, and the window can be moved by its title bar. The main window's only tab may be
    /// pulled out; the main window then shows its welcome screen.
    public static func decide(
        dropWasHandled: Bool, releasedOverAppWindow: Bool, tabsInSourceWindow: Int, sourceIsTerminalWindow: Bool
    ) -> TabDragOutcome {
        if dropWasHandled || releasedOverAppWindow { return .nothing }
        if sourceIsTerminalWindow && tabsInSourceWindow < 2 { return .nothing }
        return .openInNewWindow
    }
}

/// A tab's name, when the user has given it one instead of the automatic title.
public enum TabName {
    public static let maximumLength = 60

    /// The name to keep: trimmed, on one line, at most ``maximumLength`` characters. `nil`
    /// (an empty name) means "go back to the automatic title".
    public static func normalised(_ text: String) -> String? {
        let oneLine = text.components(separatedBy: .newlines).joined(separator: " ")
        let trimmed = oneLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(maximumLength)).trimmingCharacters(in: .whitespaces)
    }
}

/// Naming a copy of a host.
public enum CopyName {
    /// "web", then "web copy", "web copy 2", "web copy 3"…: the first not already in `existing`
    /// (compared without case). Copying a copy keeps one "copy" ("web copy" gives "web copy 2").
    public static func of(_ name: String, among existing: [String]) -> String {
        let taken = Set(existing.map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        var base = name.trimmingCharacters(in: .whitespaces)
        if base.isEmpty { base = "Host" }
        // "x copy" or "x copy 3" is copied as "x copy N", not "x copy copy".
        if let range = base.range(of: #" copy( \d+)?$"#, options: .regularExpression) {
            base = String(base[..<range.lowerBound])
        }
        let first = "\(base) copy"
        if !taken.contains(first.lowercased()) { return first }
        var number = 2
        while taken.contains("\(first) \(number)".lowercased()) { number += 1 }
        return "\(first) \(number)"
    }
}

/// Whether a host's key is one the user has already trusted, from the keys stored
/// for its `hostname:port`.
public enum HostTrust {
    public struct Key: Equatable, Sendable {
        public var keyType: String
        public var fingerprintSHA256: String
        public var addedAt: Date
        public var source: HostKeySource
        public var revoked: Bool

        public init(keyType: String, fingerprintSHA256: String, addedAt: Date, source: HostKeySource, revoked: Bool) {
            self.keyType = keyType; self.fingerprintSHA256 = fingerprintSHA256
            self.addedAt = addedAt; self.source = source; self.revoked = revoked
        }
    }

    public enum Status: Equatable, Sendable {
        /// No key is stored: the first connection asks the user to verify the server's.
        case unknown
        /// At least one stored key is trusted. Only these keys are accepted.
        case trusted([Key])
        /// Keys are stored but all have been revoked, so a connection is refused until one is restored.
        case revoked([Key])

        public var isTrusted: Bool { if case .trusted = self { true } else { false } }
    }

    /// Trusted keys first (and listed alone when there are any: a revoked key beside them is
    /// history, and does not make the host untrusted), newest first.
    public static func status(of keys: [Key]) -> Status {
        let sorted = keys.sorted { $0.addedAt > $1.addedAt }
        let trusted = sorted.filter { !$0.revoked }
        if !trusted.isEmpty { return .trusted(trusted) }
        return sorted.isEmpty ? .unknown : .revoked(sorted)
    }
}

/// Which sidebar folders are collapsed, as text that can be kept in the user defaults so the
/// sidebar opens as it was left.
public enum CollapsedFolders {
    public static func decode(_ text: String) -> Set<UUID> {
        Set(text.split(separator: ",").compactMap { UUID(uuidString: String($0).trimmingCharacters(in: .whitespaces)) })
    }

    /// Sorted, so the stored text does not change when nothing else did.
    public static func encode(_ ids: Set<UUID>) -> String {
        ids.map(\.uuidString).sorted().joined(separator: ",")
    }

    /// Forgets folders that no longer exist. With no folders to compare against (they may not
    /// have loaded yet) nothing is dropped.
    public static func pruned(_ ids: Set<UUID>, keeping existing: Set<UUID>) -> Set<UUID> {
        existing.isEmpty ? ids : ids.intersection(existing)
    }
}

/// Checks a port forward before it is saved.
public enum ForwardCheck {
    /// Why the forward cannot be saved, in words for the person entering it; `nil` when it is fine.
    public static func problem(
        kind: ForwardKind, bindAddress: String, bindPort: Int, destinationHost: String, destinationPort: Int
    ) -> String? {
        let address = bindAddress.trimmingCharacters(in: .whitespaces)
        if address.isEmpty { return "Say which address to listen on (127.0.0.1 keeps it to this Mac)." }
        // Remote forwards may use 0: the server then picks a free port. A local one needs a real port.
        let lowest = kind == .remote ? 0 : 1
        if bindPort < lowest || bindPort > 65_535 {
            return kind == .remote ? "The port must be 0 (the server chooses) or 1 to 65535." : "The port must be 1 to 65535."
        }
        if kind != .dynamic {
            if destinationHost.trimmingCharacters(in: .whitespaces).isEmpty { return "Say where connections should go." }
            if destinationPort < 1 || destinationPort > 65_535 { return "The destination port must be 1 to 65535." }
        }
        return nil
    }

    /// Whether `address` is only reachable from the machine itself.
    public static func isLoopback(_ address: String) -> Bool {
        let value = address.trimmingCharacters(in: .whitespaces).lowercased()
        return value == "127.0.0.1" || value == "localhost" || value == "::1" || value.hasPrefix("127.")
    }

    /// A caution about who can use the forward, or `nil`.
    public static func caution(kind: ForwardKind, bindAddress: String) -> String? {
        guard !isLoopback(bindAddress) else { return nil }
        switch kind {
        case .local, .dynamic:
            return "Anyone who can reach this Mac on that address can use the tunnel."
        case .remote:
            return "The server only listens on addresses other than its own if it has GatewayPorts set; otherwise it listens on 127.0.0.1 regardless."
        }
    }

    /// A one-line description of what the forward does, in plain words.
    public static func explanation(
        kind: ForwardKind, bindAddress: String, bindPort: Int, destinationHost: String, destinationPort: Int
    ) -> String {
        let port = bindPort == 0 ? "a port the server chooses" : "port \(bindPort)"
        switch kind {
        case .local:
            return "Listens on \(bindAddress), port \(bindPort), on this Mac. Each connection goes through the server to \(destinationHost):\(destinationPort)."
        case .dynamic:
            return "A SOCKS5 proxy on \(bindAddress), port \(bindPort), on this Mac. Programs that use it reach whatever they ask for through the server."
        case .remote:
            return "Makes the server listen on \(bindAddress), \(port). Each connection to it comes back through here to \(destinationHost):\(destinationPort), on this Mac or its network."
        }
    }
}

/// What a session should do when its host's forwards change (a forward was added, edited,
/// switched on or off, or deleted).
public enum ForwardSync {
    public struct Item: Equatable, Sendable {
        public var id: UUID
        public var isEnabled: Bool
        public var autoStart: Bool
        public init(id: UUID, isEnabled: Bool, autoStart: Bool) { self.id = id; self.isEnabled = isEnabled; self.autoStart = autoStart }
    }

    /// - Returns: the forwards to stop (running, but now gone or switched off) and to start
    ///   (switched on or added just now, set to start by themselves, while the session is up).
    ///   A forward the user stopped by hand is left stopped: it is only started when it
    ///   *becomes* enabled.
    public static func changes(
        old: [Item], new: [Item], running: Set<UUID>, isSessionLive: Bool
    ) -> (stop: [UUID], start: [UUID]) {
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let after = Dictionary(new.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        let stop = running.filter { after[$0]?.isEnabled != true }.sorted { $0.uuidString < $1.uuidString }
        guard isSessionLive else { return (stop, []) }
        let start = new.filter { item in
            item.isEnabled && item.autoStart && !running.contains(item.id) && before[item.id]?.isEnabled != true
        }.map(\.id)
        return (stop, start)
    }
}
