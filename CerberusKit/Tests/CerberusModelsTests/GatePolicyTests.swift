import Testing
@testable import CerberusModels

@Suite("Biometric gate policy")
struct GatePolicyTests {
    @Test func neverAsksForNothing() {
        for action in GatedAction.allCases { #expect(!GatePolicy.never.requiresGate(for: action)) }
    }

    @Test func alwaysAsksForEverything() {
        for action in GatedAction.allCases { #expect(GatePolicy.always.requiresGate(for: action)) }
    }

    @Test func onRevealLeavesRoutineConnectionsAlone() {
        for action in GatedAction.allCases {
            #expect(GatePolicy.onReveal.requiresGate(for: action) == (action != .useSecret))
        }
    }

    @Test func editingASecretIsGatedByDefault() {
        #expect(GatePolicy.default.requiresGate(for: .editSecret))
        #expect(GatePolicy.default.requiresGate(for: .reveal))
        #expect(GatePolicy.default.requiresGate(for: .export))
    }

    @Test func anUnknownStoredValueKeepsTheGateOn() {
        #expect(GatePolicy(stored: "someday") == .onReveal)
        #expect(GatePolicy(stored: "") == .onReveal)
        #expect(GatePolicy(stored: "never") == .never)
    }

    @Test func settingsRoundTripThroughTheirStoredString() {
        let settings = AppSettings()
        #expect(settings.gatePolicy == .onReveal)
        settings.gatePolicy = .always
        #expect(settings.biometricGatePolicy == "always")
        #expect(settings.gatePolicy == .always)
    }
}
