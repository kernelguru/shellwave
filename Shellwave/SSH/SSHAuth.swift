import Citadel
import CryptoKit
import Foundation
import NIOCore
import NIOSSH

/// Bietet dem Server genau einmal den Geräte-Key zusammen mit dem UCM-Zertifikat an.
final class CertificateAuthDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private let username: String
    private let privateKey: Curve25519.Signing.PrivateKey
    private let certifiedKey: NIOSSHCertifiedPublicKey
    private var offered = false

    init(username: String, privateKey: Curve25519.Signing.PrivateKey, certifiedKey: NIOSSHCertifiedPublicKey) {
        self.username = username
        self.privateKey = privateKey
        self.certifiedKey = certifiedKey
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        guard !offered, availableMethods.contains(.publicKey) else {
            nextChallengePromise.fail(SSHConnectError.authenticationRejected)
            return
        }
        offered = true
        let offer = NIOSSHUserAuthenticationOffer.Offer.PrivateKey(
            privateKey: NIOSSHPrivateKey(ed25519Key: privateKey),
            certifiedKey: certifiedKey
        )
        nextChallengePromise.succeed(
            NIOSSHUserAuthenticationOffer(username: username, serviceName: "", offer: .privateKey(offer))
        )
    }
}

/// Trust on first use: Unbekannte Hosts werden gelernt, ein geänderter Host-Key bricht ab.
final class TOFUHostKeyValidator: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let known: String?
    private let onLearn: @Sendable (String) -> Void

    init(known: String?, onLearn: @escaping @Sendable (String) -> Void) {
        self.known = known
        self.onLearn = onLearn
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let presented = String(openSSHPublicKey: hostKey)
        if let known {
            if Self.normalize(known) == Self.normalize(presented) {
                validationCompletePromise.succeed(())
            } else {
                validationCompletePromise.fail(
                    SSHConnectError.hostKeyChanged(fingerprint: Self.fingerprint(of: presented))
                )
            }
        } else {
            onLearn(Self.normalize(presented))
            validationCompletePromise.succeed(())
        }
    }

    /// Nur Typ und Base64-Teil vergleichen, ohne Kommentar.
    static func normalize(_ line: String) -> String {
        line.split(separator: " ").prefix(2).joined(separator: " ")
    }

    static func fingerprint(of line: String) -> String {
        let parts = line.split(separator: " ")
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { return "?" }
        let b64 = Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:\(b64)"
    }
}

enum SSHConnectError: LocalizedError {
    /// Zertifikats-Login abgelehnt
    case authenticationRejected
    case passwordRejected
    case keyRejected
    case hostKeyChanged(fingerprint: String)
    case missingPassword

    /// Passende Ablehnung je nach Anmeldeart.
    static func rejected(for auth: AuthMethod) -> SSHConnectError {
        switch auth {
        case .password: return .passwordRejected
        case .key: return .keyRejected
        case .certificate: return .authenticationRejected
        }
    }

    /// Ist der Fehler eine Ablehnung der Anmeldung (nicht Netzwerk, Host-Key …)?
    static func isRejection(_ error: Error) -> Bool {
        if let e = error as? SSHConnectError {
            switch e {
            case .authenticationRejected, .passwordRejected, .keyRejected: return true
            default: return false
            }
        }
        if error is AuthenticationFailed { return true }
        let text = "\(error)"
        return text.contains("allAuthenticationOptionsFailed")
            || text.contains("unsupportedPasswordAuthentication")
            || text.contains("unsupportedPrivateKeyAuthentication")
    }

    var errorDescription: String? {
        switch self {
        case .authenticationRejected:
            return "Der Server hat das Zertifikat abgelehnt. Stimmen Benutzer und Principals, und vertraut der Server der UCM-CA?"
        case .passwordRejected:
            return "Benutzer oder Passwort wurde abgelehnt. Prüfe beides – manche Geräte (z. B. UniFi) haben ein eigenes SSH-Passwort, getrennt vom Konto."
        case .keyRejected:
            return "Der Server hat den Geräteschlüssel abgelehnt. Ist der öffentliche Schlüssel (Einstellungen → Geräteschlüssel) beim Benutzer in ~/.ssh/authorized_keys eingetragen?"
        case .hostKeyChanged(let fp):
            return "Achtung: Der Host-Key hat sich geändert!\nNeu: \(fp)\nWenn das gewollt ist, den gespeicherten Key in den Host-Einstellungen zurücksetzen."
        case .missingPassword:
            return "Für diesen Host ist kein Passwort gespeichert."
        }
    }
}
