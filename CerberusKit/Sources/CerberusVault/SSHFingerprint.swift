import Foundation
import CryptoKit
import NIOSSH

/// SHA-256 fingerprints in the `SHA256:base64` form OpenSSH prints.
public enum SSHFingerprint {
    public static func sha256(ofPublicKeyBlob blob: Data) -> String {
        let digest = SHA256.hash(data: blob)
        let base64 = Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:\(base64)"
    }

    public static func sha256(of key: NIOSSHPublicKey) -> String {
        sha256(ofPublicKeyBlob: wireBlob(of: key))
    }

    /// `ssh-ed25519 AAAA...`, the text form used in `known_hosts`.
    public static func openSSHRepresentation(of key: NIOSSHPublicKey) -> String {
        String(openSSHPublicKey: key)
    }

    /// The RFC 4253 public-key blob for `key`.
    public static func wireBlob(of key: NIOSSHPublicKey) -> Data {
        let text = String(openSSHPublicKey: key)
        let fields = text.split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count >= 2, let data = Data(base64Encoded: String(fields[1])) else {
            return Data()
        }
        return data
    }

    /// Key type token, e.g. `ssh-ed25519`.
    public static func keyType(of key: NIOSSHPublicKey) -> String {
        let text = String(openSSHPublicKey: key)
        return String(text.split(separator: " ").first ?? "unknown")
    }

    /// Rebuilds a key from a stored wire blob.
    public static func publicKey(fromWireBlob blob: Data, keyType: String) throws -> NIOSSHPublicKey {
        try NIOSSHPublicKey(openSSHPublicKey: "\(keyType) \(blob.base64EncodedString())")
    }

    // MARK: Randomart

    /// OpenSSH's "drunken bishop" visualisation of a key, as printed by
    /// `ssh-keygen -lv`. Gives the user something to compare by eye in the TOFU sheet.
    public static func randomArt(ofPublicKeyBlob blob: Data, keyType: String) -> String {
        let width = 17
        let height = 9
        let symbols = Array(" .o+=*BOX@%&#/^SE")
        let last = symbols.count - 1

        var field = [[Int]](repeating: [Int](repeating: 0, count: height), count: width)
        var x = width / 2
        var y = height / 2

        for byte in SHA256.hash(data: blob) {
            var input = byte
            for _ in 0..<4 {
                x += (input & 0x1) != 0 ? 1 : -1
                y += (input & 0x2) != 0 ? 1 : -1
                x = max(0, min(width - 1, x))
                y = max(0, min(height - 1, y))
                if field[x][y] < last - 2 { field[x][y] += 1 }
                input >>= 2
            }
        }
        field[width / 2][height / 2] = last - 1
        field[x][y] = last

        let title = "[\(artLabel(for: keyType))]"
        let footer = "[SHA256]"
        func border(_ text: String) -> String {
            let dashes = max(0, width - text.count)
            let left = dashes / 2
            return "+" + String(repeating: "-", count: left) + text
                + String(repeating: "-", count: dashes - left) + "+"
        }

        var lines = [border(title)]
        for row in 0..<height {
            var line = "|"
            for column in 0..<width { line.append(symbols[min(field[column][row], last)]) }
            lines.append(line + "|")
        }
        lines.append(border(footer))
        return lines.joined(separator: "\n")
    }

    private static func artLabel(for keyType: String) -> String {
        switch keyType {
        case "ssh-ed25519": "ED25519 256"
        case "ecdsa-sha2-nistp256": "ECDSA 256"
        case "ecdsa-sha2-nistp384": "ECDSA 384"
        case "ecdsa-sha2-nistp521": "ECDSA 521"
        default: keyType
        }
    }
}
