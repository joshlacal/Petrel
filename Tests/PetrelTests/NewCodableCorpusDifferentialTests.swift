import Crypto
import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
@testable import Petrel
import PetrelCore
import Testing

/// Real-corpus NewCodable-vs-Foundation differential.
///
/// Exercises 18 recorded responses from the public unauthenticated Bluesky AppView
/// (`https://public.api.bsky.app`, stored under `Vectors/bsky-recorded` with
/// `manifest.json`), plus synthetic fixtures for the three endpoints that cannot be
/// recorded unauthenticated (`getTimeline`, `listNotifications`, and `searchPosts`,
/// which returns HTTP 403 Forbidden from `public.api.bsky.app` without auth).
///
/// For every fixture this suite asserts:
/// - NewCodable decode == Foundation decode (both structurally via Swift `==` on
///   decoded models and semantically via re-encoded JSON and `ATProtoData`);
/// - `.lazy` unknown decoding matches between NewCodable and Foundation (structurally
///   and via re-encoded JSON) and round-trips to `.eager` equality;
/// - NewCodable and Foundation encoders agree, preserve every source field, and
///   re-decode identically on both backends (both eager and lazy);
/// - strict decoding (`ATProtoDecoding.decodeStrict`) agrees on both backends
///   (eager and lazy) and produces identical models with zero silent degradation;
/// - every assertion holds when every object is re-serialised `$type`-first and
///   `$type`-last.
@Suite("NewCodable vs Foundation real-corpus differential")
struct NewCodableCorpusDifferentialTests {
    // MARK: Recorded Corpus Inventory

    private static let recordedFixtureNames: Set<String> = [
        "profile",
        "profile-jp",
        "profile-labeler",
        "profiles-batch",
        "labeler-services",
        "author-feed-bsky",
        "author-feed-jp",
        "author-feed-arabic",
        "feed-whats-hot",
        "feed-science",
        "feed-ja-news",
        "thread-long-deep",
        "thread-bsky-announcement",
        "thread-not-found-parent",
        "thread-blocked-node",
        "follows-bsky",
        "lists-curate",
        "lists-moderation",
    ]

    private static func recorded(_ name: String) throws -> Data {
        guard let url = Bundle.module.url(
            forResource: name,
            withExtension: "json",
            subdirectory: "Vectors/bsky-recorded"
        ) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try Data(contentsOf: url)
    }

