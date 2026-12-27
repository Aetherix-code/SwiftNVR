import Foundation

/// A minimal arbitrary-precision unsigned integer used by the HAP SRP-6a implementation.
///
/// Limbs are 64-bit little-endian; the representation is always normalized (no trailing zero
/// limbs, zero is the empty limb array). The type is intentionally small: it provides the
/// arithmetic needed for SRP (add, subtract, multiply, divide/remainder, and Montgomery modular
/// exponentiation) without pulling in a third-party bignum library.
public struct HAPBigUInt: Sendable, Equatable, Hashable, Comparable, CustomStringConvertible {
    /// Little-endian 64-bit limbs with no trailing zero limbs.
    public private(set) var limbs: [UInt64]

    public init() {
        limbs = []
    }

    public init(_ value: UInt64) {
        limbs = value == 0 ? [] : [value]
    }

    /// Internal initializer that normalizes the limbs.
    init(limbs: [UInt64]) {
        var normalized = limbs
        while let last = normalized.last, last == 0 {
            normalized.removeLast()
        }
        self.limbs = normalized
    }

    /// Creates a value from big-endian bytes (leading zero bytes are ignored).
    public init(bigEndianBytes data: Data) {
        let bytes = [UInt8](data)
        var start = 0
        while start < bytes.count, bytes[start] == 0 {
            start += 1
        }
        var result: [UInt64] = []
        if start < bytes.count {
            result.reserveCapacity((bytes.count - start + 7) / 8)
            var end = bytes.count
            while end > start {
                let lower = max(start, end - 8)
                var limb: UInt64 = 0
                for index in lower..<end {
                    limb = (limb << 8) | UInt64(bytes[index])
                }
                result.append(limb)
                end = lower
            }
        }
        self.init(limbs: result)
    }

    /// Creates a value from a hexadecimal string. Whitespace, underscores and an optional `0x`
    /// prefix are ignored.
    public init?<S: StringProtocol>(hex: S) {
        var cleaned = ""
        for character in hex {
            if character == " " || character == "\n" || character == "\t" || character == "_" {
                continue
            }
            cleaned.append(character)
        }
        if cleaned.hasPrefix("0x") || cleaned.hasPrefix("0X") {
            cleaned.removeFirst(2)
        }
        guard !cleaned.isEmpty else { return nil }
        if cleaned.count % 2 == 1 {
            cleaned = "0" + cleaned
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(cleaned.count / 2)
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bigEndianBytes: Data(bytes))
    }

    public var isZero: Bool {
        limbs.isEmpty
    }

    public var isOdd: Bool {
        (limbs.first ?? 0) & 1 == 1
    }

