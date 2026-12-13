import Foundation
import CryptoKit
import SwiftData
import CerberusModels

/// What an export includes. App settings and session recordings are never
/// included, and sync switches are never carried across machines.
public struct BackupOptions: Sendable, Equatable {
    public var includeSecrets = true
    public var includeKnownHosts = true
    public var includeSnippets = true
    /// Appearance and behaviour preferences (never security settings). The person's own themes always travel:
    /// hosts name them, so a host restored without its theme would quietly look different.
    public var includePreferences = true

    public init(includeSecrets: Bool = true, includeKnownHosts: Bool = true, includeSnippets: Bool = true, includePreferences: Bool = true) {
        self.includeSecrets = includeSecrets
        self.includeKnownHosts = includeKnownHosts
        self.includeSnippets = includeSnippets
        self.includePreferences = includePreferences
    }
}

public struct BackupSummary: Sendable, Equatable {
    public var hosts = 0
    public var groups = 0
    public var identities = 0
    public var secrets = 0
    public var knownHostKeys = 0
    public var snippets = 0
    public var workspaces = 0
    public var themes = 0
    public var includesPreferences = false
    /// SHA-256 of the written file, so the user can verify the backup later.
    public var fileSHA256 = ""
}

public enum ImportMode: Sendable, Equatable {
    /// Add new records and leave existing ones alone. The default.
    case merge
    /// Add new records and overwrite conflicting ones with the file's version.
    case mergePreferringImport
    /// Wipe the catalogue first. The UI requires typing `REPLACE` to reach this.
    case replace
}

/// A host the file and this Mac disagree about. Never overwritten silently.
public struct HostKeyConflict: Sendable, Equatable {
    public var hostPattern: String
    public var storedFingerprint: String
    public var importedFingerprint: String
}

public struct ImportPreview: Sendable, Equatable {
    public struct Counts: Sendable, Equatable {
        public var new = 0
        public var identical = 0
        public var different = 0
        public var total: Int { new + identical + different }
    }
    public var groups = Counts()
    public var hosts = Counts()
    public var identities = Counts()
    public var snippets = Counts()
    public var workspaces = Counts()
    public var knownHostKeys = Counts()
    public var hostKeyConflicts: [HostKeyConflict] = []
    public var includesSecrets = false
    /// Themes in the file, and whether it carries preferences, for the sheet to offer them.
    public var themes = 0
    public var includesPreferences = false
}

public struct ImportResult: Sendable, Equatable {
    public var added = 0
    public var updated = 0
    public var skipped = 0
    public var hostKeyConflicts: [HostKeyConflict] = []
    /// Identities that arrived without a secret (a catalogue-only file). They will
    /// prompt for a credential at connect time.
    public var identitiesWithoutSecrets = 0
    /// The person's own themes: the whole list as it should be saved (the file's, merged into what is here), or nil
    /// when the file has none. The caller saves it (they live in a file of this Mac, not in the store).
    public var themes: [TerminalTheme]?
}

/// Exports and imports the catalogue.
///
/// Main-actor isolated because it reads and writes SwiftData models. All slow work
/// (key derivation) runs detached, and the live store is only touched after the
/// archive has been fully authenticated and decoded, so a wrong passphrase or a
/// damaged file leaves it untouched.
@MainActor
public enum BackupService {
    // MARK: Export

