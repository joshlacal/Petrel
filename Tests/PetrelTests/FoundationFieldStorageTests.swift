import Foundation
@testable import Petrel
@testable import PetrelCore
import PetrelSyntaxCore
import Testing

/// `Foundation.Date` and `Locale.Language` are resilient types: the compiler does not know
/// their layout, so a struct that stores one inline has no fixed layout either, and every
/// copy, move and destroy of it (and of each generated record holding it) goes through
/// runtime value witnesses. On the 50-post timeline benchmark that cost 20-40% of decode time.
///
/// `ATProtocolDate` therefore stores its instant as a `Double` and `LanguageCodeContainer`
/// keeps an explicitly assigned `Locale.Language` behind a reference. These tests pin both the
/// storage shape and the behaviour that has to survive the change.
struct FoundationFieldStorageTests {
    // MARK: - Storage shape

    @Test("ATProtocolDate stores no Foundation.Date")
    func dateStoresNoFoundationDate() throws {
        let parsed = try #require(ATProtocolDate(iso8601String: "2026-08-21T12:00:00.000Z"))
        for value in [ATProtocolDate(date: Date(timeIntervalSince1970: 1_700_000_000.123)), parsed] {
            let children = Array(Mirror(reflecting: value).children)
            #expect(!children.isEmpty)
            #expect(!children.contains { $0.value is Date }, "\(children.map { type(of: $0.value) })")
        }
    }

    @Test("The syntax parsers' results store no Foundation.Date")
    func parsedDatetimeStoresNoFoundationDate() throws {
        let text = "2026-08-21T12:00:00.000Z"
        guard case let .success(core) = PetrelSyntaxCore.DatetimeSyntax.parseClassified(text),
              case let .success(wrapped) = Petrel.DatetimeSyntax.parseClassified(text)
        else {
            Issue.record("a canonical datetime did not parse")
            return
        }
        let expected = Date(timeIntervalSince1970: 1_787_313_600)
        #expect(core.date == expected)
        #expect(wrapped.date == expected)
        for children in [Array(Mirror(reflecting: core).children), Array(Mirror(reflecting: wrapped).children)] {
            #expect(!children.isEmpty)
            #expect(!children.contains { $0.value is Date }, "\(children.map { type(of: $0.value) })")
        }
    }

    @Test("LanguageCodeContainer does not store a Locale.Language inline")
    func languageContainerIsSmall() {
        // A reference, an optional String and a flag. Locale.Language alone is several times this.
        #expect(MemoryLayout<LanguageCodeContainer>.size <= 32)
    }

    // MARK: - Dates keep their exact instant

    static let instants: [Double] = [
        0, 1, -1, 0.001, -0.001, 978_307_200, 978_307_199.999, 1_700_000_000, 1_700_000_000.123,
        1_723_456_789.987, 1_785_672_000.5, -62_167_219_200, 253_402_300_799.999, 4_102_444_800.25,
        1e-9, 123_456_789.000_001, -2_208_988_800.75,
    ]

    @Test("A Date handed to ATProtocolDate comes back bit for bit", arguments: instants)
    func dateRoundTripsExactly(_ unix: Double) {
        let date = Date(timeIntervalSince1970: unix)
        let wrapped = ATProtocolDate(date: date)
        #expect(wrapped.date == date)
        #expect(wrapped.date.timeIntervalSinceReferenceDate.bitPattern == date.timeIntervalSinceReferenceDate.bitPattern)
        #expect(wrapped == ATProtocolDate(date: date))
        #expect(wrapped.hashValue == ATProtocolDate(date: date).hashValue)
    }

    @Test("Macro-validated initialisers produce the same instant as Date(timeIntervalSince1970:)", arguments: instants)
    func macroInitialisersMatchFoundation(_ unix: Double) {
        let expected = Date(timeIntervalSince1970: unix).timeIntervalSinceReferenceDate.bitPattern
        let millis = ATProtocolDate(_petrelMacroValidatedCanonicalMillisZ: unix)
        let seconds = ATProtocolDate(_petrelMacroValidatedCanonicalSecondsZ: unix)
        let verbatim = ATProtocolDate(_petrelMacroValidatedVerbatim: "1985-04-12T23:20:50.120000+01:00", timeIntervalSince1970: unix)
        for value in [millis, seconds, verbatim] {
            #expect(value.date.timeIntervalSinceReferenceDate.bitPattern == expected)
        }
        #expect(millis == seconds)
        #expect(millis == ATProtocolDate(date: Date(timeIntervalSince1970: unix)))
    }