    /// Number of significant bits (zero has bit length 0).
    public var bitLength: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 64 + (64 - top.leadingZeroBitCount)
    }

    /// Returns the bit at `index` (0 is the least significant bit).
    public func bit(at index: Int) -> Bool {
        guard index >= 0 else { return false }
        let limbIndex = index / 64
        guard limbIndex < limbs.count else { return false }
        return (limbs[limbIndex] >> UInt64(index % 64)) & 1 == 1
    }

    /// Big-endian bytes without leading zero bytes. Zero encodes as empty data.
    public var minimalBigEndianBytes: Data {
        guard !isZero else { return Data() }
        var bytes = [UInt8]()
        bytes.reserveCapacity(limbs.count * 8)
        for limb in limbs.reversed() {
            for shift in stride(from: 56, through: 0, by: -8) {
                bytes.append(UInt8(truncatingIfNeeded: limb >> UInt64(shift)))
            }
        }
        var start = 0
        while start < bytes.count - 1, bytes[start] == 0 {
            start += 1
        }
        return Data(bytes[start...])
    }

    /// Big-endian bytes left-padded with zeros to exactly `length` bytes.
    ///
    /// - Precondition: `length` is at least the value's minimal byte length.
    public func bigEndianBytes(paddedTo length: Int) -> Data {
        let minimal = minimalBigEndianBytes
        precondition(minimal.count <= length, "HAPBigUInt does not fit in \(length) bytes")
        if minimal.count == length { return minimal }
        return Data(repeating: 0, count: length - minimal.count) + minimal
    }

    public var description: String {
        guard let top = limbs.last else { return "0" }
        var result = String(top, radix: 16, uppercase: true)
        for limb in limbs.dropLast().reversed() {
            let hex = String(limb, radix: 16, uppercase: true)
            result += String(repeating: "0", count: 16 - hex.count) + hex
        }
        return result
    }

    // MARK: - Comparison

    public static func < (lhs: HAPBigUInt, rhs: HAPBigUInt) -> Bool {
        if lhs.limbs.count != rhs.limbs.count {
            return lhs.limbs.count < rhs.limbs.count
        }
        for index in stride(from: lhs.limbs.count - 1, through: 0, by: -1) where lhs.limbs[index] != rhs.limbs[index] {
            return lhs.limbs[index] < rhs.limbs[index]
        }
        return false
    }

    // MARK: - Addition and subtraction

    public func adding(_ other: HAPBigUInt) -> HAPBigUInt {
        let count = max(limbs.count, other.limbs.count)
        var result = [UInt64](repeating: 0, count: count + 1)
        var carry: UInt64 = 0
        for index in 0..<count {
            let a = index < limbs.count ? limbs[index] : 0
            let b = index < other.limbs.count ? other.limbs[index] : 0
            let sum = UInt128(a) + UInt128(b) + UInt128(carry)
            result[index] = UInt64(truncatingIfNeeded: sum)
            carry = UInt64(truncatingIfNeeded: sum >> 64)
        }
        result[count] = carry
        return HAPBigUInt(limbs: result)
    }

    /// - Precondition: `self >= other`.
    public func subtracting(_ other: HAPBigUInt) -> HAPBigUInt {
        precondition(self >= other, "HAPBigUInt subtraction underflow")
        var result = [UInt64](repeating: 0, count: limbs.count)
        var borrow: UInt64 = 0
        for index in 0..<limbs.count {
            let a = limbs[index]
            let b = index < other.limbs.count ? other.limbs[index] : 0
            let (partial, overflow1) = a.subtractingReportingOverflow(b)
            let (difference, overflow2) = partial.subtractingReportingOverflow(borrow)
            result[index] = difference
            borrow = (overflow1 || overflow2) ? 1 : 0
        }
        return HAPBigUInt(limbs: result)
    }

    // MARK: - Multiplication

    public func multiplied(by other: HAPBigUInt) -> HAPBigUInt {
        guard !isZero, !other.isZero else { return HAPBigUInt() }
        let a = limbs
        let b = other.limbs
        var result = [UInt64](repeating: 0, count: a.count + b.count)
        for i in 0..<a.count {
            var carry: UInt128 = 0
            for j in 0..<b.count {
                let product = UInt128(a[i]) * UInt128(b[j]) + UInt128(result[i + j]) + carry
                result[i + j] = UInt64(truncatingIfNeeded: product)
                carry = product >> 64
            }
            var index = i + b.count
            while carry != 0, index < result.count {
                let sum = UInt128(result[index]) + carry
                result[index] = UInt64(truncatingIfNeeded: sum)
                carry = sum >> 64
                index += 1
            }
        }
        return HAPBigUInt(limbs: result)
    }

    // MARK: - Division

    /// Long division returning quotient and remainder.
    ///
    /// - Precondition: `divisor` is non-zero.
    public func quotientAndRemainder(dividingBy divisor: HAPBigUInt) -> (quotient: HAPBigUInt, remainder: HAPBigUInt) {
        precondition(!divisor.isZero, "HAPBigUInt division by zero")
        if self < divisor {
            return (HAPBigUInt(), self)
        }
        let bits = bitLength
        var quotient = [UInt64](repeating: 0, count: limbs.count)
        var remainder = HAPBigUInt()
        for bitIndex in stride(from: bits - 1, through: 0, by: -1) {
            remainder = remainder.adding(remainder)
            if bit(at: bitIndex) {
                remainder = remainder.adding(HAPBigUInt(1))
            }
            if remainder >= divisor {
                remainder = remainder.subtracting(divisor)
                quotient[bitIndex / 64] |= UInt64(1) << UInt64(bitIndex % 64)
            }
        }
        return (HAPBigUInt(limbs: quotient), remainder)
    }

    public func remainder(dividingBy divisor: HAPBigUInt) -> HAPBigUInt {
        quotientAndRemainder(dividingBy: divisor).remainder
    }
}

