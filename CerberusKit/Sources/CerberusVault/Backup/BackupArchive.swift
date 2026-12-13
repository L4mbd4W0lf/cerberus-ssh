import Foundation
import CerberusModels

/// The plaintext inside a `.cerberusvault` file: a portable,
/// SwiftData-independent snapshot of the catalogue.
///
/// Records mirror the persisted models field for field, minus device-specific state
/// (`lastConnectedAt`, `connectionCount`) and `AppSettings`, which is never exported.
public struct BackupArchive: Codable, Sendable, Equatable {
    public static let schemaVersion = 1

    public var schemaVersion: Int = BackupArchive.schemaVersion
    public var createdAt: Date
    public var groups: [GroupRecord] = []
    public var hosts: [HostRecord] = []
    public var identities: [IdentityRecord] = []
    /// Optional so backups made before vault keys existed still decode.
    public var keys: [KeyRecord]?
    /// Empty for a catalogue-only export, which is safe to share with a colleague.
    public var secrets: [SecretRecord] = []
    public var knownHostKeys: [KnownHostRecord] = []
    public var snippets: [SnippetRecord] = []
    /// Saved workspaces. Optional so every backup made before they existed still decodes.
    public var workspaces: [WorkspaceRecord]?
    /// The person's own terminal themes (made in the editor or imported from iTerm2), which hosts may name.
    /// Optional so every backup made before they were included still decodes.
    public var themes: [StoredTheme]?
    /// Appearance and behaviour preferences (never security settings, see ``PreferencesRecord``). Optional for
    /// the same reason.
    public var preferences: PreferencesRecord?

    public init(createdAt: Date = Date()) {
        self.createdAt = createdAt
    }

    public var includesSecrets: Bool { !secrets.isEmpty }

    /// A folder of the host tree. Still called a group, and kept under `groups`, because that is how backups
    /// name it on disk. `sortIndex` is no longer used for anything, and is written as 0 so older readers still decode it.
    public struct GroupRecord: Codable, Sendable, Equatable {
        public var id: UUID
        public var name: String
        public var sortIndex: Int
        public var colorTag: String?
        public var parentID: UUID?
        /// The folder's place among its siblings in Custom Order. Optional so older backups still decode.
        public var sortOrder: Int?
    }

    public struct ForwardRecord: Codable, Sendable, Equatable {
        public var id: UUID
        public var kind: ForwardKind
        public var bindAddress: String
        public var bindPort: Int
        public var destinationHost: String?
        public var destinationPort: Int?
        public var autoStart: Bool
        /// Optional so backups made before forwards could be switched off still decode (as on).
        public var isEnabled: Bool?
        /// Optional so backups made before forwards could be named still decode.
        public var name: String?
    }

    public struct HostRecord: Codable, Sendable, Equatable {
        public var id: UUID
        public var name: String
        public var hostname: String
        public var port: Int
        public var identityID: UUID?
        public var groupID: UUID?
        /// The host's place among its siblings in Custom Order. Optional so older backups still decode.
        public var sortOrder: Int?
        public var tags: [String]
        public var jumpHostIDs: [UUID]
        public var environment: [String: String]
        public var initialCommand: String?
        public var terminalType: String
        public var themeID: String?
        public var keepAliveInterval: Int
        public var autoReconnect: Bool
        public var loggingEnabled: Bool
        /// Optional so backups made before this existed still decode.
        public var recordInput: Bool?
        public var agentForwarding: Bool
        public var compression: Bool
        public var notes: String?
        /// Optional so backups made before favourites existed still decode (as not a favourite).
        public var isFavourite: Bool?
        /// Optional so backups made before hosts could skip authentication still decode.
        public var usesNoAuthentication: Bool?
        public var noAuthenticationUsername: String?
        public var portForwards: [ForwardRecord]
    }

    public struct IdentityRecord: Codable, Sendable, Equatable {
        public var id: UUID
        public var name: String
        public var username: String
        public var kind: IdentityKind
        public var vaultItemID: UUID?
        public var publicKeyFingerprint: String?
        public var keyAlgorithm: String?
        public var keyIsEncrypted: Bool
        public var agentKeyComment: String?
        /// Optional so backups made before vault keys existed still decode.
        public var vaultKeyID: UUID?
    }

    /// A key kept in the vault. Its private half, when included, is in ``secrets``.
    public struct KeyRecord: Codable, Sendable, Equatable {
        public var id: UUID
        public var name: String
        public var algorithm: String
        public var fingerprintSHA256: String
        public var publicKeyLine: String
        public var isEncrypted: Bool
        public var origin: KeyOrigin
        public var vaultItemID: UUID?
        public var createdAt: Date
    }

    public struct SecretRecord: Codable, Sendable, Equatable {
        public var vaultItemID: UUID
        public var payload: VaultPayload
    }

    public struct KnownHostRecord: Codable, Sendable, Equatable {
        public var id: UUID
        public var hostPattern: String
        public var keyType: String
        public var publicKeyBlob: Data
        public var fingerprintSHA256: String
        public var addedAt: Date
        public var source: HostKeySource
        public var revoked: Bool
    }

    public struct SnippetRecord: Codable, Sendable, Equatable {
        public var id: UUID
        public var title: String
        public var body: String
        public var tags: [String]
        public var sendNewline: Bool
        public var scopeHostIDs: [UUID]
    }

