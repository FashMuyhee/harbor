import CryptoKit
import Foundation
import Security

enum JWT {
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func signingInput(header: [String: Any], claims: [String: Any]) throws -> String {
        let h = try JSONSerialization.data(withJSONObject: header, options: .sortedKeys)
        let c = try JSONSerialization.data(withJSONObject: claims, options: .sortedKeys)
        return base64URL(h) + "." + base64URL(c)
    }

    /// App Store Connect: ES256 with the `.p8` (PKCS#8 P-256) key. JWT wants the
    /// raw r‖s signature, which is CryptoKit's `rawRepresentation`.
    static func es256(keyID: String, claims: [String: Any], p8PEM: String) throws -> String {
        let key: P256.Signing.PrivateKey
        do {
            key = try P256.Signing.PrivateKey(pemRepresentation: p8PEM)
        } catch {
            throw HarborError("The App Store Connect key isn't a valid .p8 (P-256) private key.")
        }
        let input = try signingInput(header: ["alg": "ES256", "kid": keyID, "typ": "JWT"], claims: claims)
        let signature = try key.signature(for: Data(input.utf8))
        return input + "." + base64URL(signature.rawRepresentation)
    }

    /// Google service accounts: RS256. CryptoKit has no RSA, so use the Security
    /// framework, which wants a PKCS#1 key — unwrap the PKCS#8 envelope first.
    static func rs256(claims: [String: Any], privateKeyPEM: String) throws -> String {
        let der = try pemBody(privateKeyPEM)
        let pkcs1 = privateKeyPEM.contains("BEGIN RSA PRIVATE KEY") ? der : try DER.pkcs1FromPKCS8(der)
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(pkcs1 as CFData, attributes as CFDictionary, &error) else {
            throw HarborError("The service-account private key couldn't be loaded: \(error?.takeRetainedValue().localizedDescription ?? "unknown error")")
        }
        let input = try signingInput(header: ["alg": "RS256", "typ": "JWT"], claims: claims)
        guard let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(input.utf8) as CFData, &error) else {
            throw HarborError("RS256 signing failed: \(error?.takeRetainedValue().localizedDescription ?? "unknown error")")
        }
        return input + "." + base64URL(signature as Data)
    }

    private static func pemBody(_ pem: String) throws -> Data {
        let body = pem.split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("-----") }
            .joined()
        guard let data = Data(base64Encoded: body) else { throw HarborError("Malformed PEM key.") }
        return data
    }
}

/// Just enough DER to pull the PKCS#1 key out of a PKCS#8 PrivateKeyInfo:
/// SEQUENCE { INTEGER version, SEQUENCE algorithm, OCTET STRING privateKey }.
enum DER {
    private static func readTLV(_ b: [UInt8], _ i: inout Int) throws -> (tag: UInt8, content: Range<Int>) {
        guard i + 2 <= b.count else { throw HarborError("Truncated DER.") }
        let tag = b[i]
        var length = Int(b[i + 1])
        i += 2
        if length & 0x80 != 0 {
            let n = length & 0x7f
            guard n > 0, n <= 4, i + n <= b.count else { throw HarborError("Bad DER length.") }
            length = 0
            for _ in 0..<n { length = (length << 8) | Int(b[i]); i += 1 }
        }
        guard i + length <= b.count else { throw HarborError("Truncated DER.") }
        let range = i..<(i + length)
        i += length
        return (tag, range)
    }

    static func pkcs1FromPKCS8(_ der: Data) throws -> Data {
        let b = [UInt8](der)
        var i = 0
        let outer = try readTLV(b, &i)
        guard outer.tag == 0x30 else { throw HarborError("Not a PKCS#8 key.") }
        var j = outer.content.lowerBound
        guard try readTLV(b, &j).tag == 0x02, try readTLV(b, &j).tag == 0x30 else {
            throw HarborError("Not a PKCS#8 key.")
        }
        let key = try readTLV(b, &j)
        guard key.tag == 0x04 else { throw HarborError("Not a PKCS#8 key.") }
        return Data(b[key.content])
    }
}
