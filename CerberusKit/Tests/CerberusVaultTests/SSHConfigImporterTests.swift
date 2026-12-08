import Testing
import Foundation
import SwiftData
import CerberusModels
@testable import CerberusVault

@Suite("Importing ssh_config", .serialized)
@MainActor
struct SSHConfigImporterTests {
    private func makeContext() throws -> ModelContext { ModelContext(try CerberusSchema.localContainer(inMemory: true)) }

    private func makeVault() async throws -> Vault {
        let vault = Vault(keyStore: InMemoryDataKeyStore())
        try await vault.prepare()
        return vault
    }

    /// A throwaway home folder with one real key in `.ssh`.
    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        let ssh = home.appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
        try KeyFixtures.ed25519Private.write(to: ssh.appendingPathComponent("id_ed25519"), atomically: true, encoding: .utf8)
        try KeyFixtures.ed25519Public.write(to: ssh.appendingPathComponent("id_ed25519.pub"), atomically: true, encoding: .utf8)
        return home
    }

    private func run(_ config: String, selected: Set<String>? = nil, home: URL, context: ModelContext, vault: Vault) async -> SSHConfigImporter.Outcome {
        let parsed = SSHConfigParser.parse(config)
        return await SSHConfigImporter.apply(
            parsed: parsed, selected: selected ?? Set(parsed.hosts.map(\.alias)), folderName: "From ssh config",
            passphrases: [:], home: home, context: context, vault: vault
        )
    }

    @Test func aHostWithAKeyGetsAnIdentityAndTheKeyIsSealed() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let context = try makeContext(), vault = try await makeVault()
        let outcome = await run("""
        Host web
            HostName web.example.com
            User deploy
            Port 2222
            IdentityFile ~/.ssh/id_ed25519
            LocalForward 8080 localhost:80
            Compression yes
        """, home: home, context: context, vault: vault)

        #expect(outcome.hostsAdded == 1 && outcome.keysImported == 1 && outcome.identitiesCreated == 1 && outcome.forwardsAdded == 1)
        #expect(outcome.needSignIn.isEmpty && outcome.problems.isEmpty)

        let host = try #require(try context.fetch(FetchDescriptor<SSHHost>()).first)
        #expect(host.name == "web" && host.hostname == "web.example.com" && host.port == 2222 && host.compression)
        #expect(host.folder?.name == "From ssh config")
        #expect(host.portForwards?.count == 1)
        let identity = try #require(host.identity)
        #expect(identity.username == "deploy" && identity.kind == .privateKey && identity.vaultKeyID != nil)
        let key = try #require(try context.fetch(FetchDescriptor<VaultKey>()).first)
        #expect(key.fingerprintSHA256 == KeyFixtures.ed25519Fingerprint)
        #expect(key.id == identity.vaultKeyID)
    }

    @Test func twoHostsSharingAKeyAndUserShareOneIdentity() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let context = try makeContext(), vault = try await makeVault()
        let outcome = await run("""
        Host a
            User root
        Host b
            User root
        Host c
            User other
        Host *
            IdentityFile ~/.ssh/id_ed25519
        """, home: home, context: context, vault: vault)
        #expect(outcome.hostsAdded == 3 && outcome.keysImported == 1 && outcome.identitiesCreated == 2)
        #expect(try context.fetch(FetchDescriptor<VaultKey>()).count == 1)
    }

    @Test func importingTwiceChangesNothing() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let context = try makeContext(), vault = try await makeVault()
        let config = "Host web\n  HostName w.example.com\n  IdentityFile ~/.ssh/id_ed25519\n"
        _ = await run(config, home: home, context: context, vault: vault)
        let again = await run(config, home: home, context: context, vault: vault)
        #expect(again.hostsAdded == 0 && again.skippedExisting == ["web"] && again.keysImported == 0)
        #expect(try context.fetch(FetchDescriptor<SSHHost>()).count == 1)
    }

    @Test func anExistingKeyIsReusedByFingerprint() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let context = try makeContext(), vault = try await makeVault()
        try await VaultKeyService.importKey(name: "mine", privateKeyPEM: KeyFixtures.ed25519Private, passphrase: nil,
                                            publicKeyText: nil, context: context, vault: vault)
        let outcome = await run("Host a\n  IdentityFile ~/.ssh/id_ed25519", home: home, context: context, vault: vault)
        #expect(outcome.keysImported == 0 && outcome.keysReused == 1)
        #expect(try context.fetch(FetchDescriptor<VaultKey>()).count == 1)
    }

    @Test func aHostWhoseKeyIsMissingIsImportedAndFlagged() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let context = try makeContext(), vault = try await makeVault()
        let outcome = await run("Host a\n  IdentityFile ~/.ssh/not_here\nHost b", home: home, context: context, vault: vault)
        #expect(outcome.hostsAdded == 2 && Set(outcome.needSignIn) == ["a", "b"])
        #expect(try context.fetch(FetchDescriptor<Identity>()).isEmpty)
    }

    @Test func jumpHostsAreLinkedInOrderAndDependenciesComeAlong() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let context = try makeContext(), vault = try await makeVault()
        // Only "inner" is chosen, but it cannot work without "bastion", which is in the file.
        let outcome = await run("""
        Host bastion
            HostName bastion.example.com
        Host inner
            HostName 10.0.0.5
            ProxyJump bastion, stranger.example.com:2200
        """, selected: ["inner"], home: home, context: context, vault: vault)
        #expect(outcome.hostsAdded == 1)
        #expect(outcome.jumpHostsAdded == 2)  // bastion, and a stub for the one not in the file
        let hosts = try context.fetch(FetchDescriptor<SSHHost>())
        let inner = try #require(hosts.first { $0.name == "inner" })
        let names = inner.jumpHostIDs.compactMap { id in hosts.first { $0.id == id }?.name }
        #expect(names == ["bastion", "stranger.example.com"])
        let stub = try #require(hosts.first { $0.name == "stranger.example.com" })
        #expect(stub.port == 2200)
    }

    @Test func anSshWProxyCommandIsImportedAsAJumpHost() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let context = try makeContext(), vault = try await makeVault()
        let outcome = await run("""
        Host bastion
            HostName bastion.example.com
        Host inner
            HostName 10.0.0.5
            ProxyCommand ssh -q -W %h:%p bastion
        Host odd
            HostName 10.0.0.6
            ProxyCommand nc -X 5 -x proxy:1080 %h %p
        """, home: home, context: context, vault: vault)
        let hosts = try context.fetch(FetchDescriptor<SSHHost>())
        let inner = try #require(hosts.first { $0.name == "inner" })
        #expect(inner.jumpHostIDs.compactMap { id in hosts.first { $0.id == id }?.name } == ["bastion"])
        #expect(outcome.problems.contains { $0.contains("inner") && $0.contains("turned into a jump host") })
        // One that is not a plain jump is still reported, and connects directly.
        let odd = try #require(hosts.first { $0.name == "odd" })
        #expect(odd.jumpHostIDs.isEmpty)
        #expect(outcome.problems.contains { $0.contains("odd") && $0.contains("ProxyCommand") })
    }

    @Test func aJumpLoopIsBrokenRatherThanImported() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let context = try makeContext(), vault = try await makeVault()
        let outcome = await run("Host a\n  ProxyJump b\nHost b\n  ProxyJump a", home: home, context: context, vault: vault)
        #expect(outcome.problems.contains { $0.contains("loop") })
        let hosts = try context.fetch(FetchDescriptor<SSHHost>())
        #expect(hosts.count == 2)
        for h in hosts { #expect((try? JumpChainResolver.resolve(for: h, lookup: { id in hosts.first { $0.id == id } })) != nil) }
    }

    @Test func aDifferingExistingHostIsNotOverwritten() async throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let context = try makeContext(), vault = try await makeVault()
        context.insert(SSHHost(name: "web", hostname: "old.example.com"))
        try context.save()
        let parsed = SSHConfigParser.parse("Host web\n  HostName new.example.com")
        let existing = try context.fetch(FetchDescriptor<SSHHost>())
        #expect(SSHConfigImporter.status(of: parsed.hosts[0], among: existing) == .differs(existingAddress: "old.example.com:22"))
        let outcome = await run("Host web\n  HostName new.example.com", home: home, context: context, vault: vault)
        #expect(outcome.skippedExisting == ["web"])
        #expect(try context.fetch(FetchDescriptor<SSHHost>()).first?.hostname == "old.example.com")
    }

    @Test func pathExpansion() {
        let home = URL(fileURLWithPath: "/Users/me")
        #expect(SSHConfigImporter.expand("~/.ssh/k", home: home)?.path == "/Users/me/.ssh/k")
        #expect(SSHConfigImporter.expand("%d/.ssh/k", home: home)?.path == "/Users/me/.ssh/k")
        #expect(SSHConfigImporter.expand("/abs/k", home: home)?.path == "/abs/k")
        #expect(SSHConfigImporter.expand("relative/k", home: home) == nil)
    }

    @Test func keyNeedsListTheFilesAndWhoUsesThem() throws {
        let home = try makeHome(); defer { try? FileManager.default.removeItem(at: home) }
        let parsed = SSHConfigParser.parse("Host a\n  IdentityFile ~/.ssh/id_ed25519\nHost b\n  IdentityFile ~/.ssh/id_ed25519\nHost c")
        let needs = SSHConfigImporter.keyNeeds(for: parsed.hosts, home: home)
        #expect(needs.count == 1 && needs[0].usedBy == ["a", "b"] && !needs[0].isEncrypted)
        #expect(needs[0].fileName == "id_ed25519")
    }
}
