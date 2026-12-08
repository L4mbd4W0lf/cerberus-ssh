import Testing
import Foundation
@testable import CerberusModels

@Suite("Redacting log lines")
struct LogRedactorTests {
    @Test("A private key goes, whole, and so does one that is cut off")
    func privateKeys() {
        let key = """
        before -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
        -----END OPENSSH PRIVATE KEY----- after
        """
        #expect(LogRedactor.redact(key) == "before [private key removed] after")
        let cut = "error: -----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA1234"
        #expect(LogRedactor.redact(cut) == "error: [private key removed]")
        #expect(!LogRedactor.redact("x -----BEGIN PRIVATE KEY----- AAAA").contains("AAAA"))
    }

    @Test("A value assigned to a secret-sounding name goes; the name and the rest of the line stay")
    func assignments() {
        #expect(LogRedactor.redact("login failed, password=hunter2 for deploy") == "login failed, password=[removed] for deploy")
        #expect(LogRedactor.redact("passphrase: correct horse") == "passphrase: [removed] horse")
        #expect(LogRedactor.redact(#"{"token": "abc.def", "user": "x"}"#) == #"{"token": [removed], "user": "x"}"#)
        #expect(LogRedactor.redact("PASSWORD = 'a b c' next") == "PASSWORD = [removed] next")
        #expect(LogRedactor.redact("api_key=XYZ&other=1") == "api_key=[removed]&other=1")
        #expect(LogRedactor.redact("otp=123456") == "otp=[removed]")
    }

    @Test("Long base64 runs go; fingerprints, paths and ordinary sentences do not")
    func base64() {
        let blob = String(repeating: "aB3dE6gH9jK2mN5pQ8sT1vW4yZ7", count: 4)   // 108 characters, mixed
        #expect(LogRedactor.redact("sealed \(blob) end") == "sealed [108 characters removed] end")
        let kept = [
            "host key SHA256:Fp0jcaPCV4fh4o0mTwNp+rXdq0hU/wZe6FztlRwqLpU accepted",
            "reading /Users/someone/Library/Application Support/CerberusSSH/workspace.json failed",
            "/Users/lambdawolf/Projects/CerberusSSH/CerberusKit/Sources/CerberusVault/Backup/BackupService.swift:452",
            "connecting to web-1.example.test:2222 as deploy, 3 jump hosts, ssh-ed25519",
            "the quick brown fox jumps over the lazy dog, again and again, until the sentence is long enough to pass eighty characters",
        ]
        for line in kept { #expect(LogRedactor.redact(line) == line, "changed: \(line)") }
    }

    @Test("It is idempotent, and leaves an empty line alone")
    func idempotent() {
        let line = "password=abc " + String(repeating: "aB3dE6gH9jK2mN5pQ8sT1vW4yZ7", count: 4)
        let once = LogRedactor.redact(line)
        #expect(LogRedactor.redact(once) == once)
        #expect(LogRedactor.redact("") == "")
    }
}
