import CommonCrypto
import CryptoKit
import Foundation

/// The standard security handler (§7.6.3): RC4 40/128 (R2–R4), AES-128
/// (AESV2, R4) and AES-256 (AESV3, R5/R6). Decrypts what the parser reads and
/// encrypts what the incremental writer adds, with the same file key, so an
/// edited protected file stays protected with the same passwords.
public struct SecurityHandler: Sendable {
    public enum Method: Sendable, Equatable { case none, rc4, aesV2, aesV3 }

    public let fileKey: [UInt8]
    public let streamMethod: Method
    public let stringMethod: Method
    public let encryptMetadata: Bool
    /// Object number of the /Encrypt dictionary itself (never encrypted).
    public let encryptDictNumber: Int?

    static let padding: [UInt8] = [
        0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41, 0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08,
        0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80, 0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A,
    ]

    /// Builds the handler from the trailer's /Encrypt dictionary, authenticating
    /// `password` (user or owner; empty when nil). Throws `encrypted` when the
    /// password doesn't open the file.
    public init(encrypt: [String: PDFObject], documentID: Data, password: String?, encryptDictNumber: Int?, resolve: (PDFObject) -> PDFObject) throws {
        guard resolve(encrypt["Filter"] ?? .null).nameValue == "Standard" else { throw PDFSyntaxError.unsupportedFilter("security handler") }
        let v = resolve(encrypt["V"] ?? .null).intValue ?? 0
        let r = resolve(encrypt["R"] ?? .null).intValue ?? 2
        var lengthBits = resolve(encrypt["Length"] ?? .null).intValue ?? 40
        let o = resolve(encrypt["O"] ?? .null).stringValue ?? Data()
        let u = resolve(encrypt["U"] ?? .null).stringValue ?? Data()
        let p = Int32(truncatingIfNeeded: resolve(encrypt["P"] ?? .null).intValue ?? -1)
        self.encryptDictNumber = encryptDictNumber
        let metadataEncrypted = (resolve(encrypt["EncryptMetadata"] ?? .boolean(true)) != .boolean(false))
        encryptMetadata = metadataEncrypted

        // Crypt filters (V4/V5) decide the method per kind.
        var stm: Method = .rc4, str: Method = .rc4
        if v >= 4 {
            let filters = resolve(encrypt["CF"] ?? .null).dictValue ?? [:]
            func method(_ name: String) -> Method {
                if name == "Identity" { return .none }
                let cf = resolve(filters[name] ?? .null).dictValue ?? [:]
                if let len = resolve(cf["Length"] ?? .null).intValue { lengthBits = len <= 40 ? len * 8 : len }
                switch resolve(cf["CFM"] ?? .null).nameValue {
                case "AESV2": return .aesV2
                case "AESV3": return .aesV3
                case "V2": return .rc4
                case "None": return .none
                default: return .none
                }
            }
            stm = method(resolve(encrypt["StmF"] ?? .null).nameValue ?? "Identity")
            str = method(resolve(encrypt["StrF"] ?? .null).nameValue ?? "Identity")
        }
        streamMethod = stm
        stringMethod = str
        let passwordBytes = Array((password ?? "").utf8)

        if r >= 5 {
            // AES-256: SHA-256 based (R5), or the hardened hash (R6).
            guard u.count >= 48, o.count >= 48 else { throw PDFSyntaxError.encrypted }
            let uBytes = [UInt8](u), oBytes = [UInt8](o)
            let ue = [UInt8](resolve(encrypt["UE"] ?? .null).stringValue ?? Data())
            let oe = [UInt8](resolve(encrypt["OE"] ?? .null).stringValue ?? Data())
            let pw = Array(passwordBytes.prefix(127))
            // User password?
            let userHash = Self.hash2B(pw + Array(uBytes[32..<40]), password: pw, userData: [], revision: r)
            let key256: [UInt8]
            if userHash == Array(uBytes[0..<32]) {
                let intermediate = Self.hash2B(pw + Array(uBytes[40..<48]), password: pw, userData: [], revision: r)
                key256 = Self.aesNoPadDecrypt(ue, key: intermediate)
            } else {
                let ownerHash = Self.hash2B(pw + Array(oBytes[32..<40]) + Array(uBytes[0..<48]), password: pw, userData: Array(uBytes[0..<48]), revision: r)
                guard ownerHash == Array(oBytes[0..<32]) else { throw PDFSyntaxError.encrypted }
                let intermediate = Self.hash2B(pw + Array(oBytes[40..<48]) + Array(uBytes[0..<48]), password: pw, userData: Array(uBytes[0..<48]), revision: r)
                key256 = Self.aesNoPadDecrypt(oe, key: intermediate)
            }
            guard key256.count == 32 else { throw PDFSyntaxError.encrypted }
            fileKey = key256
            return
        }

        // RC4 / AESV2: algorithm 2.
        let keyLength = r == 2 ? 5 : max(5, min(16, lengthBits / 8))
        func computeKey(_ pw: [UInt8]) -> [UInt8] {
            var input = Array((pw + Self.padding).prefix(32))
            input += Array(o.prefix(32))
            let pBytes = withUnsafeBytes(of: UInt32(bitPattern: p).littleEndian) { Array($0) }
            input += pBytes
            input += [UInt8](documentID)
            if r >= 4, !metadataEncrypted { input += [0xFF, 0xFF, 0xFF, 0xFF] }
            var key = Array(Insecure.MD5.hash(data: input))
            if r >= 3 { for _ in 0..<50 { key = Array(Insecure.MD5.hash(data: Array(key.prefix(keyLength)))) } }
            return Array(key.prefix(keyLength))
        }
        func userPasswordValid(_ key: [UInt8]) -> Bool {
            if r == 2 {
                return Self.rc4(Self.padding, key: key) == [UInt8](u.prefix(32))
            }
            var hashInput = Self.padding
            hashInput += [UInt8](documentID)
            var x = Array(Insecure.MD5.hash(data: hashInput))
            x = Self.rc4(x, key: key)
            for i in 1...19 {
                let k = key.map { $0 ^ UInt8(i) }
                x = Self.rc4(x, key: k)
            }
            return Array(x.prefix(16)) == [UInt8](u.prefix(16))
        }
        var key = computeKey(passwordBytes)
        if !userPasswordValid(key) {
            // Try as owner password (algorithm 3.7): recover the user password.
            var ownerKey = Array(Insecure.MD5.hash(data: Array((passwordBytes + Self.padding).prefix(32))))
            if r >= 3 { for _ in 0..<50 { ownerKey = Array(Insecure.MD5.hash(data: ownerKey)) } }
            ownerKey = Array(ownerKey.prefix(keyLength))
            var userPassword = [UInt8](o.prefix(32))
            if r == 2 {
                userPassword = Self.rc4(userPassword, key: ownerKey)
            } else {
                for i in stride(from: 19, through: 0, by: -1) {
                    userPassword = Self.rc4(userPassword, key: ownerKey.map { $0 ^ UInt8(i) })
                }
            }
            key = computeKey(userPassword)
            guard userPasswordValid(key) else { throw PDFSyntaxError.encrypted }
        }
        fileKey = key
    }

