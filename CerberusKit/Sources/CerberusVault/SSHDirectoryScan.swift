import Foundation

/// What an OpenSSH `~/.ssh` folder holds that CerberusSSH can bring in.
///
/// Only reads: nothing is copied or changed, and `config` is never looked at (spec D4).
public struct SSHDirectoryScan: Sendable, Equatable {
    public struct KeyFile: Sendable, Equatable, Identifiable {
        public var url: URL
        public var algorithm: String
        public var isEncrypted: Bool
        /// The matching `.pub` file, when there is one.
        public var publicKeyURL: URL?

        public var id: String { url.path }
        public var fileName: String { url.lastPathComponent }
    }

    public var keys: [KeyFile] = []
    public var knownHostsURL: URL?

    public init() {}

    public var isEmpty: Bool { keys.isEmpty && knownHostsURL == nil }

    /// Files that are never keys, whatever they contain.
    private static let ignored: Set<String> = ["config", "known_hosts", "known_hosts.old", "authorized_keys", "environment", "rc"]
    /// A private key file is a few kilobytes; anything bigger is something else.
    private static let largestKeyFile = 64 * 1024

    public static func scan(_ directory: URL) -> SSHDirectoryScan {
        let manager = FileManager.default
        var result = SSHDirectoryScan()

        let known = directory.appendingPathComponent("known_hosts")
        if let size = (try? manager.attributesOfItem(atPath: known.path))?[.size] as? Int, size > 0 {
            result.knownHostsURL = known
        }

        let names = ((try? manager.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
        for name in names where !name.hasPrefix(".") && !name.hasSuffix(".pub") && !ignored.contains(name) {
            let url = directory.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue,
                  let size = (try? manager.attributesOfItem(atPath: url.path))?[.size] as? Int,
                  size > 0, size <= largestKeyFile,
                  let text = try? String(contentsOf: url, encoding: .utf8),
                  text.contains("-----BEGIN"), text.contains("PRIVATE KEY-----")
            else { continue }

            let inspected = try? OpenSSHKeyParser.inspect(pem: text)
            let pub = directory.appendingPathComponent(name + ".pub")
            result.keys.append(KeyFile(
                url: url,
                algorithm: inspected?.algorithm.isEmpty == false ? inspected!.algorithm : "private key",
                isEncrypted: inspected?.isEncrypted ?? text.contains("ENCRYPTED"),
                publicKeyURL: manager.fileExists(atPath: pub.path) ? pub : nil
            ))
        }
        return result
    }

    /// The folder OpenSSH uses for the current user.
    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
    }
}
