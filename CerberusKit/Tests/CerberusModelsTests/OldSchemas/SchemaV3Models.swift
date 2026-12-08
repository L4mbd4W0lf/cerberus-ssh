import Foundation
import SwiftData
@testable import CerberusModels

/// Version 1.2.0 of the schema, kept here only so the tests can write a store the way that release did and
/// check that the app still opens it. The app itself no longer lists it: see ``CerberusSchema/localContainer(inMemory:at:backupFolder:)``.
enum CerberusSchemaV3: VersionedSchema {
    static let versionIdentifier = Schema.Version(1, 2, 0)
    static var models: [any PersistentModel.Type] {
        [HostGroup.self, SSHHost.self, Identity.self, PortForward.self,
         CerberusModels.VaultItem.self, CerberusModels.VaultKey.self, CerberusModels.KnownHostKey.self,
         CerberusModels.Snippet.self, CerberusModels.AppSettings.self]
    }
}

/// The models whose shape changed after 1.2.0, as they were in it. Only what is stored is kept: these
/// exist so a 1.2.0 catalogue can be opened and migrated, and the app never uses them.
extension CerberusSchemaV3 {
    @Model
    final class HostGroup {
        var id: UUID = UUID()
        var name: String = ""
        var sortIndex: Int = 0
        var colorTag: String?
        var parent: HostGroup?
        @Relationship(deleteRule: .cascade, inverse: \HostGroup.parent)
        var children: [HostGroup]? = []
        @Relationship(inverse: \SSHHost.group)
        var hosts: [SSHHost]? = []
        init() {}
    }

    @Model
    final class SSHHost {
        var id: UUID = UUID()
        var name: String = ""
        var hostname: String = ""
        var port: Int = 22
        var identity: Identity?
        var group: HostGroup?
        var tags: [String] = []
        var jumpHostIDs: [UUID] = []
        @Relationship(deleteRule: .cascade, inverse: \PortForward.host)
        var portForwards: [PortForward]? = []
        var environment: [String: String] = [:]
        var initialCommand: String?
        var terminalType: String = "xterm-256color"
        var themeID: String?
        var keepAliveInterval: Int = 60
        var autoReconnect: Bool = false
        var loggingEnabled: Bool = false
        var recordInput: Bool = false
        var agentForwarding: Bool = false
        var compression: Bool = false
        var lastConnectedAt: Date?
        var connectionCount: Int = 0
        var notes: String?
        var detectedOSRawValue: String?
        var detectedOSVersion: String?
        var isFavourite: Bool = false
        init() {}
    }

    @Model
    final class Identity {
        var id: UUID = UUID()
        var name: String = ""
        var username: String = ""
        var kindRawValue: String = IdentityKind.password.rawValue
        var vaultItemID: UUID?
        var publicKeyFingerprint: String?
        var keyAlgorithm: String?
        var keyIsEncrypted: Bool = false
        var agentKeyComment: String?
        var vaultKeyID: UUID?
        @Relationship(inverse: \SSHHost.identity)
        var hosts: [SSHHost]? = []
        init() {}
    }

    @Model
    final class PortForward {
        var id: UUID = UUID()
        var kindRawValue: String = ForwardKind.local.rawValue
        var bindAddress: String = "127.0.0.1"
        var bindPort: Int = 0
        var destinationHost: String?
        var destinationPort: Int?
        var autoStart: Bool = false
        var name: String?
        var isEnabled: Bool = true
        var host: SSHHost?
        init() {}
    }
}
