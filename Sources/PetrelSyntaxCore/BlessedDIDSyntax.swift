//
//  BlessedDIDSyntax.swift
//
//  Canonical ATProto blessed-DID (`did:plc`, `did:web`) and reserved-TLD
//  validation shared across Petrel, PetrelPLC, PetrelCrypto, and
//  PetrelOAuthScopes with explicit policy modes.
//

import Foundation

/// Canonical ATProto blessed-DID (`did:plc`, `did:web`) and reserved-TLD
/// validation with explicit policy modes.
public enum BlessedDIDSyntax {
    /// The two DID methods blessed by AT Protocol.
    public enum AtprotoDIDMethod: Equatable, Sendable {
        case plc
        case web
    }

    /// Explicit policy modes for `did:web` validation across Petrel targets.
    ///
    /// Differences between ATProto account/handle resolution, service-auth
    /// token validation, and `@atproto/oauth-scopes` WHATWG URL compatibility
    /// are declared here as typed options rather than accidental divergences.
    public enum WebDIDPolicy: Equatable, Sendable {
        /// Strict ATProto account/handle host rules (used by `Petrel`
        /// `DID.isValidAtprotoDID` and `PetrelPLC` `AccountIdentifiers`):
        /// - No path segments (`:`).
        /// - Case-insensitive `%3A` port delimiter on case-insensitive
        ///   `localhost` only, port in `1...65535` (leading zeros permitted).
        /// - Non-localhost hosts must be valid ATProto handles (2+ labels,
        ///   TLD starts with ASCII letter, mixed-case ASCII allowed) and must
        ///   not end in a reserved TLD (``disallowedTLDs``).
        case atprotoAccount(allowLocalhost: Bool = true)

        /// Strict lowercase service-auth rules (used by `PetrelCrypto`
        /// `ServiceAuthSyntax`):
        /// - No path segments (`:`).
        /// - Uppercase `%3A` port delimiter on exact lowercase `localhost`
        ///   only, port in `1...65535` with no leading zeros.
        /// - Non-localhost hosts must be lowercase DNS hostnames (`[a-z0-9-]`,
        ///   2+ labels, TLD starts with a lowercase letter); reserved TLDs are
        ///   not rejected.
        case serviceAuth

        /// WHATWG URL compatibility rules (used by `PetrelOAuthScopes`
        /// `AtprotoSyntax`, matching `@atproto/did`'s `isAtprotoDidWeb`):
        /// - Requires DID Core MSID syntax (uppercase `%XX` hex escapes, no
        ///   trailing `:`).
        /// - No path segments (`:`).
        /// - Uppercase `%3A` port delimiter on exact lowercase `localhost`
        ///   only, port empty or `0...65535` (leading zeros permitted).
        /// - Percent-decoded ASCII host validated against WHATWG forbidden
        ///   domain code points, RFC 3492 Punycode `xn--` labels, and WHATWG
        ///   IPv4 address rules; reserved TLDs are not rejected.
        case oauthScopeWHATWG
    }

    /// Structured failure reasons for `did:web` validation.
    public enum WebDIDFailure: Error, Equatable, Sendable {
        case invalidSyntax
        case pathNotAllowed
        case invalidPort
        case portNotAllowed
        case localhostNotAllowed
        case invalidHost
        case disallowedTLD
    }

    // MARK: - Reserved TLDs

    /// Registration-time reserved top-level domains that ATProto handles and
    /// strict `did:web` account hosts may not use (matches `@atproto/syntax`
    /// `DISALLOWED_TLDS`). Note: `.test` is intentionally permitted.
    public static let disallowedTLDs: Set<String> = [
        ".alt", ".arpa", ".example", ".internal", ".invalid", ".local", ".localhost", ".onion",
    ]

    /// Whether `hostname` does not end with one of ``disallowedTLDs``.
    ///
    /// - Parameters:
    ///   - hostname: The handle or hostname to check.
    ///   - caseInsensitive: Pass `false` for exact upstream `@atproto/syntax`
    ///     `isValidTld` parity (which checks lowercase suffixes without
    ///     lowercasing input), or `true` for case-insensitive host checks.
    @inlinable
    public static func isValidTLD(_ hostname: String, caseInsensitive: Bool = false) -> Bool {
        withSyntaxSpan(hostname) { bytes in
            isValidTLDBytes(bytes, caseInsensitive: caseInsensitive)
        }
    }

