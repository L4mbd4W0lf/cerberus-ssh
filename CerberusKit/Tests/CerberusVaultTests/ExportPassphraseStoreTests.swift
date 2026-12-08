import Foundation
import Testing
@testable import CerberusVault

@Suite("Export passphrase store")
struct ExportPassphraseStoreTests {
    @Test func inMemoryRoundTrip() throws {
        let store = InMemoryExportPassphraseStore()
        #expect(try store.load() == nil)
        try store.save("correct horse")
        #expect(try store.load() == "correct horse")
        try store.save("battery staple")
        #expect(try store.load() == "battery staple")
        try store.forget()
        #expect(try store.load() == nil)
    }

    @Test func keychainMovesAPassphraseFromTheOldName() throws {
        let account = UUID().uuidString
        let old = KeychainExportPassphraseStore(service: "com.cerberusssh.tests.passphrase.old", account: account)
        let new = KeychainExportPassphraseStore(
            service: "com.cerberusssh.tests.passphrase.new", account: account, legacyService: old.service
        )
        defer { try? new.forget() }
        try old.save("from before")
        #expect(try new.load() == "from before")
        #expect(try old.load() == nil)
        try new.forget()
        #expect(try new.load() == nil)
    }

    @Test func keychainRoundTripUsesItsOwnItem() throws {
        let store = KeychainExportPassphraseStore(service: "com.cerberusssh.tests.passphrase", account: UUID().uuidString)
        defer { try? store.forget() }
        #expect(try store.load() == nil)
        try store.save("one")
        #expect(try store.load() == "one")
        try store.save("two")
        #expect(try store.load() == "two")
        try store.forget()
        #expect(try store.load() == nil)
        try store.forget()  // forgetting nothing is fine
    }

    @Test func inMemorySharingFollowsWhatIsSaved() throws {
        let store = InMemoryExportPassphraseStore()
        try store.setShared(true)
        #expect(try !store.isShared(), "nothing saved, so nothing is shared")
        try store.save("pw")
        try store.setShared(true)
        #expect(try store.isShared())
        try store.setShared(false)
        #expect(try !store.isShared())
        try store.setShared(true)
        try store.forget()
        #expect(try !store.isShared() && store.load() == nil)
    }

    /// Where the build cannot use iCloud Keychain (no keychain access group, as in this test runner and in a
    /// development-signed release), asking to share must not lose the passphrase: it stays on this Mac.
    @Test(.enabled(if: !KeychainCheck.run().synchronizable.isWorking, "only where iCloud Keychain is not available"))
    func sharingFallsBackToThisMacWhenTheBuildCannotShare() throws {
        let store = KeychainExportPassphraseStore(service: "com.cerberusssh.tests.passphrase", account: UUID().uuidString, shareOnSave: { true })
        defer { try? store.forget() }
        try store.save("kept")
        #expect(try store.load() == "kept")
        #expect(try !store.isShared())
        try store.setShared(false)   // nothing to move; must not throw
        #expect(try store.load() == "kept")
    }

    /// Only on a build that can use iCloud Keychain (the signed app; the check below decides).
    @Test(.enabled(if: KeychainCheck.run().synchronizable.isWorking, "needs a keychain access group"))
    func sharedPassphraseMovesBothWays() throws {
        let store = KeychainExportPassphraseStore(service: "com.cerberusssh.tests.passphrase", account: UUID().uuidString, shareOnSave: { true })
        defer { try? store.forget() }
        try store.save("shared one")
        #expect(try store.isShared() && store.load() == "shared one")
        try store.setShared(false)
        #expect(try !store.isShared() && store.load() == "shared one")
        try store.setShared(true)
        #expect(try store.isShared() && store.load() == "shared one")
        try store.forget()
        #expect(try store.load() == nil)
    }
}
