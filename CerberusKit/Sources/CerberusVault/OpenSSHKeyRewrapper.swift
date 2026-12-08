import Foundation
import Security

/// Changes the passphrase of an `openssh-key-v1` file, like `ssh-keygen -p`: the key itself is not touched,
/// only the protection around it (aes256-ctr with a bcrypt-pbkdf key, 16 rounds, a fresh salt).
public enum OpenSSHKeyRewrapper {
    static let cipherName = "aes256-ctr"
    static let rounds: UInt32 = 16

    /// `pem` with `newPassphrase` on it, or no passphrase when that is empty or `nil`.
    /// `oldPassphrase` is needed when `pem` is protected now.
    public static func rewrap(pem: String, oldPassphrase: String?, newPassphrase: String?) throws -> String {
        // The older RSA PEM form has no container to rewrite.
        let legacy = try LegacyRSAPEM.components(in: pem)
        if LegacyRSAPEM.isEncrypted(pem) || legacy != nil {
            throw VaultError.unsupportedKeyFormat("This key is in the older RSA PEM format, whose passphrase cannot be changed here.")
        }
        let container = try OpenSSHKeyParser.decodeContainer(pem: pem)

        var section: Data
        if container.isEncrypted {
            guard let oldPassphrase, !oldPassphrase.isEmpty else { throw VaultError.passphraseRequired }
            section = try OpenSSHKeyCipher.decrypt(
                section: container.privateSection, cipherName: container.cipherName, kdfName: container.kdfName,
                kdfOptions: container.kdfOptions, passphrase: oldPassphrase
            )
        } else {
            section = container.privateSection
        }
        defer { SecretWipe.wipe(&section) }

        let decoded = try OpenSSHKeyParser.decodePrivateSection(section, wasEncrypted: container.isEncrypted)
        guard decoded.publicKeyBlob == container.publicKeyBlob else {
            throw VaultError.malformedKey("public and private sections disagree")
        }

        let newPassphrase = (newPassphrase?.isEmpty ?? true) ? nil : newPassphrase
        let blockSize = newPassphrase == nil ? 8 : 16

        // Everything after the check numbers up to the end of the comment, with new check numbers and padding.
        var body = SSHWireWriter()
        let check = UInt32.random(in: .min ... .max)
        body.writeUInt32(check)
        body.writeUInt32(check)
        body.append(bytes: section[section.startIndex + 8 ..< section.startIndex + decoded.bodyLength])
        var pad: UInt8 = 1
        while body.data.count % blockSize != 0 { body.append(byte: pad); pad += 1 }

        var name = "none", kdf = "none"
        var kdfOptions = Data()
        var privateSection = body.data
        if let newPassphrase {
            var salt = [UInt8](repeating: 0, count: 16)
            guard SecRandomCopyBytes(kSecRandomDefault, salt.count, &salt) == errSecSuccess else {
                throw VaultError.malformedKey("no random numbers available")
            }
            var options = SSHWireWriter()
            options.writeString(salt)
            options.writeUInt32(rounds)
            kdfOptions = options.data
            privateSection = try OpenSSHKeyCipher.encrypt(
                section: body.data, cipherName: cipherName, salt: salt, rounds: Int(rounds), passphrase: newPassphrase
            )
            name = cipherName; kdf = "bcrypt"
        }

        var file = SSHWireWriter()
        file.append(bytes: OpenSSHKeyParser.magic)
        file.writeString(name)
        file.writeString(kdf)
        file.writeString(kdfOptions)
        file.writeUInt32(1)
        file.writeString(container.publicKeyBlob)
        file.writeString(privateSection)
        return armoured(file.data)
    }

    static func armoured(_ data: Data) -> String {
        let base64 = data.base64EncodedString()
        var lines: [String] = []
        var index = base64.startIndex
        while index < base64.endIndex {
            let end = base64.index(index, offsetBy: 70, limitedBy: base64.endIndex) ?? base64.endIndex
            lines.append(String(base64[index..<end]))
            index = end
        }
        return ([OpenSSHKeyParser.beginMarker] + lines + [OpenSSHKeyParser.endMarker]).joined(separator: "\n") + "\n"
    }
}
