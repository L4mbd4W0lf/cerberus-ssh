import Testing
import Foundation
import NIOCore
import NIOEmbedded
import NIOSSH
@testable import CerberusSSHCore

@Suite("No authentication")
struct NoAuthenticationTests {
    private func delegate(credentials: SSHCredentials) -> CredentialAuthDelegate {
        CredentialAuthDelegate(
            username: "guest", credentials: credentials, onAttempt: { _ in }, onFailure: { _ in },
            diagnostics: nil, keyboardInteractive: nil, hostDescription: "guest@public.example.com"
        )
    }

    private func nextOffer(_ delegate: CredentialAuthDelegate) throws -> NIOSSHUserAuthenticationOffer? {
        let loop = EmbeddedEventLoop()
        defer { try? loop.syncShutdownGracefully() }
        let promise = loop.makePromise(of: NIOSSHUserAuthenticationOffer?.self)
        let all: NIOSSHAvailableUserAuthenticationMethods = [.publicKey, .password, .keyboardInteractive]
        delegate.nextAuthenticationType(availableMethods: all, nextChallengePromise: promise)
        return try promise.futureResult.wait()
    }

    @Test("The none method is offered first, with the user name and no secret")
    func offersNone() throws {
        let offer = try #require(try nextOffer(delegate(credentials: .noAuthentication)))
        #expect(offer.username == "guest")
        guard case NIOSSHUserAuthenticationOffer.Offer.none = offer.offer else { Issue.record("expected the none method"); return }
    }

    @Test("It is offered once; if the server wants more, the connection fails rather than looping")
    func offeredOnce() throws {
        let d = delegate(credentials: .noAuthentication)
        _ = try nextOffer(d)
        #expect(throws: SSHError.self) { _ = try nextOffer(d) }
    }

    @Test("Credentials with no authentication are not empty, and ordinary ones never offer none")
    func credentialsShape() throws {
        #expect(!SSHCredentials.noAuthentication.isEmpty)
        #expect(SSHCredentials().isEmpty)
        let d = delegate(credentials: .password("pw"))
        guard case .password = try nextOffer(d)?.offer else { Issue.record("expected the password"); return }
    }
}
