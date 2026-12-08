import NIOSSH
import CerberusVault

/// Deterministic keys for exercising host-key policy. These authenticate nothing.
enum Fixtures {
    static let serverKeyA = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKZo1wQ8/+S9eEehFjo4EkBUNKK01ythLphWDiDfB1aa"
    static let serverKeyB = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJ1234567890abcdefghijklmnopqrstuvwxyzAB"

    static func publicKey(_ line: String) throws -> NIOSSHPublicKey {
        try NIOSSHPublicKey(openSSHPublicKey: line)
    }

    /// Two distinct, valid Ed25519 public keys.
    static func distinctKeyPair() throws -> (NIOSSHPublicKey, NIOSSHPublicKey) {
        let first = try OpenSSHKeyParser.parse(pem: TestKeys.ed25519A).nioKey.publicKey
        let second = try OpenSSHKeyParser.parse(pem: TestKeys.ed25519B).nioKey.publicKey
        return (first, second)
    }
}