    /// Allocation-free byte check for ``isValidTLD(_:caseInsensitive:)``.
    @inlinable
    public static func isValidTLDBytes(_ bytes: Span<UInt8>, caseInsensitive: Bool = false) -> Bool {
        let count = bytes.count
        guard count >= 4 else { return true }
        // Find the last '.' in the trailing 10 bytes (longest suffix is ".localhost", 10 bytes).
        let searchStart = count > 10 ? count &- 10 : 0
        var dotIndex = -1
        var i = count &- 1
        while i >= searchStart {
            if bytes[i] == SyntaxByte.dot {
                dotIndex = i
                break
            }
            i &-= 1
        }
        guard dotIndex >= 0 else { return true }
        let tldStart = dotIndex &+ 1
        let tldLen = count &- tldStart

        @inline(__always)
        func eq(_ literal: StaticString) -> Bool {
            guard tldLen == literal.utf8CodeUnitCount else { return false }
            let ptr = literal.utf8Start
            for j in 0 ..< tldLen {
                var b = bytes[tldStart &+ j]
                if caseInsensitive, SyntaxByte.isUpper(b) {
                    b &+= 0x20
                }
                if b != ptr[j] { return false }
            }
            return true
        }

        switch tldLen {
        case 3:
            return !eq("alt")
        case 4:
            return !eq("arpa")
        case 5:
            return !eq("local") && !eq("onion")
        case 7:
            return !eq("example") && !eq("invalid")
        case 8:
            return !eq("internal")
        case 9:
            return !eq("localhost")
        default:
            return true
        }
    }

    // MARK: - did:plc

    /// Whether `bytes` is a valid 24-character lowercase base32 `did:plc`
    /// method-specific identifier (`[a-z2-7]{24}`).
    @inlinable
    public static func isValidPLCIdentifierBytes(_ bytes: Span<UInt8>) -> Bool {
        guard bytes.count == 24 else { return false }
        for i in 0 ..< 24 {
            let b = bytes[i]
            guard SyntaxByte.isLower(b) || (b >= 0x32 && b <= 0x37) else {
                return false
            }
        }
        return true
    }

    /// Whether `bytes` is a valid `did:plc:` DID (32 bytes: `did:plc:` +
    /// 24 base32 characters `[a-z2-7]`).
    @inlinable
    public static func isValidDIDPlcBytes(_ bytes: Span<UInt8>) -> Bool {
        guard bytes.count == 32,
              bytes[0] == 0x64, bytes[1] == 0x69, bytes[2] == 0x64, bytes[3] == 0x3A,
              bytes[4] == 0x70, bytes[5] == 0x6C, bytes[6] == 0x63, bytes[7] == 0x3A
        else {
            return false
        }
        return isValidPLCIdentifierBytes(bytes.extracting(8 ..< 32))
    }

    /// Whether `did` is a valid `did:plc:` DID.
    @inlinable
    public static func isValidDIDPlc(_ did: String) -> Bool {
        withSyntaxSpan(did) { isValidDIDPlcBytes($0) }
    }

    // MARK: - Blessed ATProto DIDs

    /// Returns the blessed ATProto DID method (`.plc` or `.web`) if `did` is
    /// valid under `webPolicy`, or `nil` otherwise.
    public static func atprotoDIDMethod(
        _ did: String,
        webPolicy: WebDIDPolicy = .atprotoAccount()
    ) -> AtprotoDIDMethod? {
        if isValidDIDPlc(did) {
            return .plc
        }
        if isValidWebDID(did, policy: webPolicy) {
            return .web
        }
        return nil
    }

    /// Whether `did` is a valid ATProto `did:plc` or `did:web` under `webPolicy`.
    @inlinable
    public static func isValidAtprotoDID(
        _ did: String,
        webPolicy: WebDIDPolicy = .atprotoAccount()
    ) -> Bool {
        atprotoDIDMethod(did, webPolicy: webPolicy) != nil
    }

    // MARK: - did:web

    /// Whether `did` is a valid `did:web:` DID under `policy`.
    @inlinable
    public static func isValidWebDID(
        _ did: String,
        policy: WebDIDPolicy = .atprotoAccount()
    ) -> Bool {
        if case .success = validateWebDID(did, policy: policy) {
            return true
        }
        return false
    }

    /// Validates a full `did:web:` DID string under `policy`.
    public static func validateWebDID(
        _ did: String,
        policy: WebDIDPolicy = .atprotoAccount()
    ) -> Result<Void, WebDIDFailure> {
        switch policy {
        case .atprotoAccount, .serviceAuth:
            guard ATProtoSyntax.isValidDID(did), did.hasPrefix("did:web:") else {
                return .failure(.invalidSyntax)
            }
            return validateWebDIDIdentifier(String(did.dropFirst(8)), policy: policy)

        case .oauthScopeWHATWG:
            guard hasBytePrefix(did, "did:web:") else {
                return .failure(.invalidSyntax)
            }
            return validateWebDIDIdentifier(String(did.dropFirst(8)), policy: policy)
        }
    }

