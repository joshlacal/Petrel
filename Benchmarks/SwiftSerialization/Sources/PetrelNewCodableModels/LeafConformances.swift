// Hand-written: swift-serialization conformances for Petrel's validated
// string types. Each decode reads the string and runs the same public
// validating initializer Petrel's Codable path uses, so validation cost is
// the same on both sides of the benchmark.

import NewCodable
import Petrel

@usableFromInline
func leafError(_ what: StaticString, _ value: String) -> CodingError.Decoding {
    CodingError.dataCorrupted(debugDescription: "Invalid \(what): \(value.prefix(64))")
}

extension ATProtocolURI: @retroactive JSONDecodable, @retroactive JSONEncodable {
    @inlinable
    public static func decode(from decoder: inout some JSONDecoderProtocol & ~Escapable) throws(CodingError.Decoding) -> ATProtocolURI {
        let s = try decoder.decode(String.self)
        do { return try ATProtocolURI(uriString: s) } catch { throw leafError("AT-URI", s) }
    }
    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(uriString())
    }
}

extension CIDString: @retroactive JSONDecodable, @retroactive JSONEncodable {
    @inlinable
    public static func decode(from decoder: inout some JSONDecoderProtocol & ~Escapable) throws(CodingError.Decoding) -> CIDString {
        let s = try decoder.decode(String.self)
        do { return try CIDString(cidString: s) } catch { throw leafError("CID", s) }
    }
    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(string)
    }
}

extension ATProtocolDate: @retroactive JSONDecodable, @retroactive JSONEncodable {
    @inlinable
    public static func decode(from decoder: inout some JSONDecoderProtocol & ~Escapable) throws(CodingError.Decoding) -> ATProtocolDate {
        let s = try decoder.decode(String.self)
        do { return try ATProtocolDate(datetimeString: s) } catch { throw leafError("datetime", s) }
    }
    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(iso8601String)
    }
}

extension DID: @retroactive JSONDecodable, @retroactive JSONEncodable {
    @inlinable
    public static func decode(from decoder: inout some JSONDecoderProtocol & ~Escapable) throws(CodingError.Decoding) -> DID {
        let s = try decoder.decode(String.self)
        do { return try DID(didString: s) } catch { throw leafError("DID", s) }
    }
    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(didString())
    }
}

extension Handle: @retroactive JSONDecodable, @retroactive JSONEncodable {
    @inlinable
    public static func decode(from decoder: inout some JSONDecoderProtocol & ~Escapable) throws(CodingError.Decoding) -> Handle {
        let s = try decoder.decode(String.self)
        do { return try Handle(handleString: s) } catch { throw leafError("handle", s) }
    }
    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(description)
    }
}

extension URI: @retroactive JSONDecodable, @retroactive JSONEncodable {
    @inlinable
    public static func decode(from decoder: inout some JSONDecoderProtocol & ~Escapable) throws(CodingError.Decoding) -> URI {
        let s = try decoder.decode(String.self)
        do { return try URI(validating: s) } catch { throw leafError("URI", s) }
    }
    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(uriString())
    }
}

extension LanguageCodeContainer: @retroactive JSONDecodable, @retroactive JSONEncodable {
    @inlinable
    public static func decode(from decoder: inout some JSONDecoderProtocol & ~Escapable) throws(CodingError.Decoding) -> LanguageCodeContainer {
        let s = try decoder.decode(String.self)
        do { return try LanguageCodeContainer(validating: s) } catch { throw leafError("language tag", s) }
    }
    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(languageTag)
    }
}