    /// A saved workspace. Its hosts are by host id, as in the store; a restore maps them to the hosts it matched.
    public struct WorkspaceRecord: Codable, Sendable, Equatable {
        public var id: UUID
        public var name: String
        public var hostIDs: [UUID]
        /// A ``WorkspaceOpening`` raw value, kept as text so a value from a newer app still decodes.
        public var opening: String
        public var reusesOpenSessions: Bool
        public var layout: SavedPaneLayout?
        /// What each host types once connected, by position. Optional (and left out when there is none) so the
        /// files stay as small as they were.
        public var startups: [PaneStartup?]?
        public var broadcastsOnOpen: Bool?
        public var sortOrder: Int
        public var createdAt: Date
    }

    // MARK: Encoding

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> BackupArchive {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let archive: BackupArchive
        do {
            archive = try decoder.decode(BackupArchive.self, from: data)
        } catch {
            // This is the plaintext of a file that has already authenticated, so the passphrase was right.
            throw VaultArchiveError.unreadableContents
        }
        guard archive.schemaVersion <= BackupArchive.schemaVersion else {
            throw VaultArchiveError.unsupportedVersion(UInt8(clamping: archive.schemaVersion))
        }
        return archive
    }
}

// MARK: - Model → record

extension BackupArchive.GroupRecord {
    init(folder: TreeNode) {
        self.init(id: folder.id, name: folder.name, sortIndex: 0, colorTag: folder.colorTag, parentID: folder.parent?.id,
                  sortOrder: folder.sortOrder)
    }
}

extension BackupArchive.ForwardRecord {
    init(_ forward: PortForward) {
        self.init(
            id: forward.id, kind: forward.kind, bindAddress: forward.bindAddress,
            bindPort: forward.bindPort, destinationHost: forward.destinationHost,
            destinationPort: forward.destinationPort, autoStart: forward.autoStart, isEnabled: forward.isEnabled, name: forward.name
        )
    }
}

extension BackupArchive.HostRecord {
    init(_ host: SSHHost) {
        self.init(
            id: host.id, name: host.name, hostname: host.hostname, port: host.port,
            identityID: host.liveIdentity?.id, groupID: host.folder?.id, sortOrder: host.node?.sortOrder, tags: host.tags,
            jumpHostIDs: host.jumpHostIDs, environment: host.environment,
            initialCommand: host.initialCommand, terminalType: host.terminalType,
            themeID: host.themeID, keepAliveInterval: host.keepAliveInterval,
            autoReconnect: host.autoReconnect, loggingEnabled: host.loggingEnabled,
            recordInput: host.recordInput,
            agentForwarding: host.agentForwarding, compression: host.compression,
            notes: host.notes,
            isFavourite: host.isFavourite,
            usesNoAuthentication: host.usesNoAuthentication ? true : nil,
            noAuthenticationUsername: host.noAuthenticationUsername,
            portForwards: (host.portForwards ?? [])
                .map(BackupArchive.ForwardRecord.init)
                .sorted { $0.id.uuidString < $1.id.uuidString }
        )
    }
}

extension BackupArchive.IdentityRecord {
    init(_ identity: Identity) {
        self.init(
            id: identity.id, name: identity.name, username: identity.username,
            kind: identity.kind, vaultItemID: identity.vaultItemID,
            publicKeyFingerprint: identity.publicKeyFingerprint,
            keyAlgorithm: identity.keyAlgorithm, keyIsEncrypted: identity.keyIsEncrypted,
            agentKeyComment: identity.agentKeyComment, vaultKeyID: identity.vaultKeyID
        )
    }
}

extension BackupArchive.KeyRecord {
    init(_ key: VaultKey) {
        self.init(
            id: key.id, name: key.name, algorithm: key.algorithm,
            fingerprintSHA256: key.fingerprintSHA256, publicKeyLine: key.publicKeyLine,
            isEncrypted: key.isEncrypted, origin: key.origin, vaultItemID: key.vaultItemID,
            createdAt: key.createdAt
        )
    }
}

extension BackupArchive.KnownHostRecord {
    init(_ key: KnownHostKey) {
        self.init(
            id: key.id, hostPattern: key.hostPattern, keyType: key.keyType,
            publicKeyBlob: key.publicKeyBlob, fingerprintSHA256: key.fingerprintSHA256,
            addedAt: key.addedAt, source: key.source, revoked: key.revoked
        )
    }
}

extension BackupArchive.SnippetRecord {
    init(_ snippet: Snippet) {
        self.init(
            id: snippet.id, title: snippet.title, body: snippet.body, tags: snippet.tags,
            sendNewline: snippet.sendNewline, scopeHostIDs: snippet.scopeHostIDs
        )
    }
}

extension BackupArchive.WorkspaceRecord {
    init(_ workspace: SavedWorkspace) {
        self.init(
            id: workspace.id, name: workspace.name, hostIDs: workspace.hostIDs, opening: workspace.openingRawValue,
            reusesOpenSessions: workspace.reusesOpenSessions, layout: workspace.layout,
            startups: workspace.startupData == nil ? nil : workspace.startups,
            broadcastsOnOpen: workspace.broadcastsOnOpen ? true : nil,
            sortOrder: workspace.sortOrder, createdAt: workspace.createdAt
        )
    }
}