    /// Validates the method-specific identifier of a `did:web:` DID (the
    /// substring after `did:web:`) under `policy`.
    public static func validateWebDIDIdentifier(
        _ identifier: String,
        policy: WebDIDPolicy = .atprotoAccount()
    ) -> Result<Void, WebDIDFailure> {
        switch policy {
        case let .atprotoAccount(allowLocalhost):
            return validateAccountWebDIDIdentifier(identifier, allowLocalhost: allowLocalhost)
        case .serviceAuth:
            return validateServiceAuthWebDIDIdentifier(identifier)
        case .oauthScopeWHATWG:
            return validateOAuthScopeWHATWGWebDIDIdentifier(identifier)
        }
    }

    // MARK: - Policy: atprotoAccount

    private static func validateAccountWebDIDIdentifier(
        _ identifier: String,
        allowLocalhost: Bool
    ) -> Result<Void, WebDIDFailure> {
        guard !identifier.isEmpty, !identifier.contains(":") else {
            return .failure(.pathNotAllowed)
        }

        var host = identifier
        var hasPort = false
        if let escape = identifier.range(of: "%3A", options: .caseInsensitive) {
            let portText = identifier[escape.upperBound...]
            guard !portText.isEmpty,
                  portText.utf8.allSatisfy(SyntaxByte.isDigit),
                  let port = Int(portText), (1 ... 65_535).contains(port)
            else {
                return .failure(.invalidPort)
            }
            host = String(identifier[..<escape.lowerBound])
            hasPort = true
        }

        if isASCIIEqualCaseInsensitive(host, "localhost") {
            return allowLocalhost ? .success(()) : .failure(.localhostNotAllowed)
        }

        // A port is only allowed on localhost.
        guard !hasPort else {
            return .failure(.portNotAllowed)
        }

        guard ATProtoSyntax.isValidHandle(host) else {
            return .failure(.invalidHost)
        }

        guard isValidTLD(host, caseInsensitive: true) else {
            return .failure(.disallowedTLD)
        }

        return .success(())
    }

    // MARK: - Policy: serviceAuth

    private static func validateServiceAuthWebDIDIdentifier(
        _ identifier: String
    ) -> Result<Void, WebDIDFailure> {
        // Path-based did:web (further `:` segments) is not supported in atproto.
        guard !identifier.isEmpty, !identifier.contains(":") else {
            return .failure(.pathNotAllowed)
        }
        let pieces = identifier.components(separatedBy: "%3A")
        guard (1 ... 2).contains(pieces.count), !pieces[0].contains("%") else {
            return .failure(.invalidHost)
        }
        let host = pieces[0]
        if pieces.count == 2 {
            // Ports are allowed for exact lowercase localhost only, with no leading zeros.
            guard host == "localhost" else {
                return .failure(.portNotAllowed)
            }
            let port = pieces[1]
            guard !port.isEmpty,
                  port.utf8.allSatisfy(SyntaxByte.isDigit),
                  port.count == 1 || port.first != "0",
                  let number = UInt16(port), number > 0
            else {
                return .failure(.invalidPort)
            }
            return .success(())
        }
        if host == "localhost" {
            return .success(())
        }
        // Lowercase hostname: valid ATProto handle with no uppercase ASCII letters.
        let validLowercaseHostname = withSyntaxSpan(host) { bytes -> Bool in
            switch ATProtoSyntax.validateHandleBytes(bytes) {
            case let .success(hasUpper):
                return !hasUpper
            case .failure:
                return false
            }
        }
        return validLowercaseHostname ? .success(()) : .failure(.invalidHost)
    }

    // MARK: - Policy: oauthScopeWHATWG

