import Foundation
import os
import SwiftData

/// The app's log, for finding out why something did not work when nothing says so on screen.
///
/// Every line goes to the unified log (subsystem `com.mythicalsoft.CerberusSSH`, one category per
/// area, visible in Console.app) and, in a debug build, is also printed so it appears in
/// Xcode's debug console, prefixed `[CerberusSSH]`. Search the console for `ERROR` or `WARN`.
///
/// **Never pass a secret.** Messages are for facts about what happened (which host, which step,
/// the error); passwords, passphrases, keys and one-time codes must not be put in them. Every line also goes through
/// ``LogRedactor``, which removes private keys, `password=…` assignments and long base64 runs: a net, not a licence.
public enum CerberusLog {
    public enum Level: String, Sendable {
        case info = "INFO ", warning = "WARN ", error = "ERROR"
    }

    private static let subsystem = "com.mythicalsoft.CerberusSSH"

    public static func info(_ category: String, _ message: String) { write(.info, category, message) }
    public static func warning(_ category: String, _ message: String) { write(.warning, category, message) }

    public static func error(_ category: String, _ message: String, _ error: (any Error)? = nil) {
        write(.error, category, error.map { "\(message): \(describe($0))" } ?? message)
    }

    /// For a `catch` block: the file the error was caught in becomes the category, and the function
    /// says where. Usage: `catch { CerberusLog.caught(error) }`.
    public static func caught(_ error: any Error, file: String = #fileID, function: String = #function, note: String = "") {
        let category = file.split(separator: "/").last.map { String($0.replacingOccurrences(of: ".swift", with: "")) } ?? file
        write(.error, category, "\(function)\(note.isEmpty ? "" : " (\(note))"): \(describe(error))")
    }

    /// The error with its type, since a bare `localizedDescription` often loses what it was
    /// ("The operation couldn't be completed. (NIOSSH.NIOSSHError error 1.)").
    public static func describe(_ error: any Error) -> String {
        let ns = error as NSError
        let text = "\(error)"
        let local = error.localizedDescription
        var parts = ["\(type(of: error))"]
        if text != local, !text.isEmpty { parts.append(text) }
        parts.append(local)
        if ns.domain != "Swift.CancellationError" { parts.append("(\(ns.domain) \(ns.code))") }
        return parts.joined(separator: " · ")
    }

    private static func write(_ level: Level, _ category: String, _ original: String) {
        // The net under the rule above: whatever arrives, secrets are taken out before it is written anywhere.
        let message = LogRedactor.redact(original)
        let logger = Logger(subsystem: subsystem, category: category)
        switch level {
        case .info: logger.info("\(message, privacy: .public)")
        case .warning: logger.warning("\(message, privacy: .public)")
        case .error: logger.error("\(message, privacy: .public)")
        }
        #if DEBUG
        print("[CerberusSSH] \(level.rawValue) \(category): \(message)")
        #endif
    }
}

extension ModelContext {
    /// Saves, and says so in the log when it fails: a failed save otherwise loses the user's
    /// change without a word.
    public func saveLogged(file: String = #fileID, function: String = #function) {
        do { try save() } catch { CerberusLog.caught(error, file: file, function: function, note: "saving") }
    }

    /// A fetch that returns nothing when it fails, after saying why in the log.
    public func fetchLogged<T: PersistentModel>(
        _ descriptor: FetchDescriptor<T>, file: String = #fileID, function: String = #function
    ) -> [T] {
        do { return try fetch(descriptor) } catch {
            CerberusLog.caught(error, file: file, function: function, note: "fetching \(T.self)")
            return []
        }
    }
}
