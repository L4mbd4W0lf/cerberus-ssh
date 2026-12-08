import Foundation

/// Reads OpenSSH client configuration (`~/.ssh/config`) for the one-time import.
///
/// It follows OpenSSH's rules where they matter for an import: for each concrete host name
/// the *first* value found for an option wins, across every `Host` block whose patterns match
/// it, in file order, so a `Host *` block at the end supplies defaults. `IdentityFile` is the
/// exception and accumulates. `Include` is followed. `Match` blocks are skipped, because what
/// they match depends on the moment of connecting.
public enum SSHConfigParser {
    public struct Forward: Sendable, Equatable {
        public var kind: ForwardKind
        public var bindAddress: String
        public var bindPort: Int
        public var destinationHost: String?
        public var destinationPort: Int?
    }

    /// One entry of a `ProxyJump` list: `[user@]host[:port]`.
    public struct JumpRef: Sendable, Equatable {
        public var user: String?
        public var host: String
        public var port: Int?
    }

    public struct Host: Sendable, Equatable {
        /// The name after `Host`, which is what `ssh <alias>` uses.
        public var alias: String
        public var hostname: String
        public var user: String?
        public var port: Int
        public var identityFiles: [String] = []
        public var jumps: [JumpRef] = []
        public var forwards: [Forward] = []
        public var keepAliveInterval: Int?
        public var compression: Bool?
        public var forwardAgent: Bool?
        public var remoteCommand: String?
        public var environment: [String: String] = [:]
        /// Set when the host is reached with a `ProxyCommand` that is not the plain `ssh -W %h:%p jump` form, which can't be imported.
        public var proxyCommand: String?
        /// Set when the `ProxyCommand` was `ssh -W %h:%p <jump>` and has been turned into a jump host (in ``jumps``).
        public var proxyCommandBecameJump = false
    }

    public struct Result: Sendable, Equatable {
        public var hosts: [Host] = []
        /// `Host` blocks made only of patterns (`Host *`, `Host *.corp`): used as defaults, not imported.
        public var patternBlocks = 0
        /// `Match` blocks, which are skipped.
        public var matchBlocks = 0
        /// `Include` lines that matched nothing readable.
        public var unresolvedIncludes = 0
        /// Options that were read but have no equivalent here, by name, with how many times.
        public var ignoredOptions: [String: Int] = [:]
    }

    /// `includes` turns an `Include` pattern into the text of each file it names.
    public static func parse(_ text: String, includes: (String) -> [String]? = { _ in nil }) -> Result {
        var result = Result()
        var lines: [Line] = []
        flatten(text, includes: includes, depth: 0, into: &lines, result: &result)

        // Split into blocks. Lines before the first Host belong to a block that matches everything.
        struct Block { var patterns: [String]?; var options: [(key: String, value: String)] = []; var isMatch = false }
        var blocks = [Block(patterns: nil)]
        for line in lines {
            switch line.key {
            case "host":
                blocks.append(Block(patterns: line.values))
            case "match":
                blocks.append(Block(patterns: nil, isMatch: true))
                result.matchBlocks += 1
            default:
                blocks[blocks.count - 1].options.append((line.key, line.rawValue))
            }
        }

        var aliases: [String] = []
        for block in blocks {
            guard let patterns = block.patterns else { continue }
            if patterns.allSatisfy({ isPattern($0) }) { result.patternBlocks += 1 }
            for p in patterns where !isPattern(p) && !aliases.contains(p) { aliases.append(p) }
        }

        let applicable = blocks.filter { !$0.isMatch }
        for alias in aliases {
            var host = Host(alias: alias, hostname: alias, user: nil, port: 22)
            var seen = Set<String>()
            var ignored: [String: Int] = [:]
            for block in applicable where matches(alias, block.patterns) {
                for (key, value) in block.options {
                    let first = seen.insert(key).inserted
                    switch key {
                    case "identityfile": host.identityFiles.append(value)
                    case "localforward", "remoteforward", "dynamicforward":
                        if let f = forward(key, value) { host.forwards.append(f) }
                    case _ where !first: continue
                    case "hostname": host.hostname = value
                    case "user": host.user = value
                    case "port": if let p = Int(value), (1...65535).contains(p) { host.port = p }
                    case "proxyjump":
                        host.jumps = value.lowercased() == "none" ? [] : value.split(separator: ",").compactMap { jumpRef(String($0)) }
                    case "proxycommand":
                        if value.lowercased() == "none" {
                            host.proxyCommand = nil
                        } else if host.jumps.isEmpty, let jump = jumpRef(fromProxyCommand: value) {
                            host.jumps = [jump]
                            host.proxyCommandBecameJump = true
                        } else {
                            host.proxyCommand = value
                        }
                    case "serveraliveinterval": host.keepAliveInterval = Int(value)
                    case "compression": host.compression = yesNo(value)
                    case "forwardagent": host.forwardAgent = yesNo(value)
                    case "remotecommand": host.remoteCommand = value
                    case "setenv":
                        for pair in splitWords(value) {
                            if let eq = pair.firstIndex(of: "=") { host.environment[String(pair[..<eq])] = String(pair[pair.index(after: eq)...]) }
                        }
                    default: ignored[key, default: 0] += 1
                    }
                }
            }
            // Tokens like %h in a HostName are left as they are by OpenSSH only for %h itself.
            host.hostname = host.hostname.replacingOccurrences(of: "%h", with: alias)
            for (k, n) in ignored { result.ignoredOptions[k, default: 0] += n }
            result.hosts.append(host)
        }
        return result
    }

