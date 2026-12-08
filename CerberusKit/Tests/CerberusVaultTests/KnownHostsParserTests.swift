import Testing
import Foundation
import SwiftData
import CerberusModels
@testable import CerberusVault

@Suite("known_hosts import")
struct KnownHostsParserTests {
    private let ed25519 = "AAAAC3NzaC1lZDI1NTE5AAAAINL40rwO7HdosIgm2M6hJx+/U3zXEKywNww7KW4mENbE"
    private let ecdsa = "AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBCUyu5Cv6GAhdnu63dWVNRgzsj8kL5NtWFrsdmELqEEtfqm2xPLGXyqjJ1iEQTlt6Xzm29XmFeFDpDqHSd8zrN8="

    @Test("Plain hosts get the default port; bracketed hosts keep theirs")
    func patterns() {
        let result = KnownHostsParser.parse("""
        example.com ssh-ed25519 \(ed25519)
        [example.org]:2222 ssh-ed25519 \(ed25519)
        """)
        #expect(result.records.map(\.hostPattern) == ["example.com:22", "example.org:2222"])
        #expect(result.records.allSatisfy { $0.source == .imported && !$0.revoked })
    }

    @Test("A comma-separated host list yields one record per name")
    func hostLists() {
        let result = KnownHostsParser.parse("a.example,192.0.2.7 ssh-ed25519 \(ed25519) comment here")
        #expect(result.records.map(\.hostPattern) == ["a.example:22", "192.0.2.7:22"])
    }

    @Test("The fingerprint matches what OpenSSH prints")
    func fingerprint() {
        let result = KnownHostsParser.parse("h ssh-ed25519 \(ed25519)")
        #expect(result.records.first?.fingerprintSHA256 == "SHA256:vZg4OfxiPPzGYxKS1g3ZStNwdRGnx3fnUpG0axZ7NnA")
    }

    @Test("Entries the app cannot use are skipped and counted, not silently dropped")
    func skipped() {
        let result = KnownHostsParser.parse("""
        # a comment

        |1|c2FsdA==|aGFzaA== ssh-ed25519 \(ed25519)
        *.example.com ssh-ed25519 \(ed25519)
        host ssh-dss AAAAB3NzaC1kc3MAAACBAP1
        @cert-authority *.corp ssh-ed25519 \(ed25519)
        broken-line
        ok.example ssh-ed25519 \(ed25519)
        """)
        #expect(result.records.map(\.hostPattern) == ["ok.example:22"])
        #expect(result.skippedHashed == 1)
        #expect(result.skippedPatterns == 1)
        #expect(result.skippedKeyTypes == 1)
        #expect(result.skippedAuthorities == 1)
        #expect(result.malformed == 1)
    }

    @Test("@revoked entries are kept as revoked")
    func revoked() {
        let result = KnownHostsParser.parse("@revoked bad.example ssh-ed25519 \(ed25519)")
        #expect(result.records.first?.revoked == true)
    }

    @Test("ECDSA keys are accepted and duplicates collapsed")
    func ecdsaAndDuplicates() {
        let result = KnownHostsParser.parse("""
        h ecdsa-sha2-nistp256 \(ecdsa)
        h ecdsa-sha2-nistp256 \(ecdsa)
        """)
        #expect(result.records.count == 1)
    }

    @MainActor
    @Test("Importing never replaces a key you already trust")
    func conflictsAreSurfaced() async throws {
        let context = ModelContext(try CerberusSchema.localContainer(inMemory: true))
        context.insert(KnownHostKey(
            hostPattern: "example.com:22", keyType: "ssh-ed25519",
            publicKeyBlob: Data([1, 2, 3]), fingerprintSHA256: "SHA256:mine"
        ))
        try context.save()

        let parsed = KnownHostsParser.parse("""
        example.com ssh-ed25519 \(ed25519)
        new.example ssh-ed25519 \(ed25519)
        """)
        let vault = Vault(keyStore: InMemoryDataKeyStore())
        let result = try await BackupService.apply(
            BackupService.archive(from: parsed), mode: .mergePreferringImport, context: context, vault: vault
        )

        #expect(result.hostKeyConflicts.map(\.hostPattern) == ["example.com:22"])
        let stored = try context.fetch(FetchDescriptor<KnownHostKey>())
        #expect(stored.count == 2)
        #expect(stored.first { $0.hostPattern == "example.com:22" }?.fingerprintSHA256 == "SHA256:mine")
    }

    @Test("An RSA host key is imported, since RSA servers can be reached")
    func rsaHostKey() throws {
        let key = try SSHKeyGenerator.generate(.rsa2048)
        let result = KnownHostsParser.parse("legacy.example \(key.publicKeyLine)\n")
        #expect(result.records.count == 1)
        #expect(result.records.first?.keyType == "ssh-rsa")
        #expect(result.skippedKeyTypes == 0 && result.malformed == 0)
    }
}
