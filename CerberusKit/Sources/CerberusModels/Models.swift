import Foundation
import SwiftData

// MARK: - TreeNode

/// One entry in the host tree. A node with a ``host`` is a host row; one without is a folder.
/// Folders and hosts nest by the same ``children`` relationship, so the sidebar is a single tree.
///
/// Every host has exactly one node of its own (made with the host, removed with it); it sits under a
/// folder, or at the top level when it has no parent. Only folders have children, and only they carry a
/// name and a colour of their own: a host node is named by its host and takes the colour of its folders.
@Model
public final class TreeNode {
    public var id: UUID = UUID()
    /// The folder's name. Empty for a host node, which is named by its host (see ``title``).
    public var name: String = ""
    public var colorTag: String?
    /// Where the node sits among its siblings in Custom Order (0, 1, 2…). SwiftData keeps relationships unordered,
    /// so the order is a number of its own. Other sort orders ignore it.
    public var sortOrder: Int = 0

    public var parent: TreeNode?

    @Relationship(deleteRule: .cascade, inverse: \TreeNode.parent)
    public var children: [TreeNode]? = []

    /// The host this node shows; nil for a folder. The other side is ``SSHHost/node``.
    public var host: SSHHost?

    public init(
        id: UUID = UUID(),
        name: String = "",
        colorTag: String? = nil,
        sortOrder: Int = TreeNode.endOfOrder,
        parent: TreeNode? = nil,
        host: SSHHost? = nil
    ) {
        self.id = id
        self.name = name
        self.colorTag = colorTag
        self.sortOrder = sortOrder
        self.parent = parent
        self.host = host
    }

    /// A ``sortOrder`` that puts a node after its siblings in Custom Order: the time in milliseconds, which is more
    /// than the 0, 1, 2… that a drop numbers the siblings with, and grows with each node made.
    public static var endOfOrder: Int { Int(Date().timeIntervalSince1970 * 1000) }

    /// Shown as a host row.
    public var isHost: Bool { host != nil }

    /// A folder: a node with no host assigned.
    public var isFolder: Bool { host == nil }

    /// What the row says: the host's label, or the folder's name.
    public var title: String { host?.displayLabel ?? name }

    /// The id the sidebar selects the row by: the host's, so a selected host row is the host itself; a folder's own.
    public var rowID: UUID { host?.id ?? id }

    /// The names of the folders from the top down to the one this node is (or, for a host node, is in);
    /// empty at the top level. Used for display and search.
    public var pathComponents: [String] {
        var components: [String] = []
        var node: TreeNode? = isFolder ? self : parent
        var guardCount = 0
        while let current = node, guardCount < 64 {
            components.append(current.name)
            node = current.parent
            guardCount += 1
        }
        return components.reversed()
    }

    /// Every node below this one, at any depth (not this node itself). Guards against a corrupt cycle.
    public var descendants: [TreeNode] {
        var found: [TreeNode] = []
        var seen: Set<UUID> = [id]
        var frontier = children ?? []
        while let next = frontier.popLast() {
            guard seen.insert(next.id).inserted else { continue }
            found.append(next)
            frontier.append(contentsOf: next.children ?? [])
        }
        return found
    }

    /// Whether this node is `other` or somewhere below it.
    public func isInside(_ other: TreeNode) -> Bool {
        var node: TreeNode? = self
        var guardCount = 0
        while let current = node, guardCount < 1_000 {
            if current.id == other.id { return true }
            node = current.parent
            guardCount += 1
        }
        return false
    }

    /// Whether a node may be moved under `newParent` (nil: the top level): only a folder takes children,
    /// and a folder can't go into itself or one of its own descendants, which would orphan the subtree.
    public func canMove(under newParent: TreeNode?) -> Bool {
        guard let newParent else { return true }
        return newParent.isFolder && !newParent.isInside(self)
    }