    // MARK: Lines

    struct Line { var key: String; var values: [String]; var rawValue: String }

    private static let maxIncludeDepth = 8

    private static func flatten(
        _ text: String, includes: (String) -> [String]?, depth: Int, into lines: inout [Line], result: inout Result
    ) {
        for raw in text.split(whereSeparator: \.isNewline) {
            guard let line = tokenise(String(raw)) else { continue }
            if line.key == "include" {
                var found = false
                if depth < maxIncludeDepth {
                    for pattern in line.values {
                        if let texts = includes(pattern), !texts.isEmpty {
                            found = true
                            for t in texts { flatten(t, includes: includes, depth: depth + 1, into: &lines, result: &result) }
                        }
                    }
                }
                if !found { result.unresolvedIncludes += 1 }
                continue
            }
            lines.append(line)
        }
    }

    /// `Keyword value`, `Keyword=value` or `Keyword = value`, with quotes and `#` comments.
    static func tokenise(_ raw: String) -> Line? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
        guard let split = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "=" }) else { return nil }
        let key = String(trimmed[..<split]).lowercased()
        var rest = String(trimmed[split...]).trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("=") { rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces) }
        let words = splitWords(rest)
        guard !words.isEmpty else { return nil }
        // A value that is one quoted string keeps its inner spaces; otherwise it is the text as written.
        let rawValue = rest.hasPrefix("\"") && words.count == 1 ? words[0] : stripComment(rest)
        return Line(key: key, values: words, rawValue: rawValue)
    }

    private static func stripComment(_ text: String) -> String {
        var inQuote = false
        for (i, c) in zip(text.indices, text) {
            if c == "\"" { inQuote.toggle() }
            if c == "#", !inQuote, i == text.startIndex || text[text.index(before: i)] == " " {
                return String(text[..<i]).trimmingCharacters(in: .whitespaces)
            }
        }
        return text
    }

    /// Splits on spaces, honouring double quotes, and stops at an unquoted `#` comment.
    static func splitWords(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var inQuote = false
        var started = false
        for c in text {
            if c == "\"" { inQuote.toggle(); started = true; continue }
            if !inQuote, c == "#", !started { break }
            if !inQuote, c == " " || c == "\t" {
                if started { words.append(current); current = ""; started = false }
                continue
            }
            current.append(c)
            started = true
        }
        if started { words.append(current) }
        return words
    }

    // MARK: Matching

    static func isPattern(_ s: String) -> Bool { s.contains("*") || s.contains("?") || s.hasPrefix("!") }

    /// `Host` patterns as OpenSSH reads them: any positive match, and no negated one.
    static func matches(_ alias: String, _ patterns: [String]?) -> Bool {
        guard let patterns else { return true }  // the part of the file before any Host line
        var matched = false
        for p in patterns {
            if p.hasPrefix("!") { if glob(String(p.dropFirst()), alias) { return false } }
            else if glob(p, alias) { matched = true }
        }
        return matched
    }

    static func glob(_ pattern: String, _ text: String) -> Bool {
        let p = Array(pattern.lowercased()), t = Array(text.lowercased())
        var pi = 0, ti = 0, star = -1, mark = 0
        while ti < t.count {
            if pi < p.count, p[pi] == "?" || p[pi] == t[ti] { pi += 1; ti += 1 }
            else if pi < p.count, p[pi] == "*" { star = pi; mark = ti; pi += 1 }
            else if star >= 0 { pi = star + 1; mark += 1; ti = mark }
            else { return false }
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }

    // MARK: Values

    private static func yesNo(_ v: String) -> Bool? {
        switch v.lowercased() { case "yes", "true": true; case "no", "false": false; default: nil }
    }

    /// `ssh [options] -W %h:%p [user@]jump`, the old way of writing a jump host, as the jump host it means. Other
    /// commands (`nc`, `connect-proxy`, a script) are not recognised and return nil. Options that do not change
    /// where the connection goes (`-q`, `-T`, `-x`, `-a`, `-o …`, `-i file`, `-F file`) are allowed and ignored;
    /// `-p port` and `-l user` apply to the jump host.
    static func jumpRef(fromProxyCommand command: String) -> JumpRef? {
        let words = splitWords(command)
        guard let program = words.first, program == "ssh" || program.hasSuffix("/ssh") else { return nil }
        var user: String?, port: Int?, destination: String?
        var forwardsStdio = false
        var i = 1
        while i < words.count {
            let word = words[i]
            func argument() -> String? { i += 1; return i < words.count ? words[i] : nil }
            if word == "-W" {
                guard let target = argument(), target == "%h:%p" else { return nil }
                forwardsStdio = true
            } else if word == "-p" {
                guard let value = argument(), let p = Int(value) else { return nil }
                port = p
            } else if word == "-l" {
                guard let value = argument() else { return nil }
                user = value
            } else if ["-o", "-i", "-F", "-b", "-c", "-E", "-S"].contains(word) {
                if argument() == nil { return nil }
            } else if word.hasPrefix("-") {
                // -q -T -x -a -v and the like take nothing; one that takes a value (-L, -R, -D, -J, -w) is not a plain jump.
                if let flag = word.dropFirst().first, "LRDJwOQ".contains(flag) { return nil }
            } else if destination == nil {
                destination = word
            } else {
                return nil   // a remote command after the host: not a plain jump
            }
            i += 1
        }
        guard forwardsStdio, let destination, var ref = jumpRef(destination) else { return nil }
        if ref.user == nil { ref.user = user }
        if ref.port == nil { ref.port = port }
        return ref
    }

    static func jumpRef(_ text: String) -> JumpRef? {
        var s = text.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }
        var user: String?
        if let at = s.lastIndex(of: "@") { user = String(s[..<at]); s = String(s[s.index(after: at)...]) }
        var port: Int?
        if let colon = s.lastIndex(of: ":"), !s.hasPrefix("["), let p = Int(s[s.index(after: colon)...]) {
            port = p; s = String(s[..<colon])
        }
        guard !s.isEmpty else { return nil }
        return JumpRef(user: user, host: s.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), port: port)
    }

    /// `[bind:]port host:port` for -L/-R, `[bind:]port` for -D.
    static func forward(_ key: String, _ value: String) -> Forward? {
        let words = splitWords(value)
        guard let first = words.first, let (bind, port) = bindAndPort(first) else { return nil }
        if key == "dynamicforward" {
            return Forward(kind: .dynamic, bindAddress: bind, bindPort: port, destinationHost: nil, destinationPort: nil)
        }
        guard words.count >= 2, let dest = hostAndPort(words[1]) else { return nil }
        return Forward(kind: key == "localforward" ? .local : .remote, bindAddress: bind, bindPort: port,
                       destinationHost: dest.0, destinationPort: dest.1)
    }

    private static func bindAndPort(_ s: String) -> (String, Int)? {
        if let colon = s.lastIndex(of: ":") {
            guard let p = Int(s[s.index(after: colon)...]) else { return nil }
            let bind = String(s[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            return (bind.isEmpty || bind == "*" ? "127.0.0.1" : bind, p)
        }
        return Int(s).map { ("127.0.0.1", $0) }
    }

    private static func hostAndPort(_ s: String) -> (String, Int)? {
        guard let colon = s.lastIndex(of: ":"), let p = Int(s[s.index(after: colon)...]) else { return nil }
        let host = String(s[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return host.isEmpty ? nil : (host, p)
    }
}
