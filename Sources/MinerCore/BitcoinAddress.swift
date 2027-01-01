import Foundation

/// A Bitcoin address with a correct checksum, and the output script it stands for.
public struct BitcoinAddress: Equatable, Sendable {
    private static let segwitAlphabet = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l".utf8)
    private static let checksumLength = 6
    private static let bech32Constant: UInt32 = 1
    private static let bech32mConstant: UInt32 = 0x2bc830a3

    public let isMainnet: Bool
    let script: Data

    public init?(_ text: String) {
        guard let (script, isMainnet) = Self.segwit(text) ?? Self.legacy(text) else { return nil }
        self.script = script
        self.isMainnet = isMainnet
    }

    private static func legacy(_ text: String) -> (Data, Bool)? {
        guard let payload = Base58.decodeChecked(text), payload.count == 21, let version = payload.first else { return nil }
        let hash = payload.dropFirst()
        switch version {
        case 0x00, 0x6f: return (Data([0x76, 0xa9, 0x14]) + hash + Data([0x88, 0xac]), version == 0x00)
        case 0x05, 0xc4: return (Data([0xa9, 0x14]) + hash + Data([0x87]), version == 0x05)
        default: return nil
        }
    }

    /// BIP 173 and BIP 350.
    private static func segwit(_ text: String) -> (Data, Bool)? {
        let lower = text.lowercased()
        guard text.utf8.count <= 90, text == lower || text == text.uppercased(),
              let separator = lower.lastIndex(of: "1") else { return nil }
        let network = String(lower[..<separator])
        let values = lower[lower.index(after: separator)...].utf8.compactMap { segwitAlphabet.firstIndex(of: $0) }
        guard ["bc", "tb", "bcrt"].contains(network), values.count > checksumLength,
              values.count == lower[separator...].utf8.count - 1 else { return nil }
        let version = values[0]
        let constant = version == 0 ? bech32Constant : bech32mConstant
        guard version <= 16, checksum(network, values) == constant,
              let program = bytes(values.dropFirst().dropLast(checksumLength)),
              (2...40).contains(program.count), version != 0 || [20, 32].contains(program.count) else { return nil }
        let opcode = UInt8(version == 0 ? 0 : 0x50 + version)
        return (Data([opcode, UInt8(program.count)]) + program, network == "bc")
    }

    private static func checksum(_ network: String, _ values: [Int]) -> UInt32 {
        let expanded = network.utf8.map { Int($0) >> 5 } + [0] + network.utf8.map { Int($0) & 31 } + values
        let generator: [UInt32] = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
        return expanded.reduce(UInt32(1)) { sum, value in
            generator.enumerated().reduce((sum & 0x1ffffff) << 5 ^ UInt32(value)) {
                sum >> UInt32(25 + $1.offset) & 1 == 1 ? $0 ^ $1.element : $0
            }
        }
    }

    /// Groups of 5 bits become bytes. What is left over must be zero.
    private static func bytes(_ groups: ArraySlice<Int>) -> Data? {
        var result = Data(), buffer = 0, bits = 0
        for group in groups {
            buffer = (buffer << 5 | group) & 0xfff
            bits += 5
            if bits >= 8 {
                bits -= 8
                result.append(UInt8(buffer >> bits & 0xff))
            }
        }
        return bits < 5 && buffer & (1 << bits - 1) == 0 ? result : nil
    }
}

enum Base58 {
    private static let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz".utf8)
    private static let maximumLength = 64

    /// The bytes without their checksum, or nil if it is wrong.
    static func decodeChecked(_ text: String) -> Data? {
        let digits = Array(text.utf8)
        guard (1...maximumLength).contains(digits.count), let bytes = decode(digits), bytes.count > 4 else { return nil }
        let payload = Data(bytes.dropLast(4))
        return sha256d(payload).prefix(4) == bytes.suffix(4) ? payload : nil
    }

    private static func decode(_ digits: [UInt8]) -> Data? {
        var bytes = [UInt8]()
        for digit in digits {
            guard var carry = alphabet.firstIndex(of: digit) else { return nil }
            for index in bytes.indices {
                carry += Int(bytes[index]) * 58
                bytes[index] = UInt8(carry & 0xff)
                carry >>= 8
            }
            while carry > 0 {
                bytes.append(UInt8(carry & 0xff))
                carry >>= 8
            }
        }
        let zeros = digits.prefix { $0 == alphabet[0] }.count
        return Data(repeating: 0, count: zeros) + Data(bytes.reversed())
    }
}

/// The reward in a coinbase transaction without its witness.
enum Coinbase {
    /// How much of the reward goes to `script`, from 0 to 1.
    static func share(of script: Data, in transaction: Data) throws -> Double {
        var reader = ByteReader(transaction)
        _ = try reader.bytes(4)
        guard try reader.compactSize() == 1 else { throw ByteError.tooShort }
        _ = try reader.bytes(36)
        _ = try reader.bytes(reader.compactSize())
        _ = try reader.bytes(4)
        var total = 0.0, ours = 0.0
        for _ in 0..<(try reader.compactSize()) {
            let value = Double(try reader.integer(UInt64.self))
            total += value
            if try reader.bytes(reader.compactSize()) == script { ours += value }
        }
        return total > 0 ? ours / total : 0
    }
}

private extension ByteReader {
    mutating func compactSize() throws -> Int {
        switch try integer(UInt8.self) {
        case 0xfd: Int(try integer(UInt16.self))
        case 0xfe: Int(try integer(UInt32.self))
        case 0xff: throw ByteError.tooShort
        case let small: Int(small)
        }
    }
}