    public static func makeArchive(
        context: ModelContext,
        vault: Vault,
        options: BackupOptions,
        themes: [TerminalTheme] = [],
        defaults: UserDefaults = .standard
    ) async throws -> BackupArchive {
        var archive = BackupArchive()
        if !themes.isEmpty { archive.themes = themes.map(StoredTheme.init) }
        if options.includePreferences {
            let settings = try context.fetch(FetchDescriptor<AppSettings>()).first
            archive.preferences = PreferencesRecord.capture(settings: settings, defaults: defaults)
        }
        archive.groups = try context.fetch(FetchDescriptor<TreeNode>())
            .filter(\.isFolder)
            .map(BackupArchive.GroupRecord.init(folder:))
            .sorted { $0.id.uuidString < $1.id.uuidString }
        archive.hosts = try context.fetch(FetchDescriptor<SSHHost>())
            .map(BackupArchive.HostRecord.init)
            .sorted { $0.id.uuidString < $1.id.uuidString }
        let identities = try context.fetch(FetchDescriptor<Identity>())
        archive.identities = identities
            .map(BackupArchive.IdentityRecord.init)
            .sorted { $0.id.uuidString < $1.id.uuidString }

        let vaultKeys = try context.fetch(FetchDescriptor<VaultKey>())
        archive.keys = vaultKeys.map(BackupArchive.KeyRecord.init).sorted { $0.id.uuidString < $1.id.uuidString }

        if options.includeKnownHosts {
            archive.knownHostKeys = try context.fetch(FetchDescriptor<KnownHostKey>())
                .map(BackupArchive.KnownHostRecord.init)
                .sorted { $0.id.uuidString < $1.id.uuidString }
        }
        if options.includeSnippets {
            archive.snippets = try context.fetch(FetchDescriptor<Snippet>())
                .map(BackupArchive.SnippetRecord.init)
                .sorted { $0.id.uuidString < $1.id.uuidString }
        }
        // Workspaces travel with the hosts they name, like the folders.
        let workspaces = try context.fetch(FetchDescriptor<SavedWorkspace>())
        if !workspaces.isEmpty {
            archive.workspaces = workspaces.map(BackupArchive.WorkspaceRecord.init).sorted { $0.id.uuidString < $1.id.uuidString }
        }

        if options.includeSecrets {
            let items = try context.fetch(FetchDescriptor<VaultItem>())
            let wanted = Set(identities.compactMap(\.vaultItemID)).union(vaultKeys.compactMap(\.vaultItemID))
            for item in items where wanted.contains(item.id) {
                let payload = try await VaultItemBridge.reveal(item, using: vault)
                archive.secrets.append(.init(vaultItemID: item.id, payload: payload))
            }
            archive.secrets.sort { $0.vaultItemID.uuidString < $1.vaultItemID.uuidString }
        }
        return archive
    }

    /// Builds, seals and summarises an export. The caller writes the returned data
    /// atomically and should record `lastExportAt`.
    public static func export(
        context: ModelContext,
        vault: Vault,
        options: BackupOptions,
        passphrase: String,
        iterations: UInt32 = VaultArchive.defaultIterations,
        themes: [TerminalTheme] = [],
        defaults: UserDefaults = .standard
    ) async throws -> (data: Data, summary: BackupSummary) {
        let archive = try await makeArchive(context: context, vault: vault, options: options, themes: themes, defaults: defaults)
        let plaintext = try archive.encoded()
        let file = try await Task.detached(priority: .userInitiated) {
            try VaultArchive.seal(plaintext, passphrase: passphrase, iterations: iterations)
        }.value

        var summary = BackupSummary()
        summary.hosts = archive.hosts.count
        summary.groups = archive.groups.count
        summary.identities = archive.identities.count
        summary.secrets = archive.secrets.count
        summary.knownHostKeys = archive.knownHostKeys.count
        summary.snippets = archive.snippets.count
        summary.workspaces = archive.workspaces?.count ?? 0
        summary.themes = archive.themes?.count ?? 0
        summary.includesPreferences = archive.preferences != nil
        summary.fileSHA256 = SHA256.hash(data: file).map { String(format: "%02x", $0) }.joined()
        return (file, summary)
    }

    // MARK: Import

    /// Authenticates and decodes a file. Throws before anything is applied.
    public static func open(
        file: Data,
        passphrase: String,
        minimumIterations: UInt32 = VaultArchive.defaultIterations
    ) async throws -> BackupArchive {
        let plaintext = try await Task.detached(priority: .userInitiated) {
            try VaultArchive.open(file, passphrase: passphrase, minimumIterations: minimumIterations)
        }.value
        return try BackupArchive.decode(plaintext)
    }

