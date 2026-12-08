//===----------------------------------------------------------------------===//
//
// CerberusSSH patch: a small unsigned big integer, just enough for finite-field
// Diffie-Hellman (`diffie-hellman-group14-*`): bytes in and out, multiply, divide with
// remainder, and modular exponentiation. Not constant-time; the exponent is a fresh random
// value used once, which is what the protocol does with it.
//
//===----------------------------------------------------------------------===//

internal enum BigUIntOrder { case less, equal, greater }

/// An unsigned integer of any size, as little-endian 32-bit limbs with no leading zero limbs.
internal struct BigUInt: Equatable, Sendable {
    private(set) var limbs: [UInt32]

    init(limbs: [UInt32]) {
        self.limbs = limbs
        self.trim()
    }

    init(_ value: UInt64) {
        self.init(limbs: [UInt32(truncatingIfNeeded: value), UInt32(truncatingIfNeeded: value >> 32)])
    }

    /// From big-endian bytes (any leading zeros are fine).
    init<Bytes: Collection>(bytes: Bytes) where Bytes.Element == UInt8 {
        var limbs: [UInt32] = []
        var current: UInt32 = 0
        var shift: UInt32 = 0
        for byte in bytes.reversed() {
            current |= UInt32(byte) << shift
            shift += 8
            if shift == 32 { limbs.append(current); current = 0; shift = 0 }
        }
        if shift > 0 { limbs.append(current) }
        self.init(limbs: limbs)
    }

    /// Big-endian, without leading zeros (empty for zero).
    var bytes: [UInt8] {
        var out: [UInt8] = []
        for limb in limbs.reversed() {
            out.append(UInt8(truncatingIfNeeded: limb >> 24))
            out.append(UInt8(truncatingIfNeeded: limb >> 16))
            out.append(UInt8(truncatingIfNeeded: limb >> 8))
            out.append(UInt8(truncatingIfNeeded: limb))
        }
        return Array(out.drop { $0 == 0 })
    }

    /// The SSH `mpint` encoding: big-endian, with a zero byte in front if the top bit is set.
    var mpintBytes: [UInt8] {
        var out = bytes
        if let first = out.first, first & 0x80 != 0 { out.insert(0, at: 0) }
        return out
    }

    var isZero: Bool { limbs.isEmpty }

    var bitWidth: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    private mutating func trim() {
        while limbs.last == 0 { limbs.removeLast() }
    }

    static let zero = BigUInt(limbs: [])
    static let one = BigUInt(1)

    static func < (lhs: BigUInt, rhs: BigUInt) -> Bool { lhs.compare(rhs) == .less }

    func compare(_ other: BigUInt) -> BigUIntOrder {
        if limbs.count != other.limbs.count { return limbs.count < other.limbs.count ? .less : .greater }
        for index in stride(from: limbs.count - 1, through: 0, by: -1) where limbs[index] != other.limbs[index] {
            return limbs[index] < other.limbs[index] ? .less : .greater
        }
        return .equal
    }

    // MARK: Arithmetic

    /// `self - other`. The caller guarantees `other <= self`.
    func subtracting(_ other: BigUInt) -> BigUInt {
        precondition(compare(other) != .less, "BigUInt subtraction would be negative")
        var result = limbs
        var borrow: Int64 = 0
        for index in 0..<result.count {
            var difference = Int64(result[index]) - borrow - (index < other.limbs.count ? Int64(other.limbs[index]) : 0)
            if difference < 0 { difference += 1 << 32; borrow = 1 } else { borrow = 0 }
            result[index] = UInt32(truncatingIfNeeded: difference)
        }
        return BigUInt(limbs: result)
    }

    func multiplied(by other: BigUInt) -> BigUInt {
        guard !isZero, !other.isZero else { return .zero }
        var result = [UInt32](repeating: 0, count: limbs.count + other.limbs.count)
        for (i, a) in limbs.enumerated() {
            var carry: UInt64 = 0
            for (j, b) in other.limbs.enumerated() {
                let product = UInt64(a) * UInt64(b) + UInt64(result[i + j]) + carry
                result[i + j] = UInt32(truncatingIfNeeded: product)
                carry = product >> 32
            }
            result[i + other.limbs.count] = UInt32(truncatingIfNeeded: carry)
        }
        return BigUInt(limbs: result)
    }

