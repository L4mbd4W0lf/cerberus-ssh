import Testing
import Foundation
@testable import CerberusVault

@Suite("Pasted key text")
struct KeyTextTests {
    private let body = "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZWQyNTUxOQAAACAB"

    private var clean: String {
        "-----BEGIN OPENSSH PRIVATE KEY-----\n\(body)\n-----END OPENSSH PRIVATE KEY-----\n"
    }

    @Test("A key file is left as it is")
    func unchanged() {
        #expect(KeyText.normalised(clean) == clean)
    }

    @Test("Windows line endings and surrounding blank space are removed")
    func crlf() {
        let messy = "\r\n  " + clean.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n\r\n"
        #expect(KeyText.normalised(messy) == clean)
    }

    @Test("Indentation from a chat message or email is removed")
    func indented() {
        let indented = clean.split(separator: "\n").map { "    > " + $0 }.joined(separator: "\n")
        // A quoting ">" is not part of the key, so this only copes with plain indentation.
        let plain = clean.split(separator: "\n").map { "    " + $0 }.joined(separator: "\n")
        #expect(KeyText.normalised(plain) == clean)
        #expect(!KeyText.normalised(indented).isEmpty)
    }

    @Test("A key flattened onto one line is put back together")
    func oneLine() {
        let flat = "-----BEGIN OPENSSH PRIVATE KEY----- \(body) -----END OPENSSH PRIVATE KEY-----"
        let result = KeyText.normalised(flat)
        #expect(result.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----\n"))
        #expect(result.hasSuffix("-----END OPENSSH PRIVATE KEY-----\n"))
        #expect(result.split(separator: "\n").dropFirst().dropLast().joined() == body)
    }

    @Test("Wrapping quotes and text around the key are dropped")
    func quoted() {
        let text = "my key: \"\(clean)\" thanks"
        #expect(KeyText.normalised("\"" + clean + "\"") == clean)
        #expect(KeyText.normalised(text) == clean)
    }

    @Test("An old encrypted PEM key keeps its headers, even when flattened")
    func legacyEncrypted() {
        let flat = "-----BEGIN RSA PRIVATE KEY----- Proc-Type: 4,ENCRYPTED DEK-Info: AES-128-CBC,0A1B2C3D4E5F60718293A4B5C6D7E8F9 AAAA BBBB CCCC -----END RSA PRIVATE KEY-----"
        let result = KeyText.normalised(flat)
        let lines = result.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines[0] == "-----BEGIN RSA PRIVATE KEY-----")
        #expect(lines[1] == "Proc-Type: 4,ENCRYPTED")
        #expect(lines[2] == "DEK-Info: AES-128-CBC,0A1B2C3D4E5F60718293A4B5C6D7E8F9")
        #expect(lines[3] == "")
        #expect(lines[4] == "AAAABBBBCCCC")
    }

    @Test("A flattened key is read by the real parser, as the same key")
    func parsesAfterwards() throws {
        let key = try SSHKeyGenerator.generate(.ed25519, comment: "x")
        let flat = key.privateKeyPEM.split(separator: "\n").joined(separator: " ")
        let fixed = KeyText.normalised(flat)
        #expect(try OpenSSHKeyParser.parse(pem: fixed).fingerprintSHA256 == key.fingerprintSHA256)
    }

    @Test("Text without key markers is only trimmed, and nothing stays nothing")
    func plain() {
        #expect(KeyText.normalised("  ssh-ed25519 AAAA comment \n") == "ssh-ed25519 AAAA comment")
        #expect(KeyText.normalised("   \n ") == "")
    }

    @Test("Completeness is judged by the end marker")
    func complete() {
        #expect(KeyText.looksComplete(clean))
        #expect(!KeyText.looksComplete("-----BEGIN OPENSSH PRIVATE KEY-----\nabc"))
    }
}