    /// Moves the node under `newParent` (nil: the top level).
    public func move(under newParent: TreeNode?) {
        guard newParent?.id != parent?.id else { return }
        parent = newParent
        // Arrives at the end of its new folder in Custom Order.
        sortOrder = Self.endOfOrder
    }

    /// Gives every host that has no node one at the top level, so no host is missing from the sidebar. Hosts get
    /// their node when they are made, so this only mends a store that was changed some other way. Returns how many.
    @discardableResult
    public static func repairMissingNodes(in context: ModelContext) -> Int {
        guard let hosts = try? context.fetch(FetchDescriptor<SSHHost>()) else { return 0 }
        let orphans = hosts.filter { $0.node == nil }
        for host in orphans { host.move(to: nil) }
        if !orphans.isEmpty { try? context.save() }
        return orphans.count
    }
}

// MARK: - SSHHost

/// A remote endpoint.
@Model
public final class SSHHost {
    public var id: UUID = UUID()
    public var name: String = ""
    public var hostname: String = ""
    public var port: Int = 22

    public var identity: Identity?
    /// The host's place in the tree: its node, which says which folder it is in. See ``TreeNode``.
    @Relationship(deleteRule: .cascade, inverse: \TreeNode.host)
    public var node: TreeNode?

    public var tags: [String] = []

    /// Ordered ProxyJump hops, by ``SSHHost/id``.
    ///
    /// IDs rather than a relationship: SwiftData relationships are *unordered*
    /// sets, and hop order is load-bearing for correctness, so the ordering is kept
    /// explicitly here and resolved via ``JumpChainResolver``. This also avoids a
    /// self-referencing many-to-many relationship, which CloudKit handles poorly.
    public var jumpHostIDs: [UUID] = []

    @Relationship(deleteRule: .cascade, inverse: \PortForward.host)
    public var portForwards: [PortForward]? = []

    public var environment: [String: String] = [:]
    public var initialCommand: String?
    public var terminalType: String = "xterm-256color"
    public var themeID: String?
    public var keepAliveInterval: Int = 60
    public var autoReconnect: Bool = false
    public var loggingEnabled: Bool = false
    /// Also record what is typed (never at password prompts). Off unless chosen.
    public var recordInput: Bool = false
    public var agentForwarding: Bool = false
    public var compression: Bool = false
    public var lastConnectedAt: Date?
    public var connectionCount: Int = 0
    public var notes: String?
    /// The operating system found on the server at the last connect, as an ``OperatingSystem`` raw value.
    /// Stored as text so a newer app's value does not break an older one's store.
    public var detectedOSRawValue: String?
    /// The server's own description of that system, e.g. `Ubuntu 24.04.1 LTS`.
    public var detectedOSVersion: String?
    /// Listed in the sidebar's Favourites tab. A personal marker: Duplicate does not copy it.
    public var isFavourite: Bool = false
    /// A public server that lets anyone in: sign in with the SSH "none" method, sending ``noAuthenticationUsername``
    /// and no secret. The host then has no identity.
    public var usesNoAuthentication: Bool = false
    public var noAuthenticationUsername: String?

    public init(
        id: UUID = UUID(),
        name: String = "",
        hostname: String = "",
        port: Int = 22,
        identity: Identity? = nil,
        folder: TreeNode? = nil,
        tags: [String] = [],
        jumpHostIDs: [UUID] = [],
        terminalType: String = "xterm-256color",
        keepAliveInterval: Int = 60,
        autoReconnect: Bool = false
    ) {
        self.id = id
        self.name = name
        self.hostname = hostname
        self.port = port
        self.identity = identity
        self.tags = tags
        self.jumpHostIDs = jumpHostIDs
        self.terminalType = terminalType
        self.keepAliveInterval = keepAliveInterval
        self.autoReconnect = autoReconnect
        self.node = TreeNode(parent: folder, host: self)
    }

    /// `hostname:port`, the primary key for host-key lookups.
    public var hostKeyPattern: String { "\(hostname):\(port)" }

