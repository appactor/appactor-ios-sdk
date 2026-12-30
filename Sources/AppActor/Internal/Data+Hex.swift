import Foundation

extension Data {
    /// Returns the bytes encoded as lowercase hexadecimal.
    var lowercaseHexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
