import Foundation

enum ByteError: Error { case tooShort }

/// Reads the little-endian fields of a binary message from front to back.
struct ByteReader {
    private var rest: Data

    init(_ data: Data) { rest = data }

    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, rest.count >= count else { throw ByteError.tooShort }
        defer { rest = rest.dropFirst(count) }
        return Data(rest.prefix(count))
    }

    mutating func integer<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        try bytes(MemoryLayout<T>.size).reversed().reduce(0) { $0 << 8 | T($1) }
    }

    /// Bytes with their length in front, as `T`.
    mutating func prefixed<T: FixedWidthInteger>(_ type: T.Type) throws -> Data {
        try bytes(Int(integer(type)))
    }
}

extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    /// Text of at most 255 printable ASCII characters, length in front.
    mutating func appendShortText(_ text: String) {
        let bytes = text.utf8.filter { (0x20...0x7e).contains($0) }.prefix(255)
        append(UInt8(bytes.count))
        append(contentsOf: bytes)
    }
}
