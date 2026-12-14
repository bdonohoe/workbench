import CryptoKit
import Foundation

// How a device and a Mac prove who they are to each other and agree on
// keys for one connection, on any path (home network, Tailscale, relay,
// loopback). It's the SIGMA pattern: one-time X25519 keys for the
// connection, each side signing everything said so far with its long-lived
// P-256 key.
//
//   device -> Mac   hello: one-time public key, 16 random bytes, and which
//                   device this is (nil while pairing)
//   Mac -> device   challenge: the Mac's public key, its one-time public
//                   key, 16 random bytes, and its signature over the
//                   transcript
//   device -> Mac   proof, sealed with the new keys: the device's
//                   signature over the transcript, and while pairing, its
//                   public key, its name and the one-time pairing code
//
// The device checks the Mac's key against the fingerprint in the pairing
// code it scanned, so nobody else can answer as the Mac. The Mac checks the
// device's key against its list of paired devices, or the pairing code
// while pairing. Recorded traffic stays sealed even if either long-lived
// key leaks later, because the connection's keys come from the one-time
// keys alone.

/// Device to Mac, inside `ClientMessage.device`. Answered before anything
/// else is.
public enum DeviceClientMessage: Codable, Sendable {
    case hello(DeviceHello)
    /// Sealed with the connection's keys, so the pairing code inside
    /// never travels in the clear.
    case proof(Data)
}

/// Mac to device, inside `ServerMessage.device`.
public enum DeviceServerMessage: Codable, Sendable {
    case challenge(DeviceChallenge)
    /// Why the Mac turned the device away. The connection closes after.
    case rejected(String)
}

public struct DeviceHello: Codable, Sendable {
    public var version: Int
    /// The device's key fingerprint, or nil while pairing.
    public var device: String?
    public var ephemeral: Data
    public var nonce: Data
}

public struct DeviceChallenge: Codable, Sendable {
    public var macKey: Data
    public var ephemeral: Data
    public var nonce: Data
    public var signature: Data
}

/// What a device sends to pair: its key, its name, and the code from the
/// Mac's screen (or the old pairing token, from a phone moving over).
public struct DeviceEnrollment: Codable, Sendable {
    public var publicKey: Data
    public var name: String
    public var code: String

    public init(publicKey: Data, name: String, code: String) {
        self.publicKey = publicKey
        self.name = name
        self.code = code
    }
}

struct DeviceProofBody: Codable, Sendable {
    var signature: Data
    var enrollment: DeviceEnrollment?
}

/// What the Mac sends a device once it's in, sealed, right after the
/// welcome: what it needs to reach the Mac through the relay, which a
/// pairing code doesn't carry. Sent on every connection, so a new relay
/// room reaches devices without a new pairing.
public struct DeviceAccess: Codable, Sendable, Hashable {
    public var device: String
    public var macName: String
    public var relay: RelayEndpoint?
    /// The room's secret, for the relay's own seal.
    public var relaySecret: String?

    public init(device: String, macName: String, relay: RelayEndpoint?, relaySecret: String?) {
        self.device = device
        self.macName = macName
        self.relay = relay
        self.relaySecret = relaySecret
    }
}

public enum DeviceHandshakeError: Error, Equatable, Sendable {
    /// The Mac's key isn't the one in the pairing.
    case wrongMac
    /// A signature didn't check out.
    case badSignature
    /// The device isn't paired with this Mac (any more).
    case unknownDevice
    /// The pairing code was wrong, used or expired.
    case badCode
    case malformed
}

public enum DeviceKeys {
    /// A key's fingerprint: the first 16 bytes of the SHA-256 of its
    /// public key, base64url. Short enough for a QR code.
    public static func fingerprint(_ publicKey: Data) -> String {
        Data(SHA256.hash(data: publicKey).prefix(16)).base64URLEncoded
    }
}

extension Data {
    public var base64URLEncoded: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public init?(base64URLEncoded text: String) {
        var base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base.count % 4 != 0 { base += "=" }
        self.init(base64Encoded: base)
    }
}