    public static func preview(_ archive: BackupArchive, context: ModelContext) throws -> ImportPreview {
        var preview = ImportPreview()
        preview.includesSecrets = archive.includesSecrets
        preview.themes = archive.themes?.count ?? 0
        preview.includesPreferences = archive.preferences != nil
        let existing = try Existing(context: context)

        for record in archive.groups {
            if let match = existing.foldersByID[record.id] {
                var current = BackupArchive.GroupRecord(folder: match)
                current.sortIndex = record.sortIndex   // no longer kept, so never a difference
                current.sortOrder = record.sortOrder   // the order is a layout choice, not a difference in content
                if current == record { preview.groups.identical += 1 }
                else { preview.groups.different += 1 }
            } else { preview.groups.new += 1 }
        }
        for record in archive.hosts {
            if let match = existing.match(host: record, archive: archive) {
                var current = BackupArchive.HostRecord(match)
                current.id = record.id
                // Compare only what the user would call "the same host".
                if current.sameContent(as: record) { preview.hosts.identical += 1 }
                else { preview.hosts.different += 1 }
            } else { preview.hosts.new += 1 }
        }
        for record in archive.identities {
            if let match = existing.match(identity: record) {
                var current = BackupArchive.IdentityRecord(match)
                current.id = record.id
                current.vaultItemID = record.vaultItemID
                if current == record { preview.identities.identical += 1 }
                else { preview.identities.different += 1 }
            } else { preview.identities.new += 1 }
        }
        for record in archive.snippets {
            if let match = existing.snippetsByID[record.id] {
                if BackupArchive.SnippetRecord(match) == record { preview.snippets.identical += 1 }
                else { preview.snippets.different += 1 }
            } else { preview.snippets.new += 1 }
        }
        for record in archive.workspaces ?? [] {
            if let match = existing.workspacesByID[record.id] {
                var current = BackupArchive.WorkspaceRecord(match)
                current.sortOrder = record.sortOrder   // the order is a layout choice, not a difference in content
                // Its hosts as they will be once the file's hosts are matched to the ones here.
                let hostIDs = record.hostIDs.map { id in
                    archive.hosts.first { $0.id == id }.flatMap { existing.match(host: $0, archive: archive)?.id } ?? id
                }
                var incoming = record
                incoming.hostIDs = hostIDs
                if current == incoming { preview.workspaces.identical += 1 }
                else { preview.workspaces.different += 1 }
            } else { preview.workspaces.new += 1 }
        }
        for record in archive.knownHostKeys {
            switch existing.classify(knownHost: record) {
            case .new: preview.knownHostKeys.new += 1
            case .identical: preview.knownHostKeys.identical += 1
            case .conflict(let conflict):
                preview.knownHostKeys.different += 1
                preview.hostKeyConflicts.append(conflict)
            }
        }
        return preview
    }