/// Montgomery modular arithmetic for an odd modulus.
///
/// All multiplications and exponentiations with the SRP-3072 modulus go through this type, which
/// keeps a single 384-byte modular exponentiation well under a millisecond on Apple silicon.
public struct HAPMontgomery: Sendable {
    public let modulus: HAPBigUInt
    private let modulusLimbs: [UInt64]
    private let negativeInverse: UInt64
    private let rSquared: HAPBigUInt

    /// Creates a Montgomery context for an odd modulus greater than 1.
    public init?(modulus: HAPBigUInt) {
        guard modulus.isOdd, modulus > HAPBigUInt(1) else { return nil }
        self.modulus = modulus
        self.modulusLimbs = modulus.limbs

        // negativeInverse = -modulus^(-1) mod 2^64 (Newton iteration).
        let n0 = modulus.limbs[0]
        var inverse: UInt64 = 1
        for _ in 0..<6 {
            inverse = inverse &* (2 &- n0 &* inverse)
        }
        self.negativeInverse = 0 &- inverse

        // rSquared = R^2 mod N, with R = 2^(64 * limbCount). Doubling 1 modulo N is cheap.
        let limbCount = modulus.limbs.count
        var value = HAPBigUInt(1)
        for _ in 0..<(2 * 64 * limbCount) {
            value = value.adding(value)
            if value >= modulus {
                value = value.subtracting(modulus)
            }
        }
        self.rSquared = value
    }

    /// Reduces a value into `0..<modulus`.
    public func reduce(_ value: HAPBigUInt) -> HAPBigUInt {
        value >= modulus ? value.remainder(dividingBy: modulus) : value
    }

    /// `(a + b) mod modulus` for values already reduced below the modulus.
    public func add(_ a: HAPBigUInt, _ b: HAPBigUInt) -> HAPBigUInt {
        let sum = a.adding(b)
        return sum >= modulus ? sum.subtracting(modulus) : sum
    }

    /// `(a - b) mod modulus`.
    public func subtract(_ a: HAPBigUInt, _ b: HAPBigUInt) -> HAPBigUInt {
        let left = reduce(a)
        let right = reduce(b)
        return left >= right ? left.subtracting(right) : left.adding(modulus).subtracting(right)
    }

    /// `a * b mod modulus`.
    public func multiply(_ a: HAPBigUInt, _ b: HAPBigUInt) -> HAPBigUInt {
        let left = reduce(a)
        let right = reduce(b)
        let leftMont = montgomeryMultiply(lhsLimbs: left.limbs, rhsLimbs: rSquared.limbs)
        return montgomeryMultiply(lhsLimbs: leftMont.limbs, rhsLimbs: right.limbs)
    }

