import Foundation

/// Côté client de SRP-6a (3072 bits, SHA-512), pour l'appairage de l'émetteur AirPlay 2.
nonisolated enum SRPClient {
    /// Renvoie la clé publique, la preuve M1, la clé de session et la preuve serveur attendue.
    static func proof(salt: Data, B bData: Data, password: String) -> (A: Data, M1: Data, K: Data, M2: Data) {
        let mont = SRPServer.mont, n = SRPServer.limbCount, L = SRPServer.length
        let H = SRPServer.H
        let x = H(salt, H(Data("Pair-Setup:\(password)".utf8)))
        let a = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let A = mont.pow(SRPServer.g, a)
        let aBytes = A.bytes(length: L)
        let B = BigUInt(bytes: bData, count: n)
        let u = H(aBytes, Data(count: max(0, L - bData.count)) + bData)
        let k = BigUInt(bytes: H(SRPServer.nBytes, SRPServer.g.bytes(length: L)), count: n)
        let kv = mont.mulMod(k, mont.pow(SRPServer.g, x))
        let base = mont.addMod(B, BigUInt(limbs: BigUInt.subtract(SRPServer.N.limbs, kv.limbs)))
        // S = base^(a + u·x) = base^a · (base^u)^x
        let S = mont.mulMod(mont.pow(base, a), mont.pow(mont.pow(base, u), x))
        let K = H(S.minimalBytes)
        let hx = Data(zip(H(SRPServer.nBytes), H(Data([5]))).map { $0 ^ $1 })
        let M1 = H(hx, H(Data("Pair-Setup".utf8)), salt, A.minimalBytes, B.minimalBytes, K)
        return (aBytes, M1, K, H(A.minimalBytes, M1, K))
    }
}
