import Foundation
import SwiftData
import CerberusModels

/// Turns parsed `ssh_config` hosts into hosts, identities, vault keys and port forwards.
///
/// Nothing is overwritten: a host whose name already exists is left alone and reported. The key
/// a host names with `IdentityFile` is read from disk and sealed in the vault (or matched to
/// one already there by fingerprint), and an identity is made for each user and key pair.
@MainActor
public enum SSHConfigImporter {
    public enum Status: Sendable, Equatable {
        case new
        /// Already present with the same address and port.
        case same
        /// A host of that name exists but points somewhere else.
        case differs(existingAddress: String)
    }

    /// A key file that hosts in the config sign in with.
    public struct KeyNeed: Sendable, Equatable, Identifiable {
        public var path: String
        public var fileName: String { URL(fileURLWithPath: path).lastPathComponent }
        public var exists: Bool
        public var isEncrypted: Bool
        public var algorithm: String
        public var usedBy: [String]
        public var id: String { path }
    }

    public struct Outcome: Sendable, Equatable {
        public var hostsAdded = 0
        public var keysImported = 0
        public var keysReused = 0
        public var identitiesCreated = 0
        public var forwardsAdded = 0
        /// Hosts made only because another host jumps through them.
        public var jumpHostsAdded = 0
        public var skippedExisting: [String] = []
        /// Imported with no identity, because no usable key was named: they need one chosen.
        public var needSignIn: [String] = []
        public var problems: [String] = []
    }

    // MARK: Looking before importing

    /// Whether each config host is new, already here, or clashes with one that is.
    public static func status(of host: SSHConfigParser.Host, among existing: [SSHHost]) -> Status {
        guard let match = existing.first(where: { IdentityName.key($0.name) == IdentityName.key(host.alias) }) else { return .new }
        return match.hostname == host.hostname && match.port == host.port ? .same : .differs(existingAddress: match.hostKeyPattern)
    }

    /// `~`, `${HOME}` and `%d` are understood; any other relative path is not guessed at.
    public static func expand(_ path: String, home: URL) -> URL? {
        var p = path.replacingOccurrences(of: "%d", with: home.path).replacingOccurrences(of: "${HOME}", with: home.path)
        if p == "~" { p = home.path } else if p.hasPrefix("~/") { p = home.path + p.dropFirst(1) }
        return p.hasPrefix("/") ? URL(fileURLWithPath: p) : nil
    }

    /// The first `IdentityFile` of a host that is a readable private key.
    static func keyFile(for host: SSHConfigParser.Host, home: URL) -> URL? {
        for candidate in host.identityFiles {
            guard let url = expand(candidate, home: home),
                  let text = try? String(contentsOf: url, encoding: .utf8),
                  text.contains("PRIVATE KEY-----") else { continue }
            return url
        }
        return nil
    }

    /// The key files the chosen hosts would sign in with, so the sheet can ask for passphrases.
    public static func keyNeeds(for hosts: [SSHConfigParser.Host], home: URL) -> [KeyNeed] {
        var needs: [String: KeyNeed] = [:]
        var order: [String] = []
        for host in hosts {
            guard let url = keyFile(for: host, home: home) else { continue }
            if needs[url.path] == nil {
                let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                let inspected = try? OpenSSHKeyParser.inspect(pem: text)
                needs[url.path] = KeyNeed(
                    path: url.path, exists: true, isEncrypted: inspected?.isEncrypted ?? text.contains("ENCRYPTED"),
                    algorithm: inspected?.algorithm.isEmpty == false ? inspected!.algorithm : "private key", usedBy: []
                )
                order.append(url.path)
            }
            needs[url.path]?.usedBy.append(host.alias)
        }
        return order.compactMap { needs[$0] }
    }

    /// The chosen hosts plus any other config host they jump through, which they cannot work without.
    public static func withJumpDependencies(of selected: Set<String>, in parsed: SSHConfigParser.Result) -> [SSHConfigParser.Host] {
        let byAlias = Dictionary(parsed.hosts.map { ($0.alias, $0) }, uniquingKeysWith: { a, _ in a })
        var wanted = selected
        var queue = Array(selected)
        while let alias = queue.popLast() {
            for ref in byAlias[alias]?.jumps ?? [] where byAlias[ref.host] != nil && !wanted.contains(ref.host) {
                wanted.insert(ref.host)
                queue.append(ref.host)
            }
        }
        return parsed.hosts.filter { wanted.contains($0.alias) }
    }

    // MARK: Importing