    /// Applies `archive` to the store. Re-seals imported secrets under this device's
    /// data key; the archive key is not retained anywhere.
    @discardableResult
    public static func apply(
        _ archive: BackupArchive,
        mode: ImportMode,
        context: ModelContext,
        vault: Vault,
        currentThemes: [TerminalTheme] = [],
        restorePreferences: Bool = false,
        defaults: UserDefaults = .standard
    ) async throws -> ImportResult {
        var result = ImportResult()
        let overwrite = mode != .merge

        do {
            if mode == .replace { try wipeCatalogue(context) }
            let existing = try Existing(context: context)
            let secrets = Dictionary(uniqueKeysWithValues: archive.secrets.map { ($0.vaultItemID, $0.payload) })

            // Folders: create/match first, link parents second, so order doesn't matter.
            var folderMap: [UUID: TreeNode] = [:]
            for record in archive.groups {
                if let match = existing.foldersByID[record.id] {
                    folderMap[record.id] = match
                    if overwrite {
                        match.name = record.name
                        match.colorTag = record.colorTag
                        if let order = record.sortOrder { match.sortOrder = order }
                        result.updated += 1
                    } else { result.skipped += 1 }
                } else {
                    let folder = TreeNode(id: record.id, name: record.name, colorTag: record.colorTag, sortOrder: record.sortOrder ?? 0)
                    context.insert(folder)
                    folderMap[record.id] = folder
                    result.added += 1
                }
            }
            for record in archive.groups {
                guard let folder = folderMap[record.id] else { continue }
                let isNew = existing.foldersByID[record.id] == nil
                if isNew || overwrite {
                    folder.parent = record.parentID.flatMap { folderMap[$0] ?? existing.foldersByID[$0] }
                }
            }

            // Keys kept in the vault, with their sealed private halves. Matched by id, or by
            // fingerprint when the same key was added independently on two machines.
            var keyIDMap: [UUID: UUID] = [:]
            let localKeys = try context.fetch(FetchDescriptor<VaultKey>())
            var keyNames = localKeys.map { (id: $0.id, name: $0.name) }
            func uniqueKeyName(_ wanted: String, for id: UUID) -> String {
                let name = IdentityName.unique(wanted, among: keyNames.filter { $0.id != id }.map(\.name))
                keyNames.removeAll { $0.id == id }
                keyNames.append((id: id, name: name))
                return name
            }
            for record in archive.keys ?? [] {
                let payload = record.vaultItemID.flatMap { secrets[$0] }
                if let match = localKeys.first(where: { $0.id == record.id })
                    ?? localKeys.first(where: { $0.fingerprintSHA256 == record.fingerprintSHA256 }) {
                    keyIDMap[record.id] = match.id
                    if overwrite {
                        match.name = uniqueKeyName(record.name, for: match.id)
                        if let payload {
                            if let itemID = match.vaultItemID, let item = existing.vaultItemsByID[itemID] {
                                try await VaultItemBridge.update(item, to: payload, using: vault)
                            } else {
                                let item = try await VaultItemBridge.makeItem(for: payload, using: vault)
                                context.insert(item)
                                match.vaultItemID = item.id
                            }
                        }
                        result.updated += 1
                    } else { result.skipped += 1 }
                } else {
                    let key = VaultKey(
                        id: record.id, name: uniqueKeyName(record.name, for: record.id),
                        algorithm: record.algorithm, fingerprintSHA256: record.fingerprintSHA256,
                        publicKeyLine: record.publicKeyLine, isEncrypted: record.isEncrypted,
                        origin: record.origin, createdAt: record.createdAt
                    )
                    context.insert(key)
                    if let itemID = record.vaultItemID, let payload {
                        let id = existing.vaultItemsByID[itemID] == nil ? itemID : UUID()
                        let item = try await VaultItemBridge.makeItem(for: payload, id: id, using: vault)
                        context.insert(item)
                        key.vaultItemID = item.id
                    }
                    keyIDMap[record.id] = key.id
                    result.added += 1
                }
            }
            let restoredKeys = Dictionary(
                uniqueKeysWithValues: try context.fetch(FetchDescriptor<VaultKey>()).map { ($0.id, $0) }
            )

            // Identities and their secrets.
            var identityMap: [UUID: Identity] = [:]
            // Names must stay unique (see ``IdentityName``): a restored identity whose name
            // another identity already has is renamed rather than refused.
            var identityNames = try context.fetch(FetchDescriptor<Identity>()).map { (id: $0.id, name: $0.name) }
            func uniqueName(_ wanted: String, for id: UUID) -> String {
                let others = identityNames.filter { $0.id != id }.map(\.name)
                let name = IdentityName.unique(wanted, among: others)
                identityNames.removeAll { $0.id == id }
                identityNames.append((id: id, name: name))
                return name
            }
            for record in archive.identities {
                if let match = existing.match(identity: record) {
                    identityMap[record.id] = match
                    if overwrite {
                        match.name = uniqueName(record.name, for: match.id)
                        match.username = record.username
                        match.kind = record.kind
                        match.publicKeyFingerprint = record.publicKeyFingerprint
                        match.keyAlgorithm = record.keyAlgorithm
                        match.keyIsEncrypted = record.keyIsEncrypted
                        match.agentKeyComment = record.agentKeyComment
                        match.vaultKeyID = record.vaultKeyID.flatMap { keyIDMap[$0] }
                        if let itemID = record.vaultItemID, let payload = secrets[itemID] {
                            try await store(payload, for: match, preferredID: itemID, existing: existing, context: context, vault: vault)
                        }
                        result.updated += 1
                    } else { result.skipped += 1 }
                } else {
                    let identity = Identity(
                        id: record.id, name: uniqueName(record.name, for: record.id), username: record.username, kind: record.kind,
                        publicKeyFingerprint: record.publicKeyFingerprint,
                        keyAlgorithm: record.keyAlgorithm, keyIsEncrypted: record.keyIsEncrypted
                    )
                    identity.agentKeyComment = record.agentKeyComment
                    identity.vaultKeyID = record.vaultKeyID.flatMap { keyIDMap[$0] }
                    context.insert(identity)
                    if let keyID = identity.vaultKeyID {
                        if restoredKeys[keyID]?.vaultItemID == nil { result.identitiesWithoutSecrets += 1 }
                    } else if let itemID = record.vaultItemID, let payload = secrets[itemID] {
                        try await store(payload, for: identity, preferredID: itemID, existing: existing, context: context, vault: vault)
                    } else if record.kind != .agent {
                        result.identitiesWithoutSecrets += 1
                    }
                    identityMap[record.id] = identity
                    result.added += 1
                }
            }

            // Hosts: create/match all first so jump chains can be remapped.
            var hostIDMap: [UUID: UUID] = [:]
            var hostModels: [UUID: (SSHHost, isNew: Bool)] = [:]
            for record in archive.hosts {
                if let match = existing.match(host: record, archive: archive) {
                    hostIDMap[record.id] = match.id
                    hostModels[record.id] = (match, false)
                    if !overwrite { result.skipped += 1 }
                } else {
                    let host = SSHHost(id: record.id, name: record.name, hostname: record.hostname, port: record.port)
                    context.insert(host)
                    hostIDMap[record.id] = host.id
                    hostModels[record.id] = (host, true)
                    result.added += 1
                }
            }
            for record in archive.hosts {
                guard let (host, isNew) = hostModels[record.id], isNew || overwrite else { continue }
                host.name = record.name
                host.hostname = record.hostname
                host.port = record.port
                host.tags = record.tags
                host.environment = record.environment
                host.initialCommand = record.initialCommand
                host.terminalType = record.terminalType
                host.themeID = record.themeID
                host.keepAliveInterval = record.keepAliveInterval
                host.autoReconnect = record.autoReconnect
                host.loggingEnabled = record.loggingEnabled
                host.recordInput = record.recordInput ?? false
                host.agentForwarding = record.agentForwarding
                host.compression = record.compression
                host.notes = record.notes
                host.isFavourite = record.isFavourite ?? false
                host.usesNoAuthentication = record.usesNoAuthentication ?? false
                host.noAuthenticationUsername = record.noAuthenticationUsername
                host.identity = record.identityID.flatMap { identityMap[$0] }
                host.move(to: record.groupID.flatMap { folderMap[$0] ?? existing.foldersByID[$0] })
                if let order = record.sortOrder { host.node?.sortOrder = order }
                host.jumpHostIDs = record.jumpHostIDs.map { hostIDMap[$0] ?? $0 }

                if !isNew {
                    for old in host.portForwards ?? [] { context.delete(old) }
                    result.updated += 1
                }
                for forward in record.portForwards {
                    context.insert(PortForward(
                        id: isNew || !existing.forwardIDs.contains(forward.id) ? forward.id : UUID(),
                        kind: forward.kind, bindAddress: forward.bindAddress, bindPort: forward.bindPort,
                        destinationHost: forward.destinationHost, destinationPort: forward.destinationPort,
                        autoStart: forward.autoStart, isEnabled: forward.isEnabled ?? true, name: forward.name, host: host
                    ))
                }
            }

            // Snippets.
            for record in archive.snippets {
                let scope = record.scopeHostIDs.map { hostIDMap[$0] ?? $0 }
                if let match = existing.snippetsByID[record.id] {
                    if overwrite {
                        match.title = record.title
                        match.body = record.body
                        match.tags = record.tags
                        match.sendNewline = record.sendNewline
                        match.scopeHostIDs = scope
                        result.updated += 1
                    } else { result.skipped += 1 }
                } else {
                    context.insert(Snippet(
                        id: record.id, title: record.title, body: record.body, tags: record.tags,
                        sendNewline: record.sendNewline, scopeHostIDs: scope
                    ))
                    result.added += 1
                }
            }

            // Workspaces, their hosts mapped to the hosts matched above. The layout goes with the host list it was
            // made for, and is dropped by the model if it no longer fits.
            for record in archive.workspaces ?? [] {
                let hostIDs = record.hostIDs.map { hostIDMap[$0] ?? $0 }
                let opening = WorkspaceOpening(rawValue: record.opening) ?? .currentWindowTabs
                if let match = existing.workspacesByID[record.id] {
                    if overwrite {
                        match.name = record.name
                        match.hostIDs = hostIDs
                        match.startups = record.startups ?? []
                        match.broadcastsOnOpen = record.broadcastsOnOpen ?? false
                        match.opening = opening
                        match.reusesOpenSessions = record.reusesOpenSessions
                        match.layout = record.layout
                        match.sortOrder = record.sortOrder
                        result.updated += 1
                    } else { result.skipped += 1 }
                } else {
                    context.insert(SavedWorkspace(
                        id: record.id, name: record.name, hostIDs: hostIDs, opening: opening,
                        reusesOpenSessions: record.reusesOpenSessions, layout: record.layout,
                        startups: record.startups ?? [], broadcastsOnOpen: record.broadcastsOnOpen ?? false,
                        sortOrder: record.sortOrder, createdAt: record.createdAt
                    ))
                    result.added += 1
                }
            }

            // Known host keys. A differing key for a known host is surfaced, never
            // overwritten — not even when preferring the import.
            for record in archive.knownHostKeys {
                switch existing.classify(knownHost: record) {
                case .identical:
                    result.skipped += 1
                case .conflict(let conflict):
                    result.hostKeyConflicts.append(conflict)
                case .new:
                    context.insert(KnownHostKey(
                        id: record.id, hostPattern: record.hostPattern, keyType: record.keyType,
                        publicKeyBlob: record.publicKeyBlob, fingerprintSHA256: record.fingerprintSHA256,
                        addedAt: record.addedAt, source: record.source, revoked: record.revoked
                    ))
                    result.added += 1
                }
            }

            try context.save()
        } catch {
            context.rollback()
            throw error
        }

        // Themes live in a file of this Mac, so they are handed back for the caller to save.
        if let themes = archive.themes {
            result.themes = CustomThemes.merged(
                current: currentThemes, imported: themes,
                preferImported: overwrite, replacingAll: mode == .replace
            )
        }
        // Preferences are the person's choice to restore (they may not want this Mac's look changed), and are
        // applied only now that the catalogue has gone in.
        if restorePreferences, let preferences = archive.preferences {
            let settings = try context.fetch(FetchDescriptor<AppSettings>()).first ?? {
                let created = AppSettings()
                context.insert(created)
                return created
            }()
            preferences.restore(into: settings, defaults: defaults)
            try context.save()
        }
        return result
    }

