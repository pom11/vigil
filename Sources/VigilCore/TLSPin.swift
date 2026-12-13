import Foundation
import CryptoKit

/// Trust-on-first-use pin identity: a lowercase hex SHA-256 over the leaf
/// certificate's DER.
///
/// The fingerprint is the whole pinning surface: a camera's self-signed
/// certificate is never system-trusted, so an unpinned client is either
/// silently trusting an attacker or useless. The client therefore REFUSES
/// any https device without a pin, reporting the served fingerprint
/// (`DeviceError.tlsUnpinned`) — that string is what goes into
/// `tls_pin` in vigil.toml, and the next connection is verified. Nothing
/// is ever trusted just because it was seen once without a pin.
public enum TLSPin {

    /// The lowercase hex SHA-256 of the certificate's DER bytes.
    public static func fingerprint(der: Data) -> String {
        SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }

    /// Canonical form of a pin as configured: hex digits only, lowercase.
    /// Tolerates the colon- or space-separated, upper-case spellings
    /// operators copy from camera UIs.
    public static func normalized(_ pin: String) -> String {
        let kept = pin.unicodeScalars.filter { !(" \t:.-".unicodeScalars.contains($0)) }
        return String(String.UnicodeScalarView(kept)).lowercased()
    }

    /// Configured pin == served fingerprint, after normalization.
    public static func matches(expected: String, got: String) -> Bool {
        normalized(expected) == got   // `got` is always already normalized
    }
}
