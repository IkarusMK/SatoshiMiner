import CryptoKit
import Foundation

public func sha256d(_ data: Data) -> Data {
    Data(SHA256.hash(data: Data(SHA256.hash(data: data))))
}

/// The header with its nonce filled in (bytes 76–79, little endian).
func header(_ header: Data, nonce: UInt32) -> Data {
    var littleEndian = nonce.littleEndian
    return header.prefix(76) + Data(bytes: &littleEndian, count: 4)
}

/// Difficulty of a hash, the way pools display it.
public func difficulty(ofHash hash: Data) -> Double {
    let value = hash.reversed().reduce(0.0) { $0 * 256 + Double($1) }
    return value == 0 ? .infinity : 65535 * pow(2, 208) / value
}

/// 256-bit threshold: a hash counts if, as a number, it is not larger.
public struct Target: Equatable, Sendable {
    let bigEndian: Data

    public init(difficulty: Double) {
        let value = 65535 / max(difficulty, .leastNormalMagnitude)
        // value = significand * 2^exponent, exact to 53 bits.
        let mantissa = UInt64(value.significand * pow(2, 52))
        self.init(mantissa: mantissa, shift: Int(value.exponent) - 52 + 208)
    }

    public init(bits: UInt32) {
        self.init(mantissa: UInt64(bits & 0x7fffff), shift: 8 * (Int(bits >> 24) - 3))
    }

    private init(mantissa: UInt64, shift: Int) {
        let width = 64 - mantissa.leadingZeroBitCount
        guard width + shift <= 256 else {
            bigEndian = Data(repeating: 0xff, count: 32)
            return
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        for bit in 0..<width where mantissa >> UInt64(bit) & 1 == 1 {
            let position = bit + shift
            if position >= 0 { bytes[31 - position / 8] |= 1 << UInt8(position % 8) }
        }
        bigEndian = Data(bytes)
    }

    /// The top 32 bits. The fast search checks only these, CryptoKit the rest.
    var topWord: UInt32 { bigEndian.prefix(4).reduce(0) { $0 << 8 | UInt32($1) } }

    public func isMet(byHash hash: Data) -> Bool {
        !bigEndian.lexicographicallyPrecedes(hash.reversed())
    }
}

public extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }

    init?(hex: String) {
        let digits = Array(hex.utf8)
        guard digits.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(digits.count / 2)
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let high = Data.nibble(digits[index]), let low = Data.nibble(digits[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
        }
        self.init(bytes)
    }

    private static func nibble(_ digit: UInt8) -> UInt8? {
        switch digit {
        case 48...57: digit - 48
        case 65...70: digit - 55
        case 97...102: digit - 87
        default: nil
        }
    }
}
