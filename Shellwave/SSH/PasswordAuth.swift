import Foundation
import NIOCore
import NIOSSH
import UIKit

/// Passwort-Anmeldung: erst „password“, sonst „keyboard-interactive“ (RFC 4256).
/// Fragt der Server bei keyboard-interactive nach dem Passwort, wird das gespeicherte
/// genommen; weitere Rückfragen (z. B. ein 2FA-Code) beantwortet der Benutzer in einem Dialog.
final class PasswordAuthDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private let username: String
    private let password: String
    private let host: String
    private var triedPassword = false
    private var keyboardAttempts = 0
    /// Das gespeicherte Passwort wird pro Verbindung nur einmal automatisch eingesetzt;
    /// fragt der Server erneut, war es falsch – dann fragt die App nach.
    private var usedStoredPassword = false
    private let lock = NSLock()

    init(username: String, password: String, host: String) {
        self.username = username
        self.password = password
        self.host = host
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        lock.lock()
        defer { lock.unlock() }
        if !triedPassword, availableMethods.contains(.password) {
            triedPassword = true
            nextChallengePromise.succeed(
                NIOSSHUserAuthenticationOffer(username: username, serviceName: "", offer: .password(.init(password: password)))
            )
            return
        }
        if keyboardAttempts < 2, availableMethods.contains(.keyboardInteractive) {
            keyboardAttempts += 1
            let responder = NIOSSHKeyboardInteractiveResponder { [weak self] challenge, promise in
                guard let self else {
                    promise.fail(SSHConnectError.authenticationRejected)
                    return
                }
                self.answer(challenge, promise: promise)
            }
            nextChallengePromise.succeed(.keyboardInteractive(username: username, responder: responder))
            return
        }
        nextChallengePromise.fail(SSHConnectError.authenticationRejected)
    }

    private func answer(_ challenge: NIOSSHKeyboardInteractiveChallenge, promise: EventLoopPromise<[String]>) {
        Task { @MainActor in
            var responses: [String] = []
            for prompt in challenge.prompts {
                if !prompt.echo, Self.isPasswordPrompt(prompt.prompt), self.takeStoredPassword() {
                    responses.append(self.password)
                    continue
                }
                let answer = await KeyboardInteractivePrompter.ask(
                    title: challenge.name.isEmpty ? self.host : challenge.name,
                    message: [challenge.instruction, prompt.prompt]
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: "\n"),
                    secure: !prompt.echo
                )
                guard let answer else {
                    promise.fail(SSHConnectError.authenticationRejected)
                    return
                }
                responses.append(answer)
            }
            promise.succeed(responses)
        }
    }

    private func takeStoredPassword() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !usedStoredPassword, !password.isEmpty else { return false }
        usedStoredPassword = true
        return true
    }

    private static func isPasswordPrompt(_ text: String) -> Bool {
        let t = text.lowercased()
        return ["password", "passwort", "kennwort", "passphrase", "mot de passe", "contraseña"].contains { t.contains($0) }
    }
}

/// Fragt eine Rückfrage des Servers (z. B. Einmalcode) über einen Dialog ab.
@MainActor
enum KeyboardInteractivePrompter {
    static func ask(title: String, message: String, secure: Bool) async -> String? {
        await withCheckedContinuation { continuation in
            guard let top = topController() else {
                continuation.resume(returning: nil)
                return
            }
            let alert = UIAlertController(title: title, message: message.isEmpty ? nil : message, preferredStyle: .alert)
            alert.addTextField { field in
                field.isSecureTextEntry = secure
                field.autocapitalizationType = .none
                field.autocorrectionType = .no
                field.textContentType = secure ? .password : .oneTimeCode
            }
            alert.addAction(UIAlertAction(title: "Abbrechen", style: .cancel) { _ in
                continuation.resume(returning: nil)
            })
            alert.addAction(UIAlertAction(title: "Senden", style: .default) { [weak alert] _ in
                continuation.resume(returning: alert?.textFields?.first?.text ?? "")
            })
            top.present(alert, animated: true)
        }
    }

    private static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}
