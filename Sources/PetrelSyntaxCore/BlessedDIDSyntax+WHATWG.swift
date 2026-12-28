//
//  BlessedDIDSyntax+WHATWG.swift
//
//  WHATWG URL compatibility policy (`WebDIDPolicy.oauthScopeWHATWG`) for
//  `did:web` validation, matching `@atproto/did`'s `isAtprotoDidWeb`.
//

import Foundation

extension BlessedDIDSyntax {
    // MARK: - Policy: oauthScopeWHATWG

    /// Validates a `did:web` method-specific identifier with exact parity to
    /// `@atproto/did`'s `isAtprotoDidWeb` (`packages/did/src/atproto.ts:74-88`)
    /// and `isDidWeb` (`packages/did/src/methods/web.ts:10-23, 68-83`).
    static func validateOAuthScopeWHATWGWebDIDIdentifier(
        _ identifier: String
    ) -> Result<Void, WebDIDFailure> {
        let msid = Array(identifier.utf8)[...]
        guard !msid.isEmpty, msid.first != SyntaxByte.colon else {
            return .failure(.invalidSyntax)
        }
        guard isDIDCoreMSID(msid) else {
            return .failure(.invalidSyntax)
        }
        // Any `:` after `did:web:` starts a path, which atproto rejects.
        guard !msid.contains(SyntaxByte.colon) else {
            return .failure(.pathNotAllowed)
        }
        // A port (`%3A`) is allowed on exact lowercase `localhost` only.
        let isLocalhost = isByteEqual(msid, "localhost")
            || hasBytePrefix(msid, "localhost%3A")
        if !isLocalhost, containsByteSequence(msid, "%3A") {
            return .failure(.portNotAllowed)
        }
        return didWebURLCanParse(msid) ? .success(()) : .failure(.invalidHost)
    }

    /// `assertDidMsid` (`packages/did/src/did.ts:133-208`):
    /// `[A-Za-z0-9._-]`, `:` (not last), or `%` followed by two UPPERCASE hex digits.
    private static func isDIDCoreMSID(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard !bytes.isEmpty else { return false }
        var i = bytes.startIndex
        while i < bytes.endIndex {
            let c = bytes[i]
            if SyntaxByte.isAlphanumeric(c) || c == SyntaxByte.dot || c == SyntaxByte.underscore || c == SyntaxByte.hyphen {
                i += 1
            } else if c == SyntaxByte.colon {
                guard i != bytes.endIndex - 1 else { return false }
                i += 1
            } else if c == SyntaxByte.percent {
                guard i + 2 < bytes.endIndex,
                      isUppercaseHexDigit(bytes[i + 1]),
                      isUppercaseHexDigit(bytes[i + 2])
                else {
                    return false
                }
                i += 3
            } else {
                return false
            }
        }
        return true
    }

    private static func isUppercaseHexDigit(_ c: UInt8) -> Bool {
        (0x30 ... 0x39).contains(c) || (0x41 ... 0x46).contains(c)
    }

    /// Whether the URL `buildDidWebUrl` derives from a `did:web` identifier
    /// (`packages/did/src/methods/web.ts:68-83`) is one WHATWG `URL.canParse` accepts.
    private static func didWebURLCanParse(_ msid: ArraySlice<UInt8>) -> Bool {
        let authority = decodeAuthority(msid)
        guard let encodedHost = stripAndValidatePort(authority) else {
            return false
        }
        let host = percentDecodeASCII(encodedHost)
        guard !host.isEmpty, host.allSatisfy({ $0 < 0x80 && !isForbiddenDomainCodePoint($0) }) else {
            return false
        }
        let labels = host.map { SyntaxByte.isUpper($0) ? $0 + 0x20 : $0 }
            .split(separator: SyntaxByte.dot, omittingEmptySubsequences: false)
        guard labels.allSatisfy(isAcceptableDomainLabel) else { return false }
        return endsInANumber(labels) ? isIPv4Address(labels) : true
    }

