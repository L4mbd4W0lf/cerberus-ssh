import Foundation
import Darwin
import NIOSSH
import CerberusVault

/// A throwaway, unprivileged OpenSSH server on a loopback port, for integration tests.
///
/// It authenticates by public key only (password auth needs root and PAM) and gives
/// every session a plain `/bin/sh`, so output is predictable. Tests that need it are
/// skipped when `/usr/sbin/sshd` is unavailable or fails to start.
final class SSHDFixture: @unchecked Sendable {
    let port: Int
    let directory: URL
    /// A private key the server accepts.
    let authorizedKeyPEM: String
    /// A private key the server does not accept.
    let unauthorizedKeyPEM: String
    /// The server's host key, as the client will see it.
    /// `nil` when the host key type is one NIOSSH cannot represent (RSA).
    let hostKey: NIOSSHPublicKey?

    private let process: Process

    static var isAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd")
            && FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen")
    }

    /// Lets the server accept one more public key (an `authorized_keys` line).
    func authorize(publicKeyLine: String) throws {
        let file = directory.appendingPathComponent("authorized_keys")
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(("\n" + publicKeyLine + "\n").utf8))
    }

    /// Returns `nil` when a server could not be started.
    /// `forceShell: false` leaves out the forced `/bin/sh` and turns on the `sftp` subsystem instead (a
    /// forced command would run in place of it).
    /// `sftp: false` (with `forceShell: false`) leaves out the subsystem too: a server that only runs commands.
    static func start(extraConfig: String = "", hostKeyType: String = "ed25519", forceShell: Bool = true, sftp: Bool = true) async -> SSHDFixture? {
        guard isAvailable else { return nil }
        return try? await SSHDFixture(extraConfig: extraConfig, hostKeyType: hostKeyType, forceShell: forceShell, sftp: sftp)
    }

    private init(extraConfig: String, hostKeyType: String, forceShell: Bool, sftp: Bool) async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cerberus-sshd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        self.directory = directory

        func keygen(_ name: String, type: String = "ed25519") throws -> String {
            let path = directory.appendingPathComponent(name).path
            let extra = type == "rsa" ? ["-b", "2048"] : []
            try Self.run("/usr/bin/ssh-keygen", ["-q", "-t", type] + extra + ["-N", "", "-f", path])
            return path
        }
        let hostKeyPath = try keygen("host", type: hostKeyType)
        let userKeyPath = try keygen("user")
        let otherKeyPath = try keygen("other")

        authorizedKeyPEM = try String(contentsOfFile: userKeyPath, encoding: .utf8)
        unauthorizedKeyPEM = try String(contentsOfFile: otherKeyPath, encoding: .utf8)
        hostKey = try? NIOSSHPublicKey(
            openSSHPublicKey: String(contentsOfFile: hostKeyPath + ".pub", encoding: .utf8)
        )

        let authorized = directory.appendingPathComponent("authorized_keys")
        try FileManager.default.copyItem(
            at: URL(fileURLWithPath: userKeyPath + ".pub"), to: authorized
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authorized.path)

        port = try Self.freePort()
        let config = """
        ListenAddress 127.0.0.1
        Port \(port)
        HostKey \(hostKeyPath)
        PidFile \(directory.appendingPathComponent("sshd.pid").path)
        AuthorizedKeysFile \(authorized.path)
        PubkeyAuthentication yes
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        UsePAM no
        StrictModes no
        PermitTTY yes
        \(forceShell ? "ForceCommand /bin/sh" : (sftp ? "Subsystem sftp /usr/libexec/sftp-server" : ""))
        LogLevel ERROR
        \(extraConfig)
        """
        let configPath = directory.appendingPathComponent("sshd_config")
        try config.write(to: configPath, atomically: true, encoding: .utf8)

        process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        process.arguments = ["-D", "-e", "-f", configPath.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()

        guard await Self.waitUntilListening(port: port) else {
            process.terminate()
            throw FixtureError.didNotStart
        }
    }

    /// Suspends every connected session process, so the server goes silent without
    /// closing the socket: what a dropped network path looks like to a client.
    func freezeSessions() { signalSessions("STOP") }
    func thawSessions() { signalSessions("CONT") }

    /// OpenSSH runs a session as a small tree (monitor and post-auth child), so every
    /// descendant of the listener has to be signalled, not just its direct children.
    private func signalSessions(_ signal: String) {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-A", "-o", "pid=,ppid="]
        let pipe = Pipe()
        ps.standardOutput = pipe
        ps.standardError = FileHandle.nullDevice
        guard (try? ps.run()) != nil else { return }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()

        var children: [Int32: [Int32]] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ").compactMap { Int32($0) }
            if parts.count == 2 { children[parts[1], default: []].append(parts[0]) }
        }
        var queue = children[process.processIdentifier] ?? []
        var all: [Int32] = []
        while let next = queue.popLast() {
            all.append(next)
            queue += children[next] ?? []
        }
        let number = signal == "STOP" ? SIGSTOP : SIGCONT
        for pid in all { kill(pid, number) }
    }

    func stop() {
        thawSessions()
        // The daemon's per-connection children (`sshd-session`) outlive it and keep their terminals
        // (and the Mac only has 511) unless they are ended too. Left alone they piled up to 500 and
        // made every test that needs a terminal fail.
        if process.isRunning {
            Self.endDescendants(of: process.processIdentifier)
            process.terminate()
        }
        endSessionsOnPort()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Ends every process below `root`: the monitor and the user-side process of each connection
    /// and the shell it runs. They are grandchildren of the daemon, so ending only its children
    /// leaves the ones that hold the terminal.
    private static func endDescendants(of root: Int32) {
        let list = Process()
        list.executableURL = URL(fileURLWithPath: "/bin/ps")
        list.arguments = ["-axo", "pid=,ppid="]
        let pipe = Pipe()
        list.standardOutput = pipe
        list.standardError = FileHandle.nullDevice
        guard (try? list.run()) != nil else { return }
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        list.waitUntilExit()

        var children: [Int32: [Int32]] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ").compactMap { Int32($0) }
            if parts.count == 2 { children[parts[1], default: []].append(parts[0]) }
        }
        var found: [Int32] = []
        var frontier = [root]
        while let next = frontier.popLast() {
            for child in children[next] ?? [] { found.append(child); frontier.append(child) }
        }
        // KILL, not TERM: a session process that is asked politely waits for its client to go away.
        for pid in found.reversed() { kill(pid, SIGKILL) }
    }

    /// Ends every process (other than this one) that has a socket on this server's port: the
    /// sessions it accepted. They are not descendants of the daemon (they have been re-parented to
    /// launchd), so the process tree cannot find them, but each holds a connection on the port.
    /// Matching by port touches only this fixture's own sessions, so servers of tests running at
    /// the same time are left alone.
    private func endSessionsOnPort() {
        let list = Process()
        list.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        list.arguments = ["-nP", "-t", "-iTCP:\(port)"]
        let pipe = Pipe()
        list.standardOutput = pipe
        list.standardError = FileHandle.nullDevice
        guard (try? list.run()) != nil else { return }
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        list.waitUntilExit()
        let me = ProcessInfo.processInfo.processIdentifier
        for pid in text.split(separator: "\n").compactMap({ Int32($0) }) where pid != me && pid != process.processIdentifier {
            kill(pid, SIGKILL)
        }
    }

    enum FixtureError: Error { case didNotStart, commandFailed(String) }

    @discardableResult
    static func run(_ tool: String, _ arguments: [String]) throws -> Int32 {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: tool)
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw FixtureError.commandFailed(tool) }
        return task.terminationStatus
    }

    private static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw FixtureError.didNotStart }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else { throw FixtureError.didNotStart }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    private static func waitUntilListening(port: Int) async -> Bool {
        for _ in 0..<100 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = UInt16(port).bigEndian
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            close(fd)
            if result == 0 { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}
