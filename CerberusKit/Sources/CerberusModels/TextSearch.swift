import Foundation

/// Word-start search over a few pieces of text, for the Settings search field. Each word typed has to start a word
/// somewhere in the text, ignoring case and accents, so "scro" finds "Scrollback" and "dark" finds "Light or Dark",
/// while "oll" finds nothing. Every word typed has to match.
public enum TextSearch {
    /// The words of `text`, folded for matching. A word is a run of letters and digits, so `SSH_AUTH_SOCK` is three
    /// words and `ssh -vv` two.
    public static func words(_ text: String) -> [String] {
        fold(text).split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// How well `query` matches something with this `title` and `other` text (its keywords, its category): `nil` when
    /// some typed word starts no word in either, 0 when every typed word starts a word of the title, and 1 when some
    /// only match the other text. A query with no words matches nothing.
    public static func rank(_ query: String, title: String, other: [String] = []) -> Int? {
        let typed = words(query)
        guard !typed.isEmpty else { return nil }
        let titleWords = words(title)
        let otherWords = other.flatMap(words)
        var rank = 0
        for word in typed {
            if titleWords.contains(where: { $0.hasPrefix(word) }) { continue }
            guard otherWords.contains(where: { $0.hasPrefix(word) }) else { return nil }
            rank = 1
        }
        return rank
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}
