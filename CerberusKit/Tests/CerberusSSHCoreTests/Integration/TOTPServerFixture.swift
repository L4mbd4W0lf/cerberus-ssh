import Foundation
import CryptoKit

/// A containerised OpenSSH server that demands a one-time code, to test
/// keyboard-interactive authentication against the real thing.
///
/// One container runs two servers:
/// - port 22, the "jumpbox": **public key and a TOTP code** (PAM `pam_google_authenticator`);
///   with `totpOnly`, only the code.
/// - port 2222, the "target": a plain public-key server with no code, reachable by tunnelling
///   through the jumpbox (`127.0.0.1:2222` as seen from inside the container).
///
/// Skipped when Docker is unavailable or the image cannot be built.
final class TOTPServerFixture: @unchecked Sendable {
    /// Shared secret baked into the test image (base32). Test-only; protects nothing.
    static let secret = "JBSWY3DPEHPK3PXP"
    static let imageTag = "cerberus-test-sshd-totp:v1"

    let jumpboxPort: Int
    let targetPort: Int
    let authorizedKeyPEM: String
    let unauthorizedKeyPEM: String

    private let directory: URL
    private let containerID: String

    static var isAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: "/usr/local/bin/docker")
            || FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/docker")
    }

    private static var docker: String {
        FileManager.default.isExecutableFile(atPath: "/usr/local/bin/docker") ? "/usr/local/bin/docker" : "/opt/homebrew/bin/docker"
    }

    // MARK: Start

    static func start(totpOnly: Bool = false) async -> TOTPServerFixture? {
        guard isAvailable, (try? ensureImage()) != nil else { return nil }
        return try? TOTPServerFixture(totpOnly: totpOnly)
    }

    private init(totpOnly: Bool) throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cerberus-totp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory

        func keygen(_ name: String) throws -> String {
            let path = directory.appendingPathComponent(name).path
            _ = try Self.run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", path])
            return path
        }
        let user = try keygen("user")
        let other = try keygen("other")
        authorizedKeyPEM = try String(contentsOfFile: user, encoding: .utf8)
        unauthorizedKeyPEM = try String(contentsOfFile: other, encoding: .utf8)
        try FileManager.default.copyItem(atPath: user + ".pub", toPath: directory.appendingPathComponent("authorized_keys").path)

        let methods = totpOnly ? "keyboard-interactive" : "publickey,keyboard-interactive"
        try """
        Port 22
        HostKey /etc/ssh/ssh_host_ed25519_key
        UsePAM yes
        PasswordAuthentication no
        KbdInteractiveAuthentication yes
        PubkeyAuthentication yes
        AuthenticationMethods \(methods)
        AuthorizedKeysFile /cfg/authorized_keys
        StrictModes no
        PermitRootLogin no
        AllowTcpForwarding yes
        PidFile /run/sshd-totp.pid
        LogLevel ERROR
        """.write(to: directory.appendingPathComponent("sshd_totp"), atomically: true, encoding: .utf8)

        try """
        Port 2222
        HostKey /etc/ssh/ssh_host_ed25519_key
        UsePAM no
        PasswordAuthentication no
        PubkeyAuthentication yes
        AuthorizedKeysFile /cfg/authorized_keys
        StrictModes no
        PidFile /run/sshd-plain.pid
        LogLevel ERROR
        """.write(to: directory.appendingPathComponent("sshd_plain"), atomically: true, encoding: .utf8)

        let output = try Self.run(Self.docker, [
            "run", "-d", "--rm",
            "-p", "127.0.0.1::22", "-p", "127.0.0.1::2222",
            "-v", "\(directory.path):/cfg:ro",
            Self.imageTag,
            "sh", "-c", "/usr/sbin/sshd.pam -f /cfg/sshd_totp && exec /usr/sbin/sshd.pam -D -e -f /cfg/sshd_plain",
        ])
        let container = output.trimmingCharacters(in: .whitespacesAndNewlines)

        func hostPort(_ inner: Int) throws -> Int {
            let text = try Self.run(Self.docker, ["port", container, "\(inner)/tcp"])
            guard let last = text.split(separator: ":").last, let port = Int(last.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw FixtureError.noPort
            }
            return port
        }
        let jumpbox = try hostPort(22)
        let target = try hostPort(2222)

        guard Self.waitUntilListening(port: jumpbox), Self.waitUntilListening(port: target) else {
            _ = try? Self.run(Self.docker, ["rm", "-f", container])
            throw FixtureError.didNotStart
        }
        containerID = container
        jumpboxPort = jumpbox
        targetPort = target
    }

    func stop() {
        _ = try? Self.run(Self.docker, ["rm", "-f", containerID])
        try? FileManager.default.removeItem(at: directory)
    }

    enum FixtureError: Error { case noPort, didNotStart, commandFailed(String) }

    // MARK: Image

    /// Builds the image once. It bakes in the TOTP secret and a PAM stack that checks only the code.
    private static func ensureImage() throws {
        if (try? run(docker, ["image", "inspect", imageTag])) != nil { return }

        let context = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cerberus-totp-image-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: context, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: context) }

        try """
        FROM alpine:3
        RUN apk add --no-cache openssh-server-pam google-authenticator linux-pam shadow \\
         && ssh-keygen -A \\
         && adduser -D -s /bin/sh tester \\
         && echo 'tester:unused-password' | chpasswd \\
         && mkdir -p /etc/totp /run \\
         && printf '%s\\n" TOTP_AUTH\\n" WINDOW_SIZE 3\\n' '\(secret)' > /etc/totp/tester \\
         && chmod 400 /etc/totp/tester \\
         && printf 'auth required pam_google_authenticator.so secret=/etc/totp/${USER} user=root\\naccount required pam_permit.so\\nsession required pam_permit.so\\npassword required pam_deny.so\\n' > /etc/pam.d/sshd
        """.write(to: context.appendingPathComponent("Dockerfile"), atomically: true, encoding: .utf8)

        _ = try run(docker, ["build", "-q", "-t", imageTag, context.path])
    }

    // MARK: TOTP (RFC 6238, SHA-1, 6 digits, 30 s)

    /// The code the server will accept now. `step` shifts by whole 30 s periods.
    static func code(at date: Date = Date(), step: Int = 0) -> String {
        let key = SymmetricKey(data: base32Decode(secret))
        var counter = UInt64(date.timeIntervalSince1970 / 30) &+ UInt64(bitPattern: Int64(step))
        counter = counter.bigEndian
        let mac = withUnsafeBytes(of: &counter) { HMAC<Insecure.SHA1>.authenticationCode(for: Data($0), using: key) }
        let bytes = Array(mac)
        let offset = Int(bytes[bytes.count - 1] & 0x0f)
        let value = (UInt32(bytes[offset] & 0x7f) << 24) | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
        return String(format: "%06d", value % 1_000_000)
    }

    private static func base32Decode(_ text: String) -> Data {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var bits = 0, accumulator = 0
        var out = Data()
        for character in text.uppercased() {
            guard let index = alphabet.firstIndex(of: character) else { continue }
            accumulator = (accumulator << 5) | index
            bits += 5
            if bits >= 8 {
                out.append(UInt8((accumulator >> (bits - 8)) & 0xff))
                bits -= 8
            }
        }
        return out
    }

    // MARK: Plumbing

    @discardableResult
    private static func run(_ tool: String, _ arguments: [String]) throws -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: tool)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        try task.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw FixtureError.commandFailed(tool) }
        return String(decoding: data, as: UTF8.self)
    }

    private static func waitUntilListening(port: Int) -> Bool {
        for _ in 0..<150 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = UInt16(port).bigEndian
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            } == 0
            var banner = [UInt8](repeating: 0, count: 4)
            let read = connected ? Darwin.read(fd, &banner, 4) : -1
            close(fd)
            // Docker accepts the TCP connection before sshd is up; wait for the banner.
            if read == 4, banner == Array("SSH-".utf8) { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return false
    }
}