public enum DeviceHandshake {
    public static let version = 1
    static let label = Data("workbench-device-v1".utf8)

    static func random(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    /// Everything said so far, which both signatures cover.
    static func transcript(hello: DeviceHello, macKey: Data, macEphemeral: Data, macNonce: Data) -> Data {
        var data = label
        data.append(Data((hello.device ?? "").utf8))
        data.append(0)
        data.append(hello.ephemeral)
        data.append(hello.nonce)
        data.append(macKey)
        data.append(macEphemeral)
        data.append(macNonce)
        return Data(SHA256.hash(data: data))
    }

    static func channel(mine: Curve25519.KeyAgreement.PrivateKey, theirs: Data, transcript: Data, isDevice: Bool) throws -> SealedChannel {
        guard let theirKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs),
              let shared = try? mine.sharedSecretFromKeyAgreement(with: theirKey) else {
            throw DeviceHandshakeError.malformed
        }
        let keys = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript, sharedInfo: label, outputByteCount: 64)
            .withUnsafeBytes { Data($0) }
        let toMac = SymmetricKey(data: keys.prefix(32)), toDevice = SymmetricKey(data: keys.suffix(32))
        return SealedChannel(sendKey: isDevice ? toMac : toDevice, receiveKey: isDevice ? toDevice : toMac)
    }

    /// The device's side.
    public struct Device: Sendable {
        private let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        public let hello: DeviceHello

        /// `device` is this device's fingerprint, or nil while pairing.
        public init(device: String?) {
            hello = DeviceHello(version: DeviceHandshake.version, device: device,
                                ephemeral: ephemeral.publicKey.rawRepresentation, nonce: DeviceHandshake.random(16))
        }

        /// Checks the Mac's answer and returns the connection's channel and
        /// the sealed proof to send. `macFingerprint` is the one the pairing
        /// code carried. `sign` signs with the device's own key.
        public func finish(challenge: DeviceChallenge, macFingerprint: String,
                           enrollment: DeviceEnrollment?, sign: (Data) throws -> Data) throws -> (channel: SealedChannel, proof: Data) {
            guard DeviceKeys.fingerprint(challenge.macKey) == macFingerprint else { throw DeviceHandshakeError.wrongMac }
            guard let macKey = try? P256.Signing.PublicKey(x963Representation: challenge.macKey),
                  let signature = try? P256.Signing.ECDSASignature(rawRepresentation: challenge.signature) else {
                throw DeviceHandshakeError.malformed
            }
            let transcript = DeviceHandshake.transcript(hello: hello, macKey: challenge.macKey,
                                                        macEphemeral: challenge.ephemeral, macNonce: challenge.nonce)
            guard macKey.isValidSignature(signature, for: transcript + Data("mac".utf8)) else { throw DeviceHandshakeError.badSignature }
            var channel = try DeviceHandshake.channel(mine: ephemeral, theirs: challenge.ephemeral, transcript: transcript, isDevice: true)
            let body = DeviceProofBody(signature: try sign(transcript + Data("device".utf8)), enrollment: enrollment)
            let proof = try channel.seal(try JSONEncoder().encode(body))
            return (channel, proof)
        }
    }

    /// The Mac's side.
    public struct Mac: Sendable {
        private let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        private let transcript: Data
        private let hello: DeviceHello
        public let challenge: DeviceChallenge

        public init(hello: DeviceHello, macKey: P256.Signing.PrivateKey) throws {
            guard hello.version == DeviceHandshake.version, hello.ephemeral.count == 32, hello.nonce.count == 16 else {
                throw DeviceHandshakeError.malformed
            }
            self.hello = hello
            let publicKey = macKey.publicKey.x963Representation
            let nonce = DeviceHandshake.random(16)
            let mine = ephemeral.publicKey.rawRepresentation
            transcript = DeviceHandshake.transcript(hello: hello, macKey: publicKey, macEphemeral: mine, macNonce: nonce)
            let signature = try macKey.signature(for: transcript + Data("mac".utf8)).rawRepresentation
            challenge = DeviceChallenge(macKey: publicKey, ephemeral: mine, nonce: nonce, signature: signature)
        }

        /// The device that said hello, as it says. Not yet proven.
        public var claimedDevice: String? { hello.device }

        public enum Outcome: Sendable {
            /// A device that was already paired.
            case known(device: String)
            /// A device pairing now, with the key and name to remember.
            case enrolling(device: String, publicKey: Data, name: String, code: String)
        }

        /// Opens and checks the device's proof. `knownKey` looks a device's
        /// public key up by fingerprint. A pairing device's code isn't
        /// checked here: the caller does, with `Outcome.enrolling`.
        public func finish(proof: Data, knownKey: (String) -> Data?) throws -> (channel: SealedChannel, outcome: Outcome) {
            var channel = try DeviceHandshake.channel(mine: ephemeral, theirs: hello.ephemeral, transcript: transcript, isDevice: false)
            guard let plain = try? channel.open(proof),
                  let body = try? JSONDecoder().decode(DeviceProofBody.self, from: plain),
                  let signature = try? P256.Signing.ECDSASignature(rawRepresentation: body.signature) else {
                throw DeviceHandshakeError.malformed
            }
            let signed = transcript + Data("device".utf8)
            if let device = hello.device {
                guard let key = knownKey(device), let publicKey = try? P256.Signing.PublicKey(x963Representation: key) else {
                    throw DeviceHandshakeError.unknownDevice
                }
                guard publicKey.isValidSignature(signature, for: signed) else { throw DeviceHandshakeError.badSignature }
                return (channel, .known(device: device))
            }
            guard let enrollment = body.enrollment,
                  let publicKey = try? P256.Signing.PublicKey(x963Representation: enrollment.publicKey) else {
                throw DeviceHandshakeError.malformed
            }
            guard publicKey.isValidSignature(signature, for: signed) else { throw DeviceHandshakeError.badSignature }
            let name = String(enrollment.name.prefix(80))
            return (channel, .enrolling(device: DeviceKeys.fingerprint(enrollment.publicKey), publicKey: enrollment.publicKey,
                                        name: name.isEmpty ? "iPhone" : name, code: enrollment.code))
        }
    }
}

