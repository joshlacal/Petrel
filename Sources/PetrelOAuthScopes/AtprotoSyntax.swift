import PetrelSyntaxCore

/// AT Protocol identifier syntax used by the scope grammar.
///
/// Every predicate here is a port of the validator the reference
/// implementation's `@atproto/oauth-scopes` calls for the same parameter, so a
/// scope string is accepted or rejected for the same reason on both sides. They
/// operate on UTF-8 bytes; each accepts ASCII only, so byte offsets and the
/// reference implementation's UTF-16 offsets coincide on every accepted value.
public enum AtprotoSyntax {
    // MARK: - DID

    /// Whether `value` is a DID under the AT Protocol DID syntax
    /// (`packages/syntax/src/did.ts:51`): at most 2048 bytes and
    /// `^did:[a-z]+:[a-zA-Z0-9._:%-]*[a-zA-Z0-9._-]$`.
    ///
    /// This is the method-agnostic identifier grammar. It is not the predicate
    /// the scope grammar applies to an `aud` parameter; that one is
    /// ``isValidAtprotoDIDRefAbsolute(_:)``.
    public static func isValidDID(_ value: String) -> Bool {
        ATProtoSyntax.isValidDID(value)
    }

    private static let didPrefix: [UInt8] = Array("did:".utf8)

    /// `[a-zA-Z0-9._-]`
    private static func isDIDNameChar(_ c: UInt8) -> Bool {
        SyntaxByte.isAlphanumeric(c) || c == SyntaxByte.dot || c == SyntaxByte.underscore || c == SyntaxByte.hyphen
    }

