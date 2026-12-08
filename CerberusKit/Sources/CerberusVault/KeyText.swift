import Foundation

/// Tidies key text that was pasted rather than read from a file, which arrives in all sorts of
/// shapes: Windows line endings, an indent from an email or chat, surrounding quotes, or the
/// whole key flattened onto one line.
public enum KeyText {
    private static let beginPattern = #"-----BEGIN ([A-Z0-9 ]+)-----"#

    /// The text as a key file would have it, or `""` when there is nothing to keep. Text that
    /// has no key markers is only trimmed (a public key line, say).
    public static func normalised(_ text: String) -> String {
        var cleaned = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'`")))
        guard !cleaned.isEmpty else { return "" }

        guard let begin = cleaned.range(of: beginPattern, options: .regularExpression),
              let end = cleaned.range(of: #"-----END [A-Z0-9 ]+-----"#, options: .regularExpression),
              begin.lowerBound < end.lowerBound else {
            return cleaned
        }
        // Anything before the marker (a label, a prompt) or after the end marker is not the key.
        cleaned = String(cleaned[begin.lowerBound..<end.upperBound])

        // Already on several lines: keep them, just trimmed, with no blank ones.
        if cleaned.contains("\n") {
            let lines = cleaned.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return lines.joined(separator: "\n") + "\n"
        }

        // Flattened onto one line: rebuild it.
        let header = String(cleaned[cleaned.range(of: beginPattern, options: .regularExpression)!])
        let footer = String(cleaned[cleaned.range(of: #"-----END [A-Z0-9 ]+-----"#, options: .regularExpression)!])
        var body = String(cleaned.dropFirst(header.count).dropLast(footer.count))

        // Old encrypted PEM has headers ("Proc-Type: …", "DEK-Info: …") before the base64. When the
        // key was flattened onto one line they have to be found by their shape.
        var headers: [String] = []
        if let proc = body.range(of: #"Proc-Type:\s*[0-9]+,\s*[A-Z-]+"#, options: .regularExpression) {
            headers.append(String(body[proc]).replacingOccurrences(of: #":\s+"#, with: ": ", options: .regularExpression))
            body.removeSubrange(proc)
        }
        if let dek = body.range(of: #"DEK-Info:\s*[A-Za-z0-9-]+,\s*[0-9A-Fa-f]+"#, options: .regularExpression) {
            headers.append(String(body[dek]).replacingOccurrences(of: #":\s+"#, with: ": ", options: .regularExpression)
                .replacingOccurrences(of: #",\s+"#, with: ",", options: .regularExpression))
            body.removeSubrange(dek)
        }

        let base64 = body.filter { !$0.isWhitespace }
        var lines = [header]
        if !headers.isEmpty { lines += headers + [""] }
        var index = base64.startIndex
        while index < base64.endIndex {
            let next = base64.index(index, offsetBy: 64, limitedBy: base64.endIndex) ?? base64.endIndex
            lines.append(String(base64[index..<next]))
            index = next
        }
        lines.append(footer)
        return lines.joined(separator: "\n") + "\n"
    }

    /// Whether `text` has the end marker of a key, so it is worth reporting a fault with it
    /// instead of waiting for more to be typed or pasted.
    public static func looksComplete(_ text: String) -> Bool {
        text.contains("-----END ")
    }
}
