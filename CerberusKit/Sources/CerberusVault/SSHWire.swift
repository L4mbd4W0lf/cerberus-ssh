import Foundation

/// Reader for the SSH binary wire format (RFC 4251 §5).
struct SSHWireReader {
    private let bytes: [UInt8]
    private(set) var offset = 0

    init(_ data: Data) {
        self.bytes = Array(data)
    }

    var isAtEnd: Bool { offset >= bytes.count }
    var remaining: Int { bytes.count - offset }

    mutating func readBytes(_ count: Int) throws -> [UInt8] {
        guard count >= 0, remaining >= count else {
            throw VaultError.malformedKey("unexpected end of key data")
        }
        defer { offset += count }
        return Array(bytes[offset..<(offset + count)])
    }

    mutating func readUInt32() throws -> UInt32 {
        let raw = try readBytes(4)
        return (UInt32(raw[0]) << 24) | (UInt32(raw[1]) << 16) | (UInt32(raw[2]) << 8) | UInt32(raw[3])
    }

    mutating func readUInt8() throws -> UInt8 {
        try readBytes(1)[0]
    }

    /// Length-prefixed blob.
    mutating func readString() throws -> Data {
        let length = try readUInt32()
        guard length <= UInt32(remaining) else {
            throw VaultError.malformedKey("string length \(length) exceeds remaining data")
        }
        return Data(try readBytes(Int(length)))
    }

    mutating func readStringUTF8() throws -> String {
        let data = try readString()
        guard let string = String(data: data, encoding: .utf8) else {
            throw VaultError.malformedKey("non-UTF8 string field")
        }
        return string
    }

    /// Multiple-precision integer: strips the sign-padding zero byte.
    mutating func readMPInt() throws -> [UInt8] {
        var value = Array(try readString())
        while value.first == 0 { value.removeFirst() }
        return value
    }

    /// Left-pads an mpint to a fixed width, as CryptoKit's raw representations require.
    mutating func readMPInt(paddedTo width: Int) throws -> [UInt8] {
        let value = try readMPInt()
        guard value.count <= width else {
            throw VaultError.malformedKey("integer wider than expected \(width) bytes")
        }
        return [UInt8](repeating: 0, count: width - value.count) + value
    }
}

/// Writer for the SSH binary wire format, used to rebuild public-key blobs.
struct SSHWireWriter {
    private(set) var data = Data()

    mutating func writeUInt32(_ value: UInt32) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    mutating func writeString(_ bytes: some Collection<UInt8>) {
        writeUInt32(UInt32(bytes.count))
        data.append(contentsOf: bytes)
    }

    /// A non-negative multiple-precision integer: no leading zeros, and a zero byte in front
    /// when the top bit is set so it is not read as negative.
    mutating func writeMPInt(_ value: some Collection<UInt8>) {
        var digits = Array(value.drop { $0 == 0 })
        if let first = digits.first, first & 0x80 != 0 { digits.insert(0, at: 0) }
        writeString(digits)
    }

    mutating func append(bytes: some Collection<UInt8>) { data.append(contentsOf: bytes) }
    mutating func append(byte: UInt8) { data.append(byte) }

    mutating func writeString(_ string: String) {
        writeString(Array(string.utf8))
    }
}