    /// `isDid` of `@atproto/did` (`packages/did/src/did.ts:210-245`), the W3C
    /// DID Core grammar that DID references are checked against.
    ///
    /// It differs from ``isValidDID(_:)`` in three ways: the method name is
    /// `[a-z0-9]+`, a `%` must introduce two UPPERCASE hexadecimal digits
    /// (`did.ts:173-199`), and the only constraint on the final byte is that it
    /// is not `:`.
    static func isDIDCoreDID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count <= 2048, bytes.starts(with: didPrefix) else { return false }
        guard let separator = bytes[4...].firstIndex(of: 0x3A) else { return false }
        let method = bytes[4 ..< separator]
        guard !method.isEmpty, method.allSatisfy({ SyntaxByte.isLower($0) || SyntaxByte.isDigit($0) })
        else { return false }
        return isDIDCoreMSID(bytes[(separator + 1)...])
    }

    /// `assertDidMsid`, `packages/did/src/did.ts:133-208`.
    private static func isDIDCoreMSID(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard !bytes.isEmpty else { return false }
        var i = bytes.startIndex
        while i < bytes.endIndex {
            let c = bytes[i]
            if isDIDNameChar(c) {
                i += 1
            } else if c == 0x3A { // ":" — anywhere but last
                guard i != bytes.endIndex - 1 else { return false }
                i += 1
            } else if c == 0x25 { // "%" HEXDIG HEXDIG
                guard i + 2 < bytes.endIndex,
                      isUppercaseHexDigit(bytes[i + 1]), isUppercaseHexDigit(bytes[i + 2])
                else { return false }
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

    // MARK: - NSID

    /// Whether `value` is an NSID, as `isValidNsid` decides it
    /// (`packages/syntax/src/nsid.ts:164-180`): at most 317 bytes, at least
    /// three `.`-separated segments of 1 to 63 bytes, and
    ///
    ///  - the first segment starts with a letter;
    ///  - no segment but the last starts or ends with `-`;
    ///  - the last ("name") segment starts with a letter and contains letters
    ///    and digits only.
    ///
    /// Only the first and last segments may not start with a digit, so
    /// `com.9example.foo` is an NSID and `com.example.1foo` is not.
    public static func isValidNSID(_ value: String) -> Bool {
        ATProtoSyntax.isValidNSID(value)
    }

    // MARK: - Record key

    /// Whether `value` is a record key: 1 to 512 bytes of `[A-Za-z0-9._:~-]`,
    /// and neither `.` nor `..`.
    public static func isValidRecordKey(_ value: String) -> Bool {
        ATProtoSyntax.isValidRecordKey(value)
    }

    // MARK: - DID references

    /// Whether `value` is an absolute DID reference, `<did>#<fragment>`, for any
    /// DID method. Port of `isDidRefAbsolute`,
    /// `packages/did/src/did-ref.ts:11-18`:
    ///
    ///  1. exactly one `#` (`:14`, `:16`);
    ///  2. a non-empty fragment (`:15`);
    ///  3. the fragment is an RFC 3986 section 3.5 `fragment`
    ///     (`isFragment`, `packages/did/src/lib/uri.ts:5-59`);
    ///  4. the part before `#` is a DID Core DID (`isDid`,
    ///     `packages/did/src/did.ts:233-245`).
    public static func isValidDIDRefAbsolute(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard let hash = bytes.firstIndex(of: 0x23) else { return false }
        guard hash != bytes.count - 1 else { return false }
        guard !bytes[(hash + 1)...].contains(0x23) else { return false }
        guard isFragment(bytes, from: hash + 1, to: bytes.count) else { return false }
        return isDIDCoreDID(String(decoding: bytes[..<hash], as: UTF8.self))
    }

    /// Whether `value` is an absolute DID reference whose DID is one AT
    /// Protocol accepts: `did:plc` or `did:web`, followed by a mandatory
    /// non-empty fragment, as in `did:web:api.example.com#svc_appview`.
    ///
    /// This is the predicate the `aud` parameter of `rpc:` and `include:`
    /// scopes is validated with. Port of `isAtprotoDidRefAbsolute`,
    /// `packages/did/src/atproto.ts:230-235`, which is two independent checks:
    /// ``isValidDIDRefAbsolute(_:)`` on the whole value, then
    /// ``isValidAtprotoDID(_:)`` on the part before `#`.
    public static func isValidAtprotoDIDRefAbsolute(_ value: String) -> Bool {
        guard isValidDIDRefAbsolute(value) else { return false }
        let bytes = Array(value.utf8)
        guard let hash = bytes.firstIndex(of: 0x23) else { return false }
        return isValidAtprotoDID(String(decoding: bytes[..<hash], as: UTF8.self))
    }

    /// Whether `value` is a DID of a method AT Protocol accepts for identities:
    /// `did:plc`, or a `did:web` with no path and no port other than on
    /// `localhost`. Port of `isAtprotoDid`, `packages/did/src/atproto.ts:27-29`.
    public static func isValidAtprotoDID(_ value: String) -> Bool {
        BlessedDIDSyntax.isValidAtprotoDID(value, webPolicy: .oauthScopeWHATWG)
    }

    // MARK: - RFC 3986 fragment

    /// `isFragment`, `packages/did/src/lib/uri.ts:5-59`:
    /// `fragment = *( pchar / "/" / "?" )`. An empty range is a fragment here;
    /// a caller that requires a non-empty one checks that itself.
    static func isFragment(_ value: [UInt8], from start: Int, to end: Int) -> Bool {
        var i = start
        while i < end {
            switch value[i] {
            case 0x41 ... 0x5A, 0x61 ... 0x7A, 0x30 ... 0x39,
                 0x2D, 0x2E, 0x5F, 0x7E: // unreserved
                break
            case 0x21, 0x24, 0x26, 0x27, 0x28, 0x29,
                 0x2A, 0x2B, 0x2C, 0x3B, 0x3D: // sub-delims
                break
            case 0x3A, 0x40: // ":" "@"
                break
            case 0x2F, 0x3F: // "/" "?"
                break
            case 0x25: // "%" HEXDIG HEXDIG
                guard i + 2 < end, hexValue(value[i + 1]) != nil, hexValue(value[i + 2]) != nil else {
                    return false
                }
                i += 2
            default:
                return false
            }
            i += 1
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
}
