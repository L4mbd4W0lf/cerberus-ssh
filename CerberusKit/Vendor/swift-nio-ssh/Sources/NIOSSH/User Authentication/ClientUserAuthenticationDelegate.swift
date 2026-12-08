//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftNIO open source project
//
// Copyright (c) 2020 Apple Inc. and the SwiftNIO project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of SwiftNIO project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import NIOCore

/// A ``NIOSSHClientUserAuthenticationDelegate`` is an object that can provide a sequence of
/// SSH user authentication methods based on the the acceptable list from the server.
///
/// This protocol defines the interface that will be used by the user authentication state
/// machine to move forward with challenges. Implementers of this protocol are free to take
/// time to actually get responses: for example, for password authentication it is possible
/// that the application would like to provide a user-interactive password prompt. This is
/// enabled by allowing implementers to satisfy a promise, rather than requiring that they
/// synchronously provide a response.
/// A set of questions from the server during keyboard-interactive authentication
/// (RFC 4256), for example "Verification code:". CerberusSSH patch.
public struct NIOSSHKeyboardInteractiveRequest: Sendable, Equatable {
    public struct Prompt: Sendable, Equatable {
        /// The question to show the user.
        public var text: String
        /// Whether the answer may be echoed as it is typed. False for secrets.
        public var echo: Bool

        public init(text: String, echo: Bool) {
            self.text = text
            self.echo = echo
        }
    }

    /// A short title the server wants displayed, often empty.
    public var name: String
    /// Longer instructions for the user, often empty.
    public var instruction: String
    public var languageTag: String
    public var prompts: [Prompt]

    public init(name: String, instruction: String, languageTag: String, prompts: [Prompt]) {
        self.name = name
        self.instruction = instruction
        self.languageTag = languageTag
        self.prompts = prompts
    }
}

public protocol NIOSSHClientUserAuthenticationDelegate {
    /// Called when ``NIOSSH`` would like to attempt to offer a new authentication method.
    ///
    /// The callback is provided the authentication methods that the server is willing to accept in
    /// `availableMethods`. The delegate needs to provide an authentication offer by completing
    /// `nextChallengePromise`. If no further authentication offers are available (perhaps because the server
    /// has rejected them all) then this promise should be failed, which will terminate connection establishment.
    ///
    /// - parameters:
    ///     - availableMethods: The authentication methods the server is willing to accept.
    ///     - nextChallengePromise: An `EventLoopPromise` to be fulfilled with the next authentication offer.
    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    )

    /// Answers a keyboard-interactive question set (RFC 4256). Succeed the promise with
    /// exactly one answer per prompt, in order; fail it to abandon authentication.
    /// CerberusSSH patch. A default implementation (which fails) is provided.
    func respond(
        to request: NIOSSHKeyboardInteractiveRequest,
        responsePromise: EventLoopPromise<[String]>
    )
}

extension NIOSSHClientUserAuthenticationDelegate {
    /// Answers a keyboard-interactive question set. Succeed the promise with exactly one
    /// answer per prompt, in order; fail it to abandon authentication.
    ///
    /// The default implementation fails, so existing delegates are unaffected unless they
    /// offer ``NIOSSHUserAuthenticationOffer/Offer/keyboardInteractive(_:)``.
    public func respond(
        to request: NIOSSHKeyboardInteractiveRequest,
        responsePromise: EventLoopPromise<[String]>
    ) {
        responsePromise.fail(
            NIOSSHError.protocolViolation(
                protocolName: "userauth",
                violation: "keyboard-interactive requested but the delegate does not answer it"
            )
        )
    }
}