    /// Every `.json` file in the recorded corpus directory.
    ///
    /// `Bundle.urls(forResourcesWithExtension:subdirectory:)` returns `[NSURL]` on Linux, so this
    /// finds the directory through the manifest and lists it with `FileManager`.
    private static func recordedJSONFileURLs() throws -> [URL] {
        guard let manifestURL = Bundle.module.url(
            forResource: "manifest",
            withExtension: "json",
            subdirectory: "Vectors/bsky-recorded"
        ) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try FileManager.default
            .contentsOfDirectory(at: manifestURL.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
    }

    // MARK: Synthetic Fixtures (auth-gated / 403 unauthenticated endpoints)

    private static let did = "did:plc:z72i7hdynmk6r22z27h6tvur"
    private static let cid = "bafyreidh754j3y7isnikzv2itrkywmhrfqcx646hl6w5r62wqecioychoi"
    private static let blobCID = "bafkreihwihm6kpd6zuwhhlro75p5qks5qtrcu55jp3gddbfjsieiv7wuka"

    private static let authorJSON = #"""
    {"did":"\#(did)","handle":"bsky.app","displayName":"Bluesky","avatar":"https://cdn.bsky.app/img/avatar/plain/\#(did)/\#(blobCID)","labels":[],"createdAt":"2023-04-12T04:53:57.057Z","associated":{"chat":{"allowIncoming":"none"}},"viewer":{"muted":false,"blockedBy":false}}
    """#

    private static let postRecordJSON = #"""
    {"$type":"app.bsky.feed.post","text":"Hello — #atproto https://catbird.blue/docs","createdAt":"2026-11-11T10:00:00.000Z","langs":["en"],"facets":[{"index":{"byteStart":10,"byteEnd":18},"features":[{"$type":"app.bsky.richtext.facet#tag","tag":"atproto"}]},{"index":{"byteStart":19,"byteEnd":45},"features":[{"uri":"https://catbird.blue/docs","$type":"app.bsky.richtext.facet#link"}]}],"embed":{"$type":"app.bsky.embed.images","images":[{"alt":"a catbird","image":{"$type":"blob","ref":{"$link":"\#(blobCID)"},"mimeType":"image/jpeg","size":123456},"aspectRatio":{"width":800,"height":600}}]},"xFutureField":{"nested":[1,true,null,"ok"]}}
    """#

    private static func postViewJSON(rkey: String) -> String {
        #"""
        {"uri":"at://\#(did)/app.bsky.feed.post/\#(rkey)","cid":"\#(cid)","author":\#(authorJSON),"record":\#(postRecordJSON),"embed":{"$type":"app.bsky.embed.images#view","images":[{"thumb":"https://cdn.bsky.app/img/feed_thumbnail/plain/\#(did)/\#(blobCID)","fullsize":"https://cdn.bsky.app/img/feed_fullsize/plain/\#(did)/\#(blobCID)","alt":"a catbird","aspectRatio":{"width":800,"height":600}}]},"replyCount":3,"repostCount":9007199254740993,"likeCount":42,"quoteCount":0,"indexedAt":"2026-11-11T10:00:01.123Z","viewer":{"threadMuted":false,"embeddingDisabled":false},"labels":[]}
        """#
    }

    private static let timelineJSON = Data(#"""
    {"cursor":"1731319201123::\#(cid)","feed":[{"post":\#(postViewJSON(rkey: "3lahs2x7c2c2a")),"reason":{"$type":"app.bsky.feed.defs#reasonRepost","by":\#(authorJSON),"indexedAt":"2026-11-11T10:05:00.000Z"},"feedContext":"ctx"},{"post":\#(postViewJSON(rkey: "3lahs2x7c2c2b")),"reply":{"root":{"$type":"app.bsky.feed.defs#postView",\#(postViewJSON(rkey: "3lahs2x7c2c2c").dropFirst()),"parent":{"$type":"app.bsky.feed.defs#notFoundPost","uri":"at://\#(did)/app.bsky.feed.post/3lahs2x7c2c2d","notFound":true}}},{"post":\#(postViewJSON(rkey: "3lahs2x7c2c2e")),"reason":{"$type":"app.bsky.feed.defs#reasonFromTheFuture","weight":7}}]}
    """#.utf8)

    private static let threadJSON = Data(#"""
    {"thread":{"$type":"app.bsky.feed.defs#threadViewPost","post":\#(postViewJSON(rkey: "3lahs2x7c2c2f")),"replies":[{"$type":"app.bsky.feed.defs#threadViewPost","post":\#(postViewJSON(rkey: "3lahs2x7c2c2g")),"replies":[]},{"$type":"app.bsky.feed.defs#blockedPost","uri":"at://\#(did)/app.bsky.feed.post/3lahs2x7c2c2h","blocked":true,"author":{"did":"\#(did)","viewer":{"blocking":"at://\#(did)/app.bsky.graph.block/3lahs2x7c2c2i"}}},{"$type":"app.bsky.feed.defs#notFoundPost","uri":"at://\#(did)/app.bsky.feed.post/3lahs2x7c2c2j","notFound":true}]}}
    """#.utf8)

    private static let notificationsJSON = Data(#"""
    {"cursor":"2026-11-11T10:00:00.000Z","priority":false,"seenAt":"2026-11-11T09:00:00.000Z","notifications":[{"uri":"at://\#(did)/app.bsky.feed.like/3lahs2x7c2c2k","cid":"\#(cid)","author":\#(authorJSON),"reason":"like","reasonSubject":"at://\#(did)/app.bsky.feed.post/3lahs2x7c2c2a","record":{"$type":"app.bsky.feed.like","subject":{"uri":"at://\#(did)/app.bsky.feed.post/3lahs2x7c2c2a","cid":"\#(cid)"},"createdAt":"2026-11-11T10:00:00.000Z"},"isRead":false,"indexedAt":"2026-11-11T10:00:00.500Z","labels":[]},{"uri":"at://\#(did)/app.bsky.feed.post/3lahs2x7c2c2l","cid":"\#(cid)","author":\#(authorJSON),"reason":"reply","record":\#(postRecordJSON),"isRead":true,"indexedAt":"2026-11-11T10:00:00Z"},{"uri":"at://\#(did)/com.example.future.thing/3lahs2x7c2c2m","cid":"\#(cid)","author":\#(authorJSON),"reason":"future-reason","record":{"$type":"com.example.future.thing","payload":{"n":9007199254740993,"b":{"$bytes":"aGVsbG8"},"l":{"$link":"\#(cid)"}}},"isRead":true,"indexedAt":"2026-11-11T10:00:00Z"}]}
    """#.utf8)

    private static let searchPostsJSON = Data(#"""
    {"cursor":"25","hitsTotal":2,"posts":[\#(postViewJSON(rkey: "3lahs2x7c2c2n")),\#(postViewJSON(rkey: "3lahs2x7c2c2o"))]}
    """#.utf8)

    // MARK: Engine

    /// Runs every differential assertion for `type` on `data`, comparing values
    /// both structurally (`equals`, which catches typed-vs-extraFields and
    /// typed-vs-unexpected divergences that re-encoding would mask) and through
    /// order-insensitive JSON / `ATProtoData` round-trips.
    private static func assertDifferential<T: Codable & DAGCBORCodable>(
        _ type: T.Type,
        _ data: Data,
        _ label: String,
        equals: (T, T) -> Bool,
        checkStrict: Bool = true,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            #expect(PetrelJSON.isUsingNewCodable, "\(label): NewCodable backend inactive", sourceLocation: sourceLocation)
            #expect(type is any PetrelJSONDecodable.Type, "\(label): \(type) does not adopt NewCodable", sourceLocation: sourceLocation)
            #expect(type is any PetrelJSONEncodable.Type, "\(label): \(type) does not adopt NewCodable encode", sourceLocation: sourceLocation)
        }

        // Eager decode on both backends.
        let nc = try Differential.eager { try Differential.decodeNewCodable(type, data) }
        let foundation = try Differential.eager { try Differential.decodeFoundation(type, data) }
        #expect(equals(nc, foundation), "\(label): eager NewCodable != Foundation (structural)", sourceLocation: sourceLocation)

        // Lazy decode on both backends.
        let ncLazy = try Differential.lazy { try Differential.decodeNewCodable(type, data) }
        let foundationLazy = try Differential.lazy { try Differential.decodeFoundation(type, data) }
        #expect(equals(ncLazy, foundationLazy), "\(label): lazy NewCodable != Foundation (structural)", sourceLocation: sourceLocation)

        // Strict decode parity (eager & lazy) on both backends.
        if checkStrict {
            let ncStrict = try Differential.eager { try Differential.decodeStrictNewCodable(type, data) }
            let foundationStrict = try Differential.eager { try Differential.decodeStrictFoundation(type, data) }
            #expect(equals(ncStrict, foundationStrict), "\(label): strict eager NewCodable != Foundation", sourceLocation: sourceLocation)
            #expect(equals(ncStrict, nc), "\(label): strict eager != lenient eager (silent degradation?)", sourceLocation: sourceLocation)

            let ncStrictLazy = try Differential.lazy { try Differential.decodeStrictNewCodable(type, data) }
            let foundationStrictLazy = try Differential.lazy { try Differential.decodeStrictFoundation(type, data) }
            #expect(equals(ncStrictLazy, foundationStrictLazy), "\(label): strict lazy NewCodable != Foundation", sourceLocation: sourceLocation)
            #expect(equals(ncStrictLazy, ncLazy), "\(label): strict lazy != lenient lazy", sourceLocation: sourceLocation)
        }

        let reference = try Differential.encodeFoundation(foundation)

        func sameJSON(_ value: T, _ what: String) throws {
            let viaFoundation = try Differential.encodeFoundation(value)
            let viaNewCodable = try Differential.encodeNewCodable(value)
            #expect(try Differential.semanticallyEqual(viaFoundation, reference), "\(label): \(what) (Foundation encode) differs", sourceLocation: sourceLocation)
            #expect(try Differential.semanticallyEqual(viaNewCodable, reference), "\(label): \(what) (NewCodable encode) differs", sourceLocation: sourceLocation)
        }

        // Both encoders agree on eager and lazy decodes, and preserve every source field.
        try sameJSON(nc, "eager NewCodable")
        try sameJSON(ncLazy, "lazy NewCodable")
        try sameJSON(foundationLazy, "lazy Foundation")
        #expect(try Differential.semanticallyEqual(reference, data), "\(label): encode drops or alters source fields", sourceLocation: sourceLocation)

        // ATProtoData parity on raw fixture and re-encoded bytes.
        let ncEncoded = try Differential.encodeNewCodable(nc)
        let ncDataTree = try Differential.decodeNewCodable(ATProtoData.self, data)
        let fDataTree = try Differential.decodeFoundation(ATProtoData.self, data)
        #expect(ncDataTree == fDataTree, "\(label): raw ATProtoData NewCodable != Foundation", sourceLocation: sourceLocation)
        let ncEncodedDataTree = try Differential.decodeNewCodable(ATProtoData.self, ncEncoded)
        #expect(ncEncodedDataTree == ncDataTree, "\(label): re-encoded ATProtoData differs from raw source", sourceLocation: sourceLocation)

        // Full re-encode round-trip matrix (eager NC/Foundation encode -> eager NC/Foundation decode).
        #expect(try equals(Differential.eager { try Differential.decodeNewCodable(type, ncEncoded) }, nc), "\(label): NC→NC eager round-trip !=", sourceLocation: sourceLocation)
        #expect(try equals(Differential.eager { try Differential.decodeFoundation(type, ncEncoded) }, nc), "\(label): NC→Foundation eager round-trip !=", sourceLocation: sourceLocation)
        #expect(try equals(Differential.eager { try Differential.decodeNewCodable(type, reference) }, nc), "\(label): Foundation→NC eager round-trip !=", sourceLocation: sourceLocation)
        #expect(try equals(Differential.eager { try Differential.decodeFoundation(type, reference) }, nc), "\(label): Foundation→Foundation eager round-trip !=", sourceLocation: sourceLocation)

        // Full re-encode round-trip matrix for lazy decodes (both staying lazy and hydrating eager).
        let lazyNCEncoded = try Differential.encodeNewCodable(ncLazy)
        let lazyFEncoded = try Differential.encodeFoundation(foundationLazy)
        #expect(try equals(Differential.lazy { try Differential.decodeNewCodable(type, lazyNCEncoded) }, ncLazy), "\(label): lazy NC→NC round-trip !=", sourceLocation: sourceLocation)
        #expect(try equals(Differential.lazy { try Differential.decodeFoundation(type, lazyNCEncoded) }, ncLazy), "\(label): lazy NC→Foundation round-trip !=", sourceLocation: sourceLocation)
        #expect(try equals(Differential.lazy { try Differential.decodeNewCodable(type, lazyFEncoded) }, ncLazy), "\(label): lazy Foundation→NC round-trip !=", sourceLocation: sourceLocation)
        #expect(try equals(Differential.eager { try Differential.decodeNewCodable(type, lazyNCEncoded) }, nc), "\(label): lazy encode → eager NC !=", sourceLocation: sourceLocation)
        #expect(try equals(Differential.eager { try Differential.decodeFoundation(type, lazyNCEncoded) }, nc), "\(label): lazy encode → eager Foundation !=", sourceLocation: sourceLocation)

        // DAG-CBOR canonical byte-for-byte parity across eager/lazy and both backends.
        let ncCBOR = try nc.encodedDAGCBOR()
        let foundationCBOR = try foundation.encodedDAGCBOR()
        let ncLazyCBOR = try ncLazy.encodedDAGCBOR()
        let foundationLazyCBOR = try foundationLazy.encodedDAGCBOR()
        #expect(ncCBOR == foundationCBOR, "\(label): DAG-CBOR eager NewCodable != Foundation", sourceLocation: sourceLocation)
        #expect(ncLazyCBOR == foundationCBOR, "\(label): DAG-CBOR lazy NewCodable != eager Foundation", sourceLocation: sourceLocation)
        #expect(foundationLazyCBOR == foundationCBOR, "\(label): DAG-CBOR lazy Foundation != eager Foundation", sourceLocation: sourceLocation)

        // $type-first / $type-last key orders (eager & lazy, both backends).
        for placement in [Differential.TypeKeyPlacement.first, .last] {
            let reordered = try Differential.reserialize(data, typeKey: placement)
            let rNC = try Differential.eager { try Differential.decodeNewCodable(type, reordered) }
            let rF = try Differential.eager { try Differential.decodeFoundation(type, reordered) }
            let rNCLazy = try Differential.lazy { try Differential.decodeNewCodable(type, reordered) }
            let rFLazy = try Differential.lazy { try Differential.decodeFoundation(type, reordered) }
            #expect(equals(rNC, nc), "\(label): \(placement) eager NewCodable !=", sourceLocation: sourceLocation)
            #expect(equals(rF, nc), "\(label): \(placement) eager Foundation !=", sourceLocation: sourceLocation)
            #expect(equals(rNCLazy, ncLazy), "\(label): \(placement) lazy NewCodable !=", sourceLocation: sourceLocation)
            #expect(equals(rFLazy, ncLazy), "\(label): \(placement) lazy Foundation !=", sourceLocation: sourceLocation)
            try sameJSON(rNC, "\(placement) eager NewCodable")
            try sameJSON(rNCLazy, "\(placement) lazy NewCodable")
        }
    }

    /// `Equatable` convenience overload.
    private static func assertDifferential<T: Codable & DAGCBORCodable & Equatable>(
        _ type: T.Type,
        _ data: Data,
        _ label: String,
        checkStrict: Bool = true,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        try assertDifferential(type, data, label, equals: ==, checkStrict: checkStrict, sourceLocation: sourceLocation)
    }

    // MARK: Recorded Public AppView Corpus Tests

    @Test("recorded app.bsky.actor.getProfile responses")
    func recordedProfiles() throws {
        for name in ["profile", "profile-jp", "profile-labeler"] {
            try Self.assertDifferential(AppBskyActorDefs.ProfileViewDetailed.self, Self.recorded(name), name)
        }
    }

    @Test("recorded app.bsky.actor.getProfiles response")
    func recordedProfilesBatch() throws {
        try Self.assertDifferential(
            AppBskyActorGetProfiles.Output.self,
            Self.recorded("profiles-batch"),
            "profiles-batch",
            equals: { $0.profiles == $1.profiles }
        )
    }

    @Test("recorded app.bsky.labeler.getServices response")
    func recordedLabelerServices() throws {
        try Self.assertDifferential(
            AppBskyLabelerGetServices.Output.self,
            Self.recorded("labeler-services"),
            "labeler-services",
            equals: { $0.views == $1.views }
        )
    }

    @Test("recorded app.bsky.feed.getAuthorFeed responses")
    func recordedAuthorFeeds() throws {
        for name in ["author-feed-bsky", "author-feed-jp", "author-feed-arabic"] {
            try Self.assertDifferential(
                AppBskyFeedGetAuthorFeed.Output.self,
                Self.recorded(name),
                name,
                equals: { $0.cursor == $1.cursor && $0.feed == $1.feed }
            )
        }
    }

    @Test("recorded app.bsky.feed.getFeed responses")
    func recordedFeeds() throws {
        for name in ["feed-whats-hot", "feed-science", "feed-ja-news"] {
            try Self.assertDifferential(
                AppBskyFeedGetFeed.Output.self,
                Self.recorded(name),
                name,
                equals: { $0.cursor == $1.cursor && $0.feed == $1.feed }
            )
        }
    }

    @Test("recorded app.bsky.feed.getPostThread responses")
    func recordedThreads() throws {
        for name in ["thread-long-deep", "thread-bsky-announcement", "thread-not-found-parent", "thread-blocked-node"] {
            try Self.assertDifferential(
                AppBskyFeedGetPostThread.Output.self,
                Self.recorded(name),
                name,
                equals: { $0.thread == $1.thread && $0.threadgate == $1.threadgate }
            )
        }
    }

    @Test("recorded app.bsky.graph.getFollows response")
    func recordedFollows() throws {
        try Self.assertDifferential(
            AppBskyGraphGetFollows.Output.self,
            Self.recorded("follows-bsky"),
            "follows-bsky",
            equals: { $0.subject == $1.subject && $0.cursor == $1.cursor && $0.follows == $1.follows }
        )
    }

    @Test("recorded app.bsky.graph.getLists responses")
    func recordedLists() throws {
        for name in ["lists-curate", "lists-moderation"] {
            try Self.assertDifferential(
                AppBskyGraphGetLists.Output.self,
                Self.recorded(name),
                name,
                equals: { $0.cursor == $1.cursor && $0.lists == $1.lists }
            )
        }
    }

    // MARK: Recorded Corpus Manifest & Semantic Coverage Verification

    private struct CorpusManifest: Decodable {
        struct Sanitization: Decodable {
            let policy: String
            let sanitizedAt: String
            let optedOutAccountsStripped: Int
            let optedOutInlineProfilesStripped: Int
            let optedOutBareDidReferencesStripped: Int
            let optedOutLabelOccurrencesStripped: Int
            let unresolvableSuspendedDidsStripped: Int
            let modifiedFixtures: Int
            let remainingOptedOutAccounts: Int
            let remainingUnresolvableDids: Int
            let totalVerifiedLiveDids: Int
        }

        struct CoverageSummary: Decodable {
            let fixtureCount: Int
            let totalBytes: Int
            let distinctTypes: Int
            let quotedRecordViewCount: Int
            let quotedRecordPostCount: Int
            let recordWithMediaViewCount: Int
            let recordWithMediaPostCount: Int
            let recordWithMediaMediaKinds: [String]
        }

        struct ViewerObjectsNote: Decodable {
            let fixture: String
            let count: Int
            let paths: [String]
            let explanation: String
        }

        struct Entry: Decodable {
            let name: String
            let file: String
            let endpoint: String
            let query: String
            let recordedAt: String
            let bytes: Int
            let sha256: String
            let labels: [String]
            let scripts: [String]
            let types: [String]
            let notes: String
        }

        let source: String
        let authenticated: Bool
        let liveVerifiedAt: String
        let verifiedLiveDids: [String]
        let sanitization: Sanitization
        let coverageSummary: CoverageSummary
        let viewerObjectsNote: ViewerObjectsNote
        let fixtures: [Entry]
    }

    @Test("recorded corpus manifest integrity and 100% fixture exercise")
    func recordedManifestIntegrity() throws {
        let manifestData = try Self.recorded("manifest")
        let manifest = try JSONDecoder().decode(CorpusManifest.self, from: manifestData)
        #expect(manifest.source == "https://public.api.bsky.app")
        #expect(manifest.authenticated == false)
        #expect(!manifest.liveVerifiedAt.isEmpty)
        #expect(manifest.sanitization.remainingOptedOutAccounts == 0)
        #expect(manifest.sanitization.remainingUnresolvableDids == 0)
        #expect(manifest.sanitization.optedOutAccountsStripped == 101)
        #expect(manifest.sanitization.optedOutInlineProfilesStripped == 94)
        #expect(manifest.sanitization.optedOutBareDidReferencesStripped == 7)
        #expect(manifest.sanitization.unresolvableSuspendedDidsStripped == 3)
        #expect(manifest.sanitization.totalVerifiedLiveDids == manifest.verifiedLiveDids.count)
        #expect(manifest.verifiedLiveDids == Array(Set(manifest.verifiedLiveDids)).sorted())
        #expect(!manifest.verifiedLiveDids.isEmpty)
        #expect(manifest.viewerObjectsNote.fixture == "author-feed-jp.json")
        #expect(manifest.viewerObjectsNote.count == 4)
        #expect(manifest.viewerObjectsNote.paths.count == 4)
        #expect(manifest.coverageSummary.fixtureCount == Self.recordedFixtureNames.count)
        #expect(manifest.coverageSummary.distinctTypes >= 43)
        #expect(manifest.fixtures.count == Self.recordedFixtureNames.count)
        #expect(Set(manifest.fixtures.map(\.name)) == Self.recordedFixtureNames)

        let bundledJSONURLs = try Self.recordedJSONFileURLs()
        let bundledNames = Set(bundledJSONURLs.map { $0.deletingPathExtension().lastPathComponent })
        #expect(
            bundledNames == Self.recordedFixtureNames.union(["manifest"]),
            "Every .json file in Vectors/bsky-recorded must be listed in manifest.json and recordedFixtureNames"
        )

        var manifestTypes: Set<String> = []
        var totalFixtureBytes = 0
        for entry in manifest.fixtures {
            #expect(
                !entry.labels.contains("!no-unauthenticated"),
                "\(entry.file): manifest must not list !no-unauthenticated in labels"
            )
            let data = try Self.recorded(entry.name)
            #expect(data.count == entry.bytes, "\(entry.file): byte size mismatch")
            totalFixtureBytes += data.count
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            #expect(digest == entry.sha256, "\(entry.file): SHA-256 mismatch")
            manifestTypes.formUnion(entry.types)
        }
        #expect(totalFixtureBytes == manifest.coverageSummary.totalBytes)
        #expect(manifestTypes.count >= 43, "Expected >= 43 distinct $types in manifest; got \(manifestTypes.count)")
        #expect(manifestTypes.count == manifest.coverageSummary.distinctTypes)
        for requiredType in [
            "app.bsky.embed.record",
            "app.bsky.embed.record#view",
            "app.bsky.embed.record#viewRecord",
            "app.bsky.embed.recordWithMedia",
            "app.bsky.embed.recordWithMedia#view",
            "app.bsky.feed.post#replyRef",
        ] {
            #expect(manifestTypes.contains(requiredType), "Missing required $type '\(requiredType)' in manifest.json")
        }
    }

    // MARK: Privacy & Credential Regression Guard

    private static let forbiddenCredentialKeys: Set<String> = [
        "accessjwt",
        "refreshjwt",
        "password",
        "passwd",
        "apppassword",
        "app_password",
        "secret",
        "clientsecret",
        "client_secret",
        "privatekey",
        "private_key",
        "apikey",
        "api_key",
        "x-api-key",
        "authorization",
        "bearer",
        "cookie",
        "set-cookie",
        "session",
        "sessionid",
        "session_id",
        "sessiontoken",
        "session_token",
        "authtoken",
        "auth_token",
        "dpop",
        "email",
    ]

    private static let allowedPublicSupportEmails: Set<String> = [
        "support@bsky.app",
    ]

    /// Recursively inspects a JSON payload for `!no-unauthenticated` opt-out labels,
    /// credential-like object keys, 3-segment JWT/JWS tokens, Bearer/DPoP tokens,
    /// Authorization/Cookie headers, PEM private keys, and non-public email addresses.
    static func privacyAndCredentialViolations(
        in data: Data,
        fixtureName: String,
        allowOptOutPolicyStringAt policyAllowedPaths: Set<String> = []
    ) throws -> [String] {
        let root = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])

        let jwtRegex = try NSRegularExpression(
            pattern: #"\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\b"#
        )
        let bearerRegex = try NSRegularExpression(
            pattern: #"\b(?:Bearer|DPoP)\s+[A-Za-z0-9._~+/=-]{8,}"#,
            options: [.caseInsensitive]
        )
        let headerRegex = try NSRegularExpression(
            pattern: #"\b(?:Authorization|Set-Cookie|Cookie)\s*:"#,
            options: [.caseInsensitive]
        )
        let emailRegex = try NSRegularExpression(
            pattern: #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#
        )

        var violations: [String] = []

        func matches(_ regex: NSRegularExpression, in text: String) -> [String] {
            let range = NSRange(text.startIndex ..< text.endIndex, in: text)
            return regex.matches(in: text, range: range).compactMap { match in
                Range(match.range, in: text).map { String(text[$0]) }
            }
        }

        func walk(_ value: Any, path: String) {
            if let dict = value as? [String: Any] {
                for key in dict.keys.sorted() {
                    let childPath = "\(path).\(key)"
                    let normalizedKey = key.lowercased()
                    if Self.forbiddenCredentialKeys.contains(normalizedKey) {
                        violations.append("\(fixtureName) \(childPath): forbidden credential/PII key '\(key)'")
                    }
                    if key == "labels" {
                        if let labelList = dict[key] as? [Any] {
                            for (index, item) in labelList.enumerated() {
                                if let labelDict = item as? [String: Any],
                                   let val = labelDict["val"] as? String,
                                   val.caseInsensitiveCompare("!no-unauthenticated") == .orderedSame
                                {
                                    violations.append(
                                        "\(fixtureName) \(childPath)[\(index)].val: !no-unauthenticated opt-out label"
                                    )
                                }
                            }
                        } else if let selfLabels = dict[key] as? [String: Any],
                                  let values = selfLabels["values"] as? [Any]
                        {
                            for (index, item) in values.enumerated() {
                                if let labelDict = item as? [String: Any],
                                   let val = labelDict["val"] as? String,
                                   val.caseInsensitiveCompare("!no-unauthenticated") == .orderedSame
                                {
                                    violations.append(
                                        "\(fixtureName) \(childPath).values[\(index)].val: !no-unauthenticated self-label"
                                    )
                                }
                            }
                        }
                    }
                    if let child = dict[key] {
                        walk(child, path: childPath)
                    }
                }
            } else if let array = value as? [Any] {
                for (index, element) in array.enumerated() {
                    walk(element, path: "\(path)[\(index)]")
                }
            } else if let text = value as? String {
                if !policyAllowedPaths.contains(path),
                   text.localizedCaseInsensitiveContains("!no-unauthenticated")
                {
                    violations.append("\(fixtureName) \(path): contains !no-unauthenticated opt-out marker")
                }
                if !matches(jwtRegex, in: text).isEmpty {
                    violations.append("\(fixtureName) \(path): contains JWT/JWS token")
                }
                if !matches(bearerRegex, in: text).isEmpty {
                    violations.append("\(fixtureName) \(path): contains Bearer/DPoP credential")
                }
                if !matches(headerRegex, in: text).isEmpty {
                    violations.append("\(fixtureName) \(path): contains Authorization/Cookie header")
                }
                if text.contains("-----BEGIN"), text.contains("PRIVATE KEY-----") {
                    violations.append("\(fixtureName) \(path): contains PEM private key")
                }
                for email in matches(emailRegex, in: text) where !Self.allowedPublicSupportEmails.contains(email.lowercased()) {
                    violations.append("\(fixtureName) \(path): contains non-public email '\(email)'")
                }
            }
        }

        walk(root, path: "$")
        return violations
    }

    /// Extracts EVERY `did:plc:[a-z2-7]{24}` and `did:web:[a-zA-Z0-9._:%-]+` substring
    /// from both raw UTF-8 text and every decoded JSON key and string value so bare
    /// AT-URIs, replyRefs, mention facets, threadgate hiddenReplies, and JSON-escaped
    /// strings are all inspected.
    static func extractAllDIDs(in data: Data) throws -> Set<String> {
        let didRegex = try NSRegularExpression(
            pattern: #"did:plc:[a-z2-7]{24}|did:web:[a-zA-Z0-9._:%-]+"#
        )
        var dids: Set<String> = []

        func scan(_ text: String) {
            let range = NSRange(text.startIndex ..< text.endIndex, in: text)
            for match in didRegex.matches(in: text, range: range) {
                if let swiftRange = Range(match.range, in: text) {
                    dids.insert(String(text[swiftRange]))
                }
            }
        }

        if let rawText = String(data: data, encoding: .utf8) {
            scan(rawText)
        }

        let root = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        func walk(_ value: Any) {
            if let dict = value as? [String: Any] {
                for (key, child) in dict {
                    scan(key)
                    walk(child)
                }
            } else if let array = value as? [Any] {
                for element in array {
                    walk(element)
                }
            } else if let text = value as? String {
                scan(text)
            }
        }
        walk(root)
        return dids
    }

    @Test("recorded corpus contains zero !no-unauthenticated opt-outs, credentials, JWTs, private tokens, or unverified DIDs")
    func recordedCorpusPrivacyAndCredentialGuard() throws {
        let urls = try Self.recordedJSONFileURLs()
        #expect(urls.count == Self.recordedFixtureNames.count + 1)

        let manifestData = try Self.recorded("manifest")
        let manifest = try JSONDecoder().decode(CorpusManifest.self, from: manifestData)
        let verifiedLiveDIDs = Set(manifest.verifiedLiveDids)

        var allViolations: [String] = []
        var corpusDIDs: Set<String> = []
        var inspectedFixtureCount = 0

        for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let fileName = url.lastPathComponent
            let data = try Data(contentsOf: url)
            if fileName == "manifest.json" {
                let violations = try Self.privacyAndCredentialViolations(
                    in: data,
                    fixtureName: fileName,
                    allowOptOutPolicyStringAt: ["$.sanitization.policy"]
                )
                allViolations.append(contentsOf: violations)
            } else {
                inspectedFixtureCount += 1
                let violations = try Self.privacyAndCredentialViolations(in: data, fixtureName: fileName)
                allViolations.append(contentsOf: violations)
                try corpusDIDs.formUnion(Self.extractAllDIDs(in: data))
            }
        }

        #expect(inspectedFixtureCount == Self.recordedFixtureNames.count)
        #expect(allViolations.isEmpty, "Privacy/credential violations found:\n\(allViolations.joined(separator: "\n"))")

        let unverifiedDIDs = corpusDIDs.subtracting(verifiedLiveDIDs).sorted()
        #expect(
            unverifiedDIDs.isEmpty,
            "Corpus contains DIDs absent from manifest.json verifiedLiveDids (re-run python3 Scripts/verify-corpus-optouts.py): \(unverifiedDIDs)"
        )
        let staleManifestDIDs = verifiedLiveDIDs.subtracting(corpusDIDs).sorted()
        #expect(
            staleManifestDIDs.isEmpty,
            "manifest.json verifiedLiveDids contains stale DIDs not present in fixtures: \(staleManifestDIDs)"
        )
    }

    @Test(
        "live check: 100% of corpus DIDs resolve on public.api.bsky.app with zero !no-unauthenticated opt-outs",
        .enabled(if: ProcessInfo.processInfo.environment["PETREL_LIVE_CORPUS_CHECK"] == "1")
    )
    func liveCorpusOptOutAndResolutionCheck() async throws {
        struct GetProfilesResponse: Decodable {
            struct Label: Decodable {
                let val: String
            }

            struct Profile: Decodable {
                let did: String
                let handle: String?
                let labels: [Label]?
            }

            let profiles: [Profile]
        }

        var allDIDs: Set<String> = []
        for name in Self.recordedFixtureNames.sorted() {
            try allDIDs.formUnion(Self.extractAllDIDs(in: Self.recorded(name)))
        }
        let sortedDIDs = allDIDs.sorted()
        #expect(!sortedDIDs.isEmpty)

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        var resolvedProfiles: [String: GetProfilesResponse.Profile] = [:]
        let batchSize = 25
        for start in stride(from: 0, to: sortedDIDs.count, by: batchSize) {
            let end = min(start + batchSize, sortedDIDs.count)
            let batch = sortedDIDs[start ..< end]
            var components = try #require(
                URLComponents(string: "https://public.api.bsky.app/xrpc/app.bsky.actor.getProfiles")
            )
            components.queryItems = batch.map { URLQueryItem(name: "actors", value: $0) }
            let url = try #require(components.url)
            var request = URLRequest(url: url)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("PetrelLiveCorpusCheck/1.0", forHTTPHeaderField: "User-Agent")

            let (data, response) = try await session.data(for: request)
            let httpResponse = try #require(response as? HTTPURLResponse)
            #expect(httpResponse.statusCode == 200, "public.api.bsky.app returned HTTP \(httpResponse.statusCode)")

            let decoded = try JSONDecoder().decode(GetProfilesResponse.self, from: data)
            for profile in decoded.profiles {
                resolvedProfiles[profile.did] = profile
            }
        }

        let unresolved = sortedDIDs.filter { resolvedProfiles[$0] == nil }
        #expect(unresolved.isEmpty, "Unresolvable corpus DIDs on public.api.bsky.app: \(unresolved)")

        let optedOut = sortedDIDs.compactMap { did -> String? in
            guard let profile = resolvedProfiles[did] else {
                return nil
            }
            let hasOptOut = (profile.labels ?? []).contains {
                $0.val.caseInsensitiveCompare("!no-unauthenticated") == .orderedSame
            }
            return hasOptOut ? "\(did) (@\(profile.handle ?? "unknown"))" : nil
        }
        #expect(optedOut.isEmpty, "Opted-out (!no-unauthenticated) corpus DIDs found live: \(optedOut)")
    }

    @Test("privacy and credential guard rejects !no-unauthenticated opt-outs, JWTs, Bearer tokens, and credential keys")
    func privacyAndCredentialGuardRejectsViolations() throws {
        // 1. Unstripped AppView profile/author carrying !no-unauthenticated label must fail.
        let optedOutProfile = Data(#"""
        {"feed":[{"post":{"uri":"at://did:plc:example/app.bsky.feed.post/3abc","author":{"did":"did:plc:example","handle":"optedout.bsky.social","labels":[{"src":"did:plc:example","uri":"did:plc:example","val":"!no-unauthenticated","cts":"2024-01-01T00:00:00.000Z"}]}}}]}
        """#.utf8)
        let optOutViolations = try Self.privacyAndCredentialViolations(in: optedOutProfile, fixtureName: "tainted-opt-out.json")
        #expect(!optOutViolations.isEmpty)
        #expect(optOutViolations.contains { $0.contains("!no-unauthenticated") })

        // 2. Self-label carrying !no-unauthenticated must fail.
        let selfLabelPayload = Data(#"""
        {"record":{"$type":"app.bsky.feed.post","text":"hi","labels":{"$type":"com.atproto.label.defs#selfLabels","values":[{"val":"!no-unauthenticated"}]}}}
        """#.utf8)
        let selfLabelViolations = try Self.privacyAndCredentialViolations(in: selfLabelPayload, fixtureName: "tainted-self-label.json")
        #expect(!selfLabelViolations.isEmpty)
        #expect(selfLabelViolations.contains { $0.contains("self-label") })

        // 3. Session credentials (accessJwt, refreshJwt, email) + 3-segment JWT value must fail.
        let jwtPayload = Data(#"""
        {"accessJwt":"eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJkaWQ6cGxjOmFiYyJ9.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c","refreshJwt":"tok","email":"user@example.com"}
        """#.utf8)
        let jwtViolations = try Self.privacyAndCredentialViolations(in: jwtPayload, fixtureName: "tainted-jwt.json")
        #expect(jwtViolations.contains { $0.contains("accessJwt") })
        #expect(jwtViolations.contains { $0.contains("refreshJwt") })
        #expect(jwtViolations.contains { $0.contains("JWT/JWS") })
        #expect(jwtViolations.contains { $0.contains("forbidden credential/PII key 'email'") })
        #expect(jwtViolations.contains { $0.contains("non-public email") })

        // 4. Bearer auth, Cookie header, and PEM private key must fail.
        let headerAndKeyPayload = Data(#"""
        {"note":"Authorization: Bearer secret_token_12345","hdr":"Set-Cookie: sid=abc","pem":"-----BEGIN PRIVATE KEY-----\nMIIE\n-----END PRIVATE KEY-----"}
        """#.utf8)
        let headerViolations = try Self.privacyAndCredentialViolations(in: headerAndKeyPayload, fixtureName: "tainted-headers.json")
        #expect(headerViolations.contains { $0.contains("Bearer/DPoP") })
        #expect(headerViolations.contains { $0.contains("Authorization/Cookie") })
        #expect(headerViolations.contains { $0.contains("PEM private key") })

        // 5. Public single-segment pagination cursor and official Bluesky support email must pass with 0 false positives.
        let benignPayload = Data(#"""
        {"cursor":"f5t.eyJyZXZpc2lvbiI6Mn0","description":"Bugs and feedback: support@bsky.app","labels":[{"val":"bot"}]}
        """#.utf8)
        let benignViolations = try Self.privacyAndCredentialViolations(in: benignPayload, fixtureName: "benign.json")
        #expect(benignViolations.isEmpty, "Unexpected false positives: \(benignViolations)")

        // 6. Bare DIDs in AT-URIs (e.g. hiddenReplies), mention facets, did:web services, and escaped strings must be extracted and caught if absent from verifiedLiveDids.
        let bareDIDPayload = Data(#"""
        {"threadgate":{"record":{"hiddenReplies":["at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/app.bsky.feed.post/3abc"]}},"facets":[{"features":[{"did":"did\u003aplc\u003abbbbbbbbbbbbbbbbbbbbbbbb"}]}],"service":"did:web:feeds.example.com"}
        """#.utf8)
        let extracted = try Self.extractAllDIDs(in: bareDIDPayload)
        #expect(extracted == [
            "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa",
            "did:plc:bbbbbbbbbbbbbbbbbbbbbbbb",
            "did:web:feeds.example.com",
        ])
        let manifestData = try Self.recorded("manifest")
        let manifest = try JSONDecoder().decode(CorpusManifest.self, from: manifestData)
        #expect(!extracted.isSubset(of: Set(manifest.verifiedLiveDids)))
    }

    @Test("recorded corpus decodes all embed kinds, facets, labels, non-Latin text, deleted/blocked/deep threads, and lazy unknowns")
    func recordedCorpusFeatureCoverage() throws {
        var embedKinds: Set<String> = []
        var facetKinds: Set<String> = []
        var labelValues: Set<String> = []
        var totalPostsChecked = 0

        func inspectPost(_ eagerPost: AppBskyFeedDefs.PostView, _ lazyNCPost: AppBskyFeedDefs.PostView, _ lazyFPost: AppBskyFeedDefs.PostView) throws {
            totalPostsChecked += 1
            if let embed = eagerPost.embed {
                switch embed {
                case .appBskyEmbedImagesView: embedKinds.insert("images")
                case .appBskyEmbedVideoView: embedKinds.insert("video")
                case .appBskyEmbedGalleryView: embedKinds.insert("gallery")
                case .appBskyEmbedExternalView: embedKinds.insert("external")
                case .appBskyEmbedRecordView: embedKinds.insert("record")
                case .appBskyEmbedRecordWithMediaView: embedKinds.insert("recordWithMedia")
                case .unexpected: embedKinds.insert("unexpected")
                }
            }
            for label in eagerPost.labels ?? [] {
                labelValues.insert(label.val)
            }
            for label in eagerPost.author.labels ?? [] {
                labelValues.insert(label.val)
            }

            // Verify eager vs lazy ATProtocolUnknown parity + hash parity + on-demand hydration on every real post.
            #expect(eagerPost.record.isTyped)
            #expect(!lazyNCPost.record.isTyped)
            #expect(!lazyFPost.record.isTyped)
            #expect(lazyNCPost.record == lazyFPost.record)
            #expect(lazyNCPost.record.hashValue == lazyFPost.record.hashValue)
            #expect(lazyNCPost.record.typeIdentifier == eagerPost.record.typeIdentifier)
            #expect(try lazyNCPost.record.toData() == eagerPost.record.toData())
            if let postRecord = eagerPost.record.decoded(AppBskyFeedPost.self) {
                let hydratedNC = try lazyNCPost.record.decode(as: AppBskyFeedPost.self)
                let hydratedF = try lazyFPost.record.decode(as: AppBskyFeedPost.self)
                #expect(hydratedNC == postRecord)
                #expect(hydratedF == postRecord)
                for facet in postRecord.facets ?? [] {
                    for feature in facet.features {
                        switch feature {
                        case .appBskyRichtextFacetMention: facetKinds.insert("mention")
                        case .appBskyRichtextFacetLink: facetKinds.insert("link")
                        case .appBskyRichtextFacetTag: facetKinds.insert("tag")
                        case .unexpected: facetKinds.insert("unexpected")
                        }
                    }
                }
            }
        }

        for name in ["author-feed-bsky", "author-feed-jp", "author-feed-arabic"] {
            let data = try Self.recorded(name)
            let eager = try Differential.eager { try Differential.decodeNewCodable(AppBskyFeedGetAuthorFeed.Output.self, data) }
            let lazyNC = try Differential.lazy { try Differential.decodeNewCodable(AppBskyFeedGetAuthorFeed.Output.self, data) }
            let lazyF = try Differential.lazy { try Differential.decodeFoundation(AppBskyFeedGetAuthorFeed.Output.self, data) }
            #expect(!eager.feed.isEmpty)
            for i in eager.feed.indices {
                try inspectPost(eager.feed[i].post, lazyNC.feed[i].post, lazyF.feed[i].post)
            }
        }

        for name in ["feed-whats-hot", "feed-science", "feed-ja-news"] {
            let data = try Self.recorded(name)
            let eager = try Differential.eager { try Differential.decodeNewCodable(AppBskyFeedGetFeed.Output.self, data) }
            let lazyNC = try Differential.lazy { try Differential.decodeNewCodable(AppBskyFeedGetFeed.Output.self, data) }
            let lazyF = try Differential.lazy { try Differential.decodeFoundation(AppBskyFeedGetFeed.Output.self, data) }
            #expect(!eager.feed.isEmpty)
            for i in eager.feed.indices {
                try inspectPost(eager.feed[i].post, lazyNC.feed[i].post, lazyF.feed[i].post)
            }
        }

        // All 5 standard embed types + gallery and all 3 facet feature types decoded cleanly.
        for requiredEmbed in ["images", "video", "external", "record", "recordWithMedia", "gallery"] {
            #expect(embedKinds.contains(requiredEmbed), "Missing embed kind \(requiredEmbed) in recorded corpus; saw \(embedKinds)")
        }
        for requiredFacet in ["mention", "link", "tag"] {
            #expect(facetKinds.contains(requiredFacet), "Missing facet kind \(requiredFacet) in recorded corpus; saw \(facetKinds)")
        }
        #expect(!labelValues.isEmpty, "Expected real labels across recorded corpus")
        #expect(!labelValues.contains("!no-unauthenticated"), "Opted-out !no-unauthenticated labels must be stripped")
        #expect(totalPostsChecked >= 90)

        /// Verify deleted (notFoundPost), blocked (blockedPost), and deep thread structures actually decoded.
        func walkThread(_ node: AppBskyFeedDefs.ThreadViewPost, depth: Int) -> (nodes: Int, maxDepth: Int, sawNotFound: Bool, sawBlocked: Bool) {
            var count = 1
            var deepest = depth
            var notFound = false
            var blocked = false
            if let parent = node.parent {
                switch parent {
                case let .appBskyFeedDefsThreadViewPost(p):
                    let r = walkThread(p, depth: depth + 1)
                    count += r.nodes; deepest = max(deepest, r.maxDepth); notFound = notFound || r.sawNotFound; blocked = blocked || r.sawBlocked
                case .appBskyFeedDefsNotFoundPost:
                    count += 1; deepest = max(deepest, depth + 1); notFound = true
                case .appBskyFeedDefsBlockedPost:
                    count += 1; deepest = max(deepest, depth + 1); blocked = true
                case .unexpected:
                    count += 1
                }
            }
            for reply in node.replies ?? [] {
                switch reply {
                case let .appBskyFeedDefsThreadViewPost(rNode):
                    let r = walkThread(rNode, depth: depth + 1)
                    count += r.nodes; deepest = max(deepest, r.maxDepth); notFound = notFound || r.sawNotFound; blocked = blocked || r.sawBlocked
                case .appBskyFeedDefsNotFoundPost:
                    count += 1; deepest = max(deepest, depth + 1); notFound = true
                case .appBskyFeedDefsBlockedPost:
                    count += 1; deepest = max(deepest, depth + 1); blocked = true
                case .unexpected:
                    count += 1
                }
            }
            return (count, deepest, notFound, blocked)
        }

        let longThread = try Differential.decodeNewCodable(AppBskyFeedGetPostThread.Output.self, Self.recorded("thread-long-deep"))
        guard case let .appBskyFeedDefsThreadViewPost(longRoot) = longThread.thread else {
            Issue.record("Expected threadViewPost root in thread-long-deep")
            return
        }
        let longStats = walkThread(longRoot, depth: 0)
        #expect(longStats.nodes >= 150)
        #expect(longStats.maxDepth >= 8)

        let notFoundThread = try Differential.decodeNewCodable(AppBskyFeedGetPostThread.Output.self, Self.recorded("thread-not-found-parent"))
        guard case let .appBskyFeedDefsThreadViewPost(nfRoot) = notFoundThread.thread else {
            Issue.record("Expected threadViewPost root in thread-not-found-parent")
            return
        }
        #expect(walkThread(nfRoot, depth: 0).sawNotFound, "Expected real app.bsky.feed.defs#notFoundPost node")

        let blockedThread = try Differential.decodeNewCodable(AppBskyFeedGetPostThread.Output.self, Self.recorded("thread-blocked-node"))
        guard case let .appBskyFeedDefsThreadViewPost(blkRoot) = blockedThread.thread else {
            Issue.record("Expected threadViewPost root in thread-blocked-node")
            return
        }
        #expect(walkThread(blkRoot, depth: 0).sawBlocked, "Expected real app.bsky.feed.defs#blockedPost node")

        // Verify non-Latin scripts decoded intact (Japanese, Arabic, Korean).
        let jpProfile = try Differential.decodeNewCodable(AppBskyActorDefs.ProfileViewDetailed.self, Self.recorded("profile-jp"))
        #expect(jpProfile.displayName?.contains("日本語") == true)
        let arabicFeed = try Differential.decodeNewCodable(AppBskyFeedGetAuthorFeed.Output.self, Self.recorded("author-feed-arabic"))
        let hasArabic = arabicFeed.feed.contains {
            ($0.post.record.decoded(AppBskyFeedPost.self)?.text ?? "").unicodeScalars.contains { (0x0600 ... 0x06FF).contains($0.value) }
        }
        #expect(hasArabic)
        let batchProfiles = try Differential.decodeNewCodable(AppBskyActorGetProfiles.Output.self, Self.recorded("profiles-batch"))
        let hasHangul = batchProfiles.profiles.contains {
            ($0.displayName ?? "").unicodeScalars.contains { (0xAC00 ... 0xD7AF).contains($0.value) }
        }
        #expect(hasHangul)

        // Verify pinned + reposted feed reasons decoded in author-feed-bsky.
        let bskyAuthorFeed = try Differential.decodeNewCodable(AppBskyFeedGetAuthorFeed.Output.self, Self.recorded("author-feed-bsky"))
        let sawPin = bskyAuthorFeed.feed.contains {
            if case .appBskyFeedDefsReasonPin = $0.reason {
                return true
            }
            return false
        }
        let sawRepost = bskyAuthorFeed.feed.contains {
            if case .appBskyFeedDefsReasonRepost = $0.reason {
                return true
            }
            return false
        }
        #expect(sawPin, "Expected real app.bsky.feed.defs#reasonPin in author-feed-bsky")
        #expect(sawRepost, "Expected real app.bsky.feed.defs#reasonRepost in author-feed-bsky")
    }

    @Test("recorded corpus decodes real quoted-record (viewRecord), recordWithMedia (images/video/external), and replyRef coverage")
    func recordedCorpusEmbedAndTypeCoverageGuard() throws {
        var quotedRecordViewCount = 0
        var quotedRecordPostCount = 0
        var recordWithMediaViewCount = 0
        var recordWithMediaPostCount = 0
        var recordWithMediaMediaKinds: Set<String> = []
        var fixturesWithQuotedRecord: Set<String> = []
        var fixturesWithRecordWithMedia: Set<String> = []

        func inspectPostView(_ post: AppBskyFeedDefs.PostView, fixture: String) {
            if let embed = post.embed {
                switch embed {
                case let .appBskyEmbedRecordView(recordView):
                    if case let .appBskyEmbedRecordViewRecord(viewRecord) = recordView.record {
                        #expect(viewRecord.value.decoded(AppBskyFeedPost.self) != nil, "\(fixture): quoted viewRecord value must decode as AppBskyFeedPost")
                        quotedRecordViewCount += 1
                        fixturesWithQuotedRecord.insert(fixture)
                    }
                case let .appBskyEmbedRecordWithMediaView(rwmView):
                    if case let .appBskyEmbedRecordViewRecord(viewRecord) = rwmView.record.record {
                        #expect(viewRecord.value.decoded(AppBskyFeedPost.self) != nil, "\(fixture): recordWithMedia viewRecord value must decode as AppBskyFeedPost")
                        recordWithMediaViewCount += 1
                        fixturesWithRecordWithMedia.insert(fixture)
                    }
                    switch rwmView.media {
                    case .appBskyEmbedImagesView: recordWithMediaMediaKinds.insert("images")
                    case .appBskyEmbedVideoView: recordWithMediaMediaKinds.insert("video")
                    case .appBskyEmbedExternalView: recordWithMediaMediaKinds.insert("external")
                    case .appBskyEmbedGalleryView: recordWithMediaMediaKinds.insert("gallery")
                    case .unexpected: recordWithMediaMediaKinds.insert("unexpected")
                    }
                default:
                    break
                }
            }
            if let postRecord = post.record.decoded(AppBskyFeedPost.self),
               let recordEmbed = postRecord.embed
            {
                switch recordEmbed {
                case .appBskyEmbedRecord:
                    quotedRecordPostCount += 1
                case .appBskyEmbedRecordWithMedia:
                    recordWithMediaPostCount += 1
                default:
                    break
                }
            }
        }

        func inspectFeedItems(_ items: [AppBskyFeedDefs.FeedViewPost], fixture: String) {
            for item in items {
                inspectPostView(item.post, fixture: fixture)
                if let reply = item.reply {
                    if case let .appBskyFeedDefsPostView(rootPost) = reply.root {
                        inspectPostView(rootPost, fixture: fixture)
                    }
                    if case let .appBskyFeedDefsPostView(parentPost) = reply.parent {
                        inspectPostView(parentPost, fixture: fixture)
                    }
                }
            }
        }

        func inspectThreadNode(_ node: AppBskyFeedDefs.ThreadViewPost, fixture: String) {
            inspectPostView(node.post, fixture: fixture)
            if case let .appBskyFeedDefsThreadViewPost(parent) = node.parent {
                inspectThreadNode(parent, fixture: fixture)
            }
            for reply in node.replies ?? [] {
                if case let .appBskyFeedDefsThreadViewPost(child) = reply {
                    inspectThreadNode(child, fixture: fixture)
                }
            }
        }

        for name in ["author-feed-bsky", "author-feed-jp", "author-feed-arabic"] {
            let output = try Differential.eager {
                try Differential.decodeNewCodable(AppBskyFeedGetAuthorFeed.Output.self, Self.recorded(name))
            }
            inspectFeedItems(output.feed, fixture: name)
        }

        for name in ["feed-whats-hot", "feed-science", "feed-ja-news"] {
            let output = try Differential.eager {
                try Differential.decodeNewCodable(AppBskyFeedGetFeed.Output.self, Self.recorded(name))
            }
            inspectFeedItems(output.feed, fixture: name)
        }

        for name in ["thread-long-deep", "thread-bsky-announcement", "thread-not-found-parent", "thread-blocked-node"] {
            let output = try Differential.eager {
                try Differential.decodeNewCodable(AppBskyFeedGetPostThread.Output.self, Self.recorded(name))
            }
            if name == "thread-bsky-announcement" {
                #expect(output.threadgate != nil, "thread-bsky-announcement must preserve top-level threadgate coverage")
            }
            if case let .appBskyFeedDefsThreadViewPost(root) = output.thread {
                inspectThreadNode(root, fixture: name)
            }
        }

        // Guard against silent coverage loss from future opt-out stripping:
        // both quoted-record (embed.record + viewRecord) and recordWithMedia must decode cleanly.
        #expect(quotedRecordViewCount >= 20, "Expected >= 20 decoded embed.record#viewRecord embeds; saw \(quotedRecordViewCount)")
        #expect(quotedRecordPostCount >= 20, "Expected >= 20 decoded AppBskyFeedPost embed.record payloads; saw \(quotedRecordPostCount)")
        #expect(recordWithMediaViewCount >= 4, "Expected >= 4 decoded embed.recordWithMedia#view embeds; saw \(recordWithMediaViewCount)")
        #expect(recordWithMediaPostCount >= 4, "Expected >= 4 decoded AppBskyFeedPost embed.recordWithMedia payloads; saw \(recordWithMediaPostCount)")
        for mediaKind in ["images", "video", "external"] {
            #expect(
                recordWithMediaMediaKinds.contains(mediaKind),
                "Expected recordWithMedia media variant '\(mediaKind)'; saw \(recordWithMediaMediaKinds)"
            )
        }
        #expect(
            fixturesWithRecordWithMedia.contains("author-feed-jp"),
            "author-feed-jp must retain real decoded recordWithMedia embeds"
        )
        #expect(
            fixturesWithRecordWithMedia.contains("feed-whats-hot"),
            "feed-whats-hot must retain real decoded recordWithMedia embeds"
        )
        #expect(
            fixturesWithRecordWithMedia.contains("thread-bsky-announcement"),
            "thread-bsky-announcement must retain real decoded recordWithMedia embeds"
        )
        #expect(
            fixturesWithQuotedRecord.contains("thread-bsky-announcement"),
            "thread-bsky-announcement must retain real decoded quoted-record (viewRecord) embeds"
        )

        // Independently walk raw JSON across all 18 fixtures to confirm >= 43 distinct $types
        // (including app.bsky.feed.post#replyRef, record, and recordWithMedia) and zero opt-outs.
        var rawTypes: Set<String> = []
        func collectRawTypes(_ value: Any) {
            if let dict = value as? [String: Any] {
                if let type = dict["$type"] as? String {
                    rawTypes.insert(type)
                }
                for child in dict.values {
                    collectRawTypes(child)
                }
            } else if let array = value as? [Any] {
                for element in array {
                    collectRawTypes(element)
                }
            }
        }
        for name in Self.recordedFixtureNames.sorted() {
            let data = try Self.recorded(name)
            let violations = try Self.privacyAndCredentialViolations(in: data, fixtureName: "\(name).json")
            #expect(violations.isEmpty, "\(name).json privacy/credential violation: \(violations)")
            let json = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            collectRawTypes(json)
        }
        #expect(rawTypes.count >= 43, "Expected >= 43 distinct raw $types across recorded corpus; saw \(rawTypes.count)")
        for requiredType in [
            "app.bsky.embed.record",
            "app.bsky.embed.record#view",
            "app.bsky.embed.record#viewRecord",
            "app.bsky.embed.recordWithMedia",
            "app.bsky.embed.recordWithMedia#view",
            "app.bsky.feed.post#replyRef",
        ] {
            #expect(rawTypes.contains(requiredType), "Missing raw $type '\(requiredType)' in recorded corpus")
        }
    }

    @Test("recorded corpus BskyJSON parse and deterministic serialization parity")
    func recordedBskyJSONParity() throws {
        for name in Self.recordedFixtureNames.sorted() {
            let data = try Self.recorded(name)
            let ncParsed = try BskyJSON.parse(data)
            let fParsed = try _PetrelSerializationBackendControl.withFoundationFallback {
                try BskyJSON.parse(data)
            }
            #expect(ncParsed == fParsed, "\(name): BskyJSON.parse NewCodable != Foundation")
            let ncSerialized = try ncParsed.serialized()
            let fSerialized = try _PetrelSerializationBackendControl.withFoundationFallback {
                try fParsed.serialized()
            }
            #expect(ncSerialized == fSerialized, "\(name): BskyJSON.serialized NewCodable != Foundation")
        }
    }

    // MARK: Synthetic Fixtures (endpoints requiring auth / blocked unauthenticated)

    @Test("timeline — synthetic (getTimeline requires auth)")
    func timeline() throws {
        try Self.assertDifferential(
            AppBskyFeedGetTimeline.Output.self,
            Self.timelineJSON,
            "timeline",
            equals: { $0.cursor == $1.cursor && $0.feed == $1.feed }
        )
    }

    @Test("post thread — synthetic (combined blocked + not-found replies)")
    func thread() throws {
        try Self.assertDifferential(
            AppBskyFeedGetPostThread.Output.self,
            Self.threadJSON,
            "thread",
            equals: { $0.thread == $1.thread && $0.threadgate == $1.threadgate }
        )
    }

    @Test("notifications — synthetic (listNotifications requires auth)")
    func notifications() throws {
        try Self.assertDifferential(
            AppBskyNotificationListNotifications.Output.self,
            Self.notificationsJSON,
            "notifications",
            equals: { $0.cursor == $1.cursor && $0.notifications == $1.notifications && $0.priority == $1.priority && $0.seenAt == $1.seenAt }
        )
    }

    @Test("searchPosts — synthetic (public.api.bsky.app returns HTTP 403 unauthenticated)")
    func searchPosts() throws {
        try Self.assertDifferential(
            AppBskyFeedSearchPosts.Output.self,
            Self.searchPostsJSON,
            "searchPosts",
            equals: { $0.cursor == $1.cursor && $0.hitsTotal == $1.hitsTotal && $0.posts == $1.posts }
        )
    }

    @Test("records: post, post view, and an open-union unknown")
    func records() throws {
        try Self.assertDifferential(AppBskyFeedPost.self, Data(Self.postRecordJSON.utf8), "post record")
        try Self.assertDifferential(AppBskyFeedDefs.PostView.self, Data(Self.postViewJSON(rkey: "3lahs2x7c2c2a").utf8), "post view")
        try Self.assertDifferential(ATProtocolUnknown.self, Data(Self.postRecordJSON.utf8), "post as unknown")
        let record = Data(Self.postRecordJSON.utf8)
        let eagerUnknown = try Differential.decodeNewCodable(ATProtocolUnknown.self, record)
        for lazyUnknown in try [
            Differential.lazy { try Differential.decodeNewCodable(ATProtocolUnknown.self, record) },
            Differential.lazy { try Differential.decodeFoundation(ATProtocolUnknown.self, record) },
        ] {
            #expect(try lazyUnknown.toData() == eagerUnknown.toData())
            #expect(try lazyUnknown.decode(as: AppBskyFeedPost.self) == eagerUnknown.decode(as: AppBskyFeedPost.self))
        }
    }

    @Test("$type re-serialisation helper really moves $type")
    func reserializeHelper() throws {
        let source = Data(#"{"b":1,"$type":"x.y.z","a":{"$type":"q.r.s","z":true}}"#.utf8)
        let first = try String(decoding: Differential.reserialize(source, typeKey: .first), as: UTF8.self)
        let last = try String(decoding: Differential.reserialize(source, typeKey: .last), as: UTF8.self)
        #expect(first == #"{"$type":"x.y.z","a":{"$type":"q.r.s","z":true},"b":1}"#)
        #expect(last == #"{"a":{"z":true,"$type":"q.r.s"},"b":1,"$type":"x.y.z"}"#)
        let big = try String(decoding: Differential.reserialize(Data(#"{"n":9007199254740993}"#.utf8), typeKey: .first), as: UTF8.self)
        #expect(big == #"{"n":9007199254740993}"#)
    }
}