    public var displayLabel: String { name.isEmpty ? hostname : name }

    /// The user name this host signs in as, from its identity or, with no authentication, from the host itself.
    public var loginUsername: String? {
        usesNoAuthentication ? noAuthenticationUsername : liveIdentity?.username
    }

    /// The identity, unless it has been deleted. One that is deleted but not yet saved away still hangs off the host
    /// and reading it traps; a row on screen can be redrawn in that moment, so everything that reads a host's
    /// identity goes through here.
    public var liveIdentity: Identity? {
        guard let identity, !identity.isDeleted, identity.modelContext != nil else { return nil }
        return identity
    }

    /// Whether there is something to sign in with: an identity, or the no-authentication switch.
    public var hasLogin: Bool { usesNoAuthentication || liveIdentity != nil }

    /// What the last connect found running on the server; nil until one has.
    public var detectedOS: OperatingSystem? {
        get { detectedOSRawValue.flatMap(OperatingSystem.init(rawValue:)) }
        set { detectedOSRawValue = newValue?.rawValue }
    }

    /// The folder the host is in; nil at the top level.
    public var folder: TreeNode? { node?.parent }

    /// The names of the folders above the host, from the top down; empty at the top level.
    public var folderPath: [String] { node?.pathComponents ?? [] }

    /// Files the host in `newFolder` (nil: the top level), giving it a node if it somehow has none.
    public func move(to newFolder: TreeNode?) {
        guard let node else {
            self.node = TreeNode(parent: newFolder, host: self)
            return
        }
        node.move(under: newFolder)
    }
}

// MARK: - Identity

/// Credential metadata. Carries **no** secret material.
@Model
public final class Identity {
    public var id: UUID = UUID()
    public var name: String = ""
    public var username: String = ""

    /// Stored as a raw value so the schema stays CloudKit-compatible.
    public var kindRawValue: String = IdentityKind.password.rawValue

    /// Points at the sealed ``VaultItem``. Nil for `.agent` identities.
    public var vaultItemID: UUID?

    public var publicKeyFingerprint: String?
    public var keyAlgorithm: String?
    public var keyIsEncrypted: Bool = false
    public var agentKeyComment: String?

    /// A key kept in the vault (``VaultKey``) that this identity signs in with. When set it
    /// takes the place of ``vaultItemID`` for a private-key identity.
    public var vaultKeyID: UUID?

    @Relationship(inverse: \SSHHost.identity)
    public var hosts: [SSHHost]? = []

    /// Gets ready to be deleted: each host that signed in with this identity signs in with none instead, as the
    /// same user, rather than being left with nothing to sign in with.
    public func releaseHosts() {
        for host in hosts ?? [] where !host.isDeleted {
            host.usesNoAuthentication = true
            host.noAuthenticationUsername = username
            host.identity = nil
        }
    }

    public init(
        id: UUID = UUID(),
        name: String = "",
        username: String = "",
        kind: IdentityKind = .password,
        vaultItemID: UUID? = nil,
        publicKeyFingerprint: String? = nil,
        keyAlgorithm: String? = nil,
        keyIsEncrypted: Bool = false
    ) {
        self.id = id
        self.name = name
        self.username = username
        self.kindRawValue = kind.rawValue
        self.vaultItemID = vaultItemID
        self.publicKeyFingerprint = publicKeyFingerprint
        self.keyAlgorithm = keyAlgorithm
        self.keyIsEncrypted = keyIsEncrypted
    }

    public var kind: IdentityKind {
        get { IdentityKind(rawValue: kindRawValue) ?? .password }
        set { kindRawValue = newValue.rawValue }
    }
}

// MARK: - VaultKey

