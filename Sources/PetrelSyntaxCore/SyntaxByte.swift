//
//  SyntaxByte.swift
//
//  Shared ASCII byte classification helpers, zero-copy Span<UInt8> bridge,
//  and SyntaxFailure type used by both Petrel runtime types and
//  PetrelMacrosPlugin compile-time literal validators.
//

import Foundation

// MARK: - Byte classes

public enum SyntaxByte {
    public static let percent: UInt8 = 0x25
    public static let plus: UInt8 = 0x2B
    public static let hyphen: UInt8 = 0x2D
    public static let dot: UInt8 = 0x2E
    public static let slash: UInt8 = 0x2F
    public static let colon: UInt8 = 0x3A
    public static let equals: UInt8 = 0x3D
    public static let underscore: UInt8 = 0x5F
    public static let tilde: UInt8 = 0x7E

    // 128-bit ASCII lookup masks (lo = 0x00...0x3F, hi = 0x40...0x7F).
    public static let alnumLo: UInt64 = 0x03FF_0000_0000_0000
    public static let alnumHi: UInt64 = 0x07FF_FFFE_07FF_FFFE

    public static let didBodyNoColLo: UInt64 = 0x03FF_6020_0000_0000
    public static let didBodyNoColHi: UInt64 = 0x07FF_FFFE_87FF_FFFE

    public static let handleLowLo: UInt64 = 0x03FF_2000_0000_0000
    public static let handleLowHi: UInt64 = 0x07FF_FFFE_0000_0000

    public static let nsidCharLo: UInt64 = 0x03FF_2000_0000_0000
    public static let nsidCharHi: UInt64 = 0x07FF_FFFE_07FF_FFFE

    public static let rkeyCharLo: UInt64 = 0x07FF_6000_0000_0000
    public static let rkeyCharHi: UInt64 = 0x47FF_FFFE_87FF_FFFE

    public static let cidCharLo: UInt64 = 0x23FF_0800_0000_0000
    public static let cidCharHi: UInt64 = 0x07FF_FFFE_07FF_FFFE

    public static let uriSchemeLo: UInt64 = 0x03FF_6800_0000_0000
    public static let uriSchemeHi: UInt64 = 0x07FF_FFFE_07FF_FFFE

    @inline(__always)
    @inlinable
    public static func matchesMask(_ byte: UInt8, lo: UInt64, hi: UInt64) -> Bool {
        if byte >= 128 { return false }
        let mask = byte < 64 ? lo : hi
        return (mask & (1 &<< UInt64(byte & 63))) != 0
    }

    @inline(__always)
    @inlinable
    public static func loadSIMD16(_ base: UnsafePointer<UInt8>, at offset: Int) -> SIMD16<UInt8> {
        UnsafeRawPointer(base).loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self)
    }

    @inline(__always)
    @inlinable
    public static func isLowerOrDigit16(_ vec: SIMD16<UInt8>) -> Bool {
        // Vector-by-vector comparisons + SIMD2<UInt64> reduction avoid Swift's scalar-RHS loop
        // and out-of-line SIMD.max() call, compiling to pure 12-instruction ARM64 NEON.
        let lower = (vec &- SIMD16<UInt8>(repeating: 0x61)) .<= SIMD16<UInt8>(repeating: 25)
        let digit = (vec &- SIMD16<UInt8>(repeating: 0x30)) .<= SIMD16<UInt8>(repeating: 9)
        let m = unsafeBitCast(lower .| digit, to: SIMD2<UInt64>.self)
        return (m[0] & m[1]) == ~UInt64(0)
    }

    @inline(__always)
    @inlinable
    public static func isAlnum16(_ vec: SIMD16<UInt8>) -> Bool {
        let alpha = ((vec | SIMD16<UInt8>(repeating: 0x20)) &- SIMD16<UInt8>(repeating: 0x61)) .<= SIMD16<UInt8>(repeating: 25)
        let digit = (vec &- SIMD16<UInt8>(repeating: 0x30)) .<= SIMD16<UInt8>(repeating: 9)
        let m = unsafeBitCast(alpha .| digit, to: SIMD2<UInt64>.self)
        return (m[0] & m[1]) == ~UInt64(0)
    }

    @inline(__always)
    @inlinable
    public static func isURIPrintableASCII16(_ vec: SIMD16<UInt8>) -> Bool {
        let ok = (vec &- SIMD16<UInt8>(repeating: 0x21)) .< SIMD16<UInt8>(repeating: 0x5E)
        let m = unsafeBitCast(ok, to: SIMD2<UInt64>.self)
        return (m[0] & m[1]) == ~UInt64(0)
    }

    @inline(__always)
    @inlinable
    public static func isLower(_ byte: UInt8) -> Bool {
        (byte &- 0x61) <= 25
    }

    @inline(__always)
    @inlinable
    public static func isUpper(_ byte: UInt8) -> Bool {
        (byte &- 0x41) <= 25
    }

    @inline(__always)
    @inlinable
    public static func isAlpha(_ byte: UInt8) -> Bool {
        ((byte | 0x20) &- 0x61) <= 25
    }

    @inline(__always)
    @inlinable
    public static func isDigit(_ byte: UInt8) -> Bool {
        (byte &- 0x30) <= 9
    }

    @inline(__always)
    @inlinable
    public static func isAlphanumeric(_ byte: UInt8) -> Bool {
        matchesMask(byte, lo: alnumLo, hi: alnumHi)
    }
}

/// Runs `body` over the UTF-8 bytes of `string` as a zero-copy `Span<UInt8>`
/// with zero heap allocations for both small inline strings (`<= 15` bytes) and
/// large contiguous native UTF-8 strings.
@inline(__always)
@inlinable
public func withSyntaxSpan<Result>(
    _ string: borrowing String,
    _ body: (Span<UInt8>) throws -> Result
) rethrows -> Result {
    if let result = try string.utf8.withContiguousStorageIfAvailable({ buf in
        try body(Span(_unsafeElements: buf))
    }) {
        return result
    }
    var owned = copy string
    return try owned.withUTF8 { buf in
        try body(Span(_unsafeElements: buf))
    }
}

/// Runs `body` over the UTF-8 bytes of `string` with zero heap allocations
/// for both small inline strings (`<= 15` bytes) and large native strings.
@inline(__always)
@inlinable
public func withSyntaxBytes<Result>(
    _ string: borrowing String,
    _ body: (UnsafeBufferPointer<UInt8>) throws -> Result
) rethrows -> Result {
    if let result = try string.utf8.withContiguousStorageIfAvailable(body) {
        return result
    }
    var owned = copy string
    return try owned.withUTF8(body)
}

/// Quotes an input for an error message, shortened so that an 8 KB rejected
/// value does not end up verbatim in logs.
public func syntaxExcerpt(_ input: String) -> String {
    let limit = 80
    guard input.count > limit else { return "\"\(input)\"" }
    return "\"\(input.prefix(limit))…\" (\(input.utf8.count) bytes)"
}

/// A validation failure carrying its reason; expressible by a string literal
/// (with interpolation) so scanners can write `.failure("reason")`.
public struct SyntaxFailure: Error, Equatable, Sendable, ExpressibleByStringInterpolation {
    public let reason: String

    public init(stringLiteral value: String) {
        reason = value
    }

    public init(_ reason: String) {
        self.reason = reason
    }
}
