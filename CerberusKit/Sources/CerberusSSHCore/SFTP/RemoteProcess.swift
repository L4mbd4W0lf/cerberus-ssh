import Foundation

/// A command running on a server, with its standard input and output as pipes. A connection makes these over an SSH
/// `exec` channel; the tests make them from local processes.
public protocol RemoteProcess: Sendable {
    func write(_ bytes: [UInt8]) async throws
    /// Ends the command's standard input (it sees end of file).
    func closeInput() async
    /// The next piece of standard output; nil when the command has ended. One reader at a time.
    func read() async throws -> [UInt8]?
    /// What the command wrote to standard error so far.
    func errorText() async -> String
    /// The command's exit status, once its output has ended; nil if it did not say.
    func exitStatus() async -> Int?
    /// Stops the command (closes its channel).
    func close() async
}

public protocol RemoteExecuting: Sendable {
    /// Starts `command` as the signed-in user would run it from a shell.
    func start(_ command: String) async throws -> any RemoteProcess
}

public struct RemoteCommandFailed: Error, LocalizedError {
    public var command: String
    public var status: Int?
    public var message: String
    public var errorDescription: String? {
        message.isEmpty ? "The command failed on the server (status \(status.map(String.init) ?? "unknown"))." : message
    }
}

public extension RemoteExecuting {
    /// Runs `command` to the end and returns what it printed. A non-zero status throws, with what it said on standard
    /// error, unless `allowing` lists that status.
    func run(_ command: String, allowing: Set<Int> = [0], input: [UInt8]? = nil) async throws -> (output: [UInt8], status: Int) {
        let process = try await start(command)
        if let input { try await process.write(input) }
        await process.closeInput()
        var output: [UInt8] = []
        while let chunk = try await process.read() { output += chunk }
        let status = await process.exitStatus() ?? 0
        let error = await process.errorText().trimmingCharacters(in: .whitespacesAndNewlines)
        await process.close()
        guard allowing.contains(status) else { throw RemoteCommandFailed(command: command, status: status, message: error) }
        return (output, status)
    }
}
