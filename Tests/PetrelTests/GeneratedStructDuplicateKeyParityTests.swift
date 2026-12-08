import Foundation
@testable import Petrel
import PetrelCore
import Testing

/// Verifies OS-version parity (iOS 26+ `NewCodable` vs iOS 18–25 Foundation `JSONDecoder`)
/// for duplicate JSON object keys across generated Petrel Lexicon structs, binary and
/// object `Output` structs, `required_nullable` fields, `wireTypeTag`, `_ncExtraFields`,
/// and unions.
///
/// Foundation `JSONDecoder` resolves duplicate JSON object keys first-occurrence-wins
/// while syntactically validating the entire document up front. Generated `NewCodable`
/// decoders now enforce the identical policy via `_ncSeen` bitmasks and first-wins
/// `_ncExtraFields` insertion.
@Suite("Generated Struct First-Occurrence-Wins Duplicate Key Parity Tests")
struct GeneratedStructDuplicateKeyParityTests {
    private static let cid1 = "bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku"
    private static let cid2 = "bafkreiclp443lavogvhj3d2ob2cxbfuscni2k5jk7bebjzg7khl3esabwq"
    private static let uri1 = "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3k2yihcrp6f2c"
    private static let uri2 = "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post/3k2yihcrp6f2d"
    private static let ts1 = "2026-01-01T00:00:00.000Z"
    private static let ts2 = "2026-12-31T23:59:59.000Z"

    // MARK: - Parity Helpers

