import Foundation
import LocalAuthentication

/// The user-presence check in front of sensitive actions: revealing a
/// secret, replacing a pinned host key, exporting the vault.
public enum BiometricGate {
    public enum Outcome: Sendable, Equatable {
        case approved
        case denied
        /// The Mac has neither biometrics nor a passcode, so nothing can be asked.
        case unavailable
    }

    /// Asks for Touch ID, falling back to the account password.
    public static func authenticate(reason: String) async -> Outcome {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return .unavailable
        }
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return ok ? .approved : .denied
        } catch {
            return .denied
        }
    }
}