    // MARK: Decrypt / encrypt

    public func decrypt(_ data: Data, for ref: ObjectRef, isString: Bool) -> Data {
        transform(data, for: ref, isString: isString, encrypting: false)
    }

    public func encrypt(_ data: Data, for ref: ObjectRef, isString: Bool) -> Data {
        transform(data, for: ref, isString: isString, encrypting: true)
    }

    private func transform(_ data: Data, for ref: ObjectRef, isString: Bool, encrypting: Bool) -> Data {
        let method = isString ? stringMethod : streamMethod
        switch method {
        case .none:
            return data
        case .rc4:
            return Data(Self.rc4([UInt8](data), key: objectKey(ref, aes: false)))
        case .aesV2:
            return encrypting ? Self.aesCBCEncrypt([UInt8](data), key: objectKey(ref, aes: true)) : Self.aesCBCDecrypt([UInt8](data), key: objectKey(ref, aes: true))
        case .aesV3:
            return encrypting ? Self.aesCBCEncrypt([UInt8](data), key: fileKey) : Self.aesCBCDecrypt([UInt8](data), key: fileKey)
        }
    }

    /// Algorithm 1: object-specific key for RC4 / AESV2.
    private func objectKey(_ ref: ObjectRef, aes: Bool) -> [UInt8] {
        var input = fileKey
        input += [UInt8(ref.number & 0xFF), UInt8((ref.number >> 8) & 0xFF), UInt8((ref.number >> 16) & 0xFF)]
        input += [UInt8(ref.generation & 0xFF), UInt8((ref.generation >> 8) & 0xFF)]
        if aes { input += [0x73, 0x41, 0x6C, 0x54] } // "sAlT"
        let digest = Array(Insecure.MD5.hash(data: input))
        return Array(digest.prefix(min(fileKey.count + 5, 16)))
    }