    public static func apply(
        parsed: SSHConfigParser.Result,
        selected: Set<String>,
        folderName: String,
        passphrases: [String: String],
        home: URL,
        context: ModelContext,
        vault: Vault
    ) async -> Outcome {
        var outcome = Outcome()
        let hosts = withJumpDependencies(of: selected, in: parsed)
        var existing = context.fetchLogged(FetchDescriptor<SSHHost>())

        // The group they go in.
        let folderTitle = IdentityName.trimmed(folderName)
        let group: TreeNode? = folderTitle.isEmpty ? nil : {
            let folders = context.fetchLogged(FetchDescriptor<TreeNode>()).filter(\.isFolder)
            if let found = folders.first(where: { $0.parent == nil && IdentityName.key($0.name) == IdentityName.key(folderTitle) }) { return found }
            let made = TreeNode(name: folderTitle)
            context.insert(made)
            return made
        }()

        // Keys, once each.
        var keyCache: [String: VaultKey?] = [:]
        func vaultKey(for url: URL) async -> VaultKey? {
            if let cached = keyCache[url.path] { return cached }
            var result: VaultKey?
            do {
                let pem = try String(contentsOf: url, encoding: .utf8)
                let passphrase = passphrases[url.path].flatMap { $0.isEmpty ? nil : $0 }
                let metadata = try await vault.keyMetadata(pem: pem, passphrase: passphrase)
                if let have = context.fetchLogged(FetchDescriptor<VaultKey>()).first(where: { $0.fingerprintSHA256 == metadata.fingerprintSHA256 }) {
                    result = have
                    outcome.keysReused += 1
                } else {
                    let pub = url.appendingPathExtension("pub")
                    result = try await VaultKeyService.importKey(
                        name: uniqueKeyName(url.lastPathComponent, in: context), privateKeyPEM: pem, passphrase: passphrase,
                        publicKeyText: try? String(contentsOf: pub, encoding: .utf8), context: context, vault: vault
                    )
                    outcome.keysImported += 1
                }
            } catch {
                CerberusLog.caught(error, note: "importing key \(url.path)")
                let why = (error as? LocalizedError)?.errorDescription ?? (error as? VaultError)?.description ?? error.localizedDescription
                outcome.problems.append("\(url.lastPathComponent): \(why)")
            }
            keyCache[url.path] = .some(result)
            return result
        }

        var identityCache: [String: Identity] = [:]
        func identity(user: String, key: VaultKey) -> Identity {
            let cacheKey = "\(user)\u{0}\(key.id)"
            if let cached = identityCache[cacheKey] { return cached }
            let all = context.fetchLogged(FetchDescriptor<Identity>())
            if let found = all.first(where: { $0.username == user && $0.vaultKeyID == key.id }) {
                identityCache[cacheKey] = found
                return found
            }
            var name = "\(user) (\(key.name))", n = 2
            while IdentityName.problem(with: name, among: all.map { (id: $0.id, name: $0.name) }) != nil {
                name = "\(user) (\(key.name)) \(n)"; n += 1
            }
            let made = Identity(name: name, username: user, kind: .privateKey)
            context.insert(made)
            try? VaultKeyService.assign(key, to: made, context: context)
            outcome.identitiesCreated += 1
            identityCache[cacheKey] = made
            return made
        }

        // Create the hosts.
        var created: [String: SSHHost] = [:]
        var byAlias: [String: SSHHost] = [:]
        for host in existing { byAlias[host.name] = host }
        for config in hosts {
            let isSelected = selected.contains(config.alias)
            switch status(of: config, among: existing) {
            case .same, .differs:
                if isSelected { outcome.skippedExisting.append(config.alias) }
                continue
            case .new: break
            }
            var signIn: Identity?
            if let url = keyFile(for: config, home: home), let key = await vaultKey(for: url) {
                signIn = identity(user: config.user ?? NSUserName(), key: key)
            }
            let new = SSHHost(name: config.alias, hostname: config.hostname, port: config.port, identity: signIn, folder: group)
            if let seconds = config.keepAliveInterval { new.keepAliveInterval = seconds }
            if let compression = config.compression { new.compression = compression }
            if let agent = config.forwardAgent { new.agentForwarding = agent }
            new.initialCommand = config.remoteCommand
            new.environment = config.environment
            context.insert(new)
            for f in config.forwards {
                context.insert(PortForward(kind: f.kind, bindAddress: f.bindAddress, bindPort: f.bindPort,
                                           destinationHost: f.destinationHost, destinationPort: f.destinationPort, host: new))
                outcome.forwardsAdded += 1
            }
            if signIn == nil { outcome.needSignIn.append(config.alias) }
            if config.proxyCommandBecameJump {
                outcome.problems.append("\(config.alias): its ProxyCommand (ssh -W %h:%p …) was turned into a jump host.")
            }
            if config.proxyCommand != nil {
                outcome.problems.append("\(config.alias): uses a ProxyCommand, which isn't imported. It will connect directly; add jump hosts in its settings if it needs them.")
            }
            created[config.alias] = new
            byAlias[config.alias] = new
            existing.append(new)
            if isSelected { outcome.hostsAdded += 1 } else { outcome.jumpHostsAdded += 1 }
        }

        // Link the jump chains, now that every host exists.
        let lookup: (UUID) -> SSHHost? = { id in existing.first { $0.id == id } }
        for config in hosts {
            guard let host = created[config.alias], !config.jumps.isEmpty else { continue }
            var ids: [UUID] = []
            for ref in config.jumps {
                if let hop = byAlias[ref.host] ?? existing.first(where: { $0.hostname == ref.host && $0.port == (ref.port ?? 22) }) {
                    ids.append(hop.id)
                } else {
                    let stub = SSHHost(name: ref.host, hostname: ref.host, port: ref.port ?? 22, folder: group)
                    context.insert(stub)
                    existing.append(stub)
                    byAlias[ref.host] = stub
                    outcome.jumpHostsAdded += 1
                    outcome.needSignIn.append(ref.host)
                    ids.append(stub.id)
                }
            }
            host.jumpHostIDs = ids
            do { _ = try JumpChainResolver.resolve(for: host, lookup: lookup) } catch {
                host.jumpHostIDs = []
                outcome.problems.append("\(config.alias): its jump chain would loop or is too deep, so it was left out.")
            }
        }

        do { try context.save() } catch {
            CerberusLog.caught(error, note: "saving the ssh_config import")
            outcome.problems.append("Could not save: \(error.localizedDescription)")
        }
        return outcome
    }

    private static func uniqueKeyName(_ base: String, in context: ModelContext) -> String {
        var candidate = base, n = 2
        while VaultKeyService.nameProblem(candidate, in: context) != nil { candidate = "\(base) \(n)"; n += 1 }
        return candidate
    }
}
