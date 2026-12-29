import CryptoKit
import Foundation
import Security
import os

let log = Logger(subsystem: "com.tayseer.tandem", category: "app")

/// P-256 ECDH + HKDF-SHA256 + AES-256-GCM. Mirrors Crypto.kt on the phone byte for byte.
enum Crypto {
    static func random(_ n: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &g) })
    }
    static func sha256(_ parts: Data...) -> Data {
        var h = SHA256(); parts.forEach { h.update(data: $0) }; return Data(h.finalize())
    }
    static func hmac(_ key: Data, _ data: Data) -> Data { Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key))) }
    static func hkdf(_ secret: Data, _ salt: Data, _ info: Data) -> Data { hmac(hmac(salt, secret), info + Data([1])) }
    static func agree(_ mine: P256.KeyAgreement.PrivateKey, _ theirs: Data) throws -> Data {
        try mine.sharedSecretFromKeyAgreement(with: .init(x963Representation: theirs)).withUnsafeBytes { Data($0) }
    }
    static func code(_ shared: Data, _ transcript: Data) -> String {
        let n = hkdf(shared, transcript, Data("tandem code".utf8)).prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return String(format: "%06d", Int(n % 1_000_000))
    }
}

/// One direction of the encrypted stream; the nonce is a counter.
struct Sealer {
    let key: SymmetricKey
    private var n: UInt64 = 0
    init(_ k: Data) { key = SymmetricKey(data: k) }
    private mutating func nonce() -> AES.GCM.Nonce {
        var be = n.bigEndian; n += 1
        return try! AES.GCM.Nonce(data: Data(count: 4) + Data(bytes: &be, count: 8))
    }
    mutating func seal(_ d: Data) throws -> Data { let b = try AES.GCM.seal(d, using: key, nonce: nonce()); return b.ciphertext + b.tag }
    mutating func open(_ d: Data) throws -> Data {
        guard d.count > 16 else { throw LinkError("short frame") }
        return try AES.GCM.open(.init(nonce: nonce(), ciphertext: d.dropLast(16), tag: d.suffix(16)), using: key)
    }
}

struct LinkError: LocalizedError { let text: String; init(_ t: String) { text = t }; var errorDescription: String? { text } }

enum Keychain {
    /// Copies of the app made for testing keep their own keys.
    private static let service = Bundle.main.bundleIdentifier == "com.tayseer.tandem.mac" ? "com.tayseer.tandem.pair" : (Bundle.main.bundleIdentifier ?? "tandem") + ".pair"
    private static func q(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: id]
    }
    static func save(_ id: String, _ key: Data) {
        SecItemDelete(q(id) as CFDictionary)
        var a = q(id); a[kSecValueData as String] = key
        a[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(a as CFDictionary, nil)
    }
    static func load(_ id: String) -> Data? {
        var a = q(id); a[kSecReturnData as String] = true
        var out: CFTypeRef?
        let r = SecItemCopyMatching(a as CFDictionary, &out)
        if r != errSecSuccess { log.error("keychain read failed: \(r)") }
        return r == errSecSuccess ? out as? Data : nil
    }
    static func delete(_ id: String) { SecItemDelete(q(id) as CFDictionary) }
}
