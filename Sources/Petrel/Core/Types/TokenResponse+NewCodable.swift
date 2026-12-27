import Foundation
import PetrelCore
import SIMDSerialization

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension TokenResponse: PetrelJSONDecodable {
    enum CodingField: UInt32, JSONOptimizedCodingField {
        case accessToken = 0
        case tokenType
        case expiresIn
        case refreshToken
        case scope
        case sub
        case dpopJkt
        case member
        case unknown

        @_transparent
        var staticString: StaticString {
            switch self {
            case .accessToken: "access_token"
            case .tokenType: "token_type"
            case .expiresIn: "expires_in"
            case .refreshToken: "refresh_token"
            case .scope: "scope"
            case .sub: "sub"
            case .dpopJkt: "dpop_jkt"
            case .member: "member"
            // Invariant: `.unknown` comes only from decode-side key lookup; encoders never write it.
            case .unknown: fatalError()
            }
        }

        static func field(for key: UTF8Span) throws(CodingError.Decoding) -> CodingField {
            switch UTF8SpanComparator(key) {
            case "access_token": .accessToken
            case "token_type": .tokenType
            case "expires_in": .expiresIn
            case "refresh_token": .refreshToken
            case "scope": .scope
            case "sub": .sub
            case "dpop_jkt": .dpopJkt
            case "member": .member
            default: .unknown
            }
        }
    }

    private struct DecodedFields {
        var accessToken: String?
        var tokenType: String?
        var expiresIn: Int?
        var refreshToken: String?
        var scope: String?
        var sub: String?
        var dpopJkt: String?
        var member: String?

        mutating func decode(
            _ field: CodingField,
            from valueDecoder: inout some JSONDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) {
            switch field {
            case .accessToken: accessToken = try valueDecoder.decode(String.self)
            case .tokenType: tokenType = try valueDecoder.decode(String.self)
            case .expiresIn: expiresIn = try valueDecoder.decode(Int?.self)
            case .refreshToken: refreshToken = try valueDecoder.decode(String?.self)
            case .scope: scope = try valueDecoder.decode(String.self)
            case .sub: sub = try valueDecoder.decode(String?.self)
            case .dpopJkt: dpopJkt = try valueDecoder.decode(String?.self)
            case .member: member = try valueDecoder.decode(String?.self)
            case .unknown: break
            }
        }
    }

    static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> TokenResponse {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var fields = DecodedFields()
            var seen: UInt32 = 0
            var currentField: CodingField = .unknown
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                currentField = try fieldDecoder.decode(CodingField.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                guard currentField != .unknown, _petrelClaimFirstField(&seen, bit: currentField.rawValue) else {
                    return
                }
                try fields.decode(currentField, from: &valueDecoder)
            }
            return try buildDecoded(fields, at: structDecoder.codingPath)
        }
    }

    private static func buildDecoded(
        _ fields: DecodedFields,
        at codingPath: CodingPath
    ) throws(CodingError.Decoding) -> TokenResponse {
        guard let accessToken = fields.accessToken else {
            throw CodingError.keyNotFound("access_token", at: codingPath)
        }
        guard let tokenType = fields.tokenType else {
            throw CodingError.keyNotFound("token_type", at: codingPath)
        }
        guard let scope = fields.scope else {
            throw CodingError.keyNotFound("scope", at: codingPath)
        }
        if let member = fields.member, !AtprotoSyntax.isValidDID(member) {
            throw CodingError.dataCorrupted(
                at: codingPath,
                debugDescription: "OAuth token response member claim must be a valid DID"
            )
        }
        let result = TokenResponse(
            accessToken: accessToken,
            tokenType: tokenType,
            expiresIn: fields.expiresIn,
            refreshToken: fields.refreshToken,
            scope: scope,
            sub: fields.sub,
            dpopJkt: fields.dpopJkt,
            member: fields.member
        )
        guard result.grantedScopes.contains("atproto") else {
            throw CodingError.dataCorrupted(
                at: codingPath,
                debugDescription: "OAuth token response scope must contain atproto"
            )
        }
        return result
    }
}
