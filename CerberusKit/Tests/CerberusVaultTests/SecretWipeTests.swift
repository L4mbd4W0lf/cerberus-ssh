import Foundation
import Testing
@testable import CerberusVault

@Suite("Secret wiping")
struct SecretWipeTests {
    @Test func zeroKeepsTheLengthAndClearsEveryByte() {
        var data = Data([1, 2, 3, 4, 5])
        SecretWipe.zero(&data)
        #expect(data.count == 5)
        #expect(data.allSatisfy { $0 == 0 })
    }

    @Test func wipeEmptiesTheValue() {
        var data = Data("hunter2".utf8)
        SecretWipe.wipe(&data)
        #expect(data.isEmpty)
    }

    @Test func zeroingAnArrayClearsIt() {
        var bytes: [UInt8] = [9, 9, 9]
        SecretWipe.zero(&bytes)
        #expect(bytes == [0, 0, 0])
    }

    @Test func emptyInputsAreSafe() {
        var data = Data()
        SecretWipe.wipe(&data)
        var bytes: [UInt8] = []
        SecretWipe.zero(&bytes)
        #expect(data.isEmpty && bytes.isEmpty)
    }

    @Test func sealingAndUnsealingStillRoundTrip() throws {
        // The plaintext buffers are wiped after use; the payload must be unaffected.
        let key = InMemoryDataKeyStore()
        let sealedKey = try #require(try key.loadKey())
        let id = UUID()
        let sealed = try VaultCrypto.seal(.password("s3cret"), id: id, using: sealedKey)
        let back = try VaultCrypto.unseal(sealed, id: id, using: sealedKey)
        #expect(back.password == "s3cret")
    }
}
