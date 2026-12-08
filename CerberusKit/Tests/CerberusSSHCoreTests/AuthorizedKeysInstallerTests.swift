import Testing
import Foundation
@testable import CerberusSSHCore

@Suite("Installing a key on a server", .serialized)
struct AuthorizedKeysInstallerTests {
    private let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKZo1wQ8/+S9eEehFjo4EkBUNKK01ythLphWDiDfB1aa me@mac"
    private let other = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOtherOtherOtherOtherOtherOtherOtherOtherOth them"

    private func makeHome() throws -> (LocalFileBackend, String) {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("cerberus-ak-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return (LocalFileBackend(home: path), path)
    }

    private func perms(_ path: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue
    }

    private func read(_ path: String) -> String? { FileManager.default.contents(atPath: path).flatMap { String(data: $0, encoding: .utf8) } }

    @Test("A server with no .ssh gets the folder (0700) and the file (0600)")
    func fresh() async throws {
        let (backend, home) = try makeHome()
        #expect(try await AuthorizedKeysInstaller.install(publicKeyLine: key, on: backend) == .installed)
        #expect(read(home + "/.ssh/authorized_keys") == key + "\n")
        #expect(perms(home + "/.ssh") == 0o700 && perms(home + "/.ssh/authorized_keys") == 0o600)
    }

    @Test("The key is added after the ones already there, which are not touched")
    func appends() async throws {
        let (backend, home) = try makeHome()
        try FileManager.default.createDirectory(atPath: home + "/.ssh", withIntermediateDirectories: true)
        try Data((other).utf8).write(to: URL(fileURLWithPath: home + "/.ssh/authorized_keys"))   // no trailing newline
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: home + "/.ssh/authorized_keys")
        #expect(try await AuthorizedKeysInstaller.install(publicKeyLine: key, on: backend) == .installed)
        #expect(read(home + "/.ssh/authorized_keys") == other + "\n" + key + "\n")
        #expect(perms(home + "/.ssh/authorized_keys") == 0o640)
    }

    @Test("A key that is already listed is not added again, whatever its options or comment")
    func idempotent() async throws {
        let (backend, home) = try makeHome()
        try FileManager.default.createDirectory(atPath: home + "/.ssh", withIntermediateDirectories: true)
        let existing = "# mine\ncommand=\"/bin/true\",no-pty " + key.replacingOccurrences(of: "me@mac", with: "another comment") + "\n"
        try Data(existing.utf8).write(to: URL(fileURLWithPath: home + "/.ssh/authorized_keys"))
        #expect(try await AuthorizedKeysInstaller.install(publicKeyLine: key, on: backend) == .alreadyThere)
        #expect(read(home + "/.ssh/authorized_keys") == existing)
        #expect(try await AuthorizedKeysInstaller.install(publicKeyLine: other, on: backend) == .installed)
        #expect(try await AuthorizedKeysInstaller.install(publicKeyLine: other, on: backend) == .alreadyThere)
    }

    @Test("Something that is not a public key line is refused")
    func refuses() async throws {
        let (backend, home) = try makeHome()
        for bad in ["", "nonsense", "ssh-ed25519 !!!notbase64", "ssh-ed25519 AAAA\nssh-rsa BBBB"] {
            await #expect(throws: AuthorizedKeysInstaller.InstallError.self) { _ = try await AuthorizedKeysInstaller.install(publicKeyLine: bad, on: backend) }
        }
        #expect(!FileManager.default.fileExists(atPath: home + "/.ssh"))
    }
}
