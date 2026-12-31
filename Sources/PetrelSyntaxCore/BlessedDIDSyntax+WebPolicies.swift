//
//  BlessedDIDSyntax+WebPolicies.swift
//
//  Account, service-auth `did:web` policy implementations and shared ASCII
//  byte helpers for `BlessedDIDSyntax`.
//

import Foundation

extension BlessedDIDSyntax {
    // MARK: - Policy: atprotoAccount

    static func validateAccountWebDIDIdentifier(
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
                  let port = Int(portText), (1 ... 65535).contains(port)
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

    static func validateServiceAuthWebDIDIdentifier(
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

    // MARK: - Byte helpers

    static func isASCIIEqualCaseInsensitive(_ value: String, _ literal: StaticString) -> Bool {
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

    static func hasBytePrefix(_ value: String, _ literal: StaticString) -> Bool {
        withSyntaxSpan(value) { bytes in
            let len = literal.utf8CodeUnitCount
            guard bytes.count >= len else { return false }
            let ptr = literal.utf8Start
            for i in 0 ..< len where bytes[i] != ptr[i] {
                return false
            }
            return true
        }
    }

    static func isByteEqual(_ slice: ArraySlice<UInt8>, _ literal: StaticString) -> Bool {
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

    static func hasBytePrefix(_ slice: ArraySlice<UInt8>, _ literal: StaticString) -> Bool {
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

    static func containsByteSequence(_ slice: ArraySlice<UInt8>, _ literal: StaticString) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard len > 0, slice.count >= len else { return false }
        let ptr = literal.utf8Start
        let lastStart = slice.endIndex - len
        var pos = slice.startIndex
        while pos <= lastStart {
            var matched = true
            for i in 0 ..< len where slice[pos + i] != ptr[i] {
                matched = false
                break
            }
            if matched { return true }
            pos += 1
        }
        return false
    }
}
