import Foundation
import Security

/// Probes what the running build is actually allowed to do with the Keychain.
///
/// Whether a Keychain call works depends on how the app was signed, so it can only be
/// answered by the app itself, in the build in question. This writes, reads and deletes
/// throwaway items under a service of its own and never touches the vault's data key.
public enum KeychainCheck {
    public struct Probe: Sendable, Equatable {
        public enum Result: Sendable, Equatable {
            case works
            /// `errSecMissingEntitlement`: the build lacks what this storage needs.
            case missingEntitlement
            case failed(OSStatus)
        }

        public var name: String
        public var result: Result

        public var isWorking: Bool { result == .works }

        public var detail: String {
            switch result {
            case .works: "works"
            case .missingEntitlement: "needs an entitlement this build doesn't have (-34018)"
            case .failed(let status): "failed (OSStatus \(status))"
            }
        }
    }

    public struct Report: Sendable, Equatable {
        /// Where the vault's data key lives on a normal install: create, read, update, delete.
        public var deviceOnly: Probe
        /// Where it must live for iCloud Keychain sync to carry it to another Mac.
        public var synchronizable: Probe
        /// Whether the vault's own data key is present and readable right now.
        public var dataKeyPresent: Bool

        /// The vault works on this build. Sync is a separate, later question.
        public var vaultUsable: Bool { deviceOnly.isWorking }
    }

    static let service = "com.mythicalsoft.CerberusSSH.vault.selftest"

    public static func run(
        dataKeyService: String = KeychainDataKeyStore.defaultService,
        dataKeyAccount: String = KeychainDataKeyStore.defaultAccount
    ) -> Report {
        Report(
            deviceOnly: probe(name: "Keychain on this Mac", synchronizable: false),
            synchronizable: probe(name: "iCloud Keychain", synchronizable: true),
            dataKeyPresent: (try? KeychainDataKeyStore(service: dataKeyService, account: dataKeyAccount).loadKey()) != nil
        )
    }

    private static func probe(name: String, synchronizable: Bool) -> Probe {
        let account = "probe-\(synchronizable ? "sync" : "local")"
        var base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: synchronizable ? kCFBooleanTrue! : kCFBooleanFalse!,
        ]
        let value = Data("probe".utf8)
        _ = SecItemDelete(base as CFDictionary)

        var add = base
        add[kSecValueData as String] = value
        add[kSecAttrAccessible as String] = synchronizable
            ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var status = SecItemAdd(add as CFDictionary, nil)
        defer { _ = SecItemDelete(base as CFDictionary) }
        guard status == errSecSuccess else { return Probe(name: name, result: classify(status)) }

        base[kSecReturnData as String] = true
        var found: CFTypeRef?
        status = SecItemCopyMatching(base as CFDictionary, &found)
        guard status == errSecSuccess else { return Probe(name: name, result: classify(status)) }
        guard (found as? Data) == value else { return Probe(name: name, result: .failed(errSecDecode)) }

        base[kSecReturnData as String] = nil
        status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: Data("probe2".utf8)] as CFDictionary)
        guard status == errSecSuccess else { return Probe(name: name, result: classify(status)) }
        return Probe(name: name, result: .works)
    }

    static func classify(_ status: OSStatus) -> Probe.Result {
        status == errSecMissingEntitlement ? .missingEntitlement : .failed(status)
    }
}