/// A named SSH key kept in the vault, which identities can use. The private
/// half is sealed in the ``VaultItem`` this points at; everything here is safe to show.
@Model
public final class VaultKey {
    public var id: UUID = UUID()
    /// Unique among keys, compared the way ``IdentityName`` compares names.
    public var name: String = ""
    /// Wire name, e.g. `ssh-ed25519`.
    public var algorithm: String = ""
    public var fingerprintSHA256: String = ""
    /// The `authorized_keys` line: `ssh-ed25519 AAAA… comment`.
    public var publicKeyLine: String = ""
    public var isEncrypted: Bool = false
    public var originRawValue: String = KeyOrigin.imported.rawValue
    public var vaultItemID: UUID?
    public var createdAt: Date = Date()

    public init(
        id: UUID = UUID(), name: String = "", algorithm: String = "", fingerprintSHA256: String = "",
        publicKeyLine: String = "", isEncrypted: Bool = false, origin: KeyOrigin = .imported,
        vaultItemID: UUID? = nil, createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.algorithm = algorithm
        self.fingerprintSHA256 = fingerprintSHA256
        self.publicKeyLine = publicKeyLine
        self.isEncrypted = isEncrypted
        self.originRawValue = origin.rawValue
        self.vaultItemID = vaultItemID
        self.createdAt = createdAt
    }

    public var origin: KeyOrigin {
        get { KeyOrigin(rawValue: originRawValue) ?? .imported }
        set { originRawValue = newValue.rawValue }
    }
}

// MARK: - VaultItem

/// Sealed credential blob. Ciphertext only — safe to sync.
@Model
public final class VaultItem {
    public var id: UUID = UUID()
    public var ciphertext: Data = Data()
    public var nonce: Data = Data()
    public var keyVersion: Int = 1
    public var updatedAt: Date = Date()

    public init(
        id: UUID = UUID(),
        ciphertext: Data = Data(),
        nonce: Data = Data(),
        keyVersion: Int = 1,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.ciphertext = ciphertext
        self.nonce = nonce
        self.keyVersion = keyVersion
        self.updatedAt = updatedAt
    }
}

// MARK: - KnownHostKey

/// App-private trust store entry.
@Model
public final class KnownHostKey {
    public var id: UUID = UUID()
    public var hostPattern: String = ""
    public var keyType: String = ""
    public var publicKeyBlob: Data = Data()
    public var fingerprintSHA256: String = ""
    public var addedAt: Date = Date()
    public var sourceRawValue: String = HostKeySource.tofu.rawValue
    public var revoked: Bool = false

    public init(
        id: UUID = UUID(),
        hostPattern: String = "",
        keyType: String = "",
        publicKeyBlob: Data = Data(),
        fingerprintSHA256: String = "",
        addedAt: Date = Date(),
        source: HostKeySource = .tofu,
        revoked: Bool = false
    ) {
        self.id = id
        self.hostPattern = hostPattern
        self.keyType = keyType
        self.publicKeyBlob = publicKeyBlob
        self.fingerprintSHA256 = fingerprintSHA256
        self.addedAt = addedAt
        self.sourceRawValue = source.rawValue
        self.revoked = revoked
    }

    public var source: HostKeySource {
        get { HostKeySource(rawValue: sourceRawValue) ?? .tofu }
        set { sourceRawValue = newValue.rawValue }
    }
}

// MARK: - PortForward

/// Tunnel definition.
@Model
public final class PortForward {
    public var id: UUID = UUID()
    public var kindRawValue: String = ForwardKind.local.rawValue
    public var bindAddress: String = "127.0.0.1"
    public var bindPort: Int = 0
    public var destinationHost: String?
    public var destinationPort: Int?
    public var autoStart: Bool = false
    /// An optional name, to tell forwards apart at a glance ("Staging database").
    public var name: String?
    /// A forward that is switched off is kept (so it need not be entered again) but is never
    /// started, and a running one is stopped.
    public var isEnabled: Bool = true

    public var host: SSHHost?