    /// Replaces `%3A` with `:` up to the first path `:`.
    private static func decodeAuthority(_ msid: ArraySlice<UInt8>) -> [UInt8] {
        let hostEnd = msid.firstIndex(of: SyntaxByte.colon) ?? msid.endIndex
        var authority: [UInt8] = []
        var i = msid.startIndex
        while i < hostEnd {
            if msid[i] == SyntaxByte.percent, msid[i + 1] == 0x33, msid[i + 2] == 0x41 {
                authority.append(SyntaxByte.colon)
                i += 3
            } else {
                authority.append(msid[i])
                i += 1
            }
        }
        return authority
    }

    /// Validates an optional `:port` suffix (`0...65535` or empty) and returns the host slice.
    private static func stripAndValidatePort(_ authority: [UInt8]) -> ArraySlice<UInt8>? {
        guard let colon = authority.firstIndex(of: SyntaxByte.colon) else {
            return authority[...]
        }
        let port = authority[(colon + 1)...]
        guard port.allSatisfy(SyntaxByte.isDigit) else { return nil }
        var value = 0
        for digit in port {
            value = value * 10 + Int(digit - 0x30)
            guard value <= 65535 else { return nil }
        }
        return authority[..<colon]
    }

    /// Percent-decodes an encoded host slice whose `%XX` escapes were already validated.
    private static func percentDecodeASCII(_ encodedHost: ArraySlice<UInt8>) -> [UInt8] {
        var host: [UInt8] = []
        var j = encodedHost.startIndex
        while j < encodedHost.endIndex {
            if encodedHost[j] == SyntaxByte.percent, let decoded = decodedHexPair(encodedHost, at: j + 1) {
                host.append(decoded)
                j += 3
            } else {
                host.append(encodedHost[j])
                j += 1
            }
        }
        return host
    }

