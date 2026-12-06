import CryptoKit
import Foundation

/// Entier non signé de taille fixe (mots de 64 bits, poids faible en premier), suffisant pour SRP-3072.
nonisolated struct BigUInt: Equatable {
    var limbs: [UInt64]

    init(limbs: [UInt64]) { self.limbs = limbs }

    /// Octets gros-boutistes → entier sur `count` mots.
    init(bytes: some Collection<UInt8>, count: Int) {
        limbs = [UInt64](repeating: 0, count: count)
        for (i, b) in bytes.reversed().enumerated() where i / 8 < count {
            limbs[i / 8] |= UInt64(b) << (UInt64(i % 8) * 8)
        }
    }

    /// Octets gros-boutistes sur `length` octets (complétés par des zéros à gauche).
    func bytes(length: Int) -> Data {
        var out = Data(count: length)
        for i in 0..<length {
            let limb = i / 8
            guard limb < limbs.count else { break }
            out[length - 1 - i] = UInt8(truncatingIfNeeded: limbs[limb] >> (UInt64(i % 8) * 8))
        }
        return out
    }

    /// Octets gros-boutistes sans zéros de tête (forme « minimale », comme BN_bn2bin).
    var minimalBytes: Data {
        let full = bytes(length: limbs.count * 8)
        let trimmed = full.drop { $0 == 0 }
        return trimmed.isEmpty ? Data([0]) : Data(trimmed)
    }

    var isZero: Bool { limbs.allSatisfy { $0 == 0 } }

    static func < (a: BigUInt, b: BigUInt) -> Bool {
        for i in stride(from: max(a.limbs.count, b.limbs.count) - 1, through: 0, by: -1) {
            let x = i < a.limbs.count ? a.limbs[i] : 0, y = i < b.limbs.count ? b.limbs[i] : 0
            if x != y { return x < y }
        }
        return false
    }

    /// a - b (suppose a ≥ b, même taille).
    static func subtract(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var r = a, borrow: UInt64 = 0
        for i in 0..<r.count {
            let (d1, o1) = a[i].subtractingReportingOverflow(b[i])
            let (d2, o2) = d1.subtractingReportingOverflow(borrow)
            r[i] = d2
            borrow = (o1 ? 1 : 0) + (o2 ? 1 : 0)
        }
        return r
    }
}

/// Arithmétique modulaire de Montgomery modulo un entier impair.
nonisolated struct Montgomery {
    let n: [UInt64]
    let count: Int
    private let nPrime: UInt64
    /// R² mod N, avec R = 2^(64·count).
    private let r2: [UInt64]

    init(modulus: BigUInt) {
        n = modulus.limbs
        count = n.count
        // -N⁻¹ mod 2^64 par itérations de Newton.
        var inv: UInt64 = 1
        for _ in 0..<6 { inv = inv &* (2 &- n[0] &* inv) }
        nPrime = 0 &- inv
        // R² mod N : on double 1 autant de fois que nécessaire (2·64·count).
        var x = [UInt64](repeating: 0, count: count)
        x[0] = 1
        for _ in 0..<(2 * 64 * count) {
            let carry = x[count - 1] >> 63
            for i in stride(from: count - 1, to: 0, by: -1) { x[i] = x[i] << 1 | x[i - 1] >> 63 }
            x[0] <<= 1
            if carry == 1 || !(BigUInt(limbs: x) < modulus) { x = BigUInt.subtract(x, n) }
        }
        r2 = x
    }

    /// a·b·R⁻¹ mod N (CIOS). a et b doivent être < N.
    func mul(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var t = [UInt64](repeating: 0, count: count + 2)
        for i in 0..<count {
            var c: UInt64 = 0
            for j in 0..<count {
                let (hi, lo) = a[j].multipliedFullWidth(by: b[i])
                let (s1, o1) = t[j].addingReportingOverflow(lo)
                let (s2, o2) = s1.addingReportingOverflow(c)
                t[j] = s2
                c = hi &+ (o1 ? 1 : 0) &+ (o2 ? 1 : 0)
            }
            var (s, o) = t[count].addingReportingOverflow(c)
            t[count] = s
            t[count + 1] = o ? 1 : 0

            let m = t[0] &* nPrime
            let (hi0, lo0) = m.multipliedFullWidth(by: n[0])
            (_, o) = t[0].addingReportingOverflow(lo0)
            c = hi0 &+ (o ? 1 : 0)
            for j in 1..<count {
                let (hi, lo) = m.multipliedFullWidth(by: n[j])
                let (s1, o1) = t[j].addingReportingOverflow(lo)
                let (s2, o2) = s1.addingReportingOverflow(c)
                t[j - 1] = s2
                c = hi &+ (o1 ? 1 : 0) &+ (o2 ? 1 : 0)
            }
            (s, o) = t[count].addingReportingOverflow(c)
            t[count - 1] = s
            t[count] = t[count + 1] &+ (o ? 1 : 0)
            t[count + 1] = 0
        }
        let r = Array(t[0..<count])
        if t[count] != 0 || !(BigUInt(limbs: r) < BigUInt(limbs: n)) { return BigUInt.subtract(r, n) }
        return r
    }

    func toMont(_ a: [UInt64]) -> [UInt64] { mul(a, r2) }
    func fromMont(_ a: [UInt64]) -> [UInt64] {
        var one = [UInt64](repeating: 0, count: count); one[0] = 1
        return mul(a, one)
    }

    /// a·b mod N (entrées et sortie en représentation normale).
    func mulMod(_ a: BigUInt, _ b: BigUInt) -> BigUInt { BigUInt(limbs: mul(toMont(a.limbs), b.limbs)) }

    /// (a + b) mod N.
    func addMod(_ a: BigUInt, _ b: BigUInt) -> BigUInt {
        var r = [UInt64](repeating: 0, count: count), carry: UInt64 = 0
        for i in 0..<count {
            let (s1, o1) = a.limbs[i].addingReportingOverflow(b.limbs[i])
            let (s2, o2) = s1.addingReportingOverflow(carry)
            r[i] = s2
            carry = (o1 ? 1 : 0) + (o2 ? 1 : 0)
        }
        if carry != 0 || !(BigUInt(limbs: r) < BigUInt(limbs: n)) { r = BigUInt.subtract(r, n) }
        return BigUInt(limbs: r)
    }

    /// base^exp mod N, exposant en octets gros-boutistes.
    func pow(_ base: BigUInt, _ exp: Data) -> BigUInt {
        let b = toMont(base.limbs)
        var acc = toMont({ var one = [UInt64](repeating: 0, count: count); one[0] = 1; return one }())
        for byte in exp {
            for bit in stride(from: 7, through: 0, by: -1) {
                acc = mul(acc, acc)
                if (byte >> UInt8(bit)) & 1 == 1 { acc = mul(acc, b) }
            }
        }
        return BigUInt(limbs: fromMont(acc))
    }
}

