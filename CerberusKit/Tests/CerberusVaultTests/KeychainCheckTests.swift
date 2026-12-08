import Testing
import Security
@testable import CerberusVault

@Suite("Keychain check")
struct KeychainCheckTests {
    @Test func missingEntitlementIsRecognised() {
        #expect(KeychainCheck.classify(errSecMissingEntitlement) == .missingEntitlement)
        #expect(KeychainCheck.classify(errSecAuthFailed) == .failed(errSecAuthFailed))
    }

    @Test func aProbeNamesWhatItFound() {
        #expect(KeychainCheck.Probe(name: "x", result: .works).isWorking)
        #expect(KeychainCheck.Probe(name: "x", result: .missingEntitlement).detail.contains("-34018"))
        #expect(!KeychainCheck.Probe(name: "x", result: .failed(-25300)).isWorking)
    }

    @Test func theCheckNeverTouchesTheVaultDataKey() {
        // A service that cannot exist: the report must say the data key is absent, not create it.
        let report = KeychainCheck.run(dataKeyService: "com.cerberusssh.tests.absent", dataKeyAccount: "none")
        #expect(!report.dataKeyPresent)
    }
}