    /// Long division (Knuth, algorithm D). `divisor` must not be zero.
    func quotientAndRemainder(dividingBy divisor: BigUInt) -> (quotient: BigUInt, remainder: BigUInt) {
        precondition(!divisor.isZero, "division by zero")
        if compare(divisor) == .less { return (.zero, self) }

        // One-limb divisor: simple short division.
        if divisor.limbs.count == 1 {
            let d = UInt64(divisor.limbs[0])
            var quotient = [UInt32](repeating: 0, count: limbs.count)
            var remainder: UInt64 = 0
            for index in stride(from: limbs.count - 1, through: 0, by: -1) {
                let current = (remainder << 32) | UInt64(limbs[index])
                quotient[index] = UInt32(truncatingIfNeeded: current / d)
                remainder = current % d
            }
            return (BigUInt(limbs: quotient), BigUInt(remainder))
        }

        // Normalise so the divisor's top limb has its high bit set.
        let shift = divisor.limbs.last!.leadingZeroBitCount
        let v = divisor.shiftedLeft(bits: shift).limbs
        var u = self.shiftedLeft(bits: shift).limbs
        if u.count == limbs.count { u.append(0) }
        let n = v.count, m = u.count - n
        var quotient = [UInt32](repeating: 0, count: m)
        let base: UInt64 = 1 << 32

        for j in stride(from: m - 1, through: 0, by: -1) {
            let numerator = (UInt64(u[j + n]) << 32) | UInt64(u[j + n - 1])
            var qhat = numerator / UInt64(v[n - 1])
            var rhat = numerator % UInt64(v[n - 1])
            while qhat >= base || qhat * UInt64(v[n - 2]) > ((rhat << 32) | UInt64(u[j + n - 2])) {
                qhat -= 1
                rhat += UInt64(v[n - 1])
                if rhat >= base { break }
            }

            // Multiply and subtract qhat * v from u[j ... j + n].
            var borrow: Int64 = 0
            var carry: UInt64 = 0
            for i in 0..<n {
                let product = qhat * UInt64(v[i]) + carry
                carry = product >> 32
                let difference = Int64(u[i + j]) - borrow - Int64(product & 0xFFFF_FFFF)
                if difference < 0 { u[i + j] = UInt32(truncatingIfNeeded: difference + Int64(base)); borrow = 1 } else { u[i + j] = UInt32(truncatingIfNeeded: difference); borrow = 0 }
            }
            let top = Int64(u[j + n]) - borrow - Int64(carry)
            if top < 0 {
                // qhat was one too big: add the divisor back.
                u[j + n] = UInt32(truncatingIfNeeded: top + Int64(base))
                qhat -= 1
                var addCarry: UInt64 = 0
                for i in 0..<n {
                    let sum = UInt64(u[i + j]) + UInt64(v[i]) + addCarry
                    u[i + j] = UInt32(truncatingIfNeeded: sum)
                    addCarry = sum >> 32
                }
                u[j + n] = UInt32(truncatingIfNeeded: UInt64(u[j + n]) + addCarry)
            } else {
                u[j + n] = UInt32(truncatingIfNeeded: top)
            }
            quotient[j] = UInt32(truncatingIfNeeded: qhat)
        }

        let remainder = BigUInt(limbs: Array(u.prefix(n))).shiftedRight(bits: shift)
        return (BigUInt(limbs: quotient), remainder)
    }

    func remainder(dividingBy divisor: BigUInt) -> BigUInt { quotientAndRemainder(dividingBy: divisor).remainder }

    func shiftedLeft(bits: Int) -> BigUInt {
        guard bits > 0, !isZero else { return self }
        let limbShift = bits / 32, bitShift = bits % 32
        var result = [UInt32](repeating: 0, count: limbShift)
        var carry: UInt32 = 0
        for limb in limbs {
            if bitShift == 0 { result.append(limb) } else {
                result.append((limb << UInt32(bitShift)) | carry)
                carry = limb >> UInt32(32 - bitShift)
            }
        }
        if carry != 0 { result.append(carry) }
        return BigUInt(limbs: result)
    }

    func shiftedRight(bits: Int) -> BigUInt {
        guard bits > 0 else { return self }
        let limbShift = bits / 32, bitShift = bits % 32
        guard limbShift < limbs.count else { return .zero }
        var result: [UInt32] = []
        for index in limbShift..<limbs.count {
            let low = limbs[index] >> UInt32(bitShift)
            let high = (bitShift > 0 && index + 1 < limbs.count) ? limbs[index + 1] << UInt32(32 - bitShift) : 0
            result.append(low | high)
        }
        return BigUInt(limbs: result)
    }

    func bit(_ index: Int) -> Bool {
        let limb = index / 32
        guard limb < limbs.count else { return false }
        return (limbs[limb] >> UInt32(index % 32)) & 1 == 1
    }

    /// `self ^ exponent mod modulus`, by square-and-multiply from the top bit.
    func power(_ exponent: BigUInt, modulus: BigUInt) -> BigUInt {
        precondition(!modulus.isZero)
        if modulus == .one { return .zero }
        var result = BigUInt.one
        let base = self.remainder(dividingBy: modulus)
        for index in stride(from: exponent.bitWidth - 1, through: 0, by: -1) {
            result = result.multiplied(by: result).remainder(dividingBy: modulus)
            if exponent.bit(index) { result = result.multiplied(by: base).remainder(dividingBy: modulus) }
        }
        return result
    }
}