    // MARK: Helpers

    private static func wipeCatalogue(_ context: ModelContext) throws {
        for host in try context.fetch(FetchDescriptor<SSHHost>()) { context.delete(host) }
        for node in try context.fetch(FetchDescriptor<TreeNode>()) { context.delete(node) }
        for identity in try context.fetch(FetchDescriptor<Identity>()) { context.delete(identity) }
        for item in try context.fetch(FetchDescriptor<VaultItem>()) { context.delete(item) }
        for key in try context.fetch(FetchDescriptor<VaultKey>()) { context.delete(key) }
        for key in try context.fetch(FetchDescriptor<KnownHostKey>()) { context.delete(key) }
        for snippet in try context.fetch(FetchDescriptor<Snippet>()) { context.delete(snippet) }
        for workspace in try context.fetch(FetchDescriptor<SavedWorkspace>()) { context.delete(workspace) }
    }

    /// Seals `payload` under this device's key and points `identity` at it.
    private static func store(
        _ payload: VaultPayload,
        for identity: Identity,
        preferredID: UUID,
        existing: Existing,
        context: ModelContext,
        vault: Vault
    ) async throws {
        if let currentID = identity.vaultItemID, let item = existing.vaultItemsByID[currentID] {
            try await VaultItemBridge.update(item, to: payload, using: vault)
        } else {
            let id = existing.vaultItemsByID[preferredID] == nil ? preferredID : UUID()
            let item = try await VaultItemBridge.makeItem(for: payload, id: id, using: vault)
            context.insert(item)
            identity.vaultItemID = item.id
        }
    }

