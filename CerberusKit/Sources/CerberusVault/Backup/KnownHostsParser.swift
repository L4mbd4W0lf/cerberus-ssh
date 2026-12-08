import Foundation
import CerberusModels

/// Reads OpenSSH `known_hosts` text for the one-time import.
///
/// Only entries the app can actually use are imported:
/// - plain host names and IPs, with `[host]:port` for non-default ports;
/// - Ed25519 and ECDSA keys (the algorithms NIOSSH can verify).
///
/// Skipped, and counted so the preview can say so: hashed hosts (`|1|…`, which can't
/// be reversed into a name), wildcard and negated patterns, certificate authorities,
/// and unsupported key types (DSA, for one).
public enum KnownHostsParser {
    public struct Result: Sendable, Equatable {
        public var records: [BackupArchive.KnownHostRecord] = []
        public var skippedHashed = 0
        public var skippedPatterns = 0
        public var skippedKeyTypes = 0
        public var skippedAuthorities = 0
        public var malformed = 0

        public var skippedTotal: Int {
            skippedHashed + skippedPatterns + skippedKeyTypes + skippedAuthorities + malformed
        }
    }

    public static func parse(_ text: String, now: Date = Date()) -> Result {
        var result = Result()
        var seen = Set<String>()

        for rawLine in text.split(whereSeparator: \.isNewline) {
            var fields = rawLine.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard let first = fields.first, !first.hasPrefix("#") else { continue }

            var revoked = false
            if first.hasPrefix("@") {
                switch first {
                case "@revoked": revoked = true
                case "@cert-authority": result.skippedAuthorities += 1; continue
                default: result.malformed += 1; continue
                }
                fields.removeFirst()
            }
            guard fields.count >= 3 else { result.malformed += 1; continue }

            let hostField = fields[0]
            let keyType = fields[1]
            guard OpenSSHKeyParser.supportedAlgorithms.contains(keyType) else {
                result.skippedKeyTypes += 1; continue
            }
            guard let blob = Data(base64Encoded: fields[2]), !blob.isEmpty else {
                result.malformed += 1; continue
            }
            if hostField.hasPrefix("|") { result.skippedHashed += 1; continue }

            for entry in hostField.split(separator: ",").map(String.init) {
                if entry.contains("*") || entry.contains("?") || entry.hasPrefix("!") {
                    result.skippedPatterns += 1
                    continue
                }
                let pattern = normalise(entry)
                guard seen.insert("\(pattern)|\(fields[2])").inserted else { continue }
                result.records.append(.init(
                    id: UUID(),
                    hostPattern: pattern,
                    keyType: keyType,
                    publicKeyBlob: blob,
                    fingerprintSHA256: SSHFingerprint.sha256(ofPublicKeyBlob: blob),
                    addedAt: now,
                    source: .imported,
                    revoked: revoked
                ))
            }
        }
        return result
    }

    /// `host` → `host:22`, `[host]:2222` → `host:2222`, matching the trust store's key.
    static func normalise(_ entry: String) -> String {
        if entry.hasPrefix("["), let close = entry.firstIndex(of: "]") {
            let host = entry[entry.index(after: entry.startIndex)..<close]
            let rest = entry[entry.index(after: close)...]
            if rest.hasPrefix(":"), Int(rest.dropFirst()) != nil { return "\(host)\(rest)" }
            return "\(host):22"
        }
        return "\(entry):22"
    }
}

extension BackupService {
    /// Wraps parsed `known_hosts` entries as an archive so they pass through the same
    /// preview and conflict rules as a backup: a differing key is surfaced, not replaced.
    public static func archive(from parsed: KnownHostsParser.Result) -> BackupArchive {
        var archive = BackupArchive()
        archive.knownHostKeys = parsed.records
        return archive
    }
}
