//===----------------------------------------------------------------------===//
//
// Shellwave: post-quantum hybrid key exchange "mlkem768x25519-sha256"
// (draft-ietf-sshm-mlkem-hybrid-kex, default in OpenSSH 10), client side.
// ML-KEM-768 comes from Apple CryptoKit (iOS 26 / macOS 26).
// Licensed under Apache License v2.0 like the rest of SwiftNIO SSH.
//
//===----------------------------------------------------------------------===//

#if canImport(CryptoKit)
import CryptoKit
import NIOCore

@available(iOS 26.0, macOS 26.0, watchOS 26.0, tvOS 26.0, *)
struct MLKEM768X25519KeyExchange: NIOSSHKeyExchangeAlgorithmProtocol {
    static var keyExchangeInitMessageId: UInt8 { 30 }
    static var keyExchangeReplyMessageId: UInt8 { 31 }
    static var keyExchangeAlgorithmNames: [Substring] { ["mlkem768x25519-sha256"] }

    private static let mlkemPublicKeySize = 1184
    private static let mlkemCiphertextSize = 1088
    private static let x25519KeySize = 32

    private let ourRole: SSHConnectionRole
    private let previousSessionIdentifier: ByteBuffer?
    private let mlkemKey: MLKEM768.PrivateKey?
    private let x25519Key = Curve25519.KeyAgreement.PrivateKey()

    init(ourRole: SSHConnectionRole, previousSessionIdentifier: ByteBuffer?) {
        self.ourRole = ourRole
        self.previousSessionIdentifier = previousSessionIdentifier
        self.mlkemKey = try? MLKEM768.PrivateKey()
    }

    /// C_INIT = C_PK2 (ML-KEM-768 public key) || C_PK1 (X25519 public key)
    func initiateKeyExchangeClientSide(allocator: ByteBufferAllocator) -> ByteBuffer {
        precondition(self.ourRole.isClient, "Only clients may initiate the client side key exchange!")
        var buffer = allocator.buffer(capacity: Self.mlkemPublicKeySize + Self.x25519KeySize)
        if let mlkemKey {
            buffer.writeBytes(mlkemKey.publicKey.rawRepresentation)
        }
        buffer.writeBytes(self.x25519Key.publicKey.rawRepresentation)
        return buffer
    }

    func completeKeyExchangeServerSide(
        clientKeyExchangeMessage message: ByteBuffer,
        serverHostKey: NIOSSHPrivateKey,
        initialExchangeBytes: inout ByteBuffer,
        allocator: ByteBufferAllocator,
        expectedKeySizes: ExpectedKeySizes
    ) throws -> (KeyExchangeResult, NIOSSHKeyExchangeServerReply) {
        // Shellwave only acts as a client.
        throw NIOSSHError.keyExchangeNegotiationFailure
    }

    /// S_REPLY = S_CT2 (ML-KEM-768 ciphertext) || S_PK1 (X25519 public key)
    mutating func receiveServerKeyExchangePayload(
        serverKeyExchangeMessage: NIOSSHKeyExchangeServerReply,
        initialExchangeBytes: inout ByteBuffer,
        allocator: ByteBufferAllocator,
        expectedKeySizes: ExpectedKeySizes
    ) throws -> KeyExchangeResult {
        precondition(self.ourRole.isClient, "Only clients may receive a server key exchange packet!")
        guard let mlkemKey else { throw NIOSSHError.keyExchangeNegotiationFailure }

        var reply = serverKeyExchangeMessage.publicKey
        guard reply.readableBytes == Self.mlkemCiphertextSize + Self.x25519KeySize,
              let ciphertext = reply.readBytes(length: Self.mlkemCiphertextSize),
              let serverX25519 = reply.readBytes(length: Self.x25519KeySize)
        else {
            throw NIOSSHError.invalidSSHMessage(reason: "invalid mlkem768x25519 reply length")
        }

        // K_PQ (ML-KEM) and K_CL (X25519)
        let pqSecret = try mlkemKey.decapsulate(ciphertext)
        let serverKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverX25519)
        let classicalSecret = try self.x25519Key.sharedSecretFromKeyAgreement(with: serverKey)
        let classicalBytes = classicalSecret.withUnsafeBytes { Array($0) }
        guard classicalBytes.contains(where: { $0 != 0 }) else {
            throw NIOSSHError.weakSharedSecret(exchangeAlgorithm: "mlkem768x25519-sha256")
        }

