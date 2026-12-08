import Foundation
import NIOCore
import NIOSSH
import CerberusVault

/// What the server asked during keyboard-interactive authentication (RFC 4256), for
/// showing to the user. This is how one-time codes (TOTP, Duo, PAM) are requested.
public struct KeyboardInteractivePrompt: Sendable, Equatable {
    public struct Item: Sendable, Equatable {
        public var text: String
        /// Whether the answer may be shown as it is typed. False for codes and passwords.
        public var echo: Bool

        public init(text: String, echo: Bool) {
            self.text = text
            self.echo = echo
        }
    }

    /// Who is asking, for example `alice@bastion.example.com`.
    public var hostDescription: String
    public var name: String
    public var instruction: String
    public var items: [Item]

    public init(hostDescription: String, name: String, instruction: String, items: [Item]) {
        self.hostDescription = hostDescription
        self.name = name
        self.instruction = instruction
        self.items = items
    }

    /// Tidies what the user typed or pasted. A one-time code is often pasted as
    /// "123 456" or "123-456", which servers reject; strip those separators when the
    /// whole answer is just digits. Anything else (a password, say) is left exactly
    /// as typed.
    public static func normalizedAnswer(_ text: String) -> String {
        let separators = CharacterSet(charactersIn: " -\t")
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.unicodeScalars.filter { !separators.contains($0) }
        let looksLikeCode = !stripped.isEmpty
            && stripped.allSatisfy { CharacterSet.decimalDigits.contains($0) }
        if looksLikeCode { return String(String.UnicodeScalarView(stripped)) }
        return text.trimmingCharacters(in: .newlines)
    }
}

/// Asks the user to answer keyboard-interactive questions. Return one answer per
/// item, or `nil` if they cancelled. The answers are used once and never stored.
public typealias KeyboardInteractiveResponder = @Sendable (KeyboardInteractivePrompt) async -> [String]?