/// Serveur SRP-6a (groupe RFC 5054 3072 bits, g = 5, SHA-512), tel qu'utilisé par l'appairage HomeKit/AirPlay.
nonisolated final class SRPServer {
    static let nHex = """
        FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD\
        EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED\
        EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F\
        83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B\
        E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA0510\
        15728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7\
        ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864D87602733EC86A64521F2B18177B200C\
        BBE117577A615D6C770988C0BAD946E208E24FA074E5AB3143DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF
        """
    static let length = 384
    static let limbCount = 48
    static let nBytes: Data = {
        var d = Data()
        var it = nHex.makeIterator()
        while let a = it.next(), let b = it.next() { d.append(UInt8(String([a, b]), radix: 16)!) }
        return d
    }()
    static let N = BigUInt(bytes: nBytes, count: limbCount)
    static let mont = Montgomery(modulus: N)
    static let g = BigUInt(bytes: [5], count: limbCount)

    let salt: Data
    let B: Data
    private let b: Data
    private let v: BigUInt
    private let username: String
    /// Clé de session K = H(S), connue après `verify`.
    private(set) var sessionKey: Data?

    static func H(_ parts: Data...) -> Data {
        var h = SHA512()
        for p in parts { h.update(data: p) }
        return Data(h.finalize())
    }

    init(username: String, password: String, salt: Data? = nil, privateKey: Data? = nil) {
        self.username = username
        self.salt = salt ?? Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let mont = Self.mont
        let x = Self.H(self.salt, Self.H(Data("\(username):\(password)".utf8)))
        v = mont.pow(Self.g, x)
        let k = BigUInt(bytes: Self.H(Self.nBytes, Self.g.bytes(length: Self.length)), count: Self.limbCount)
        let kv = mont.mulMod(k, v)
        // On écarte les B à octet de tête nul : selon les implémentations, B est haché complété ou non.
        var bKey: Data, bPub: Data
        repeat {
            bKey = privateKey ?? Data((0..<32).map { _ in UInt8.random(in: 0...255) })
            bPub = mont.addMod(kv, mont.pow(Self.g, bKey)).bytes(length: Self.length)
        } while bPub.first == 0 && privateKey == nil
        b = bKey
        B = bPub
    }

    /// Vérifie la preuve M1 du client ; renvoie la preuve serveur M2 (nil si le mot de passe est faux).
    func verify(A aBytes: Data, M1: Data) -> Data? {
        let A = BigUInt(bytes: aBytes, count: Self.limbCount)
        guard aBytes.count <= Self.length, A < Self.N, !A.isZero else { return nil }
        let mont = Self.mont
        let pad = { (d: Data) in Data(count: max(0, Self.length - d.count)) + d }
        let u = Self.H(pad(aBytes), pad(B))
        let S = mont.pow(mont.mulMod(A, mont.pow(v, u)), b)
        let K = Self.H(S.minimalBytes)
        let hn = Self.H(Self.nBytes), hg = Self.H(Data([5]))
        let hxor = Data(zip(hn, hg).map { $0 ^ $1 })
        let expected = Self.H(hxor, Self.H(Data(username.utf8)), salt, A.minimalBytes, BigUInt(bytes: B, count: Self.limbCount).minimalBytes, K)
        guard expected == M1 else { return nil }
        sessionKey = K
        return Self.H(A.minimalBytes, M1, K)
    }
}