/// One end of a sealed connection: ChaCha20-Poly1305 with a counter for
/// the nonce, a key for each direction. A frame that's replayed, dropped
/// or reordered fails to open, and the connection is then no use.
public struct SealedChannel: Sendable {
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    init(sendKey: SymmetricKey, receiveKey: SymmetricKey) {
        self.sendKey = sendKey
        self.receiveKey = receiveKey
    }

    public mutating func seal(_ plain: Data) throws -> Data {
        let box = try ChaChaPoly.seal(plain, using: sendKey, nonce: Self.nonce(sent))
        sent += 1
        var frame = Data(capacity: box.ciphertext.count + box.tag.count)
        frame.append(box.ciphertext)
        frame.append(box.tag)
        return frame
    }

    public mutating func open(_ frame: Data) throws -> Data {
        guard frame.count >= 16,
              let box = try? ChaChaPoly.SealedBox(nonce: Self.nonce(received), ciphertext: frame.dropLast(16), tag: frame.suffix(16)),
              let plain = try? ChaChaPoly.open(box, using: receiveKey) else {
            throw DeviceHandshakeError.badSignature
        }
        received += 1
        return plain
    }

    private static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        withUnsafeBytes(of: counter.bigEndian) { bytes.append(contentsOf: $0) }
        return try! ChaChaPoly.Nonce(data: bytes)
    }
}

/// Compares two secrets in time that doesn't depend on where they differ.
public func constantTimeEquals(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8), y = Array(b.utf8)
    var difference = UInt8(x.count == y.count ? 0 : 1)
    for index in 0..<max(x.count, y.count) {
        difference |= (index < x.count ? x[index] : 0) ^ (index < y.count ? y[index] : 0)
    }
    return difference == 0
}
