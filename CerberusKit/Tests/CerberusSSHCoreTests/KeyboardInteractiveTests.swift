import Testing
import Foundation
import NIOCore
import NIOEmbedded
import NIOSSH
import CerberusVault
@testable import CerberusSSHCore

@Suite("Keyboard-interactive authentication")
struct KeyboardInteractiveTests {
    private func key() throws -> ParsedPrivateKey {
        try OpenSSHKeyParser.parse(pem: TestKeys.ed25519A)
    }

    private func delegate(
        credentials: SSHCredentials,
        responder: KeyboardInteractiveResponder? = nil
    ) -> CredentialAuthDelegate {
        CredentialAuthDelegate(
            username: "ops", credentials: credentials, onAttempt: { _ in }, onFailure: { _ in },
            diagnostics: nil, keyboardInteractive: responder, hostDescription: "ops@bastion"
        )
    }

    private func nextOffer(
        _ delegate: CredentialAuthDelegate,
        available: NIOSSHAvailableUserAuthenticationMethods
    ) throws -> NIOSSHUserAuthenticationOffer? {
        let loop = EmbeddedEventLoop()
        defer { try? loop.syncShutdownGracefully() }
        let promise = loop.makePromise(of: NIOSSHUserAuthenticationOffer?.self)
        delegate.nextAuthenticationType(availableMethods: available, nextChallengePromise: promise)
        return try promise.futureResult.wait()
    }

    private func isKeyboardInteractive(_ offer: NIOSSHUserAuthenticationOffer?) -> Bool {
        if case .keyboardInteractive = offer?.offer { true } else { false }
    }

