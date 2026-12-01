import Foundation
@_spi(Testing) @testable import Petrel
import PetrelCore
import Synchronization
import Testing

@Suite("ATProtocolValueContainer typed-first dispatch & bounded-depth guards")
struct ATProtocolValueContainerTypedFirstTests {
    @Test("Enum layout fits inline in 24-byte existential buffer")
    func containerLayoutFitsInline() {
        #expect(MemoryLayout<ATProtocolValueContainer>.size <= 24)
        #expect(MemoryLayout<ATProtocolValueContainer>.stride <= 24)
        #expect(MemoryLayout<LexiconCodingKey>.size <= 16)
    }

    @Test("Typed-first matches legacy dynamic decoding across valid, degraded, and adversarial JSON")
    func differentialEquivalenceWithLegacyDecoder() {
        let validCID = CID.fromDAGCBOR(Data("typed-first-cid".utf8)).string
        let payloads: [String] = [
            // Clean app.bsky.feed.post with facets, langs, reply, images embed
            """
            {
              "$type": "app.bsky.feed.post",
              "text": "Hello @alice.bsky.social check https://catbird.blue #atproto",
              "createdAt": "2026-11-30T12:00:00.000Z",
              "langs": ["en", "en-US", "ja"],
              "facets": [
                {
                  "index": { "byteStart": 6, "byteEnd": 24 },
                  "features": [
                    { "$type": "app.bsky.richtext.facet#mention", "did": "did:plc:z72i7hdynmk6r22z27h6tvur" }
                  ]
                },
                {
                  "index": { "byteStart": 31, "byteEnd": 51 },
                  "features": [
                    { "$type": "app.bsky.richtext.facet#link", "uri": "https://catbird.blue/path?q=1#top" }
                  ]
                }
              ],
              "reply": {
                "root": { "cid": "\(validCID)", "uri": "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3k2yihcrp6f2c" },
                "parent": { "cid": "\(validCID)", "uri": "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3k2yihcrp6f2d" }
              }
            }
            """,
            // Explicit null on optional fields
            """
            {
              "$type": "app.bsky.feed.post",
              "text": "Explicit nulls",
              "createdAt": "2026-11-30T12:00:00Z",
              "langs": null,
              "reply": null
            }
            """,
            // Undeclared extraFields including nested unknown objects, arrays, booleans, and null
            """
            {
              "$type": "app.bsky.feed.post",
              "text": "With extra fields",
              "createdAt": "2026-11-30T12:00:00Z",
              "futureScalar": "preserved",
              "futureFlag": true,
              "futureCount": 42,
              "futureNull": null,
              "futureNested": { "$type": "com.example.future#widget", "items": [1, "two", false] }
            }
            """,
            // Degraded optional field (`tags` is string instead of [String])
            """
            {
              "$type": "app.bsky.feed.post",
              "text": "Malformed optional tags",
              "createdAt": "2026-11-30T12:00:00Z",
              "tags": "not-an-array"
            }
            """,
            // Missing required field (`createdAt`) -> demotes cleanly to `.unknownType`
            """
            {
              "$type": "app.bsky.feed.post",
              "text": "Missing createdAt"
            }
            """,
            // Fractional float in untyped extra field (lenient `.float`, strict throws)
            """
            {
              "$type": "app.bsky.feed.post",
              "text": "Fractional extra field",
              "createdAt": "2026-11-30T12:00:00Z",
              "score": 1.5
            }
            """,
            // Unsigned integer overflow > Int64.max (throws in both lenient and strict)
            """
            {
              "$type": "app.bsky.feed.post",
              "text": "Overflow",
              "createdAt": "2026-11-30T12:00:00Z",
              "overflow": 9223372036854775808
            }
            """,
            // Invalid single-key `$link` inside extra field (throws)
            """
            {
              "$type": "app.bsky.feed.post",
              "text": "Bad link",
              "createdAt": "2026-11-30T12:00:00Z",
              "badLink": { "$link": "not-a-valid-cid" }
            }
            """,
            // CIDv0 `$link` (rejected per ATProto data model)
            """
            {
              "$type": "app.bsky.feed.post",
              "text": "CIDv0 link",
              "createdAt": "2026-11-30T12:00:00Z",
              "v0Link": { "$link": "QmPZ9gcCEpqKTo6aq61g2nXGUhM4iCL3ewB6LDXZCtioEB" }
            }
            """,
            // Multi-key `$link` lookalike (valid ordinary object, does NOT throw)
            """
            {
              "$type": "app.bsky.feed.post",
              "text": "Lookalike link object",
              "createdAt": "2026-11-30T12:00:00Z",
              "lookalike": { "$link": "not-a-valid-cid", "extra": 1 }
            }
            """,
            // Valid `$bytes` (unpadded + padded) and multi-key `$bytes` lookalike
            """
            {
              "$type": "app.bsky.feed.post",
              "text": "Bytes test",
              "createdAt": "2026-11-30T12:00:00Z",
              "rawBytes": { "$bytes": "AAECAw" },
              "lookalikeBytes": { "$bytes": "not-base64%%%", "extra": true }
            }
            """,
            // Valid Blob in embed vs malformed Blob (negative size)
            """
            {
              "$type": "app.bsky.feed.post",
              "text": "Image blob post",
              "createdAt": "2026-11-30T12:00:00Z",
              "embed": {
                "$type": "app.bsky.embed.images",
                "images": [
                  {
                    "alt": "cat",
                    "image": {
                      "$type": "blob",
                      "ref": { "$link": "\(validCID)" },
                      "mimeType": "image/jpeg",
                      "size": 1024
                    }
                  }
                ]
              }
            }
            """,
            """
            {
              "$type": "app.bsky.feed.post",
              "text": "Malformed blob size",
              "createdAt": "2026-11-30T12:00:00Z",
              "badBlob": {
                "$type": "blob",
                "ref": { "$link": "\(validCID)" },
                "mimeType": "image/jpeg",
                "size": -5
              }
            }
            """,
            // Blob carrying extra sibling key or multi-key ref lookalike inside embed
            """
            {
              "$type": "app.bsky.feed.post",
              "text": "Blob with extra ref sibling",
              "createdAt": "2026-11-30T12:00:00Z",
              "embed": {
                "$type": "app.bsky.embed.images",
                "images": [
                  {
                    "alt": "cat",
                    "aspectRatio": { "$type": 123, "width": 640, "height": 480 },
                    "image": {
                      "$type": "blob",
                      "ref": { "$link": "\(validCID)", "extra": 1 },
                      "mimeType": "image/jpeg",
                      "size": 1024
                    }
                  }
                ]
              }
            }
            """,
        ]

        for (index, json) in payloads.enumerated() {
            let data = Data(json.utf8)
            assertMatchesLegacy(data: data, decoder: JSONDecoder(), label: "lenient[\(index)]")
            assertMatchesLegacy(data: data, decoder: ATProtoDecoding.strictJSONDecoder(), label: "strict[\(index)]")
        }

        // Non-identity keyDecodingStrategy must also match legacy behavior identically.
        let snakeJSON = Data(
            """
            {
              "$type": "app.bsky.feed.post",
              "text": "Snake case strategy",
              "created_at": "2026-11-30T12:00:00Z",
              "extra_key": { "nested_value": 7 }
            }
            """.utf8
        )
        let snakeDecoder = JSONDecoder()
        snakeDecoder.keyDecodingStrategy = .convertFromSnakeCase
        assertMatchesLegacy(data: snakeJSON, decoder: snakeDecoder, label: "convertFromSnakeCase")
    }

