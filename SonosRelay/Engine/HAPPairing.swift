import CryptoKit
import Foundation

/// Encodage TLV8 de HomeKit (valeurs > 255 octets découpées en fragments consécutifs du même type).
nonisolated enum TLV8 {
    enum Tag: UInt8 {
        case method = 0, identifier = 1, salt = 2, publicKey = 3, proof = 4, encryptedData = 5
        case state = 6, error = 7, signature = 10, flags = 19
    }

    static func decode(_ data: Data) -> [UInt8: Data] {
        var out: [UInt8: Data] = [:]
        let b = [UInt8](data)
        var i = 0, last: UInt8?
        while i + 2 <= b.count {
            let t = b[i], len = Int(b[i + 1])
            let end = min(i + 2 + len, b.count)
            let value = Data(b[(i + 2)..<end])
            // Fragment suivant d'une valeur longue : même type que l'élément précédent.
            if t == last, out[t] != nil { out[t]!.append(value) } else { out[t] = value }
            last = t
            i = end
        }
        return out
    }

    static func encode(_ items: [(Tag, Data)]) -> Data {
        var out = Data()
        for (tag, value) in items {
            var rest = value[...]
            repeat {
                let chunk = rest.prefix(255)
                out.append(tag.rawValue); out.append(UInt8(chunk.count)); out.append(contentsOf: chunk)
                rest = rest.dropFirst(chunk.count)
            } while !rest.isEmpty
        }
        return out
    }
}

/// Identité longue durée du récepteur (Ed25519), conservée dans les préférences.
nonisolated struct HAPIdentity {
    let id: String
    let signingKey: Curve25519.Signing.PrivateKey
    var publicKey: Data { signingKey.publicKey.rawRepresentation }

    static func load(id: String, keyName: String) -> HAPIdentity {
        let d = UserDefaults.standard
        if let raw = d.data(forKey: keyName), let k = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) {
            return HAPIdentity(id: id, signingKey: k)
        }
        let k = Curve25519.Signing.PrivateKey()
        d.set(k.rawRepresentation, forKey: keyName)
        return HAPIdentity(id: id, signingKey: k)
    }
}

nonisolated enum HAPCrypto {
    static func hkdf(_ secret: Data, salt: String, info: String, count: Int = 32) -> SymmetricKey {
        HKDF<SHA512>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: Data(salt.utf8), info: Data(info.utf8), outputByteCount: count)
    }

    /// Nonce ChaCha20 de 12 octets : 4 zéros + 8 octets (texte « PS-Msg05 » ou compteur petit-boutiste).
    static func nonce(_ tail: Data) -> ChaChaPoly.Nonce {
        try! ChaChaPoly.Nonce(data: Data(count: 12 - tail.count) + tail)
    }

    static func seal(_ plain: Data, key: SymmetricKey, nonce tail: String) -> Data? {
        guard let box = try? ChaChaPoly.seal(plain, using: key, nonce: nonce(Data(tail.utf8))) else { return nil }
        return box.ciphertext + box.tag
    }

    static func open(_ sealed: Data, key: SymmetricKey, nonce tail: String) -> Data? {
        guard sealed.count >= 16 else { return nil }
        let box = try? ChaChaPoly.SealedBox(nonce: nonce(Data(tail.utf8)), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
        return box.flatMap { try? ChaChaPoly.open($0, using: key) }
    }

    static func raw(_ secret: SharedSecret) -> Data { secret.withUnsafeBytes { Data($0) } }
}