    @Test("Parsed datetimes match Foundation's reading of the same text", arguments: [
        ("2026-08-21T12:00:00.000Z", 1_787_313_600.0),
        ("2026-08-21T12:00:00Z", 1_787_313_600.0),
        ("2024-01-02T03:04:05.678Z", 1_704_164_645.678),
        ("1970-01-01T00:00:00.000Z", 0.0),
        ("1969-12-31T23:59:59.999Z", -0.001),
        ("2001-01-01T00:00:00Z", 978_307_200.0),
        ("0000-01-01T00:00:00.000Z", -62_167_219_200.0),
        ("9999-12-31T23:59:59.999Z", 253_402_300_799.999),
        ("1985-04-12T23:20:50.120000+01:00", 482_192_450.12),
    ])
    func parsedInstantMatchesFoundation(_ text: String, _ unix: Double) throws {
        let expected = Date(timeIntervalSince1970: unix)
        let viaString = try #require(ATProtocolDate(iso8601String: text))
        #expect(viaString.date.timeIntervalSinceReferenceDate.bitPattern == expected.timeIntervalSinceReferenceDate.bitPattern)
        #expect(viaString.iso8601String == text)

        let json = Data("\"\(text)\"".utf8)
        let viaFoundationCodable = try JSONDecoder().decode(ATProtocolDate.self, from: json)
        #expect(viaFoundationCodable == viaString)
        #expect(try String(decoding: JSONEncoder().encode(viaFoundationCodable), as: UTF8.self) == "\"\(text)\"")

        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            let viaDirectJSON = try PetrelJSON.decodeNewCodable(ATProtocolDate.self, from: json)
            #expect(viaDirectJSON.date.timeIntervalSinceReferenceDate.bitPattern == expected.timeIntervalSinceReferenceDate.bitPattern)
            #expect(try PetrelJSON.encodeNewCodable(viaDirectJSON) == json)

            let cbor = try PetrelDAGCBOR.encodeNewCodable(viaString)
            let viaCBOR = try PetrelDAGCBOR.decodeNewCodable(ATProtocolDate.self, from: cbor)
            #expect(viaCBOR.date.timeIntervalSinceReferenceDate.bitPattern == expected.timeIntervalSinceReferenceDate.bitPattern)
            #expect(viaCBOR.iso8601String == text)
        }
    }

    // MARK: - Encoding a date that has no atproto form still fails, and says where

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @Test("A post whose createdAt is outside years 0000-9999 is refused by both direct encoders")
    func outOfRangeDateInARecordIsRefused() throws {
        let far = ATProtocolDate(date: Date(timeIntervalSince1970: 253_402_300_800)) // 10000-01-01T00:00:00Z
        let post = AppBskyFeedPost(text: "hello", createdAt: far)
        let fine = AppBskyFeedPost(text: "hello", createdAt: ATProtocolDate(date: Date(timeIntervalSince1970: 1_700_000_000)))

        #expect(try !PetrelJSON.encodeNewCodable(fine).isEmpty)
        #expect(try !PetrelDAGCBOR.encodeNewCodable(fine).isEmpty)

        // The JSON entry point reports the failing field.
        do {
            _ = try PetrelJSON.encodeNewCodable(post)
            Issue.record("JSON encoding of an out-of-range date succeeded")
        } catch let EncodingError.invalidValue(_, context) {
            #expect(context.debugDescription.contains("outside years 0000-9999"), "\(context.debugDescription)")
            #expect(context.codingPath.map(\.stringValue) == ["createdAt"], "\(context.codingPath)")
        } catch {
            Issue.record("unexpected JSON error: \(error)")
        }

        // The DAG-CBOR entry point wraps the same failure in its own error type.
        do {
            _ = try PetrelDAGCBOR.encodeNewCodable(post)
            Issue.record("DAG-CBOR encoding of an out-of-range date succeeded")
        } catch {
            #expect("\(error)".contains("outside years 0000-9999"), "\(error)")
        }
    }

    // MARK: - Languages

    @Test("An explicitly assigned Locale.Language is kept, copied by value, and replaced on mutation")
    func explicitLanguageSemantics() {
        let original = LanguageCodeContainer(lang: Locale.Language(identifier: "pt-BR"))
        var copy = original
        #expect(copy == original)
        #expect(copy.lang == Locale.Language(identifier: "pt-BR"))

        copy.lang = Locale.Language(identifier: "ja")
        #expect(copy.lang == Locale.Language(identifier: "ja"))
        #expect(copy.languageTag == "ja")
        #expect(original.lang == Locale.Language(identifier: "pt-BR"))
        // An explicit Locale.Language reports its language code only; region subtags
        // survive on the wire-tag path (see LanguageCodeContainerFidelityTests).
        #expect(original.languageTag == "pt")
        #expect(copy != original)

        let wire = LanguageCodeContainer(languageCode: "zh-Hans-CN")
        #expect(wire.languageTag == "zh-Hans-CN")
        #expect(wire.lang == Locale.Language(identifier: "zh-Hans-CN"))
    }
}