    // MARK: Primitives

    static func rc4(_ data: [UInt8], key: [UInt8]) -> [UInt8] {
        guard !key.isEmpty else { return data }
        var s = [UInt8](0...255)
        var j = 0
        for i in 0..<256 {
            j = (j + Int(s[i]) + Int(key[i % key.count])) & 0xFF
            s.swapAt(i, j)
        }
        var out = [UInt8](repeating: 0, count: data.count)
        var i = 0; j = 0
        for (n, byte) in data.enumerated() {
            i = (i + 1) & 0xFF
            j = (j + Int(s[i])) & 0xFF
            s.swapAt(i, j)
            out[n] = byte ^ s[(Int(s[i]) + Int(s[j])) & 0xFF]
        }
        return out
    }

    static func aesCBCDecrypt(_ data: [UInt8], key: [UInt8]) -> Data {
        guard data.count >= 32 else { return Data() }
        let iv = Array(data[0..<16]), body = Array(data[16...])
        var out = [UInt8](repeating: 0, count: body.count + 16)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                             key, key.count, iv, body, body.count, &out, out.count, &moved)
        guard status == kCCSuccess else { return Data() }
        return Data(out.prefix(moved))
    }

    static func aesCBCEncrypt(_ data: [UInt8], key: [UInt8]) -> Data {
        var iv = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, 16, &iv)
        var out = [UInt8](repeating: 0, count: data.count + 32)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                             key, key.count, iv, data, data.count, &out, out.count, &moved)
        guard status == kCCSuccess else { return Data() }
        return Data(iv + out.prefix(moved))
    }

    /// AES-256 CBC, no padding, zero IV (for the UE/OE intermediate keys).
    static func aesNoPadDecrypt(_ data: [UInt8], key: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: data.count + 16)
        var moved = 0
        let iv = [UInt8](repeating: 0, count: 16)
        let status = CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0, key, key.count, iv, data, data.count, &out, out.count, &moved)
        guard status == kCCSuccess else { return [] }
        return Array(out.prefix(moved))
    }

    /// Algorithm 2.B (R6) or plain SHA-256 (R5).
    static func hash2B(_ input: [UInt8], password: [UInt8], userData: [UInt8], revision: Int) -> [UInt8] {
        var k = Array(SHA256.hash(data: input))
        guard revision >= 6 else { return k }
        var round = 0
        while true {
            let k1 = Array(repeating: password + k + userData, count: 64).flatMap { $0 }
            var e = [UInt8](repeating: 0, count: k1.count + 16)
            var moved = 0
            let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), 0, Array(k[0..<16]), 16, Array(k[16..<32]),
                                 k1, k1.count, &e, e.count, &moved)
            guard status == kCCSuccess else { return [] }
            let eBytes = Array(e.prefix(moved))
            let mod = eBytes.prefix(16).reduce(0) { ($0 + Int($1)) % 3 }
            switch mod {
            case 0: k = Array(SHA256.hash(data: eBytes))
            case 1: k = Array(SHA384.hash(data: eBytes))
            default: k = Array(SHA512.hash(data: eBytes))
            }
            round += 1
            if round >= 64, let last = eBytes.last, Int(last) <= round - 32 { break }
        }
        return Array(k.prefix(32))
    }
}