    /// A snapshot of the current store, indexed for matching.
    private struct Existing {
        var foldersByID: [UUID: TreeNode]
        var hosts: [SSHHost]
        var identities: [Identity]
        var snippetsByID: [UUID: Snippet]
        var workspacesByID: [UUID: SavedWorkspace]
        var knownHosts: [KnownHostKey]
        var vaultItemsByID: [UUID: VaultItem]
        var forwardIDs: Set<UUID>

        init(context: ModelContext) throws {
            foldersByID = Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<TreeNode>()).filter(\.isFolder).map { ($0.id, $0) })
            hosts = try context.fetch(FetchDescriptor<SSHHost>())
            identities = try context.fetch(FetchDescriptor<Identity>())
            snippetsByID = Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<Snippet>()).map { ($0.id, $0) })
            workspacesByID = Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<SavedWorkspace>()).map { ($0.id, $0) })
            knownHosts = try context.fetch(FetchDescriptor<KnownHostKey>())
            vaultItemsByID = Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<VaultItem>()).map { ($0.id, $0) })
            forwardIDs = Set(try context.fetch(FetchDescriptor<PortForward>()).map(\.id))
        }

        /// UUID first; failing that, `hostname:port` plus username, for records that
        /// were created independently on two machines.
        func match(host record: BackupArchive.HostRecord, archive: BackupArchive) -> SSHHost? {
            if let byID = hosts.first(where: { $0.id == record.id }) { return byID }
            let username = record.usesNoAuthentication == true
                ? record.noAuthenticationUsername
                : record.identityID.flatMap { id in archive.identities.first { $0.id == id } }?.username
            return hosts.first {
                $0.hostname == record.hostname && $0.port == record.port
                    && $0.loginUsername == username
            }
        }

        func match(identity record: BackupArchive.IdentityRecord) -> Identity? {
            if let byID = identities.first(where: { $0.id == record.id }) { return byID }
            return identities.first {
                $0.username == record.username && $0.name == record.name && $0.kind == record.kind
            }
        }

        enum KnownHostClass {
            case new, identical
            case conflict(HostKeyConflict)
        }

        func classify(knownHost record: BackupArchive.KnownHostRecord) -> KnownHostClass {
            let forPattern = knownHosts.filter { $0.hostPattern == record.hostPattern }
            if forPattern.contains(where: { $0.publicKeyBlob == record.publicKeyBlob }) { return .identical }
            if let pinned = forPattern.first(where: { !$0.revoked }), !record.revoked {
                return .conflict(HostKeyConflict(
                    hostPattern: record.hostPattern,
                    storedFingerprint: pinned.fingerprintSHA256,
                    importedFingerprint: record.fingerprintSHA256
                ))
            }
            return .new
        }
    }
}

private extension BackupArchive.HostRecord {
    /// Equality ignoring identifiers that legitimately differ between machines.
    func sameContent(as other: BackupArchive.HostRecord) -> Bool {
        var a = self, b = other
        a.id = b.id
        a.identityID = b.identityID
        a.groupID = b.groupID
        a.sortOrder = b.sortOrder
        a.jumpHostIDs = b.jumpHostIDs
        a.isFavourite = a.isFavourite ?? false
        b.isFavourite = b.isFavourite ?? false
        a.portForwards = a.portForwards.map { var f = $0; f.id = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!; return f }
        b.portForwards = b.portForwards.map { var f = $0; f.id = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!; return f }
        return a == b
    }
}
