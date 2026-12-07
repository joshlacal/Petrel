import Foundation
@testable import Petrel
import Testing

/// SIMD16 leaf validators vs independent scalar reference implementations.
///
/// Each validator in `ATProtoSyntax` (and the AT-URI / language / datetime
/// validators built on the same byte scanners) takes a SIMD16 fast path once a
/// region reaches 16 bytes, with an overlapping tail load. These tests build
/// inputs at the 16-byte block boundaries (and at the same lengths *after* each
/// fixed prefix, so the SIMD region itself hits 15/16/17/…), then place every
/// boundary byte of the ASCII classes at every position and compare the
/// validator against a byte-by-byte scalar oracle written from the spec.
///
/// Language tags and datetimes have no independent scalar oracle here: their
/// mutations use bytes that are invalid at every position of those grammars, so
/// the expected answer is always "invalid".
@Suite("SIMD16 syntax validators vs scalar reference")
struct SyntaxSIMDDifferentialTests {
    static let lengths = [0, 1, 15, 16, 17, 31, 32, 33, 63, 64, 65]

    /// ASCII class-boundary bytes plus every structural punctuation byte the
    /// grammars care about.
    static let mutationBytes: [UInt8] = [
        0x00, 0x09, 0x20, 0x21, 0x22, 0x23, 0x25, 0x2B, 0x2D, 0x2E, 0x2F,
        0x30, 0x39, 0x3A, 0x3D, 0x3F, 0x40, 0x41, 0x5A, 0x5B, 0x5F, 0x60,
        0x61, 0x6A, 0x7A, 0x7B, 0x7E, 0x7F,
    ]

    // MARK: Scalar reference implementations

    enum Reference {
        static func isLower(_ b: UInt8) -> Bool {
            b >= 0x61 && b <= 0x7A
        }

        static func isUpper(_ b: UInt8) -> Bool {
            b >= 0x41 && b <= 0x5A
        }

        static func isAlpha(_ b: UInt8) -> Bool {
            isLower(b) || isUpper(b)
        }

        static func isDigit(_ b: UInt8) -> Bool {
            b >= 0x30 && b <= 0x39
        }

        static func isAlnum(_ b: UInt8) -> Bool {
            isAlpha(b) || isDigit(b)
        }

        /// `did:[a-z]+:[A-Za-z0-9._:%-]*[A-Za-z0-9._-]`, ≤ 2048.
        static func did(_ s: [UInt8]) -> Bool {
            guard s.count <= 2048, s.starts(with: Array("did:".utf8)) else { return false }
            var i = 4
            while i < s.count, isLower(s[i]) {
                i += 1
            }
            guard i > 4, i < s.count, s[i] == 0x3A else { return false }
            let body = s[(i + 1)...]
            guard let last = body.last else { return false }
            for b in body where !(isAlnum(b) || b == 0x2E || b == 0x5F || b == 0x3A || b == 0x25 || b == 0x2D) {
                return false
            }
            return last != 0x3A && last != 0x25
        }

        static func labels(_ s: [UInt8]) -> [ArraySlice<UInt8>] {
            s.split(separator: 0x2E, omittingEmptySubsequences: false)
        }

        static func handle(_ s: [UInt8]) -> Bool {
            guard !s.isEmpty, s.count <= 253 else { return false }
            let parts = labels(s)
            guard parts.count >= 2 else { return false }
            for label in parts {
                guard (1 ... 63).contains(label.count), label.first != 0x2D, label.last != 0x2D else { return false }
                for b in label where !(isAlnum(b) || b == 0x2D) {
                    return false
                }
            }
            return isAlpha(parts.last![parts.last!.startIndex])
        }

        static func nsid(_ s: [UInt8]) -> Bool {
            guard !s.isEmpty, s.count <= 317 else { return false }
            let parts = labels(s)
            guard parts.count >= 3 else { return false }
            for label in parts {
                guard (1 ... 63).contains(label.count), label.first != 0x2D, label.last != 0x2D else { return false }
                for b in label where !(isAlnum(b) || b == 0x2D) {
                    return false
                }
            }
            let name = parts.last!
            return isAlpha(s[0]) && isAlpha(name[name.startIndex]) && name.allSatisfy(isAlnum)
        }