/// Offers credentials in a fixed order.
///
/// Public key is tried before password, because a rejected key offer is cheap
/// whereas a rejected password may count against a server's retry limit. Each
/// offer is made at most once; when the list is exhausted the promise is failed,
/// which tears the connection down rather than letting NIOSSH spin.
///
/// Keyboard-interactive comes last, for servers that ask for a one-time code (alone, or
/// after a key or password). A plain "Password:" question is answered from the saved
/// password; anything else, such as a verification code, is always put to the user.
///
/// The delegate is only ever invoked on the connection's event loop, so its
/// mutable cursor needs no lock.
public final class CredentialAuthDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private let username: String
    private let credentials: SSHCredentials
    private let onAttempt: @Sendable (String) -> Void
    private let onFailure: @Sendable (any Error) -> Void
    private let diagnostics: DiagnosticSink?
    private let responder: KeyboardInteractiveResponder?
    private let hostDescription: String

    private var callbacks = 0
    private var offeredKey = false
    /// An RSA key is offered with each of these signature algorithms in turn, newest first:
    /// a current server takes the first, an old one (before OpenSSH 7.2) refuses it and takes
    /// `ssh-rsa`. A failed try costs one of the server's login attempts, so the list is short.
    private static let rsaAlgorithms: [NIOSSHRSASignatureAlgorithm] = [.sha512, .sha1]
    private var rsaAlgorithmsTried = 0
    /// Keys an ssh-agent holds, each with the signature algorithm to ask for, in the order they are tried.
    /// Built when first needed, and capped, because every wrong try costs one of the server's login attempts.
    private var agentAttempts: [(key: AgentKey, algorithm: NIOSSHRSASignatureAlgorithm?)]?
    private var agentAttemptsMade = 0
    static let maximumAgentAttempts = 5
    private var offeredPassword = false
    private var offeredNone = false
    private var keyboardInteractiveAttempts = 0
    private var usedSavedPasswordForPrompt = false

    /// A mistyped code gets another go, but not endless ones (servers cap this too).
    static let maximumKeyboardInteractiveAttempts = 3

    public convenience init(
        username: String,
        credentials: SSHCredentials,
        onAttempt: @escaping @Sendable (String) -> Void = { _ in },
        onFailure: @escaping @Sendable (any Error) -> Void = { _ in }
    ) {
        self.init(username: username, credentials: credentials, onAttempt: onAttempt, onFailure: onFailure, diagnostics: nil)
    }

    init(
        username: String,
        credentials: SSHCredentials,
        onAttempt: @escaping @Sendable (String) -> Void,
        onFailure: @escaping @Sendable (any Error) -> Void,
        diagnostics: DiagnosticSink?,
        keyboardInteractive: KeyboardInteractiveResponder? = nil,
        hostDescription: String? = nil
    ) {
        self.responder = keyboardInteractive
        self.hostDescription = hostDescription ?? username
        self.diagnostics = diagnostics
        self.username = username
        self.credentials = credentials
        self.onAttempt = onAttempt
        self.onFailure = onFailure
    }

    public func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        let methods = [
            availableMethods.contains(.publicKey) ? "publickey" : nil,
            availableMethods.contains(.password) ? "password" : nil,
            availableMethods.contains(.hostBased) ? "hostbased" : nil,
            availableMethods.contains(.keyboardInteractive) ? "keyboard-interactive" : nil,
        ].compactMap { $0 }.joined(separator: ",")
        callbacks += 1
        if callbacks == 1 {
            // Before anything has been tried the library lists every method it knows;
            // the server has not said what it accepts yet.
            diagnostics?.log(2, "Starting authentication; methods we may try: \(methods)")
        } else {
            diagnostics?.log(1, "Authentications that can continue: \(methods)")
        }

        // A public server that asks for nothing: say so once. If it wants more, there is nothing to give, and
        // the exhausted-methods failure below follows.
        if credentials.allowsNoAuthentication, !offeredNone {
            offeredNone = true
            diagnostics?.log(2, "Next authentication method: none")
            diagnostics?.log(1, "Trying no authentication for \(username)")
            onAttempt("none")
            nextChallengePromise.succeed(
                NIOSSHUserAuthenticationOffer(username: username, serviceName: "", offer: .none)
            )
            return
        }

        if availableMethods.contains(.publicKey), !offeredKey, let key = credentials.privateKey {
            var nioKey = key.nioKey
            var algorithmName = key.algorithm
            if nioKey.isRSA {
                let algorithm = Self.rsaAlgorithms[rsaAlgorithmsTried]
                rsaAlgorithmsTried += 1
                offeredKey = rsaAlgorithmsTried >= Self.rsaAlgorithms.count
                nioKey = nioKey.withRSASignatureAlgorithm(algorithm)
                algorithmName = algorithm.rawValue
                if algorithm == .sha1 {
                    diagnostics?.log(1, "The server did not accept rsa-sha2-512; trying the older ssh-rsa (SHA-1) signature")
                }
            } else {
                offeredKey = true
            }
            diagnostics?.log(2, "Next authentication method: publickey")
            diagnostics?.log(1, "Offering public key: \(algorithmName) \(key.fingerprintSHA256)")
            onAttempt("publickey (\(algorithmName))")
            nextChallengePromise.succeed(
                NIOSSHUserAuthenticationOffer(
                    username: username,
                    serviceName: "",
                    offer: .privateKey(.init(privateKey: nioKey))
                )
            )
            return
        }

        if availableMethods.contains(.publicKey), let agent = credentials.agent, offerNextAgentKey(agent, nextChallengePromise) {
            return
        }

        if availableMethods.contains(.password), !offeredPassword,
           let password = credentials.password, !password.isEmpty {
            offeredPassword = true
            diagnostics?.log(2, "Next authentication method: password")
            diagnostics?.log(1, "Trying password authentication for \(username)")
            onAttempt("password")
            nextChallengePromise.succeed(
                NIOSSHUserAuthenticationOffer(
                    username: username,
                    serviceName: "",
                    offer: .password(.init(password: password))
                )
            )
            return
        }

        if availableMethods.contains(.keyboardInteractive), responder != nil,
           keyboardInteractiveAttempts < Self.maximumKeyboardInteractiveAttempts {
            keyboardInteractiveAttempts += 1
            diagnostics?.log(2, "Next authentication method: keyboard-interactive")
            diagnostics?.log(1, "Trying keyboard-interactive authentication (attempt \(keyboardInteractiveAttempts))")
            onAttempt("keyboard-interactive")
            nextChallengePromise.succeed(
                NIOSSHUserAuthenticationOffer(
                    username: username,
                    serviceName: "",
                    offer: .keyboardInteractive(.init())
                )
            )
            return
        }

        // Host-based auth is not supported, so there is nothing left to try.
        diagnostics?.log(1, "No more authentication methods to try (key: \(offeredKey), password: \(offeredPassword), keyboard-interactive: \(keyboardInteractiveAttempts))")
        onFailure(SSHError.allAuthenticationMethodsExhausted)
        nextChallengePromise.fail(SSHError.allAuthenticationMethodsExhausted)
    }

    // MARK: ssh-agent

    /// Offers the next key the agent holds. Returns false when there is none left to offer (or the agent
    /// cannot be used and nothing else can follow), in which case the caller carries on with the other methods.
    private func offerNextAgentKey(_ source: AgentSource, _ promise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) -> Bool {
        let client = SSHAgentClient(socketPath: source.socketPath)
        if agentAttempts == nil {
            do {
                let held = try client.identities()
                diagnostics?.log(1, "The ssh-agent holds \(held.count) key(s)")
                var attempts: [(AgentKey, NIOSSHRSASignatureAlgorithm?)] = []
                for key in held {
                    guard key.isSupported else {
                        diagnostics?.log(1, "Skipping agent key \(key.fingerprintSHA256) (\(key.algorithm)): not a kind this app can sign in with")
                        continue
                    }
                    if let wanted = source.keyFingerprint, key.fingerprintSHA256 != wanted { continue }
                    if key.algorithm == "ssh-rsa" {
                        for algorithm in Self.rsaAlgorithms { attempts.append((key, algorithm)) }
                    } else {
                        attempts.append((key, nil))
                    }
                }
                agentAttempts = attempts
                if attempts.isEmpty {
                    let why = held.isEmpty
                        ? "The ssh-agent holds no keys. Add one with ssh-add."
                        : (source.keyFingerprint.map { "The ssh-agent has no key \($0)." } ?? "The ssh-agent holds no key this app can use.")
                    diagnostics?.log(1, why)
                    if credentials.password == nil, credentials.privateKey == nil { onFailure(SSHError.underlying(why)) }
                }
            } catch {
                let why = (error as? SSHAgentError)?.description ?? String(describing: error)
                diagnostics?.log(1, "ssh-agent: \(why)")
                agentAttempts = []
                if credentials.password == nil, credentials.privateKey == nil { onFailure(SSHError.underlying(why)) }
            }
        }

        guard let attempts = agentAttempts, agentAttemptsMade < min(attempts.count, Self.maximumAgentAttempts) else { return false }
        let (key, algorithm) = attempts[agentAttemptsMade]
        agentAttemptsMade += 1

        do {
            var publicKey = try NIOSSHPublicKey(openSSHPublicKey: key.openSSHLine)
            var flags: UInt32 = 0
            var algorithmName = key.algorithm
            if let algorithm {
                publicKey = publicKey.withRSASignatureAlgorithm(algorithm)
                flags = algorithm == .sha512 ? SSHAgentClient.rsaSHA2_512 : (algorithm == .sha256 ? SSHAgentClient.rsaSHA2_256 : 0)
                algorithmName = algorithm.rawValue
                if algorithm == .sha1 { diagnostics?.log(1, "The server did not accept rsa-sha2-512; trying the older ssh-rsa (SHA-1) signature") }
            }
            let signed = key, signatureFlags = flags
            let privateKey = NIOSSHPrivateKey(publicKey: publicKey) { payload in
                try client.sign(payload, with: signed, flags: signatureFlags)
            }
            diagnostics?.log(2, "Next authentication method: publickey (ssh-agent)")
            diagnostics?.log(1, "Offering agent key: \(algorithmName) \(key.fingerprintSHA256) (\(key.comment))")
            onAttempt("ssh-agent key (\(algorithmName))")
            promise.succeed(NIOSSHUserAuthenticationOffer(username: username, serviceName: "", offer: .privateKey(.init(privateKey: privateKey))))
            return true
        } catch {
            diagnostics?.log(1, "Could not use agent key \(key.fingerprintSHA256): \(error)")
            return false
        }
    }

    // MARK: Keyboard-interactive

    public func respond(
        to request: NIOSSHKeyboardInteractiveRequest,
        responsePromise: EventLoopPromise<[String]>
    ) {
        diagnostics?.log(1, "Server asked \(request.prompts.count) keyboard-interactive question(s)")
        for prompt in request.prompts {
            // The question text is not secret ("Verification code:"); answers never are logged.
            diagnostics?.log(2, "Question: \(prompt.text.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        // Some servers send an empty question set as a formality; answer it with nothing.
        if request.prompts.isEmpty {
            responsePromise.succeed([])
            return
        }

        // A bare "Password:" question is answered from the saved password, once.
        if request.prompts.count == 1,
           !usedSavedPasswordForPrompt,
           let password = credentials.password, !password.isEmpty,
           Self.isPasswordQuestion(request.prompts[0].text) {
            usedSavedPasswordForPrompt = true
            diagnostics?.log(1, "Answered the password question with the saved password")
            responsePromise.succeed([password])
            return
        }

        guard let responder else {
            responsePromise.fail(SSHError.authenticationCancelled)
            return
        }

        diagnostics?.log(1, "Waiting for you to answer the server's question")
        let prompt = KeyboardInteractivePrompt(
            hostDescription: hostDescription,
            name: request.name,
            instruction: request.instruction,
            items: request.prompts.map { .init(text: $0.text, echo: $0.echo) }
        )
        let count = request.prompts.count
        Task { [diagnostics] in
            if let answers = await responder(prompt), answers.count == count {
                diagnostics?.log(1, "Sent your answer")
                responsePromise.succeed(answers)
            } else {
                diagnostics?.log(1, "Sign-in was cancelled")
                responsePromise.fail(SSHError.authenticationCancelled)
            }
        }
    }

    /// `Password:`, `alice's password:`, `Password for alice:` and the like, but not
    /// "New password:" or a verification code.
    static func isPasswordQuestion(_ text: String) -> Bool {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return cleaned.range(
            of: #"^(?:[^\s:]+'s )?password(?: for [^\s:]+)?\s*:?$"#,
            options: .regularExpression
        ) != nil
    }
}