    public init(
        id: UUID = UUID(),
        kind: ForwardKind = .local,
        bindAddress: String = "127.0.0.1",
        bindPort: Int = 0,
        destinationHost: String? = nil,
        destinationPort: Int? = nil,
        autoStart: Bool = false,
        isEnabled: Bool = true,
        name: String? = nil,
        host: SSHHost? = nil
    ) {
        self.id = id
        self.isEnabled = isEnabled
        self.name = name
        self.kindRawValue = kind.rawValue
        self.bindAddress = bindAddress
        self.bindPort = bindPort
        self.destinationHost = destinationHost
        self.destinationPort = destinationPort
        self.autoStart = autoStart
        self.host = host
    }

    public var kind: ForwardKind {
        get { ForwardKind(rawValue: kindRawValue) ?? .local }
        set { kindRawValue = newValue.rawValue }
    }
}

// MARK: - Snippet

/// Reusable command text.
@Model
public final class Snippet {
    public var id: UUID = UUID()
    public var title: String = ""
    public var body: String = ""
    public var tags: [String] = []
    public var sendNewline: Bool = true
    public var scopeHostIDs: [UUID] = []

    public init(
        id: UUID = UUID(),
        title: String = "",
        body: String = "",
        tags: [String] = [],
        sendNewline: Bool = true,
        scopeHostIDs: [UUID] = []
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.tags = tags
        self.sendNewline = sendNewline
        self.scopeHostIDs = scopeHostIDs
    }

    public var isGlobal: Bool { scopeHostIDs.isEmpty }
}

// MARK: - AppSettings

/// Singleton preferences record. Local-only, never synced.
@Model
public final class AppSettings {
    public var id: UUID = UUID()
    public var defaultThemeID: String = "cerberus-dark"
    public var fontName: String = "SFMono-Regular"
    public var fontSize: Double = 13
    public var scrollbackLines: Int = 10_000
    public var defaultTerminalType: String = "xterm-256color"
    /// A ``TerminalCursorStyle`` raw value.
    public var cursorStyleRawValue: String = TerminalCursorStyle.blinkBlock.rawValue
    /// Remote programs may not write to the clipboard (OSC 52) unless allowed.
    public var allowRemoteClipboardWrite: Bool = false
    /// Ask before pasting text that contains a newline.
    public var confirmMultilinePaste: Bool = true
    public var biometricGatePolicy: String = "on-reveal"
    public var logRetentionDays: Int = 30
    /// Delete the oldest logs beyond this total size. 0 means no cap.
    public var logMaxMegabytes: Int = 1_024

    /// Both false on a fresh install — storage is local-only until opted in.
    public var syncCatalogueEnabled: Bool = false
    public var syncVaultEnabled: Bool = false

    public var lastExportAt: Date?

    public init(id: UUID = UUID()) {
        self.id = id
    }

    public var cursorStyle: TerminalCursorStyle {
        get { TerminalCursorStyle(rawValue: cursorStyleRawValue) ?? .blinkBlock }
        set { cursorStyleRawValue = newValue.rawValue }
    }

    /// Vault sync requires catalogue sync.
    public var effectiveVaultSync: Bool { syncCatalogueEnabled && syncVaultEnabled }
}

// MARK: - Schema

public enum CerberusSchema {
    /// Every persisted type, in dependency order.
    public static let allModels: [any PersistentModel.Type] = [
        TreeNode.self,
        SSHHost.self,
        Identity.self,
        VaultItem.self,
        VaultKey.self,
        KnownHostKey.self,
        PortForward.self,
        Snippet.self,
        SavedWorkspace.self,
        AppSettings.self,
    ]

    /// The version the app's models are at (``CerberusSchemaCurrent``), as `1.5.0`.
    public static var currentVersion: String { text(of: CerberusSchemaCurrent.versionIdentifier) }

    /// The first version whose catalogue is a tree of nodes. Any store older than this still has host groups.
    static let firstTreeVersion = Schema.Version(1, 4, 0)

    static func text(of version: Schema.Version) -> String { "\(version.major).\(version.minor).\(version.patch)" }