        static func recordKey(_ s: [UInt8]) -> Bool {
            guard (1 ... 512).contains(s.count), s != [0x2E], s != [0x2E, 0x2E] else { return false }
            return s.allSatisfy { isAlnum($0) || [0x2E, 0x2D, 0x5F, 0x3A, 0x7E].contains($0) }
        }

        static let tidAlphabet = Array("234567abcdefghijklmnopqrstuvwxyz".utf8)

        static func tid(_ s: [UInt8]) -> Bool {
            s.count == 13 && s.allSatisfy(tidAlphabet.contains) && tidAlphabet.prefix(16).contains(s[0])
        }

        static func cid(_ s: [UInt8]) -> Bool {
            guard (8 ... 256).contains(s.count), s.allSatisfy({ isAlnum($0) || $0 == 0x2B || $0 == 0x3D }) else { return false }
            return !(s.count == 46 && s[0] == 0x51 && s[1] == 0x6D)
        }

        /// ASCII-only Lexicon `uri`: scheme, `:`, non-empty remainder (after an
        /// optional `//`) with no whitespace/control bytes, ≤ 8192.
        static func uri(_ s: [UInt8]) -> Bool {
            guard !s.isEmpty, s.count <= 8192, isAlpha(s[0]), let colon = s.firstIndex(of: 0x3A) else { return false }
            for b in s[1 ..< colon] where !(isAlnum(b) || b == 0x2B || b == 0x2D || b == 0x2E) {
                return false
            }
            var rest = s[(colon + 1)...]
            for b in rest where b <= 0x20 || b == 0x7F {
                return false
            }
            if rest.starts(with: [0x2F, 0x2F]) {
                rest = rest.dropFirst(2)
            }
            return !rest.isEmpty
        }

        /// Restricted AT-URI grammar: `at://AUTHORITY[/NSID[/RKEY]]`.
        static func atURI(_ s: [UInt8]) -> Bool {
            guard s.count <= 8192, s.starts(with: Array("at://".utf8)) else { return false }
            let parts = s[5...].split(separator: 0x2F, omittingEmptySubsequences: false).map(Array.init)
            guard (1 ... 3).contains(parts.count), did(parts[0]) || handle(parts[0]) else { return false }
            if parts.count >= 2, !nsid(parts[1]) {
                return false
            }
            if parts.count == 3, !recordKey(parts[2]) {
                return false
            }
            return true
        }
    }

    // MARK: Engine

    struct Case: Sendable {
        let name: String
        /// Fixed prefix whose length is added to each target length so the
        /// SIMD-scanned region itself lands on the block boundaries.
        let prefixLength: Int
        let generate: @Sendable (Int, inout DifferentialRNG) -> [UInt8]
        let validator: @Sendable (String) -> Bool
        let reference: @Sendable ([UInt8]) -> Bool
        /// First byte offset mutated (keeps a structural prefix intact).
        let mutateFrom: Int
    }

    static func randomBytes(_ count: Int, from alphabet: [UInt8], _ rng: inout DifferentialRNG) -> [UInt8] {
        (0 ..< max(0, count)).map { _ in alphabet[Int(rng.next() % UInt64(alphabet.count))] }
    }