        // K = SHA-256(K_PQ || K_CL), used as an SSH *string* (not an mpint)
        var secretHasher = SHA256()
        pqSecret.withUnsafeBytes { secretHasher.update(bufferPointer: $0) }
        secretHasher.update(data: classicalBytes)
        let sharedSecret = Array(secretHasher.finalize())

        // H = HASH(V_C || V_S || I_C || I_S || K_S || C_INIT || S_REPLY || K)
        initialExchangeBytes.writeCompositeSSHString {
            $0.writeSSHHostKey(serverKeyExchangeMessage.hostKey)
        }
        let clientInit = self.initiateKeyExchangeClientSide(allocator: allocator)
        initialExchangeBytes.writeSSHString(clientInit.readableBytesView)
        initialExchangeBytes.writeSSHString(serverKeyExchangeMessage.publicKey.readableBytesView)
        initialExchangeBytes.writeSSHString(sharedSecret)

        var hasher = SHA256()
        hasher.update(data: initialExchangeBytes.readableBytesView)
        let exchangeHash = hasher.finalize()

        guard serverKeyExchangeMessage.hostKey.isValidSignature(serverKeyExchangeMessage.signature, for: exchangeHash) else {
            throw NIOSSHError.invalidExchangeHashSignature
        }

        let sessionID: ByteBuffer
        if let previousSessionIdentifier = self.previousSessionIdentifier {
            sessionID = previousSessionIdentifier
        } else {
            var hashBytes = allocator.buffer(capacity: SHA256.Digest.byteCount)
            hashBytes.writeContiguousBytes(exchangeHash)
            sessionID = hashBytes
        }

        let keys = Self.deriveKeys(sharedSecret: sharedSecret, exchangeHash: exchangeHash, sessionID: sessionID, sizes: expectedKeySizes)
        return KeyExchangeResult(sessionID: sessionID, keys: keys)
    }

    /// RFC 4253 7.2 with K encoded as an SSH string: HASH(K || H || X || session_id), extended if needed.
    private static func deriveKeys(sharedSecret: [UInt8], exchangeHash: SHA256.Digest, sessionID: ByteBuffer, sizes: ExpectedKeySizes) -> NIOSSHSessionKeys {
        var encodedSecret: [UInt8] = []
        let length = UInt32(sharedSecret.count)
        encodedSecret.append(contentsOf: [UInt8(length >> 24 & 0xFF), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
        encodedSecret.append(contentsOf: sharedSecret)
        let hashBytes = Array(exchangeHash)
        let session = Array(sessionID.readableBytesView)

        func derive(_ letter: Character, _ size: Int) -> [UInt8] {
            var hasher = SHA256()
            hasher.update(data: encodedSecret)
            hasher.update(data: hashBytes)
            hasher.update(data: [letter.asciiValue!])
            hasher.update(data: session)
            var output = Array(hasher.finalize())
            while output.count < size {
                var more = SHA256()
                more.update(data: encodedSecret)
                more.update(data: hashBytes)
                more.update(data: output)
                output.append(contentsOf: more.finalize())
            }
            return Array(output.prefix(size))
        }

        // Client: inbound = server to client (B, D, F), outbound = client to server (A, C, E)
        return NIOSSHSessionKeys(
            initialInboundIV: derive("B", sizes.ivSize),
            initialOutboundIV: derive("A", sizes.ivSize),
            inboundEncryptionKey: SymmetricKey(data: derive("D", sizes.encryptionKeySize)),
            outboundEncryptionKey: SymmetricKey(data: derive("C", sizes.encryptionKeySize)),
            inboundMACKey: SymmetricKey(data: derive("F", sizes.macKeySize)),
            outboundMACKey: SymmetricKey(data: derive("E", sizes.macKeySize))
        )
    }
}
#endif
