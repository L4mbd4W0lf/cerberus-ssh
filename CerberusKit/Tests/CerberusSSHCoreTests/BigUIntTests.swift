import Testing
import Foundation
@testable import NIOSSH

/// The big integer behind Diffie-Hellman, checked against Python's arbitrary-precision arithmetic.
@Suite("Big integers")
struct BigUIntTests {
    private func value(_ hex: String) -> BigUInt {
        var text = hex
        if text.count % 2 == 1 { text = "0" + text }
        var bytes: [UInt8] = []
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            bytes.append(UInt8(text[index..<next], radix: 16)!)
            index = next
        }
        return BigUInt(bytes: bytes)
    }

    private func hex(_ number: BigUInt) -> String {
        let digits = number.bytes.map { String(format: "%02x", $0) }.joined()
        let trimmed = digits.drop { $0 == "0" }
        return trimmed.isEmpty ? "0" : String(trimmed)
    }

    @Test("Multiplication, division, remainder and modular power all match Python")
    func vectors() {
        for (index, row) in bigUIntVectors.enumerated() {
            let a = value(row.a), b = value(row.b), m = value(row.m), e = value(bigUIntExponents[index])
            #expect(hex(a.multiplied(by: b)) == row.product, "product #\(index)")
            let (q, r) = a.quotientAndRemainder(dividingBy: m)
            #expect(hex(q) == row.quotient, "quotient #\(index)")
            #expect(hex(r) == row.remainder, "remainder #\(index)")
            #expect(hex(a.power(e, modulus: m)) == row.power, "power #\(index)")
        }
    }

    @Test("Bytes round-trip, and mpint puts a zero in front of a high bit")
    func encoding() {
        let number = BigUInt(bytes: [0x00, 0x00, 0x80, 0x01])
        #expect(number.bytes == [0x80, 0x01])
        #expect(number.mpintBytes == [0x00, 0x80, 0x01])
        #expect(BigUInt(bytes: [UInt8]()).bytes.isEmpty)
        #expect(BigUInt(bytes: [0x7F]).mpintBytes == [0x7F])
    }

    @Test("Comparison, subtraction and bit width")
    func basics() {
        let a = value("ffffffffffffffff"), b = value("10000000000000000")
        #expect(a < b)
        #expect(hex(b.subtracting(a)) == "1")
        #expect(b.bitWidth == 65)
        #expect(BigUInt.zero.bitWidth == 0)
    }
}