    @Test("Depth-63 degraded open-union chains execute in strictly linear O(depth) bounded passes")
    func depth63DegradedOpenUnionChainsAreLinear() {
        // Swift Testing runs @Test bodies on cooperative worker threads with a 512 KB stack.
        // In unoptimized `-Onone` Debug builds, 63 nested `app.bsky.feed.post` + `facets[].features[]`
        // wrappers (~130 nested Foundation JSONDecoder containers) exceed 512 KB of stack frames
        // on the legacy raw-first baseline. Run the deep-recursion check on an 8 MB thread
        // (matching main-thread stack size) so both `-Onone` and `-O` builds verify depth 63 cleanly.
        let failures = runOn8MBStack { () -> [String] in
            var failures: [String] = []
            ChainProbeCounter.registerOnce()

            let depth = 63
            let bottoms: [(name: String, leafJSON: String)] = [
                ("valid_int", #"{"leaf": 42}"#),
                ("lenient_float", #"{"leaf": 1.5}"#),
                ("invalid_link", #"{"$link": "not-a-valid-cid"}"#),
                ("cid_v0_link", #"{"$link": "QmPZ9gcCEpqKTo6aq61g2nXGUhM4iCL3ewB6LDXZCtioEB"}"#),
                ("uint64_overflow", #"{"leaf": 9223372036854775808}"#),
            ]

            // 1. Instrumented custom registered record chain at depth 63 (both clean & degraded optional field)
            for degraded in [false, true] {
                for (name, leafJSON) in bottoms {
                    let chainData = makeInstrumentedChainJSON(depth: depth, degraded: degraded, bottomJSON: leafJSON)

                    for strict in [false, true] {
                        let makeDecoder: () -> JSONDecoder = {
                            strict ? ATProtoDecoding.strictJSONDecoder() : JSONDecoder()
                        }

                        let (legacyOutcome, legacyPasses) = ChainProbeCounter.measure {
                            ATProtocolValueContainer.withLegacyDynamicDecoding {
                                Result { try makeDecoder().decode(ATProtocolValueContainer.self, from: chainData) }
                            }
                        }

                        let (typedFirstOutcome, typedFirstPasses) = ChainProbeCounter.measure {
                            Result { try makeDecoder().decode(ATProtocolValueContainer.self, from: chainData) }
                        }

                        if let mismatch = outcomeMismatchMessage(
                            typedFirstOutcome,
                            legacyOutcome,
                            label: "instrumented depth=\(depth) degraded=\(degraded) strict=\(strict) bottom=\(name)"
                        ) {
                            failures.append(mismatch)
                        }

                        // Without the TypedFirstScope non-nesting guard, depth 63 would perform 2^63 passes.
                        // With the guard, typed-first executes at most O(depth) passes (<= 2 * depth + 2).
                        let limit = max(2 * legacyPasses + 2, 2 * depth + 2)
                        if typedFirstPasses > limit {
                            failures.append(
                                "Expected linear O(depth) passes at depth \(depth), got typedFirst=\(typedFirstPasses) vs legacy=\(legacyPasses)"
                            )
                        }
                    }
                }
            }

            // 2. Real generated `app.bsky.feed.post` nested to depth 63 rotating across `embed`, `labels`, and `facets` open unions
            for (name, leafJSON) in bottoms {
                let postChainData = makePostOpenUnionChainJSON(depth: depth, bottomJSON: leafJSON)
                if let mismatch = legacyMismatchMessage(
                    data: postChainData,
                    decoder: JSONDecoder(),
                    label: "post-chain-lenient-\(name)"
                ) {
                    failures.append(mismatch)
                }
                if let mismatch = legacyMismatchMessage(
                    data: postChainData,
                    decoder: ATProtoDecoding.strictJSONDecoder(),
                    label: "post-chain-strict-\(name)"
                ) {
                    failures.append(mismatch)
                }
            }
            return failures
        }
        for failure in failures {
            Issue.record(Comment(rawValue: failure))
        }
    }

    @Test("Compact URI, ATProtocolURI, DID, and LanguageCodeContainer preserve full wire and semantic fidelity")
    func compactIdentifierAndLanguageFidelity() throws {
        let rawURI = "https://catbird.blue:8443/feed/post?limit=50&cursor=abc#top"
        let uri = URI(uriString: rawURI)
        #expect(uri.uriString() == rawURI)
        #expect(uri.scheme == "https")
        #expect(uri.authority == "catbird.blue")
        #expect(uri.path == "/feed/post")
        #expect(uri.query == "limit=50&cursor=abc")
        #expect(uri.fragment == "top")

        let rawATURI = "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3k2yihcrp6f2c"
        let atURI = try ATProtocolURI(uriString: rawATURI)
        #expect(atURI.uriString() == rawATURI)
        #expect(atURI.authority == "did:plc:z72i7hdynmk6r22z27h6tvur")
        #expect(atURI.collection == "app.bsky.feed.post")
        #expect(atURI.recordKey == "3k2yihcrp6f2c")

        let did = try DID(didString: "did:plc:z72i7hdynmk6r22z27h6tvur")
        #expect(did.didString() == "did:plc:z72i7hdynmk6r22z27h6tvur")
        #expect(did.method == "plc")
        #expect(did.authority == "z72i7hdynmk6r22z27h6tvur")

        let langJSON = Data(#"["en", "pt-BR", "zh-Hant-HK"]"#.utf8)
        let langs = try JSONDecoder().decode([LanguageCodeContainer].self, from: langJSON)
        #expect(langs.map(\.languageTag) == ["en", "pt-BR", "zh-Hant-HK"])
        #expect(langs[1].lang.languageCode?.identifier == "pt")
        let reencoded = try JSONEncoder().encode(langs)
        let roundTripped = try JSONDecoder().decode([LanguageCodeContainer].self, from: reencoded)
        #expect(roundTripped == langs)
    }

    // MARK: - Helpers

    private final class ThreadResultBox<T>: @unchecked Sendable {
        var value: T?
    }

    private func runOn8MBStack<T: Sendable>(_ body: @Sendable @escaping () -> T) -> T {
        let box = ThreadResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            box.value = body()
            done.signal()
        }
        thread.stackSize = 8 * 1024 * 1024
        thread.start()
        done.wait()
        return box.value!
    }

    private func legacyMismatchMessage(
        data: Data,
        decoder: @autoclosure () -> JSONDecoder,
        label: String
    ) -> String? {
        let legacy = ATProtocolValueContainer.withLegacyDynamicDecoding {
            Result { try decoder().decode(ATProtocolValueContainer.self, from: data) }
        }
        let current = Result { try decoder().decode(ATProtocolValueContainer.self, from: data) }
        return outcomeMismatchMessage(current, legacy, label: label)
    }

    private func outcomeMismatchMessage(
        _ lhs: Result<ATProtocolValueContainer, any Error>,
        _ rhs: Result<ATProtocolValueContainer, any Error>,
        label: String
    ) -> String? {
        switch (lhs, rhs) {
        case let (.success(a), .success(b)):
            return a == b ? nil : "Decoded value mismatch for \(label)"
        case (.failure, .failure):
            return nil
        case let (.success(a), .failure(bError)):
            return "Typed-first succeeded (\(a)) where legacy threw (\(bError)) for \(label)"
        case let (.failure(aError), .success(b)):
            return "Typed-first threw (\(aError)) where legacy succeeded (\(b)) for \(label)"
        }
    }

    private func assertMatchesLegacy(data: Data, decoder: @autoclosure () -> JSONDecoder, label: String) {
        let legacy = ATProtocolValueContainer.withLegacyDynamicDecoding {
            Result { try decoder().decode(ATProtocolValueContainer.self, from: data) }
        }
        let current = Result { try decoder().decode(ATProtocolValueContainer.self, from: data) }
        assertSameOutcome(current, legacy, label: label)
    }

    private func assertSameOutcome(
        _ lhs: Result<ATProtocolValueContainer, any Error>,
        _ rhs: Result<ATProtocolValueContainer, any Error>,
        label: String
    ) {
        switch (lhs, rhs) {
        case let (.success(a), .success(b)):
            #expect(a == b, "Decoded value mismatch for \(label)")
        case (.failure, .failure):
            break
        case let (.success(a), .failure(bError)):
            Issue.record("Typed-first succeeded (\(a)) where legacy threw (\(bError)) for \(label)")
        case let (.failure(aError), .success(b)):
            Issue.record("Typed-first threw (\(aError)) where legacy succeeded (\(b)) for \(label)")
        }
    }

    private func makeInstrumentedChainJSON(depth: Int, degraded: Bool, bottomJSON: String) -> Data {
        var current = """
        {
          "$type": "test.petrel.unknownWrapper",
          "bottom": \(bottomJSON)
        }
        """
        for level in 0 ..< depth {
            let countField = degraded ? #""count": "degraded-at-\#(level)""# : #""count": \#(level)"#
            current = """
            {
              "$type": "test.petrel.depth63Chain",
              \(countField),
              "child": {
                "$type": "test.petrel.unknownCarrier",
                "next": \(current)
              }
            }
            """
        }
        return Data(current.utf8)
    }

    private func makePostOpenUnionChainJSON(depth: Int, bottomJSON: String) -> Data {
        var current = """
        {
          "$type": "com.example.unknownBottom",
          "payload": \(bottomJSON)
        }
        """
        for level in 0 ..< depth {
            let degradedAttr = (level % 5 == 0) ? #", "tags": "degraded-tags""# : ""
            switch level % 3 {
            case 0:
                current = """
                {
                  "$type": "app.bsky.feed.post",
                  "text": "level-\(level)",
                  "createdAt": "2026-11-30T12:00:00Z"\(degradedAttr),
                  "embed": {
                    "$type": "com.example.unknownEmbed",
                    "child": \(current)
                  }
                }
                """
            case 1:
                current = """
                {
                  "$type": "app.bsky.feed.post",
                  "text": "level-\(level)",
                  "createdAt": "2026-11-30T12:00:00Z"\(degradedAttr),
                  "labels": {
                    "$type": "com.example.unknownLabels",
                    "child": \(current)
                  }
                }
                """
            default:
                current = """
                {
                  "$type": "app.bsky.feed.post",
                  "text": "level-\(level)",
                  "createdAt": "2026-11-30T12:00:00Z"\(degradedAttr),
                  "facets": [
                    {
                      "index": { "byteStart": 0, "byteEnd": 5 },
                      "features": [
                        {
                          "$type": "com.example.unknownFeature",
                          "child": \(current)
                        }
                      ]
                    }
                  ]
                }
                """
            }
        }
        return Data(current.utf8)
    }
}

// MARK: - Instrumented chain record for O(depth) pass verification

private final class ChainCounterBox: Sendable {
    let count = Mutex(0)
}

private enum ChainProbeCounter {
    private static let registered = Mutex(false)
    @TaskLocal static var box: ChainCounterBox?

    static func registerOnce() {
        registered.withLock { done in
            guard !done else { return }
            done = true
            ATProtocolValueContainer.registerDecoder(
                forType: InstrumentedChainRecord.typeIdentifier,
                as: InstrumentedChainRecord.self
            )
        }
    }

    static func recordDecode() {
        box?.count.withLock { $0 += 1 }
    }

    static func measure<R>(_ body: () -> R) -> (R, Int) {
        let counter = ChainCounterBox()
        let result = $box.withValue(counter, operation: body)
        let total = counter.count.withLock { $0 }
        return (result, total)
    }
}

private enum InstrumentedOpenUnion: ATProtocolCodable, ATProtocolValue {
    case unexpected(ATProtocolValueContainer)

    init(from decoder: Decoder) throws {
        let value = try ATProtocolValueContainer(from: decoder)
        self = .unexpected(value)
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case let .unexpected(value):
            try value.encode(to: encoder)
        }
    }

    func isEqual(to other: any ATProtocolValue) -> Bool {
        guard let other = other as? Self else { return false }
        return self == other
    }

    func toCBORValue() throws -> Any {
        switch self {
        case let .unexpected(value):
            return try value.toCBORValue()
        }
    }
}

private struct InstrumentedChainRecord: ATProtocolCodable, ATProtocolValue {
    static let typeIdentifier = "test.petrel.depth63Chain"

    let count: Int?
    let child: InstrumentedOpenUnion?
    let extraFields: [String: ATProtocolValueContainer]

    init(from decoder: Decoder) throws {
        ChainProbeCounter.recordDecode()
        let strict = decoder.isATProtoStrictDecoding
        let container = try decoder.container(keyedBy: LexiconCodingKey.self)
        var malformed: Set<String> = []
        do {
            count = try container.decodeIfPresent(Int.self, forKey: "count", rejectingNull: strict)
        } catch {
            guard !strict else { throw error }
            count = nil
            malformed.insert("count")
        }
        do {
            child = try container.decodeIfPresent(InstrumentedOpenUnion.self, forKey: "child", rejectingNull: strict)
        } catch {
            guard !strict else { throw error }
            child = nil
            malformed.insert("child")
        }
        extraFields = try ATProtocolValueContainer._decodeExtraFields(
            from: container,
            knownKeys: ["$type", "count", "child"],
            keepingMalformed: malformed
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: LexiconCodingKey.self)
        try container.encode(Self.typeIdentifier, forKey: "$type")
        if let count {
            try container.encode(count, forKey: "count")
        }
        if let child {
            try container.encode(child, forKey: "child")
        }
        if !extraFields.isEmpty {
            try ATProtocolValueContainer.encodeExtraFields(extraFields, to: encoder) { key in
                switch key {
                case "$type": return true
                case "count": return count != nil
                case "child": return child != nil
                default: return false
                }
            }
        }
    }

    func isEqual(to other: any ATProtocolValue) -> Bool {
        guard let other = other as? Self else { return false }
        return self == other
    }

    func toCBORValue() throws -> Any {
        var map = OrderedCBORMap(minimumCapacity: 3)
        map.append(key: "$type", value: Self.typeIdentifier)
        if let count {
            map.append(key: "count", value: count)
        }
        if let child {
            try map.append(key: "child", value: child.toCBORValue())
        }
        if extraFields.isEmpty {
            return map
        }
        return try ATProtocolValueContainer.addingExtraFields(extraFields, to: map) { key in
            switch key {
            case "$type": return true
            case "count": return count != nil
            case "child": return child != nil
            default: return false
            }
        }
    }
}
