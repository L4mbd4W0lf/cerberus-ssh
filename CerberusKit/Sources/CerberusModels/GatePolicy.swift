import Foundation

/// What a person is doing when the biometric gate might be asked for.
public enum GatedAction: Sendable, Equatable, CaseIterable {
    /// Showing a stored password, or copying out a secret.
    case reveal
    /// Replacing the password or key an identity stores.
    case editSecret
    /// Exporting the vault with its secrets.
    case export
    /// Forgetting a pinned host key so a changed one can be accepted.
    case replaceHostKey
    /// Wiping the catalogue and secrets to restore a backup.
    case replaceAll
    /// Using a stored secret to sign in. Only the strictest policy asks for this.
    case useSecret
}

/// How often the gate is asked for. Stored in ``AppSettings/biometricGatePolicy``.
public enum GatePolicy: String, CaseIterable, Identifiable, Sendable {
    /// Also before every connection that signs in with a stored secret.
    case always
    /// Before a secret is shown, replaced or exported; never on a routine connection.
    case onReveal = "on-reveal"
    /// Never asked. The data key still protects the secrets at rest.
    case never

    public var id: String { rawValue }

    public static let `default`: GatePolicy = .onReveal

    /// An unknown stored value (from a newer version, say) falls back to the default
    /// rather than silently switching the gate off.
    public init(stored: String) {
        self = GatePolicy(rawValue: stored) ?? .default
    }

    public func requiresGate(for action: GatedAction) -> Bool {
        switch self {
        case .never: false
        case .onReveal: action != .useSecret
        case .always: true
        }
    }

    public var title: String {
        switch self {
        case .always: "Always"
        case .onReveal: "When revealing or changing secrets"
        case .never: "Never"
        }
    }

    public var explanation: String {
        switch self {
        case .always:
            "Touch ID or your password is asked for before showing, changing or exporting a secret, and before every connection that signs in with a stored one."
        case .onReveal:
            "Touch ID or your password is asked for before showing, changing or exporting a secret, or replacing a host key. Ordinary connections don't ask."
        case .never:
            "Nothing is asked. Anyone using this Mac while you're signed in can reveal and export your secrets."
        }
    }
}

extension AppSettings {
    public var gatePolicy: GatePolicy {
        get { GatePolicy(stored: biometricGatePolicy) }
        set { biometricGatePolicy = newValue.rawValue }
    }
}
