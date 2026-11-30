//===----------------------------------------------------------------------===//
//
// Shellwave: keyboard-interactive user authentication (RFC 4256), client side.
// Licensed under Apache License v2.0 like the rest of SwiftNIO SSH.
//
//===----------------------------------------------------------------------===//

import NIOCore

/// One prompt of an SSH_MSG_USERAUTH_INFO_REQUEST.
public struct NIOSSHKeyboardInteractivePrompt: Hashable, Sendable {
    /// The text the server wants to show, e.g. "Password: " or "Verification code: ".
    public var prompt: String
    /// Whether the answer may be shown while typing (false for passwords).
    public var echo: Bool

    public init(prompt: String, echo: Bool) {
        self.prompt = prompt
        self.echo = echo
    }
}

/// A challenge from the server during keyboard-interactive authentication.
public struct NIOSSHKeyboardInteractiveChallenge: Hashable, Sendable {
    public var name: String
    public var instruction: String
    public var prompts: [NIOSSHKeyboardInteractivePrompt]

    public init(name: String, instruction: String, prompts: [NIOSSHKeyboardInteractivePrompt]) {
        self.name = name
        self.instruction = instruction
        self.prompts = prompts
    }
}

/// Answers keyboard-interactive challenges. The closure must complete the promise with exactly
/// one response per prompt (an empty challenge expects an empty array), or fail it to give up.
public final class NIOSSHKeyboardInteractiveResponder: Equatable, @unchecked Sendable {
    public typealias Respond = (NIOSSHKeyboardInteractiveChallenge, EventLoopPromise<[String]>) -> Void

    let respond: Respond

    public init(respond: @escaping Respond) {
        self.respond = respond
    }

    public static func == (lhs: NIOSSHKeyboardInteractiveResponder, rhs: NIOSSHKeyboardInteractiveResponder) -> Bool {
        lhs === rhs
    }
}

extension NIOSSHAvailableUserAuthenticationMethods {
    /// keyboard-interactive (RFC 4256)
    public static let keyboardInteractive: NIOSSHAvailableUserAuthenticationMethods = .init(rawValue: 1 << 3)
}

extension NIOSSHUserAuthenticationOffer {
    /// Offers a password; if the server rejects it but offers keyboard-interactive, NIOSSH
    /// retries with keyboard-interactive on its own (one delegate call is enough).
    public static func password(username: String, password: String, keyboardInteractiveFallback: NIOSSHKeyboardInteractiveResponder) -> NIOSSHUserAuthenticationOffer {
        var offer = NIOSSHUserAuthenticationOffer(username: username, serviceName: "", offer: .password(.init(password: password)))
        offer.keyboardInteractiveFallback = keyboardInteractiveFallback
        return offer
    }

    /// Offers keyboard-interactive authentication. The `offer` value is ignored for such offers.
    public static func keyboardInteractive(username: String, responder: NIOSSHKeyboardInteractiveResponder) -> NIOSSHUserAuthenticationOffer {
        var offer = NIOSSHUserAuthenticationOffer(username: username, serviceName: "", offer: .none)
        offer.keyboardInteractive = responder
        return offer
    }
}
