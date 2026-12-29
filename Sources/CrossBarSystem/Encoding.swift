import CryptoKit
import Foundation

package func sha256Hex(_ data: Data) -> String {
    hex(Data(SHA256.hash(data: data)))
}

package func hex(_ bytes: Data) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

/// The claims of a JWT, without checking its signature. Nil for a malformed token.
package func jwtPayload(_ token: String) -> [String: Any]? {
    jwtPayloadData(token).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
}

package func jwtPayloadData(_ token: String) -> Data? {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count >= 2 else { return nil }
    let payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    return Data(base64Encoded: payload + String(repeating: "=", count: (4 - payload.count % 4) % 4))
}