    /// Validates a `did:web` method-specific identifier with exact parity to
    /// `@atproto/did`'s `isAtprotoDidWeb` (`packages/did/src/atproto.ts:74-88`)
    /// and `isDidWeb` (`packages/did/src/methods/web.ts:10-23, 68-83`).
    private static func validateOAuthScopeWHATWGWebDIDIdentifier(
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
        let hostEnd = msid.firstIndex(of: SyntaxByte.colon) ?? msid.endIndex
        // `%3A` -> ":" splits the authority into host and port. A second
        // occurrence leaves a `:` inside the port, which is not a digit.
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

        let encodedHost: ArraySlice<UInt8>
        if let colon = authority.firstIndex(of: SyntaxByte.colon) {
            let port = authority[(colon + 1)...]
            guard port.allSatisfy(SyntaxByte.isDigit) else { return false }
            var value = 0
            for digit in port {
                value = value * 10 + Int(digit - 0x30)
                guard value <= 65_535 else { return false }
            }
            encodedHost = authority[..<colon]
        } else {
            encodedHost = authority[...]
        }

        // Percent-decode. `isDIDCoreMSID` already established that every `%`
        // is followed by two hexadecimal digits.
        var host: [UInt8] = []
        var j = encodedHost.startIndex
        while j < encodedHost.endIndex {
            if encodedHost[j] == SyntaxByte.percent,
               let high = hexValue(encodedHost[j + 1]),
               let low = hexValue(encodedHost[j + 2])
            {
                host.append(high << 4 | low)
                j += 3
            } else {
                host.append(encodedHost[j])
                j += 1
            }
        }

        guard !host.isEmpty, host.allSatisfy({ $0 < 0x80 && !isForbiddenDomainCodePoint($0) }) else {
            return false
        }
        let labels = host.map { SyntaxByte.isUpper($0) ? $0 + 0x20 : $0 }
            .split(separator: SyntaxByte.dot, omittingEmptySubsequences: false)
        guard labels.allSatisfy(isAcceptableDomainLabel) else { return false }
        if endsInANumber(labels) {
            return isIPv4Address(labels)
        }
        return true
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
        let base = 36, tMin = 1, tMax = 26, skew = 38, damp = 700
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
            var weight = 1
            var k = base
            while true {
                guard position < rest.endIndex else { return nil }
                let byte = rest[position]
                position += 1
                let digit: Int
                switch byte {
                case 0x61 ... 0x7A: digit = Int(byte - 0x61)
                case 0x30 ... 0x39: digit = Int(byte - 0x30) + 26
                default: return nil
                }
                guard digit <= (Int(Int32.max) - i) / weight else { return nil }
                i += digit * weight
                let threshold = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias)
                if digit < threshold { break }
                guard weight <= Int(Int32.max) / (base - threshold) else { return nil }
                weight *= base - threshold
                k += base
            }
            let count = output.count + 1
            // Bias adaptation, RFC 3492 section 6.1.
            var delta = oldI == 0 ? (i - oldI) / damp : (i - oldI) / 2
            delta += delta / count
            var adapted = 0
            while delta > ((base - tMin) * tMax) / 2 {
                delta /= base - tMin
                adapted += base
            }
            bias = adapted + (base - tMin + 1) * delta / (delta + skew)

            guard i / count <= Int(Int32.max) - n else { return nil }
            n += i / count
            i %= count
            guard n <= 0x10FFFF else { return nil }
            output.insert(UInt32(n), at: i)
            i += 1
        }
        var scalars: [Unicode.Scalar] = []
        scalars.reserveCapacity(output.count)
        for value in output {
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
        if digits.count >= 2, digits.first == 0x30,
           digits.dropFirst().first == 0x78 || digits.dropFirst().first == 0x58
        {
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

    // MARK: - Byte helpers

    private static func isASCIIEqualCaseInsensitive(_ value: String, _ literal: StaticString) -> Bool {
        withSyntaxSpan(value) { bytes in
            guard bytes.count == literal.utf8CodeUnitCount else { return false }
            let ptr = literal.utf8Start
            for i in 0 ..< bytes.count {
                var b = bytes[i]
                if SyntaxByte.isUpper(b) { b &+= 0x20 }
                if b != ptr[i] { return false }
            }
            return true
        }
    }

    private static func hasBytePrefix(_ value: String, _ literal: StaticString) -> Bool {
        withSyntaxSpan(value) { bytes in
            let len = literal.utf8CodeUnitCount
            guard bytes.count >= len else { return false }
            let ptr = literal.utf8Start
            for i in 0 ..< len {
                if bytes[i] != ptr[i] { return false }
            }
            return true
        }
    }

    private static func isByteEqual(_ slice: ArraySlice<UInt8>, _ literal: StaticString) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard slice.count == len else { return false }
        let ptr = literal.utf8Start
        var idx = slice.startIndex
        for i in 0 ..< len {
            if slice[idx] != ptr[i] { return false }
            idx += 1
        }
        return true
    }

    private static func hasBytePrefix(_ slice: ArraySlice<UInt8>, _ literal: StaticString) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard slice.count >= len else { return false }
        let ptr = literal.utf8Start
        var idx = slice.startIndex
        for i in 0 ..< len {
            if slice[idx] != ptr[i] { return false }
            idx += 1
        }
        return true
    }

    private static func containsByteSequence(_ slice: ArraySlice<UInt8>, _ literal: StaticString) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard len > 0, slice.count >= len else { return false }
        let ptr = literal.utf8Start
        let lastStart = slice.endIndex - len
        var pos = slice.startIndex
        while pos <= lastStart {
            var matched = true
            for i in 0 ..< len {
                if slice[pos + i] != ptr[i] {
                    matched = false
                    break
                }
            }
            if matched { return true }
            pos += 1
        }
        return false
    }
}