    /// `base^exponent mod modulus` (square-and-multiply in the Montgomery domain).
    public func power(_ base: HAPBigUInt, _ exponent: HAPBigUInt) -> HAPBigUInt {
        if exponent.isZero {
            return HAPBigUInt(1)
        }
        let reducedBase = reduce(base)
        let baseMont = montgomeryMultiply(lhsLimbs: reducedBase.limbs, rhsLimbs: rSquared.limbs)
        var resultMont = montgomeryMultiply(lhsLimbs: [1], rhsLimbs: rSquared.limbs)
        for bitIndex in stride(from: exponent.bitLength - 1, through: 0, by: -1) {
            resultMont = montgomeryMultiply(lhsLimbs: resultMont.limbs, rhsLimbs: resultMont.limbs)
            if exponent.bit(at: bitIndex) {
                resultMont = montgomeryMultiply(lhsLimbs: resultMont.limbs, rhsLimbs: baseMont.limbs)
            }
        }
        return montgomeryMultiply(lhsLimbs: resultMont.limbs, rhsLimbs: [1])
    }

    /// Returns `a * b * R^-1 mod N` for `a`, `b` in Montgomery form (or any values below 2R).
    ///
    /// Uses the 64x64 -> 128-bit multiply intrinsic with unsafe buffers. That keeps the hot loop
    /// roughly 2.5x faster in unoptimized (debug) builds than `UInt128` arithmetic while producing
    /// the same result.
    private func montgomeryMultiply(lhsLimbs: [UInt64], rhsLimbs: [UInt64]) -> HAPBigUInt {
        let k = modulusLimbs.count
        let lhsCount = min(lhsLimbs.count, k)
        let rhsCount = min(rhsLimbs.count, k)

        return lhsLimbs.withUnsafeBufferPointer { lhsPointer in
            rhsLimbs.withUnsafeBufferPointer { rhsPointer in
                modulusLimbs.withUnsafeBufferPointer { modulusPointer in
                    let product = UnsafeMutablePointer<UInt64>.allocate(capacity: 2 * k + 1)
                    defer { product.deallocate() }
                    product.initialize(repeating: 0, count: 2 * k + 1)

                    // Schoolbook product T = lhs * rhs (2k limbs).
                    for i in 0..<lhsCount {
                        let left = lhsPointer[i]
                        var carry: UInt64 = 0
                        for j in 0..<rhsCount {
                            let (high, low) = left.multipliedFullWidth(by: rhsPointer[j])
                            let (partial, overflow1) = product[i + j].addingReportingOverflow(low)
                            let (sum, overflow2) = partial.addingReportingOverflow(carry)
                            product[i + j] = sum
                            carry = high &+ (overflow1 ? 1 : 0) &+ (overflow2 ? 1 : 0)
                        }
                        var index = i + rhsCount
                        while carry != 0 {
                            let (sum, overflow) = product[index].addingReportingOverflow(carry)
                            product[index] = sum
                            carry = overflow ? 1 : 0
                            index += 1
                        }
                    }

                    // Montgomery reduction: for i in 0..<k, add m * N * 2^(64i) with
                    // m = T[i] * (-N^-1) mod 2^64. After the loop the low k limbs are zero.
                    for i in 0..<k {
                        let factor = product[i] &* negativeInverse
                        if factor == 0 { continue }
                        var carry: UInt64 = 0
                        for j in 0..<k {
                            let (high, low) = factor.multipliedFullWidth(by: modulusPointer[j])
                            let (partial, overflow1) = product[i + j].addingReportingOverflow(low)
                            let (sum, overflow2) = partial.addingReportingOverflow(carry)
                            product[i + j] = sum
                            carry = high &+ (overflow1 ? 1 : 0) &+ (overflow2 ? 1 : 0)
                        }
                        var index = i + k
                        while carry != 0 {
                            let (sum, overflow) = product[index].addingReportingOverflow(carry)
                            product[index] = sum
                            carry = overflow ? 1 : 0
                            index += 1
                        }
                    }

                    let highLimbs = Array(UnsafeBufferPointer(start: product + k, count: k + 1))
                    let remainder = highLimbs.withUnsafeBufferPointer { buffer in
                        var result = HAPBigUInt(limbs: Array(buffer))
                        if result >= modulus {
                            result = result.subtracting(modulus)
                        }
                        return result
                    }
                    product.deinitialize(count: 2 * k + 1)
                    return remainder
                }
            }
        }
    }
}