    /// Delivers `request` to the delegate and waits for the outcome.
    private func answer(
        _ delegate: CredentialAuthDelegate,
        _ prompts: [NIOSSHKeyboardInteractiveRequest.Prompt]
    ) async -> Result<[String], any Error> {
        let loop = EmbeddedEventLoop()
        let promise = loop.makePromise(of: [String].self)
        delegate.respond(
            to: NIOSSHKeyboardInteractiveRequest(name: "", instruction: "", languageTag: "", prompts: prompts),
            responsePromise: promise
        )
        do {
            // The responder runs on a Task, so hop off the embedded loop to wait.
            let value = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String], any Error>) in
                promise.futureResult.whenComplete { continuation.resume(with: $0) }
                loop.run()
            }
            return .success(value)
        } catch {
            return .failure(error)
        }
    }

    // MARK: Which methods get offered, and when

    @Test("Keyboard-interactive comes after a key and a password have been tried")
    func comesLast() throws {
        let d = delegate(credentials: SSHCredentials(privateKey: try key(), password: "pw"), responder: { _ in ["123456"] })
        let all: NIOSSHAvailableUserAuthenticationMethods = [.publicKey, .password, .keyboardInteractive]

        guard case .privateKey = try nextOffer(d, available: all)?.offer else { Issue.record("key first"); return }
        guard case .password = try nextOffer(d, available: all)?.offer else { Issue.record("password second"); return }
        #expect(isKeyboardInteractive(try nextOffer(d, available: all)))
    }

    @Test("A key plus a one-time code: the second step asks for the code")
    func keyThenCode() throws {
        let d = delegate(credentials: .privateKey(try key()), responder: { _ in ["123456"] })
        _ = try nextOffer(d, available: [.publicKey, .keyboardInteractive])
        // After the key the server only lists keyboard-interactive.
        #expect(isKeyboardInteractive(try nextOffer(d, available: [.keyboardInteractive])))
    }

    @Test("Without a way to ask the user, the method is never offered")
    func noResponderNoOffer() throws {
        let d = delegate(credentials: .password("pw"))
        _ = try nextOffer(d, available: [.password, .keyboardInteractive])
        #expect(throws: SSHError.allAuthenticationMethodsExhausted) {
            _ = try nextOffer(d, available: [.keyboardInteractive])
        }
    }

    @Test("A mistyped code gets three tries, then authentication stops")
    func limitedAttempts() throws {
        let d = delegate(credentials: .password("pw"), responder: { _ in ["000000"] })
        for _ in 0..<CredentialAuthDelegate.maximumKeyboardInteractiveAttempts {
            #expect(isKeyboardInteractive(try nextOffer(d, available: [.keyboardInteractive])))
        }
        #expect(throws: SSHError.allAuthenticationMethodsExhausted) {
            _ = try nextOffer(d, available: [.keyboardInteractive])
        }
    }

    // MARK: Answering

    @Test("A verification code is always put to the user, even with a saved password")
    func codeIsAskedNotGuessed() async {
        let asked = PromptCapture()
        let d = delegate(credentials: .password("saved-pw"), responder: { prompt in
            asked.record(prompt)
            return ["654321"]
        })

        let result = await answer(d, [.init(text: "Verification code: ", echo: false)])

        #expect((try? result.get()) == ["654321"])
        #expect(asked.prompts.count == 1)
        #expect(asked.prompts.first?.items.first?.text == "Verification code: ")
        #expect(asked.prompts.first?.hostDescription == "ops@bastion")
    }

    @Test("A plain Password: question is answered from the saved password without bothering the user")
    func passwordPromptAutoAnswered() async {
        let asked = PromptCapture()
        let d = delegate(credentials: .password("saved-pw"), responder: { prompt in asked.record(prompt); return ["x"] })

        let result = await answer(d, [.init(text: "Password: ", echo: false)])

        #expect((try? result.get()) == ["saved-pw"])
        #expect(asked.prompts.isEmpty, "the user must not be asked")
    }

    @Test("The saved password is offered once; a repeated question goes to the user")
    func savedPasswordOnlyOnce() async {
        let asked = PromptCapture()
        let d = delegate(credentials: .password("saved-pw"), responder: { prompt in asked.record(prompt); return ["typed"] })

        _ = await answer(d, [.init(text: "Password:", echo: false)])
        let second = await answer(d, [.init(text: "Password:", echo: false)])

        #expect((try? second.get()) == ["typed"], "a wrong saved password must not be retried forever")
        #expect(asked.prompts.count == 1)
    }

    @Test("Cancelling the prompt fails authentication")
    func cancelFails() async {
        let d = delegate(credentials: .privateKey((try? key())!), responder: { _ in nil })
        let result = await answer(d, [.init(text: "Verification code:", echo: false)])
        #expect(throws: SSHError.authenticationCancelled) { _ = try result.get() }
    }

    @Test("An answer count that doesn't match the questions is treated as a cancel")
    func wrongAnswerCount() async {
        let d = delegate(credentials: .privateKey((try? key())!), responder: { _ in ["a", "b"] })
        let result = await answer(d, [.init(text: "Code:", echo: false)])
        #expect(throws: SSHError.authenticationCancelled) { _ = try result.get() }
    }

    @Test("An empty question set is answered with nothing")
    func emptyQuestionSet() async {
        let d = delegate(credentials: .privateKey((try? key())!), responder: { _ in Issue.record("must not ask"); return nil })
        let result = await answer(d, [])
        #expect((try? result.get()) == [])
    }

    @Test("Several questions at once are all put to the user together")
    func multipleQuestions() async {
        let asked = PromptCapture()
        let d = delegate(credentials: .password("pw"), responder: { prompt in
            asked.record(prompt)
            return prompt.items.map { _ in "x" }
        })
        let result = await answer(d, [.init(text: "Password:", echo: false), .init(text: "Code:", echo: false)])
        #expect((try? result.get()) == ["x", "x"])
        #expect(asked.prompts.first?.items.count == 2)
    }

    // MARK: Recognising a password question

    @Test("Password questions are recognised, other questions are not")
    func recognition() {
        for text in ["Password:", "password: ", "Password", "alice's password:", "Password for alice:", "alice@host's password:"] {
            #expect(CredentialAuthDelegate.isPasswordQuestion(text), "\(text)")
        }
        for text in ["New password:", "Current password:", "Verification code:", "Enter OTP:", "Password and code:", "Old password for alice:", ""] {
            #expect(!CredentialAuthDelegate.isPasswordQuestion(text), "\(text)")
        }
    }
}

@Suite("One-time code tidying")
struct AnswerNormalisationTests {
    @Test("Pasted codes lose their separators")
    func codes() {
        #expect(KeyboardInteractivePrompt.normalizedAnswer("123 456") == "123456")
        #expect(KeyboardInteractivePrompt.normalizedAnswer("123-456") == "123456")
        #expect(KeyboardInteractivePrompt.normalizedAnswer("  123456  ") == "123456")
        #expect(KeyboardInteractivePrompt.normalizedAnswer("12 34 56 78") == "12345678")
    }

    @Test("Passwords and other answers are left exactly as typed")
    func passwordsUntouched() {
        #expect(KeyboardInteractivePrompt.normalizedAnswer("pass word") == "pass word")
        #expect(KeyboardInteractivePrompt.normalizedAnswer("abc-123") == "abc-123")
        #expect(KeyboardInteractivePrompt.normalizedAnswer(" secret ") == " secret ", "spaces in a password are meaningful")
        #expect(KeyboardInteractivePrompt.normalizedAnswer("123456") == "123456")
        #expect(KeyboardInteractivePrompt.normalizedAnswer("") == "")
    }

    @Test("A trailing newline from a paste is dropped")
    func newline() {
        #expect(KeyboardInteractivePrompt.normalizedAnswer("654321\n") == "654321")
    }
}

final class PromptCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [KeyboardInteractivePrompt] = []
    var prompts: [KeyboardInteractivePrompt] { lock.withLock { values } }
    func record(_ prompt: KeyboardInteractivePrompt) { lock.withLock { values.append(prompt) } }
}
