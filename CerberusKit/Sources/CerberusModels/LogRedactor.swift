import Foundation

/// Takes secrets out of text before it is written to a log. Messages are written not to contain any (the rule at the top
/// of ``CerberusLog``); this is the net under that rule, for the day an error's own text, a copied value or a careless
/// line brings one along: private keys, `password=…` style assignments and long runs of base64.
///
/// It is applied to every line of the app log and of a connection's diagnostics, so those, and anything made from them
/// (an exported log, a bug report), carry the redacted text.
public enum LogRedactor {
    private static let privateKey = try! NSRegularExpression(
        pattern: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|$)"#)

    /// `password=x`, `passphrase: x`, `"token": "x"`; the word stays, the value goes.
    private static let assignment = try! NSRegularExpression(
        pattern: #"(?i)(\b(?:pass(?:word|phrase|wd)?|secret|token|api[_-]?key|otp|one[- ]time[- ]code|private[_-]?key)\b["']?\s*[=:]\s*)("[^"]*"|'[^']*'|[^\s,;&"']+)"#)

    /// Long runs of the base64 alphabet: key bodies and sealed blobs, not fingerprints (43 characters) or paths.
    private static let base64Run = try! NSRegularExpression(pattern: #"[A-Za-z0-9+/]{80,}={0,2}"#)

    public static let placeholder = "[removed]"

    public static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        result = replace(privateKey, in: result) { _ in "[private key removed]" }
        result = replace(assignment, in: result, template: "$1" + placeholder)
        result = replace(base64Run, in: result) { match in
            let run = String(match)
            let slashes = run.filter { $0 == "/" }.count
            let hasUpper = run.contains { $0.isUppercase }, hasLower = run.contains { $0.isLowercase }, hasDigit = run.contains { $0.isNumber }
            // A path of letters and slashes is not a key: real base64 has few slashes and mixes its characters.
            guard hasUpper, hasLower, hasDigit, slashes <= run.count / 20 else { return nil }
            return "[\(run.count) characters removed]"
        }
        return result
    }

    private static func replace(_ expression: NSRegularExpression, in text: String, template: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return expression.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    /// Replaces each match with what `replacement` returns for it, or leaves it when that is nil.
    private static func replace(_ expression: NSRegularExpression, in text: String, replacement: (Substring) -> String?) -> String {
        let matches = expression.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }
        var result = text
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result), let new = replacement(result[range]) else { continue }
            result.replaceSubrange(range, with: new)
        }
        return result
    }
}
