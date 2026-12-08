import Foundation

/// Adds a public key to a server's `~/.ssh/authorized_keys` over its file backend (SFTP), so a key made or kept in the
/// vault can be put on a server without anyone typing a command there.
///
/// It only ever appends: the lines already in the file are not rewritten, so a failure part way cannot damage them. A
/// key that is already listed is left alone.
public enum AuthorizedKeysInstaller {
    public enum Outcome: Sendable, Equatable { case installed, alreadyThere }

    public enum InstallError: Error, LocalizedError, Equatable {
        case notAPublicKey
        case fileTooLarge

        public var errorDescription: String? {
            switch self {
            case .notAPublicKey: "That is not a public key line."
            case .fileTooLarge: "The server's authorized_keys file is unusually large, so it was not changed."
            }
        }
    }

    static let maximumSize: UInt64 = 4 * 1024 * 1024

    /// `publicKeyLine` is `algorithm base64 [comment]`, one line.
    public static func install(publicKeyLine: String, on backend: any FileBackend) async throws -> Outcome {
        let line = publicKeyLine.trimmingCharacters(in: .whitespacesAndNewlines)
        let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
        guard fields.count >= 2, !line.contains("\n"), !line.contains("\r"), Data(base64Encoded: fields[1]) != nil else {
            throw InstallError.notAPublicKey
        }

        let home = try await backend.home()
        let directory = POSIXPath.join(home, ".ssh")
        let file = POSIXPath.join(directory, "authorized_keys")

        guard let existing = try await backend.stat(file) else {
            if try await backend.stat(directory) == nil {
                try await backend.makeDirectory(directory)
                try await backend.setPermissions(directory, 0o700)
            }
            let writer = try await backend.openWrite(file, keepingContent: false)
            do {
                try await writer.write(offset: 0, data: Array((line + "\n").utf8))
                try await writer.finish()
            } catch { await writer.abandon(); throw error }
            try await backend.setPermissions(file, 0o600)
            return .installed
        }

        let size = existing.size ?? 0
        guard size <= maximumSize else { throw InstallError.fileTooLarge }
        let content = try await readAll(file, size: size, from: backend)
        if lists(content, algorithm: fields[0], key: fields[1]) { return .alreadyThere }

        // Added after what is there, on a line of its own.
        let needsBreak = content.last.map { $0 != UInt8(ascii: "\n") } ?? false
        let writer = try await backend.openWrite(file, keepingContent: true)
        do {
            try await writer.write(offset: UInt64(content.count), data: Array(((needsBreak ? "\n" : "") + line + "\n").utf8))
            try await writer.finish()
        } catch { await writer.abandon(); throw error }
        return .installed
    }

    private static func readAll(_ path: String, size: UInt64, from backend: any FileBackend) async throws -> [UInt8] {
        let reader = try await backend.openRead(path)
        var bytes: [UInt8] = []
        do {
            while true {
                let chunk = try await reader.read(offset: UInt64(bytes.count), length: 32 * 1024)
                if chunk.isEmpty { break }
                bytes += chunk
                if UInt64(bytes.count) > maximumSize { throw InstallError.fileTooLarge }
            }
        } catch { await reader.close(); throw error }
        await reader.close()
        return bytes
    }

    /// Whether some line of the file has this algorithm and key (options before them, and a comment after, are allowed).
    static func lists(_ content: [UInt8], algorithm: String, key: String) -> Bool {
        for raw in String(decoding: content, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let text = raw.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("#") { continue }
            let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
            for index in 1..<max(1, tokens.count) where tokens[index] == key && tokens[index - 1] == algorithm { return true }
        }
        return false
    }
}