/// Appairage côté accessoire : pair-setup (SRP, code 3939, transitoire ou non) et pair-verify.
/// Produit le secret partagé d'où sont dérivées les clés du canal de contrôle.
nonisolated final class HAPPairing {
    private let identity: HAPIdentity
    private var srp: SRPServer?
    private var verifyKey: Curve25519.KeyAgreement.PrivateKey?
    private var verifyClientPublic: Data?
    private var verifyShared: Data?

    /// Secret disponible une fois l'appairage terminé (K de SRP en transitoire, ECDH après pair-verify).
    private(set) var sharedSecret: Data?
    /// Appairage transitoire : le canal est chiffré dès la fin de pair-setup (pas de pair-verify).
    private(set) var transient = false
    var log: ((String) -> Void)?
    /// Code saisi sur l'iPhone pour un appairage non transitoire (affiché par l'app après /pair-pin-start).
    var pin: () -> String = { "3939" }
    /// Appairage pair-setup terminé (transitoire ou par code).
    var onPaired: (() -> Void)?

    init(identity: HAPIdentity) { self.identity = identity }

    private func error(_ state: UInt8) -> Data {
        TLV8.encode([(.state, Data([state])), (.error, Data([2]))]) // 2 = authentification
    }

    // MARK: Pair-setup

    func pairSetup(_ body: Data) -> Data {
        let tlv = TLV8.decode(body)
        let state = tlv[TLV8.Tag.state.rawValue]?.first ?? 0
        switch state {
        case 1:
            let flags = tlv[TLV8.Tag.flags.rawValue].map { $0.reversed().reduce(0) { $0 << 8 | UInt32($1) } } ?? 0 // petit-boutiste
            transient = flags & 0x10 != 0
            log?("Appairage : M1\(transient ? " (transitoire)" : "")")
            let s = SRPServer(username: "Pair-Setup", password: transient ? "3939" : pin())
            srp = s
            return TLV8.encode([(.state, Data([2])), (.salt, s.salt), (.publicKey, s.B)])
        case 3:
            guard let srp, let a = tlv[TLV8.Tag.publicKey.rawValue], let m1 = tlv[TLV8.Tag.proof.rawValue],
                  let m2 = srp.verify(A: a, M1: m1), let k = srp.sessionKey else {
                log?(transient ? "Appairage : preuve SRP refusée" : "Appairage : code incorrect")
                return error(4)
            }
            if transient { sharedSecret = k; onPaired?() }
            log?("Appairage : SRP validé")
            return TLV8.encode([(.state, Data([4])), (.proof, m2)])
        case 5:
            return pairSetupM5(tlv)
        default:
            log?("Appairage : état inattendu \(state)")
            return error(state &+ 1)
        }
    }

    /// Échange des clés longue durée (appairage non transitoire). On accepte toute identité cliente.
    private func pairSetupM5(_ tlv: [UInt8: Data]) -> Data {
        guard let k = srp?.sessionKey, let enc = tlv[TLV8.Tag.encryptedData.rawValue] else { return error(6) }
        let key = HAPCrypto.hkdf(k, salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info")
        guard HAPCrypto.open(enc, key: key, nonce: "PS-Msg05") != nil else { return error(6) }
        let x = HAPCrypto.hkdf(k, salt: "Pair-Setup-Accessory-Sign-Salt", info: "Pair-Setup-Accessory-Sign-Info")
        let idData = Data(identity.id.utf8)
        let info = x.withUnsafeBytes { Data($0) } + idData + identity.publicKey
        guard let sig = try? identity.signingKey.signature(for: info) else { return error(6) }
        let sub = TLV8.encode([(.identifier, idData), (.publicKey, identity.publicKey), (.signature, sig)])
        guard let sealed = HAPCrypto.seal(sub, key: key, nonce: "PS-Msg06") else { return error(6) }
        log?("Appairage : clés échangées")
        onPaired?()
        return TLV8.encode([(.state, Data([6])), (.encryptedData, sealed)])
    }

    // MARK: Pair-verify

    func pairVerify(_ body: Data) -> Data {
        let tlv = TLV8.decode(body)
        let state = tlv[TLV8.Tag.state.rawValue]?.first ?? 0
        switch state {
        case 1:
            guard let clientRaw = tlv[TLV8.Tag.publicKey.rawValue],
                  let client = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: clientRaw) else { return error(2) }
            let mine = Curve25519.KeyAgreement.PrivateKey()
            guard let shared = try? mine.sharedSecretFromKeyAgreement(with: client) else { return error(2) }
            let secret = HAPCrypto.raw(shared)
            verifyKey = mine; verifyClientPublic = clientRaw; verifyShared = secret
            let myPub = mine.publicKey.rawRepresentation
            let idData = Data(identity.id.utf8)
            guard let sig = try? identity.signingKey.signature(for: myPub + idData + clientRaw) else { return error(2) }
            let sub = TLV8.encode([(.identifier, idData), (.signature, sig)])
            let key = HAPCrypto.hkdf(secret, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")
            guard let sealed = HAPCrypto.seal(sub, key: key, nonce: "PV-Msg02") else { return error(2) }
            log?("Vérification : M1")
            return TLV8.encode([(.state, Data([2])), (.publicKey, myPub), (.encryptedData, sealed)])
        case 3:
            // Le client prouve son identité ; sans registre d'appareils appairés, on vérifie seulement le déchiffrement.
            guard let secret = verifyShared, let enc = tlv[TLV8.Tag.encryptedData.rawValue] else { return error(4) }
            let key = HAPCrypto.hkdf(secret, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")
            guard HAPCrypto.open(enc, key: key, nonce: "PV-Msg03") != nil else {
                log?("Vérification : message M3 illisible")
                return error(4)
            }
            sharedSecret = secret
            log?("Vérification : terminée")
            return TLV8.encode([(.state, Data([4]))])
        default:
            return error(state &+ 1)
        }
    }
}

/// Chiffrement du canal (trames HAP : longueur 2 octets petit-boutiste, ≤ 1024 octets, + étiquette Poly1305).
nonisolated final class HAPChannel {
    private let readKey: SymmetricKey
    private let writeKey: SymmetricKey
    private var readCounter: UInt64 = 0
    private var writeCounter: UInt64 = 0
    private var pending = Data()

    /// `incomingInfo` : clé de déchiffrement des données reçues (écrites par l'émetteur).
    init(secret: Data, salt: String, incomingInfo: String, outgoingInfo: String) {
        readKey = HAPCrypto.hkdf(secret, salt: salt, info: incomingInfo)
        writeKey = HAPCrypto.hkdf(secret, salt: salt, info: outgoingInfo)
    }

    private static func counterNonce(_ c: UInt64) -> ChaChaPoly.Nonce {
        withUnsafeBytes(of: c.littleEndian) { HAPCrypto.nonce(Data($0)) }
    }

    /// Ajoute des octets chiffrés ; renvoie le texte clair disponible (nil si une trame est corrompue).
    func decrypt(_ data: Data) -> Data? {
        pending.append(data)
        var out = Data()
        while pending.count >= 2 {
            let s = pending.startIndex
            let len = Int(pending[s]) | Int(pending[s + 1]) << 8
            guard pending.count >= 2 + len + 16 else { break }
            let aad = pending[s..<s + 2]
            let cipher = pending[(s + 2)..<(s + 2 + len)]
            let tag = pending[(s + 2 + len)..<(s + 2 + len + 16)]
            guard let box = try? ChaChaPoly.SealedBox(nonce: Self.counterNonce(readCounter), ciphertext: cipher, tag: tag),
                  let plain = try? ChaChaPoly.open(box, using: readKey, authenticating: aad) else { return nil }
            readCounter += 1
            out.append(plain)
            pending.removeSubrange(s..<(s + 2 + len + 16))
        }
        return out
    }

    func encrypt(_ data: Data) -> Data {
        var out = Data()
        var rest = data[...]
        while !rest.isEmpty {
            let chunk = rest.prefix(1024)
            rest = rest.dropFirst(chunk.count)
            let aad = Data([UInt8(chunk.count & 255), UInt8(chunk.count >> 8)])
            guard let box = try? ChaChaPoly.seal(chunk, using: writeKey, nonce: Self.counterNonce(writeCounter), authenticating: aad) else { break }
            writeCounter += 1
            out.append(aad); out.append(box.ciphertext); out.append(box.tag)
        }
        return out
    }
}