    static func version(from text: String) -> Schema.Version? {
        let parts = text.split(separator: ".").compactMap { Int($0) }
        return parts.count == 3 ? Schema.Version(parts[0], parts[1], parts[2]) : nil
    }

    /// Why a catalogue was not opened.
    public enum StoreError: Error, CustomStringConvertible {
        /// The file was written by a newer version of the app. Opening it with these models would quietly drop
        /// what is newer in it, so it is not opened.
        case newerThanApp(stored: String, app: String)

        public var description: String {
            switch self {
            case .newerThanApp(let stored, let app):
                "The catalogue was written by a newer version of CerberusSSH (\(stored); this is \(app)). Update the app to open it."
            }
        }
    }

    /// Local-only container. The default, no CloudKit attached. `at` is for tests; the app uses
    /// ``storeURL``, after moving a catalogue left in the old shared location.
    ///
    /// The store is opened with the current models and no migration plan, so SwiftData makes the changes it can
    /// itself (see the notes on ``CerberusSchemaCurrent``). Two things come first: a catalogue from an older version
    /// is copied aside (``StoreBackups``), and one from the days of host groups goes through the one step that needs
    /// code, which is the only time a plan is used.
    public static func localContainer(inMemory: Bool = false, at url: URL? = nil, backupFolder: URL? = nil) throws -> ModelContainer {
        let schema = Schema(versionedSchema: CerberusSchemaCurrent.self)
        if inMemory {
            return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        }
        let target = url ?? storeURL
        if url == nil { adoptLegacyStore(from: legacyStoreURL, to: target) }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)

        // A restore the person asked for (Settings ▸ Advanced) is carried out first, and is itself migrated as it
        // opens, from the copy it came from, so that is not copied again.
        let backups = backupFolder ?? StoreBackups.folder(for: target)
        let restored = StoreBackups.applyPendingRestore(storeAt: target, currentVersion: currentVersion, in: backups)
        let stored = StoreBackups.storedVersion(of: target)
        let storedVersion = stored.flatMap(version(from:))
        if let stored, let storedVersion, storedVersion > CerberusSchemaCurrent.versionIdentifier {
            throw StoreError.newerThanApp(stored: stored, app: currentVersion)
        }
        if !restored { StoreBackups.backUpBeforeMigrating(storeAt: target, currentVersion: currentVersion, in: backups) }

        let configuration = ModelConfiguration(schema: schema, url: target, cloudKitDatabase: .none)
        if let storedVersion, storedVersion < firstTreeVersion {
            // Older than 1.3.0 differs from 1.3.0 only by properties SwiftData adds itself, so opening it with the 1.3.0
            // models brings it there; the step to the tree of nodes then needs the plan.
            if storedVersion < CerberusSchemaV4.versionIdentifier {
                let legacy = Schema(versionedSchema: CerberusSchemaV4.self)
                _ = try ModelContainer(for: legacy, configurations: ModelConfiguration(schema: legacy, url: target, cloudKitDatabase: .none))
            }
            return try ModelContainer(for: schema, migrationPlan: CerberusMigrationPlan.self, configurations: configuration)
        }
        return try ModelContainer(for: schema, configurations: configuration)
    }

    /// On-disk files of the local store (the database plus its SQLite sidecars). Used by the "erase
    /// everything" paths.
    public static func localStoreFiles() -> [URL] {
        ["", "-shm", "-wal"].map { URL(fileURLWithPath: storeURL.path + $0) }
    }

    /// Deletes the local store from disk. Must run *before* a container opens it.
    public static func deleteLocalStoreFiles() {
        for url in localStoreFiles() { try? FileManager.default.removeItem(at: url) }
        // A catalogue still in the old shared place would be adopted again at the next launch.
        if looksLikeOurs(legacyStoreURL) {
            for suffix in ["", "-shm", "-wal"] { try? FileManager.default.removeItem(at: URL(fileURLWithPath: legacyStoreURL.path + suffix)) }
        }
    }
}
