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

import NIOConcurrencyHelpers
import NIOCore

protocol AcceptsUserAuthMessages {
    var userAuthStateMachine: UserAuthenticationStateMachine { get set }

    var connectionAttributes: SSHConnectionStateMachine.Attributes { get }
    
    var role: SSHConnectionRole { get }
}

/// This event indicates that server wants us to display the following message to the end user.
public struct NIOUserAuthBannerEvent: Hashable {
    /// The message to be displayed to end user
    public var message: String

    /// The tag  identifying the language used for `message`, following RFC 3066
    public var languageTag: String

    public init(message: String, languageTag: String) {
        self.message = message
        self.languageTag = languageTag
    }
}

/// This event indicates that server accepted our response to authentication challenge. The SSH session can be considered active after this point.
public struct UserAuthSuccessEvent: Hashable {
    public init() {}
}

extension AcceptsUserAuthMessages {
    mutating func receiveServiceRequest(_ message: SSHMessage.ServiceRequestMessage) throws -> SSHConnectionStateMachine.StateMachineInboundProcessResult {
        let result = try self.userAuthStateMachine.receiveServiceRequest(message)

        if let message = result {
            return .emitMessage(SSHMultiMessage(.serviceAccept(message)))
        } else {
            return .noMessage
        }
    }

    mutating func receiveServiceAccept(_ message: SSHMessage.ServiceAcceptMessage) throws -> SSHConnectionStateMachine.StateMachineInboundProcessResult {
        let result = try self.userAuthStateMachine.receiveServiceAccept(message)

        if let future = result {
            return .possibleFutureMessage(future.map(Self.transform(_:)))
        } else {
            return .noMessage
        }
    }

    mutating func receiveUserAuthRequest(_ message: SSHMessage.UserAuthRequestMessage) throws -> SSHConnectionStateMachine.StateMachineInboundProcessResult {
        let result = try self.userAuthStateMachine.receiveUserAuthRequest(message)
        
        if let future = result {
            var banner: SSHServerConfiguration.UserAuthBanner?
            if case .server(let config) = role {
                banner = config.banner
            }

            let connectionAttributes = self.connectionAttributes
            return .possibleFutureMessage(future.map { Self.transform($0, connectionAttributes: connectionAttributes, username: message.username, banner: banner) })
        } else {
            return .noMessage
        }
    }

    /// We've received a user auth success message.
    ///
    /// If this method completes without throwing, user auth has completed.
    mutating func receiveUserAuthSuccess() throws -> SSHConnectionStateMachine.StateMachineInboundProcessResult {
        try self.userAuthStateMachine.receiveUserAuthSuccess()
        return .event(UserAuthSuccessEvent())
    }

    mutating func receiveUserAuthFailure(_ message: SSHMessage.UserAuthFailureMessage) throws -> SSHConnectionStateMachine.StateMachineInboundProcessResult {
        let result = try self.userAuthStateMachine.receiveUserAuthFailure(message)

        if let future = result {
            return .possibleFutureMessage(future.map(Self.transform(_:)))
        } else {
            return .noMessage
        }
    }

    /// Shellwave: keyboard-interactive challenge from the server.
    mutating func receiveUserAuthInfoRequest(_ message: SSHMessage.UserAuthInfoRequestMessage) throws -> SSHConnectionStateMachine.StateMachineInboundProcessResult {
        let future = try self.userAuthStateMachine.receiveUserAuthInfoRequest(message)
        return .possibleFutureMessage(future.map { Optional(SSHMultiMessage(.userAuthInfoResponse($0))) })
    }

    mutating func receiveUserAuthBanner(_ message: SSHMessage.UserAuthBannerMessage) throws -> SSHConnectionStateMachine.StateMachineInboundProcessResult {
        try self.userAuthStateMachine.receiveUserAuthBanner(message)
        return .event(NIOUserAuthBannerEvent(message: message.message, languageTag: message.languageTag))
    }

    private static func transform(_ result: NIOSSHUserAuthenticationResponseMessage, connectionAttributes: SSHConnectionStateMachine.Attributes?, username: String, banner: SSHServerConfiguration.UserAuthBanner? = nil) -> SSHMultiMessage {
        switch result {
        case .success:
            connectionAttributes?.username = username
            
            if let banner = banner {
                // Send banner bundled with auth success to avoid leaking any information to unauthenticated clients.
                // Note that this is by no means the only option according to RFC 4252
                return SSHMultiMessage(.userAuthBanner(.init(message: banner.message, languageTag: banner.languageTag)), .userAuthSuccess)
            }

            return SSHMultiMessage(.userAuthSuccess)
        case .failure(let message):
            return SSHMultiMessage(.userAuthFailure(message))
        case .publicKeyOK(let message):
            return SSHMultiMessage(.userAuthPKOK(message))
        }
    }

    private static func transform(_ result: SSHMessage.UserAuthRequestMessage?) -> SSHMultiMessage? {
        result.map { SSHMultiMessage(.userAuthRequest($0)) }
    }
}

/// Shellwave: lets an app see the pre-authentication banner (SSH_MSG_USERAUTH_BANNER) of a
/// specific connection without adding a channel handler (Citadel builds the pipeline itself).
public enum NIOSSHBannerObserver {
    private static let lock = NIOLock()
    nonisolated(unsafe) private static var handlers: [ObjectIdentifier: @Sendable (String) -> Void] = [:]

    /// Calls `handler` for every banner the server sends on `channel`.
    public static func observe(_ channel: Channel, handler: @escaping @Sendable (String) -> Void) {
        lock.withLock { handlers[ObjectIdentifier(channel)] = handler }
    }

    public static func remove(_ channel: Channel) {
        _ = lock.withLock { handlers.removeValue(forKey: ObjectIdentifier(channel)) }
    }

    static func notify(_ channel: Channel, message: String) {
        let handler = lock.withLock { handlers[ObjectIdentifier(channel)] }
        handler?(message)
    }
}