    private static func decodedHexPair(_ bytes: ArraySlice<UInt8>, at index: Int) -> UInt8? {
        guard let high = hexValue(bytes[index]), let low = hexValue(bytes[index + 1]) else {
            return nil
        }
        return high << 4 | low
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30 ... 0x39: byte - 0x30
        case 0x41 ... 0x46: byte - 0x41 + 10
        case 0x61 ... 0x66: byte - 0x61 + 10
        default: nil
        }
    }

    /// URL Standard, "forbidden domain code point", restricted to ASCII.
    private static func isForbiddenDomainCodePoint(_ c: UInt8) -> Bool {
        if c <= 0x20 || c == 0x7F { return true }
        switch c {
        case 0x23, 0x25, 0x2F, 0x3A, 0x3C, 0x3E, 0x3F, 0x40, 0x5B, 0x5C, 0x5D, 0x5E, 0x7C: return true
        default: return false
        }
    }

    /// A label is acceptable unless it claims to be Punycode and is not.
    private static func isAcceptableDomainLabel(_ label: ArraySlice<UInt8>) -> Bool {
        guard label.starts(with: Array("xn--".utf8)) else { return true }
        guard let scalars = decodePunycode(label.dropFirst(4)) else { return false }
        guard scalars.contains(where: { $0.value >= 0x80 }) else { return false }
        return scalars.allSatisfy { scalar in
            guard scalar.value >= 0x80 else { return true }
            switch scalar.properties.generalCategory {
            case .control, .unassigned, .privateUse, .surrogate,
                 .spaceSeparator, .lineSeparator, .paragraphSeparator:
                return false
            default:
                return true
            }
        }
    }

    /// RFC 3492 section 6.2. `nil` when the input is not well-formed Punycode.
    private static func decodePunycode(_ input: ArraySlice<UInt8>) -> [Unicode.Scalar]? {
        var output: [UInt32] = []
        var rest = input
        if let delimiter = input.lastIndex(of: SyntaxByte.hyphen) {
            output = input[..<delimiter].map(UInt32.init)
            rest = input[(delimiter + 1)...]
        }
        var n = 128, i = 0, bias = 72
        var position = rest.startIndex
        while position < rest.endIndex {
            let oldI = i
            guard let nextI = decodePunycodeDelta(rest, position: &position, initialI: i, bias: bias) else {
                return nil
            }
            i = nextI
            let count = output.count + 1
            bias = adaptPunycodeBias(delta: i - oldI, numPoints: count, firstTime: oldI == 0)
            guard i / count <= Int(Int32.max) - n else { return nil }
            n += i / count
            i %= count
            guard n <= 0x10FFFF else { return nil }
            output.insert(UInt32(n), at: i)
            i += 1
        }
        return buildUnicodeScalars(output)
    }

    private static func decodePunycodeDelta(
        _ rest: ArraySlice<UInt8>,
        position: inout Int,
        initialI: Int,
        bias: Int
    ) -> Int? {
        let base = 36, tMin = 1, tMax = 26
        var i = initialI
        var weight = 1
        var k = base
        while true {
            guard position < rest.endIndex, let digit = punycodeDigit(rest[position]) else {
                return nil
            }
            position += 1
            guard digit <= (Int(Int32.max) - i) / weight else { return nil }
            i += digit * weight
            let threshold = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias)
            if digit < threshold { return i }
            guard weight <= Int(Int32.max) / (base - threshold) else { return nil }
            weight *= base - threshold
            k += base
        }
    }

    private static func punycodeDigit(_ byte: UInt8) -> Int? {
        switch byte {
        case 0x61 ... 0x7A: Int(byte - 0x61)
        case 0x30 ... 0x39: Int(byte - 0x30) + 26
        default: nil
        }
    }

    /// Bias adaptation, RFC 3492 section 6.1.
    private static func adaptPunycodeBias(delta initialDelta: Int, numPoints: Int, firstTime: Bool) -> Int {
        let base = 36, tMin = 1, tMax = 26, skew = 38, damp = 700
        var delta = firstTime ? initialDelta / damp : initialDelta / 2
        delta += delta / numPoints
        var adapted = 0
        while delta > ((base - tMin) * tMax) / 2 {
            delta /= base - tMin
            adapted += base
        }
        return adapted + (base - tMin + 1) * delta / (delta + skew)
    }

    private static func buildUnicodeScalars(_ values: [UInt32]) -> [Unicode.Scalar]? {
        var scalars: [Unicode.Scalar] = []
        scalars.reserveCapacity(values.count)
        for value in values {
            guard let scalar = Unicode.Scalar(value) else { return nil }
            scalars.append(scalar)
        }
        return scalars
    }

    /// URL Standard, "ends in a number".
    private static func endsInANumber(_ labels: [ArraySlice<UInt8>]) -> Bool {
        var parts = labels
        if parts.last?.isEmpty == true {
            guard parts.count > 1 else { return false }
            parts.removeLast()
        }
        guard let last = parts.last else { return false }
        if !last.isEmpty, last.allSatisfy(SyntaxByte.isDigit) { return true }
        return parseIPv4Number(last) != nil
    }

    /// URL Standard, "IPv4 parser", reduced to success or failure.
    private static func isIPv4Address(_ labels: [ArraySlice<UInt8>]) -> Bool {
        var parts = labels
        if parts.last?.isEmpty == true { parts.removeLast() }
        guard parts.count <= 4 else { return false }
        var numbers: [UInt64] = []
        for part in parts {
            guard let number = parseIPv4Number(part) else { return false }
            numbers.append(number)
        }
        guard let last = numbers.last, numbers.dropLast().allSatisfy({ $0 <= 255 }) else { return false }
        var limit: UInt64 = 1
        for _ in 0 ..< (5 - numbers.count) {
            limit *= 256
        }
        return last < limit
    }

    /// URL Standard, "IPv4 number parser". Values too large to matter saturate.
    private static func parseIPv4Number(_ input: ArraySlice<UInt8>) -> UInt64? {
        guard !input.isEmpty else { return nil }
        var digits = input
        var radix: UInt64 = 10
        let secondByte = digits.count >= 2 ? digits[digits.index(after: digits.startIndex)] : nil
        if digits.first == 0x30, secondByte == 0x78 || secondByte == 0x58 {
            digits = digits.dropFirst(2)
            radix = 16
        } else if digits.count >= 2, digits.first == 0x30 {
            digits = digits.dropFirst(1)
            radix = 8
        }
        var value: UInt64 = 0
        for byte in digits {
            guard let digit = hexValue(byte), UInt64(digit) < radix else { return nil }
            value = min(value * radix + UInt64(digit), 1 << 40)
        }
        return value
    }
}