    private func assertEqualParity<T: Decodable & Equatable>(
        _ type: T.Type,
        json: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> T {
        let data = Data(json.utf8)
        let nc = try Differential.decodeNewCodable(type, data)
        let foundation = try Differential.decodeFoundation(type, data)
        #expect(nc == foundation, sourceLocation: sourceLocation)
        return nc
    }

    private func assertStrictEqualParity<T: Decodable & Equatable>(
        _ type: T.Type,
        json: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> T {
        let data = Data(json.utf8)
        let nc = try Differential.decodeStrictNewCodable(type, data)
        let foundation = try Differential.decodeStrictFoundation(type, data)
        #expect(nc == foundation, sourceLocation: sourceLocation)
        return nc
    }

    private func assertCustomParity<T: Decodable>(
        _ type: T.Type,
        json: String,
        equal: (T, T) -> Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> T {
        let data = Data(json.utf8)
        let nc = try Differential.decodeNewCodable(type, data)
        let foundation = try Differential.decodeFoundation(type, data)
        #expect(equal(nc, foundation), sourceLocation: sourceLocation)
        return nc
    }

    private func assertBothThrow<T: Decodable>(
        _ type: T.Type,
        json: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let data = Data(json.utf8)
        #expect(throws: (any Error).self, "NewCodable should reject input", sourceLocation: sourceLocation) {
            _ = try Differential.decodeNewCodable(type, data)
        }
        #expect(throws: (any Error).self, "Foundation should reject input", sourceLocation: sourceLocation) {
            _ = try Differential.decodeFoundation(type, data)
        }
    }

    private func assertBothThrowStrict<T: Decodable>(
        _ type: T.Type,
        json: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let data = Data(json.utf8)
        #expect(throws: (any Error).self, "Strict NewCodable should reject input", sourceLocation: sourceLocation) {
            _ = try Differential.decodeStrictNewCodable(type, data)
        }
        #expect(throws: (any Error).self, "Strict Foundation should reject input", sourceLocation: sourceLocation) {
            _ = try Differential.decodeStrictFoundation(type, data)
        }
    }

    // MARK: - Backend Precondition

    @Test("Both NewCodable and Foundation fallback backends are exercised on OS 26+")
    func bothBackendsActive() {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            #expect(PetrelJSON.isUsingNewCodable == true)
            let insideFallback = _PetrelSerializationBackendControl.withFoundationFallback {
                PetrelJSON.isUsingNewCodable
            }
            #expect(insideFallback == false)
        }
    }

    // MARK: - Required Fields (AppBskyFeedPost)

    @Test("AppBskyFeedPost: duplicated required fields keep first occurrence including escaped keys")
    func feedPostRequiredDuplicateFields() throws {
        let json = """
        {
          "$type": "app.bsky.feed.post",
          "text": "first body",
          "text": "second body",
          "\\u0074ext": "third escaped body",
          "createdAt": "\(Self.ts1)",
          "createdAt": "\(Self.ts2)"
        }
        """
        let post = try assertEqualParity(AppBskyFeedPost.self, json: json)
        #expect(post.text == "first body")
        #expect(post.createdAt.iso8601String == Self.ts1)
        #expect(post.extraFields.isEmpty)

        // Wrong-type duplicate after valid first required field is skipped without throwing.
        let wrongTypeDuplicate = """
        {
          "text": "valid first",
          "text": 12345,
          "createdAt": "\(Self.ts1)",
          "createdAt": {"nested": [1, 2, 3]}
        }
        """
        let postWrongDup = try assertEqualParity(AppBskyFeedPost.self, json: wrongTypeDuplicate)
        #expect(postWrongDup.text == "valid first")
        #expect(postWrongDup.createdAt.iso8601String == Self.ts1)

        // Invalid first required field must fail even if a later duplicate is valid.
        let invalidFirst = """
        {
          "text": 999,
          "text": "later valid",
          "createdAt": "\(Self.ts1)"
        }
        """
        assertBothThrow(AppBskyFeedPost.self, json: invalidFirst)
    }

    // MARK: - Optional Fields: Null-First, Non-Null-First, Lenient Degradation (AppBskyActorProfile & AppBskyFeedPost)

    @Test("AppBskyActorProfile: explicit null first on optional fields stays nil even when later duplicate is non-null")
    func actorProfileNullFirstOptionalFields() throws {
        let nullFirst = """
        {
          "displayName": null,
          "displayName": "Second Display Name",
          "description": null,
          "description": "Second Bio",
          "pronouns": null,
          "pronouns": "they/them"
        }
        """
        let profile = try assertEqualParity(AppBskyActorProfile.self, json: nullFirst)
        #expect(profile.displayName == nil)
        #expect(profile.description == nil)
        #expect(profile.pronouns == nil)
        #expect(profile.extraFields.isEmpty)

        // In strict mode, non-nullable optional field with explicit null first must reject
        // even though a later duplicate provides a string.
        assertBothThrowStrict(AppBskyActorProfile.self, json: nullFirst)
    }

    @Test("AppBskyActorProfile: non-null first on optional fields is not cleared by a later null duplicate")
    func actorProfileNonNullFirstThenNull() throws {
        let nonNullFirst = """
        {
          "displayName": "First Name",
          "displayName": null,
          "description": "First Bio",
          "description": null,
          "pronouns": "she/her",
          "pronouns": null
        }
        """
        let profile = try assertEqualParity(AppBskyActorProfile.self, json: nonNullFirst)
        #expect(profile.displayName == "First Name")
        #expect(profile.description == "First Bio")
        #expect(profile.pronouns == "she/her")
        #expect(profile.extraFields.isEmpty)

        // Even under strict mode, the later null duplicate is shadowed by the valid first value.
        let strictProfile = try assertStrictEqualParity(AppBskyActorProfile.self, json: nonNullFirst)
        #expect(strictProfile == profile)
    }

    @Test("AppBskyFeedPost: lenient optional degradation and valid-first shadowing match Foundation")
    func feedPostOptionalLenientDegradationDuplicateKeys() throws {
        // First occurrence is wrong type (degraded into extraFields), second is valid:
        // first-wins keeps nil + malformed raw value in extraFields.
        let malformedFirst = """
        {
          "text": "hello",
          "tags": 42,
          "tags": ["second-tag"],
          "createdAt": "\(Self.ts1)"
        }
        """
        let degraded = try assertEqualParity(AppBskyFeedPost.self, json: malformedFirst)
        #expect(degraded.tags == nil)
        #expect(degraded.extraFields["tags"] == .integer(42))

        // First occurrence is valid, second is wrong type: first-wins keeps valid value and
        // leaves extraFields empty (in both lenient and strict modes).
        let validFirst = """
        {
          "text": "hello",
          "tags": ["first-tag"],
          "tags": 42,
          "createdAt": "\(Self.ts1)"
        }
        """
        let kept = try assertEqualParity(AppBskyFeedPost.self, json: validFirst)
        #expect(kept.tags == ["first-tag"])
        #expect(kept.extraFields.isEmpty)

        let keptStrict = try assertStrictEqualParity(AppBskyFeedPost.self, json: validFirst)
        #expect(keptStrict == kept)
    }

    // MARK: - Undeclared Extra Fields (_ncExtraFields)

    @Test("AppBskyFeedPost: duplicate undeclared extraFields keys keep first occurrence")
    func feedPostExtraFieldsFirstWins() throws {
        let json = """
        {
          "text": "hello",
          "createdAt": "\(Self.ts1)",
          "customStr": "first",
          "customStr": "second",
          "customNull": null,
          "customNull": "should-not-overwrite-null",
          "customVal": 1,
          "customVal": null,
          "customBadLink": "kept",
          "customBadLink": {"$link": "not-a-valid-cid"},
          "nested": {"k": "inner-first", "k": "inner-second"}
        }
        """
        let post = try assertEqualParity(AppBskyFeedPost.self, json: json)
        #expect(post.extraFields["customStr"] == .string("first"))
        #expect(post.extraFields["customNull"] == .null)
        #expect(post.extraFields["customVal"] == .integer(1))
        #expect(post.extraFields["customBadLink"] == .string("kept"))
        #expect(post.extraFields["nested"] == .object(["k": .string("inner-first")]))

        // Under strict mode, a float in a shadowed duplicate extra field is skipped without
        // triggering ATProtoData's strict-float rejection, matching Foundation.
        let strictShadowedFloat = """
        {
          "text": "hello",
          "createdAt": "\(Self.ts1)",
          "extra": "first",
          "extra": 1.5
        }
        """
        let strictPost = try assertStrictEqualParity(AppBskyFeedPost.self, json: strictShadowedFloat)
        #expect(strictPost.extraFields["extra"] == .string("first"))
    }

    // MARK: - Wire Type Tag ($type on non-record objects with keeps_tag)

    @Test("ComAtprotoRepoStrongRef: duplicate $type keeps first tag on round-trip encode")
    func strongRefDuplicateDollarType() throws {
        let dupTag = """
        {
          "$type": "com.example.firstTag",
          "$type": "com.example.secondTag",
          "uri": "\(Self.uri1)",
          "uri": "\(Self.uri2)",
          "cid": "\(Self.cid1)",
          "cid": "\(Self.cid2)"
        }
        """
        let nc = try Differential.decodeNewCodable(ComAtprotoRepoStrongRef.self, Data(dupTag.utf8))
        let foundation = try Differential.decodeFoundation(ComAtprotoRepoStrongRef.self, Data(dupTag.utf8))
        #expect(nc == foundation)
        #expect(nc.uri.uriString() == Self.uri1)
        #expect(nc.cid.string == Self.cid1)

        // Verify the private wireTypeTag kept the FIRST `$type` by re-encoding both backends.
        let ncEncoded = try Differential.encodeNewCodable(nc)
        let foundationEncoded = try Differential.encodeFoundation(foundation)
        #expect(try Differential.semanticallyEqual(ncEncoded, foundationEncoded))
        let dict = try #require(JSONSerialization.jsonObject(with: ncEncoded) as? [String: Any])
        #expect(dict["$type"] as? String == "com.example.firstTag")

        // Non-string `$type` first must stay nil even if a later `$type` is a valid string.
        let invalidFirstTag = """
        {
          "$type": 123,
          "$type": "com.example.secondTag",
          "uri": "\(Self.uri1)",
          "cid": "\(Self.cid1)"
        }
        """
        let ncInvalid = try Differential.decodeNewCodable(ComAtprotoRepoStrongRef.self, Data(invalidFirstTag.utf8))
        let fndInvalid = try Differential.decodeFoundation(ComAtprotoRepoStrongRef.self, Data(invalidFirstTag.utf8))
        let ncInvalidEnc = try Differential.encodeNewCodable(ncInvalid)
        let fndInvalidEnc = try Differential.encodeFoundation(fndInvalid)
        #expect(try Differential.semanticallyEqual(ncInvalidEnc, fndInvalidEnc))
        let invalidDict = try #require(JSONSerialization.jsonObject(with: ncInvalidEnc) as? [String: Any])
        #expect(invalidDict["$type"] == nil)

        // Malformed JSON in a duplicate `$type` must fail on both backends.
        let malformedDupTag = """
        {
          "$type": "com.example.firstTag",
          "$type": tru,
          "uri": "\(Self.uri1)",
          "cid": "\(Self.cid1)"
        }
        """
        assertBothThrow(ComAtprotoRepoStrongRef.self, json: malformedDupTag)
    }

    // MARK: - Malformed JSON Inside Duplicate Values

    @Test("Generated structs reject malformed JSON inside duplicate known and unknown fields on both backends")
    func malformedJSONInDuplicateValuesRejected() {
        // Malformed literal in duplicate required field.
        assertBothThrow(
            AppBskyFeedPost.self,
            json: #"{"text":"ok","text":invalid,"createdAt":"2026-01-01T00:00:00.000Z"}"#
        )
        // Truncated array in duplicate optional field.
        assertBothThrow(
            AppBskyFeedPost.self,
            json: #"{"text":"ok","tags":["a"],"tags":[1,2,"createdAt":"2026-01-01T00:00:00.000Z"}"#
        )
        // Truncated nested object in duplicate optional field.
        assertBothThrow(
            AppBskyActorProfile.self,
            json: #"{"displayName":"ok","displayName":{"unclosed":1}"#
        )
        // Malformed literal in duplicate `_ncExtraFields` key.
        assertBothThrow(
            AppBskyFeedPost.self,
            json: #"{"text":"ok","createdAt":"2026-01-01T00:00:00.000Z","extra":"ok","extra":tru}"#
        )
        // Invalid UTF-8 escape / broken string in duplicate `_ncExtraFields` key.
        assertBothThrow(
            AppBskyFeedPost.self,
            json: #"{"text":"ok","createdAt":"2026-01-01T00:00:00.000Z","extra":1,"extra":"\u12"}"#
        )
    }

    // MARK: - Generated Output Structs (output.jinja binary & object branches)

    @Test("ComAtprotoSyncGetBlob.Output (binary output.jinja): duplicate data keeps first and rejects malformed duplicates")
    func binaryOutputDuplicateKeyParity() throws {
        let json = #"{"data":"AQID","data":"BAUG"}"#
        let decoded = try assertCustomParity(
            ComAtprotoSyncGetBlob.Output.self,
            json: json,
            equal: { $0.data == $1.data }
        )
        #expect(decoded.data == Data([1, 2, 3]))

        // Valid first followed by wrong-type duplicate skips second without throwing.
        let wrongSecond = #"{"data":"AQID","data":999}"#
        let decodedWrongSecond = try assertCustomParity(
            ComAtprotoSyncGetBlob.Output.self,
            json: wrongSecond,
            equal: { $0.data == $1.data }
        )
        #expect(decodedWrongSecond.data == Data([1, 2, 3]))

        // Invalid base64 first fails even if second is valid.
        assertBothThrow(
            ComAtprotoSyncGetBlob.Output.self,
            json: #"{"data":"%%%not-base64%%%","data":"AQID"}"#
        )

        // Malformed JSON inside duplicate `data` fails on both backends.
        assertBothThrow(
            ComAtprotoSyncGetBlob.Output.self,
            json: #"{"data":"AQID","data":invalid}"#
        )
    }

    @Test("ComAtprotoRepoCreateRecord.Output (object output.jinja): duplicate keys keep first occurrence")
    func objectOutputDuplicateKeyParity() throws {
        let json = """
        {
          "uri": "\(Self.uri1)",
          "uri": "\(Self.uri2)",
          "cid": "\(Self.cid1)",
          "cid": "\(Self.cid2)",
          "validationStatus": null,
          "validationStatus": "valid"
        }
        """
        let output = try assertCustomParity(
            ComAtprotoRepoCreateRecord.Output.self,
            json: json,
            equal: {
                $0.uri == $1.uri
                    && $0.cid == $1.cid
                    && $0.commit == $1.commit
                    && $0.validationStatus == $1.validationStatus
            }
        )
        #expect(output.uri.uriString() == Self.uri1)
        #expect(output.cid.string == Self.cid1)
        #expect(output.validationStatus == nil)

        // Non-null first followed by null keeps first value.
        let valFirst = """
        {
          "uri": "\(Self.uri1)",
          "cid": "\(Self.cid1)",
          "validationStatus": "valid",
          "validationStatus": null
        }
        """
        let outputVal = try assertCustomParity(
            ComAtprotoRepoCreateRecord.Output.self,
            json: valFirst,
            equal: { $0.uri == $1.uri && $0.cid == $1.cid && $0.validationStatus == $1.validationStatus }
        )
        #expect(outputVal.validationStatus == "valid")

        // Malformed JSON in duplicate Output field is rejected on both backends.
        assertBothThrow(
            ComAtprotoRepoCreateRecord.Output.self,
            json: #"{"uri":"\#(Self.uri1)","cid":"\#(Self.cid1)","cid":tru}"#
        )
    }

    // MARK: - Required-Nullable Fields (_ncSeen presence check)

    @Test("ComAtprotoSpaceListRepoOps.OpEntry: required-nullable fields use first occurrence for both value and presence")
    func requiredNullableDuplicateKeyParity() throws {
        // Explicit `null` first on `cid` and `prev` followed by non-null strings must stay `nil`
        // AND still satisfy required-field presence.
        let nullFirst = """
        {
          "rev": "3k2yihcrp6f2c",
          "rev": "3k2yihcrp6f2d",
          "collection": "app.bsky.feed.post",
          "collection": "app.bsky.actor.profile",
          "rkey": "self",
          "rkey": "other",
          "cid": null,
          "cid": "\(Self.cid2)",
          "prev": null,
          "prev": "\(Self.cid1)"
        }
        """
        let entryNull = try assertEqualParity(ComAtprotoSpaceListRepoOps.OpEntry.self, json: nullFirst)
        #expect(entryNull.rev.description == "3k2yihcrp6f2c")
        #expect(entryNull.collection.description == "app.bsky.feed.post")
        #expect(entryNull.rkey.description == "self")
        #expect(entryNull.cid == nil)
        #expect(entryNull.prev == nil)

        // Non-null first followed by `null` must retain the first CID.
        let nonNullFirst = """
        {
          "rev": "3k2yihcrp6f2c",
          "collection": "app.bsky.feed.post",
          "rkey": "self",
          "cid": "\(Self.cid1)",
          "cid": null,
          "prev": "\(Self.cid2)",
          "prev": null
        }
        """
        let entryVal = try assertEqualParity(ComAtprotoSpaceListRepoOps.OpEntry.self, json: nonNullFirst)
        #expect(entryVal.cid?.string == Self.cid1)
        #expect(entryVal.prev?.string == Self.cid2)

        // Omitting a required-nullable field still throws on both backends.
        let missingPrev = """
        {
          "rev": "3k2yihcrp6f2c",
          "collection": "app.bsky.feed.post",
          "rkey": "self",
          "cid": null
        }
        """
        assertBothThrow(ComAtprotoSpaceListRepoOps.OpEntry.self, json: missingPrev)
    }

    // MARK: - Union with Duplicate $type and Member Fields

    @Test("AppBskyFeedPostEmbedUnion: duplicate $type and inner member keys resolve first-occurrence-wins")
    func unionDuplicateTypeAndMemberFields() throws {
        let json = """
        {
          "$type": "app.bsky.embed.external",
          "$type": "app.bsky.embed.images",
          "external": {
            "uri": "https://first.example",
            "uri": "https://second.example",
            "title": "First Title",
            "title": "Second Title",
            "description": "First Desc",
            "description": "Second Desc"
          }
        }
        """
        let embed = try assertEqualParity(AppBskyFeedPost.AppBskyFeedPostEmbedUnion.self, json: json)
        guard case let .appBskyEmbedExternal(external) = embed else {
            Issue.record("Expected .appBskyEmbedExternal, got \(embed)")
            return
        }
        #expect(external.external.uri.uriString() == "https://first.example")
        #expect(external.external.title == "First Title")
        #expect(external.external.description == "First Desc")

        // Malformed duplicate `$type` inside union object must throw on both backends.
        let malformedDupType = """
        {
          "$type": "app.bsky.embed.external",
          "external": {
            "uri": "https://first.example",
            "title": "Title",
            "description": "Desc"
          },
          "$type": invalid
        }
        """
        assertBothThrow(AppBskyFeedPost.AppBskyFeedPostEmbedUnion.self, json: malformedDupType)
    }
}