    static let lowerDigit = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)
    static let alnum = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789".utf8)

    /// Dotted lowercase labels with a letter-first final label, sized to `count`.
    static func dotted(_ count: Int, _ rng: inout DifferentialRNG, letterFinalOnly: Bool) -> [UInt8] {
        var bytes = randomBytes(count, from: lowerDigit, &rng)
        var i = 7
        while i < count - 1 {
            bytes[i] = 0x2E
            i += 8
        }
        if count > 0 {
            let lastDot = bytes.lastIndex(of: 0x2E).map { $0 + 1 } ?? 0
            if lastDot < count {
                bytes[lastDot] = 0x78
            } // 'x'
            if letterFinalOnly {
                for j in lastDot ..< count where !Reference.isAlpha(bytes[j]) {
                    bytes[j] = 0x71 // 'q'
                }
            }
            bytes[0] = 0x63 // 'c'
        }
        return bytes
    }

    static let cases: [Case] = [
        Case(name: "DID", prefixLength: 8, generate: { n, rng in
            Array(Array("did:plc:".utf8).prefix(n)) + randomBytes(n - 8, from: lowerDigit, &rng)
        }, validator: { ATProtoSyntax.didFailure($0) == nil }, reference: Reference.did, mutateFrom: 0),
        Case(
            name: "handle",
            prefixLength: 0,
            generate: { n, rng in dotted(n, &rng, letterFinalOnly: false) },
            validator: { ATProtoSyntax.handleFailure($0) == nil },
            reference: Reference.handle,
            mutateFrom: 0
        ),
        Case(
            name: "NSID",
            prefixLength: 0,
            generate: { n, rng in dotted(n, &rng, letterFinalOnly: true) },
            validator: { ATProtoSyntax.nsidFailure($0) == nil },
            reference: Reference.nsid,
            mutateFrom: 0
        ),
        Case(
            name: "TID",
            prefixLength: 13,
            generate: { n, rng in
                n == 0 ? [] : [0x33] + randomBytes(n - 1, from: Reference.tidAlphabet, &rng)
            },
            validator: {
                if case .success = ATProtoSyntax.tidValue($0) {
                    true
                } else {
                    false
                }
            },
            reference: Reference.tid,
            mutateFrom: 0
        ),
        Case(
            name: "record key",
            prefixLength: 0,
            generate: { n, rng in randomBytes(n, from: alnum, &rng) },
            validator: { ATProtoSyntax.recordKeyFailure($0) == nil },
            reference: Reference.recordKey,
            mutateFrom: 0
        ),
        Case(name: "CID", prefixLength: 4, generate: { n, rng in
            Array(Array("bafy".utf8).prefix(n)) + randomBytes(n - 4, from: lowerDigit, &rng)
        }, validator: { ATProtoSyntax.cidFailure($0) == nil }, reference: Reference.cid, mutateFrom: 0),
        Case(name: "URI", prefixLength: 6, generate: { n, rng in
            Array(Array("https:".utf8).prefix(n)) + randomBytes(n - 6, from: alnum + Array("/.?=&%-_~".utf8), &rng)
        }, validator: { ATProtoSyntax.uriFailure($0) == nil }, reference: Reference.uri, mutateFrom: 0),
        Case(name: "AT-URI (DID authority)", prefixLength: 13, generate: { n, rng in
            Array(Array("at://did:plc:".utf8).prefix(n)) + randomBytes(n - 13, from: lowerDigit, &rng)
        }, validator: { ATProtocolURI.isValidATURI($0, grammar: .restricted) }, reference: Reference.atURI, mutateFrom: 5),
        Case(name: "AT-URI (record key)", prefixLength: 57, generate: { n, rng in
            Array(Array("at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/".utf8).prefix(n))
                + randomBytes(n - 57, from: alnum, &rng)
        }, validator: { ATProtocolURI.isValidATURI($0, grammar: .restricted) }, reference: Reference.atURI, mutateFrom: 5),
    ]

    static func string(_ bytes: [UInt8]) -> String {
        String(decoding: bytes, as: UTF8.self)
    }

    @Test(
        "validator == scalar reference at block boundaries with every invalid byte at every position",
        arguments: cases.indices
    )
    func boundaryMutations(_ index: Int) {
        let c = Self.cases[index]
        var rng = DifferentialRNG(seed: 0x5EED_0000 &+ UInt64(index))
        let targets = Set(Self.lengths + Self.lengths.map { $0 + c.prefixLength }).sorted()
        var validBases = 0
        for length in targets {
            let base = c.generate(length, &rng)
            #expect(base.count == length, "\(c.name): generator produced \(base.count) bytes for \(length)")
            let expected = c.reference(base)
            if expected {
                validBases += 1
            }
            #expect(c.validator(Self.string(base)) == expected, "\(c.name) base len \(length): \(Self.string(base))")
            for position in base.indices where position >= c.mutateFrom {
                for byte in Self.mutationBytes where byte != base[position] {
                    var mutated = base
                    mutated[position] = byte
                    let want = c.reference(mutated)
                    let got = c.validator(Self.string(mutated))
                    if got != want {
                        Issue.record("\(c.name) len \(length) pos \(position) byte 0x\(String(byte, radix: 16)): validator=\(got) reference=\(want) input=\(Self.string(mutated).debugDescription)")
                    }
                }
            }
        }
        #expect(validBases > 0, "\(c.name): no valid base strings were exercised")
    }

    @Test("validator == scalar reference on seeded random near-valid inputs", arguments: cases.indices)
    func seededRandom(_ index: Int) {
        let c = Self.cases[index]
        var rng = DifferentialRNG(seed: 0xC0FF_EE00 &+ UInt64(index))
        for _ in 0 ..< 3000 {
            let length = Int(rng.next() % 100)
            var bytes = c.generate(length, &rng)
            let flips = Int(rng.next() % 3)
            for _ in 0 ..< flips where bytes.count > c.mutateFrom {
                let pos = c.mutateFrom + Int(rng.next() % UInt64(bytes.count - c.mutateFrom))
                bytes[pos] = Self.mutationBytes[Int(rng.next() % UInt64(Self.mutationBytes.count))]
            }
            let want = c.reference(bytes)
            let got = c.validator(Self.string(bytes))
            if got != want {
                Issue.record("\(c.name) random: validator=\(got) reference=\(want) input=\(Self.string(bytes).debugDescription)")
            }
        }
    }

    // MARK: Language tags and datetimes (always-invalid mutations)

    /// Bytes that are invalid at every position of a BCP 47 language tag.
    static let languageInvalid: [UInt8] = [0x00, 0x09, 0x20, 0x21, 0x2E, 0x2F, 0x3A, 0x40, 0x5B, 0x5F, 0x60, 0x7B, 0x7E, 0x7F]
    /// Bytes that are invalid at every position of an atproto datetime.
    static let datetimeInvalid: [UInt8] = [0x00, 0x09, 0x20, 0x21, 0x2C, 0x2F, 0x40, 0x5F, 0x60, 0x61, 0x78, 0x7E, 0x7F]

    static func languageTag(_ length: Int, _ rng: inout DifferentialRNG) -> [UInt8]? {
        switch length {
        case 2: return Array("en".utf8)
        case 3: return Array("eng".utf8)
        case 5: return Array("en-US".utf8)
        case 6...:
            var bytes = Array("en-x".utf8)
            while bytes.count < length {
                let room = length - bytes.count - 1
                guard room >= 1 else {
                    // One byte left: lengthen the previous subtag if it has room, else restart it.
                    if let dash = bytes.lastIndex(of: 0x2D), bytes.count - dash - 1 < 8 {
                        bytes.append(0x7A)
                    } else {
                        return nil
                    }
                    continue
                }
                bytes.append(0x2D)
                bytes += randomBytes(min(8, room), from: alnum, &rng)
            }
            return bytes
        default: return nil
        }
    }

    static func datetime(_ length: Int, _ rng: inout DifferentialRNG) -> [UInt8]? {
        let base = Array("2026-01-01T00:00:00".utf8)
        switch length {
        case 20: return base + [0x5A]
        case 22 ... 64: return base + [0x2E] + randomBytes(length - 21, from: Array("0123456789".utf8), &rng) + [0x5A]
        default: return nil
        }
    }

    @Test("language tags: valid bases accepted, invalid byte anywhere rejected")
    func languageTags() {
        var rng = DifferentialRNG(seed: 0x1A96)
        #expect(!LanguageTag.isValid(""))
        #expect(!LanguageTag.isValid("e"))
        for length in Set(Self.lengths + [2, 3, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14]).sorted() {
            guard let base = Self.languageTag(length, &rng) else { continue }
            #expect(base.count == length)
            let text = Self.string(base)
            #expect(LanguageTag.isValid(text), "base \(text)")
            #expect(LanguageCodeContainer.isValidLanguageTag(text), "base \(text)")
            for position in base.indices {
                for byte in Self.languageInvalid {
                    var mutated = base
                    mutated[position] = byte
                    let m = Self.string(mutated)
                    if LanguageTag.isValid(m) || LanguageCodeContainer.isValidLanguageTag(m) {
                        Issue.record("language tag accepted invalid byte 0x\(String(byte, radix: 16)) at \(position): \(m.debugDescription)")
                    }
                }
            }
        }
    }

    @Test("datetimes: valid bases accepted, invalid byte anywhere rejected, >64 rejected")
    func datetimes() {
        var rng = DifferentialRNG(seed: 0xDA7E)
        for length in Set(Self.lengths + [19, 20, 21, 22, 23, 24, 35, 36, 37, 47, 48, 49]).sorted() {
            guard let base = Self.datetime(length, &rng) else {
                if length < 20 || length > 64 {
                    let filler = Self.string(Array(Array("2026-01-01T00:00:00.000000000000000000000000000000000000000000000000000000000000000000000Z".utf8).suffix(length)))
                    #expect(!ATProtocolDate.isValidDatetime(filler), "length \(length) accepted: \(filler)")
                }
                continue
            }
            let text = Self.string(base)
            #expect(ATProtocolDate.isValidDatetime(text), "base \(text)")
            for position in base.indices {
                for byte in Self.datetimeInvalid {
                    var mutated = base
                    mutated[position] = byte
                    let m = Self.string(mutated)
                    if ATProtocolDate.isValidDatetime(m) {
                        Issue.record("datetime accepted invalid byte 0x\(String(byte, radix: 16)) at \(position): \(m.debugDescription)")
                    }
                }
            }
        }
        let tooLong = "2026-01-01T00:00:00." + String(repeating: "0", count: 44) + "Z"
        #expect(tooLong.utf8.count == 65)
        #expect(!ATProtocolDate.isValidDatetime(tooLong))
    }

    // MARK: Oracle self-checks against the official vectors

    @Test("scalar references agree with the official syntax vectors")
    func referencesMatchVectors() throws {
        let checks: [(String, ([UInt8]) -> Bool)] = [
            ("did", Reference.did), ("handle", Reference.handle), ("nsid", Reference.nsid),
            ("recordkey", Reference.recordKey), ("tid", Reference.tid), ("cid", Reference.cid),
            ("aturi", Reference.atURI),
        ]
        for (name, reference) in checks {
            for (suffix, expected) in [("valid", true), ("invalid", false)] {
                guard let url = Bundle.module.url(forResource: "\(name)_syntax_\(suffix)", withExtension: "txt", subdirectory: "Vectors/syntax") else {
                    Issue.record("missing vector file \(name)_syntax_\(suffix)")
                    continue
                }
                let lines = try String(decoding: Data(contentsOf: url), as: UTF8.self)
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map(String.init)
                    .filter { !$0.isEmpty && !$0.hasPrefix("#") }
                for line in lines where line.utf8.allSatisfy({ $0 < 0x80 }) {
                    // Space-grammar and query/fragment AT-URIs are outside the restricted reference.
                    if name == "aturi", expected, line.contains("?") || line.contains("#") { continue }
                    if reference(Array(line.utf8)) != expected {
                        Issue.record("reference \(name) disagrees with \(suffix) vector \(line.debugDescription)")
                    }
                }
            }
        }
    }
}
