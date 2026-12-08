import Testing
import Foundation
import SwiftData
import CerberusModels
@testable import CerberusVault

@MainActor
@Suite("Backups from released versions", .serialized)
struct BackupCompatibilityTests {
    private func id(_ n: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))! }

    @Test("The frozen 0.1.7 plaintext still decodes, every field of it")
    func frozenPlaintext() throws {
        let archive = try BackupArchive.decode(Data(FrozenBackup.frozenJSON.utf8))
        #expect(archive.schemaVersion == 1)
        #expect(archive.groups.count == 2 && archive.groups[0].colorTag == "red" && archive.groups[1].parentID == id(1))
        #expect(archive.hosts.count == 2)
        let web = try #require(archive.hosts.first { $0.id == id(10) })
        #expect(web.name == "web-1" && web.hostname == "web-1.example.com" && web.port == 2222)
        #expect(web.identityID == id(20) && web.groupID == id(2) && web.jumpHostIDs == [id(11)])
        #expect(web.tags == ["web", "prod"] && web.environment == ["LANG": "en_GB.UTF-8"])
        #expect(web.initialCommand == "tmux attach" && web.themeID == "nord" && web.keepAliveInterval == 30)
        #expect(web.autoReconnect && web.loggingEnabled && web.compression && !web.agentForwarding)
        #expect(web.recordInput == false && web.notes == "main web box")
        let forward = try #require(web.portForwards.first)
        #expect(forward.kind == .local && forward.bindPort == 8080 && forward.destinationPort == 80)
        #expect(forward.autoStart && forward.isEnabled == false && forward.name == "web")
        let bastion = try #require(archive.hosts.first { $0.id == id(11) })
        #expect(bastion.recordInput == nil && bastion.notes == nil && bastion.portForwards.isEmpty)
        #expect(archive.identities.count == 2)
        #expect(archive.identities.first { $0.id == id(20) }?.vaultKeyID == id(50))
        #expect(archive.keys?.first?.origin == .generated && archive.keys?.first?.name == "deploy key")
        #expect(archive.secrets.count == 2 && archive.includesSecrets)
        #expect(archive.knownHostKeys.first?.hostPattern == "web-1.example.com:2222")
        #expect(archive.knownHostKeys.first?.source == .tofu && archive.knownHostKeys.first?.revoked == false)
        #expect(archive.snippets.first?.scopeHostIDs == [id(10)])
        // Added after 0.1.7: a file that has none of them has none.
        #expect(archive.themes == nil && archive.preferences == nil)
        #expect(archive.hosts.allSatisfy { $0.isFavourite == nil })
        // Folders are still written as `groups` (and any custom order a backup carried is ignored).
        #expect(archive.groups.count == 2)
    }

    @Test("The frozen 0.1.7 file opens with its passphrase and restores everything, secrets included")
    func frozenSealed() async throws {
        let vault = Vault(keyStore: InMemoryDataKeyStore())
        try await vault.prepare()
        let file = try #require(Data(base64Encoded: FrozenBackup.frozenSealed))
        let archive = try await BackupService.open(file: file, passphrase: FrozenBackup.passphrase)

        let context = ModelContext(try CerberusSchema.localContainer(inMemory: true))
        let result = try await BackupService.apply(archive, mode: .replace, context: context, vault: vault)
        #expect(result.added > 0)

        let hosts = try context.fetch(FetchDescriptor<SSHHost>())
        let web = try #require(hosts.first { $0.name == "web-1" })
        #expect(web.port == 2222 && web.jumpHostIDs.count == 1)
        #expect(hosts.contains { $0.id == web.jumpHostIDs[0] && $0.name == "bastion" })
        #expect(web.folder?.name == "EU" && web.folder?.parent?.name == "Production")
        #expect(web.portForwards?.first?.isEnabled == false)
        #expect(hosts.allSatisfy { !$0.isFavourite })

        let ops = try #require(try context.fetch(FetchDescriptor<Identity>()).first { $0.name == "ops" })
        let item = try #require(try context.fetch(FetchDescriptor<VaultItem>()).first { $0.id == ops.vaultItemID })
        #expect(try await VaultItemBridge.reveal(item, using: vault) == .password("hunter2"))
        #expect(try context.fetchCount(FetchDescriptor<VaultKey>()) == 1)
        #expect(try context.fetchCount(FetchDescriptor<KnownHostKey>()) == 1)
        #expect(try context.fetchCount(FetchDescriptor<Snippet>()) == 1)
    }

    @Test("A wrong passphrase on the frozen file is still a wrong passphrase")
    func frozenWrongPassphrase() async throws {
        let file = try #require(Data(base64Encoded: FrozenBackup.frozenSealed))
        await #expect(throws: VaultArchiveError.wrongPassphraseOrCorrupt) {
            _ = try await BackupService.open(file: file, passphrase: "not-it")
        }
    }
}

@MainActor
@Suite("A backup this version cannot read")
struct BackupUnreadableTests {
    @Test("A file that authenticated but holds something unreadable is not blamed on the passphrase")
    func unreadableAfterAGoodPassphrase() async throws {
        // A well-formed container whose plaintext is not a backup (what a future, incompatible version could write).
        let file = try VaultArchive.seal(Data(#"{"schemaVersion":1,"hosts":"not a list"}"#.utf8), passphrase: "right", iterations: 1_000)
        await #expect(throws: VaultArchiveError.unreadableContents) {
            _ = try await BackupService.open(file: file, passphrase: "right", minimumIterations: 1_000)
        }
        // And a wrong passphrase on the same file is still a wrong passphrase.
        await #expect(throws: VaultArchiveError.wrongPassphraseOrCorrupt) {
            _ = try await BackupService.open(file: file, passphrase: "wrong", minimumIterations: 1_000)
        }
        #expect(VaultArchiveError.unreadableContents.description.contains("passphrase is right"))
    }

    @Test("A backup from a newer format is refused with the update message")
    func newerSchema() throws {
        let json = #"{"schemaVersion":99,"createdAt":"2026-11-04T00:00:00Z","groups":[],"hosts":[],"identities":[],"secrets":[],"knownHostKeys":[],"snippets":[]}"#
        #expect(throws: VaultArchiveError.unsupportedVersion(99)) { _ = try BackupArchive.decode(Data(json.utf8)) }
    }
}
