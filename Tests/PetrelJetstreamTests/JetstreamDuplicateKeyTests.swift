import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import Petrel
import PetrelFirehose
@testable import PetrelJetstream
import PetrelStreamingTestSupport
import Testing

/// Regression tests for duplicate JSON keys across all four hand-written object loops in
/// `JetstreamWire.swift`:
/// - `decodeV2Frame` (v2 envelope): rejects duplicate `$type`, `payload`, `error`; keeps
///   first-occurrence-wins for advisory `message`.
/// - `decodeV2Payload` (v2 payload): rejects duplicate `$type`, `seq`, `did`, `time`, `rev`,
///   `operation`, `collection`, `rkey`, `cid`, `record`, `identity`, `account`, `sync`, `name`;
///   keeps first-occurrence-wins for advisory `message`.
/// - `decodeLegacyFrame` (v1 envelope): rejects duplicate `kind`, `did`, `time_us`, `commit`,
///   `identity`, `account`.
/// - `decodeLegacyCommitObject` (v1 commit): rejects duplicate `rev`, `operation`, `collection`,
///   `rkey`, `cid`, `record`.
@Suite("Jetstream duplicate key handling")
struct JetstreamDuplicateKeyTests {
    private static func expectDuplicateMalformed(
        _ data: Data,
        legacy: Bool = false,
        expectedKey: String
    ) {
        do {
            let frame = legacy
                ? try JetstreamWire.decodeLegacyFrame(data)
                : try JetstreamWire.decodeFrame(data)
            Issue.record("expected malformedFrame for duplicate '\(expectedKey)', got \(frame)")
        } catch let JetstreamWireError.malformedFrame(detail) {
            #expect(detail.contains("duplicate key \"\(expectedKey)\""), "unexpected detail: \(detail)")
        } catch {
            Issue.record("expected JetstreamWireError.malformedFrame, got \(error)")
        }
    }

    // MARK: - v2 envelope (`decodeV2Frame`)

    @Test("v2 envelope rejects duplicate $type, payload, and error (including escaped keys and null-first)")
    func v2EnvelopeRejectsSecurityRelevantDuplicates() {
        // Duplicate $type (type confusion between message and terminal error)
        Self.expectDuplicateMalformed(
            Data(#"{"$type":"message","$type":"error","error":"FutureCursor","payload":{"$type":"network.bsky.jetstream.subscribeEvents#info","name":"OutdatedCursor"}}"#.utf8),
            expectedKey: "$type"
        )
        // Duplicate $type with identical value
        Self.expectDuplicateMalformed(
            Data(#"{"$type":"error","$type":"error","error":"FutureCursor"}"#.utf8),
            expectedKey: "$type"
        )
        // Duplicate $type via JSON Unicode escape (`\u0024type`)
        Self.expectDuplicateMalformed(
            Data(#"{"$type":"message","\u0024type":"message","payload":{"$type":"network.bsky.jetstream.subscribeEvents#info","name":"OutdatedCursor"}}"#.utf8),
            expectedKey: "$type"
        )
        // Duplicate $type where first value is non-string
        Self.expectDuplicateMalformed(
            Data(#"{"$type":123,"$type":"error","error":"FutureCursor"}"#.utf8),
            expectedKey: "$type"
        )
        // Duplicate payload (payload smuggling)
        Self.expectDuplicateMalformed(
            Data(#"{"$type":"message","payload":{"$type":"network.bsky.jetstream.subscribeEvents#info","name":"First"},"payload":{"$type":"network.bsky.jetstream.subscribeEvents#info","name":"Second"}}"#.utf8),
            expectedKey: "payload"
        )
        // Duplicate payload where first value is null
        Self.expectDuplicateMalformed(
            Data(#"{"$type":"message","payload":null,"payload":{"$type":"network.bsky.jetstream.subscribeEvents#info","name":"Second"}}"#.utf8),
            expectedKey: "payload"
        )
        // Duplicate error name (ConsumerTooSlow reconnect vs terminal error confusion)
        Self.expectDuplicateMalformed(
            Data(#"{"$type":"error","error":"FutureCursor","error":"ConsumerTooSlow"}"#.utf8),
            expectedKey: "error"
        )
    }

    @Test("v2 envelope keeps first occurrence for advisory message (including null/invalid first) and still validates duplicate syntax")
    func v2EnvelopeMessageFirstWins() throws {
        let bothStrings = Data(#"{"$type":"error","error":"FutureCursor","message":"first","message":"second"}"#.utf8)
        guard case let .error(name, message) = try JetstreamWire.decodeFrame(bothStrings) else {
            Issue.record("expected .error")
            return
        }
        #expect(name == "FutureCursor")
        #expect(message == "first")

        // Invalid/null first occurrence must still win (stay nil, not overwritten by second string).
        let nullFirst = Data(#"{"$type":"error","error":"FutureCursor","message":null,"message":"second"}"#.utf8)
        guard case let .error(nullName, nullMessage) = try JetstreamWire.decodeFrame(nullFirst) else {
            Issue.record("expected .error")
            return
        }
        #expect(nullName == "FutureCursor")
        #expect(nullMessage == nil)

        // Escaped duplicate message key also resolves first-wins.
        let escapedDup = Data(#"{"$type":"error","error":"FutureCursor","message":"first","\u006dessage":"second"}"#.utf8)
        guard case let .error(_, escapedMsg) = try JetstreamWire.decodeFrame(escapedDup) else {
            Issue.record("expected .error")
            return
        }
        #expect(escapedMsg == "first")

        // Syntactically malformed second message value must still be rejected.
        let malformedSecond = Data(#"{"$type":"error","error":"FutureCursor","message":"first","message":tru}"#.utf8)
        #expect(throws: JetstreamWireError.self) {
            _ = try JetstreamWire.decodeFrame(malformedSecond)
        }
    }

    // MARK: - v2 payload (`decodeV2Payload`)

    @Test(
        "v2 payload rejects every security-relevant duplicate key",
        arguments: [
            ("$type", #""$type":"network.bsky.jetstream.subscribeEvents#commit","$type":"network.bsky.jetstream.subscribeEvents#account","seq":1,"did":"did:plc:a","time":"2026-08-27T12:00:00Z","rev":"r1","operation":"create","collection":"app.bsky.feed.post","rkey":"k1""#),
            ("seq", #""$type":"network.bsky.jetstream.subscribeEvents#commit","seq":1,"seq":999999,"did":"did:plc:a","time":"2026-08-27T12:00:00Z","rev":"r1","operation":"create","collection":"app.bsky.feed.post","rkey":"k1""#),
            ("did", #""$type":"network.bsky.jetstream.subscribeEvents#commit","seq":1,"did":"did:plc:alice","did":"did:plc:bob","time":"2026-08-27T12:00:00Z","rev":"r1","operation":"create","collection":"app.bsky.feed.post","rkey":"k1""#),
            ("did", #""$type":"network.bsky.jetstream.subscribeEvents#commit","seq":1,"did":"did:plc:alice","\u0064id":"did:plc:bob","time":"2026-08-27T12:00:00Z","rev":"r1","operation":"create","collection":"app.bsky.feed.post","rkey":"k1""#),
            ("did", #""$type":"network.bsky.jetstream.subscribeEvents#commit","seq":1,"did":123,"did":"did:plc:bob","time":"2026-08-27T12:00:00Z","rev":"r1","operation":"create","collection":"app.bsky.feed.post","rkey":"k1""#),
            ("time", #""$type":"network.bsky.jetstream.subscribeEvents#commit","seq":1,"did":"did:plc:a","time":"2026-08-27T12:00:00Z","time":"2026-08-27T12:00:01Z","rev":"r1","operation":"create","collection":"app.bsky.feed.post","rkey":"k1""#),
            ("rev", #""$type":"network.bsky.jetstream.subscribeEvents#commit","seq":1,"did":"did:plc:a","time":"2026-08-27T12:00:00Z","rev":"rev1","rev":"rev2","operation":"create","collection":"app.bsky.feed.post","rkey":"k1""#),
            ("operation", #""$type":"network.bsky.jetstream.subscribeEvents#commit","seq":1,"did":"did:plc:a","time":"2026-08-27T12:00:00Z","rev":"r1","operation":"create","operation":"delete","collection":"app.bsky.feed.post","rkey":"k1""#),
            ("collection", #""$type":"network.bsky.jetstream.subscribeEvents#commit","seq":1,"did":"did:plc:a","time":"2026-08-27T12:00:00Z","rev":"r1","operation":"create","collection":"app.bsky.feed.like","collection":"app.bsky.graph.block","rkey":"k1""#),
            ("rkey", #""$type":"network.bsky.jetstream.subscribeEvents#commit","seq":1,"did":"did:plc:a","time":"2026-08-27T12:00:00Z","rev":"r1","operation":"delete","collection":"app.bsky.actor.profile","rkey":"other","rkey":"self""#),
            ("cid", #""$type":"network.bsky.jetstream.subscribeEvents#commit","seq":1,"did":"did:plc:a","time":"2026-08-27T12:00:00Z","rev":"r1","operation":"create","collection":"app.bsky.feed.post","rkey":"k1","cid":"cid1","cid":"cid2""#),
            ("cid", #""$type":"network.bsky.jetstream.subscribeEvents#commit","seq":1,"did":"did:plc:a","time":"2026-08-27T12:00:00Z","rev":"r1","operation":"create","collection":"app.bsky.feed.post","rkey":"k1","cid":null,"cid":"cid2""#),
            ("record", #""$type":"network.bsky.jetstream.subscribeEvents#commit","seq":1,"did":"did:plc:a","time":"2026-08-27T12:00:00Z","rev":"r1","operation":"create","collection":"app.bsky.feed.post","rkey":"k1","record":{"text":"a"},"record":{"text":"b"}"#),
            ("identity", #""$type":"network.bsky.jetstream.subscribeEvents#identity","seq":1,"did":"did:plc:a","time":"2026-08-27T12:00:00Z","identity":{"did":"did:plc:a","seq":1,"time":"2026-08-27T12:00:00Z"},"identity":{"did":"did:plc:a","seq":2,"time":"2026-08-27T12:00:01Z"}"#),
            ("account", #""$type":"network.bsky.jetstream.subscribeEvents#account","seq":1,"did":"did:plc:a","time":"2026-08-27T12:00:00Z","account":{"active":false,"did":"did:plc:a","seq":1,"time":"2026-08-27T12:00:00Z"},"account":{"active":true,"did":"did:plc:a","seq":1,"time":"2026-08-27T12:00:00Z"}"#),
            ("sync", #""$type":"network.bsky.jetstream.subscribeEvents#sync","seq":1,"did":"did:plc:a","time":"2026-08-27T12:00:00Z","sync":{"rev":"r1"},"sync":{"rev":"r2"}"#),
            ("name", #""$type":"network.bsky.jetstream.subscribeEvents#info","name":"OutdatedCursor","name":"OtherNotice""#),
        ]
    )
    func v2PayloadRejectsSecurityRelevantDuplicates(key: String, payloadBody: String) {
        let frame = Data(#"{"$type":"message","payload":{\#(payloadBody)}}"#.utf8)
        Self.expectDuplicateMalformed(frame, expectedKey: key)
    }

    @Test("v2 info payload keeps first occurrence for advisory message")
    func v2PayloadInfoMessageFirstWins() throws {
        let bothStrings = Data(#"{"$type":"message","payload":{"$type":"network.bsky.jetstream.subscribeEvents#info","name":"OutdatedCursor","message":"first","message":"second"}}"#.utf8)
        guard case let .message(.info(info)) = try JetstreamWire.decodeFrame(bothStrings) else {
            Issue.record("expected .info")
            return
        }
        #expect(info.name == "OutdatedCursor")
        #expect(info.message == "first")

        let invalidFirst = Data(#"{"$type":"message","payload":{"$type":"network.bsky.jetstream.subscribeEvents#info","name":"OutdatedCursor","message":42,"message":"second"}}"#.utf8)
        guard case let .message(.info(infoNil)) = try JetstreamWire.decodeFrame(invalidFirst) else {
            Issue.record("expected .info")
            return
        }
        #expect(infoNil.name == "OutdatedCursor")
        #expect(infoNil.message == nil)
    }

    // MARK: - Legacy `/subscribe` envelope (`decodeLegacyFrame`) & commit (`decodeLegacyCommitObject`)

    @Test(
        "legacy envelope rejects every security-relevant duplicate key",
        arguments: [
            ("kind", #"{"did":"did:plc:a","time_us":100,"kind":"identity","kind":"commit","commit":{"rev":"r1","operation":"create","collection":"app.bsky.feed.post","rkey":"k1"}}"#),
            ("did", #"{"did":"did:plc:alice","did":"did:plc:bob","time_us":100,"kind":"commit","commit":{"rev":"r1","operation":"create","collection":"app.bsky.feed.post","rkey":"k1"}}"#),
            ("did", #"{"did":"did:plc:alice","\u0064id":"did:plc:bob","time_us":100,"kind":"commit","commit":{"rev":"r1","operation":"create","collection":"app.bsky.feed.post","rkey":"k1"}}"#),
            ("time_us", #"{"did":"did:plc:a","time_us":100,"time_us":999,"kind":"commit","commit":{"rev":"r1","operation":"create","collection":"app.bsky.feed.post","rkey":"k1"}}"#),
            ("commit", #"{"did":"did:plc:a","time_us":100,"kind":"commit","commit":{"rev":"r1","operation":"create","collection":"app.bsky.feed.post","rkey":"k1"},"commit":{"rev":"r2","operation":"delete","collection":"app.bsky.feed.post","rkey":"k2"}}"#),
            ("identity", #"{"did":"did:plc:a","time_us":100,"kind":"identity","identity":{"did":"did:plc:a","seq":1,"time":"2026-08-27T12:00:00Z"},"identity":{"did":"did:plc:a","seq":2,"time":"2026-08-27T12:00:01Z"}}"#),
            ("account", #"{"did":"did:plc:a","time_us":100,"kind":"account","account":{"active":false,"did":"did:plc:a","seq":1,"time":"2026-08-27T12:00:00Z"},"account":{"active":true,"did":"did:plc:a","seq":1,"time":"2026-08-27T12:00:00Z"}}"#),
        ]
    )
    func legacyEnvelopeRejectsSecurityRelevantDuplicates(key: String, raw: String) {
        Self.expectDuplicateMalformed(Data(raw.utf8), legacy: true, expectedKey: key)
    }

    @Test(
        "legacy commit object rejects every security-relevant duplicate key",
        arguments: [
            ("rev", #""rev":"r1","rev":"r2","operation":"create","collection":"app.bsky.feed.post","rkey":"k1""#),
            ("operation", #""rev":"r1","operation":"create","operation":"delete","collection":"app.bsky.feed.post","rkey":"k1""#),
            ("collection", #""rev":"r1","operation":"create","collection":"app.bsky.feed.like","collection":"app.bsky.graph.block","rkey":"k1""#),
            ("rkey", #""rev":"r1","operation":"delete","collection":"app.bsky.actor.profile","rkey":"k1","rkey":"self""#),
            ("rkey", #""rev":"r1","operation":"delete","collection":"app.bsky.actor.profile","rkey":"k1","\u0072key":"self""#),
            ("cid", #""rev":"r1","operation":"create","collection":"app.bsky.feed.post","rkey":"k1","cid":"c1","cid":"c2""#),
            ("record", #""rev":"r1","operation":"create","collection":"app.bsky.feed.post","rkey":"k1","record":{"text":"a"},"record":{"text":"b"}"#),
        ]
    )
    func legacyCommitRejectsSecurityRelevantDuplicates(key: String, commitBody: String) {
        let raw = Data(#"{"did":"did:plc:a","time_us":100,"kind":"commit","commit":{\#(commitBody)}}"#.utf8)
        Self.expectDuplicateMalformed(raw, legacy: true, expectedKey: key)
    }

    // MARK: - Nested record JSON stays opaque & follows Petrel's first-wins decoding

    @Test("duplicate keys inside opaque record JSON do not reject the Jetstream frame and decode first-wins via decodedRecord()")
    func duplicateKeysInsideRecordBodyPassThrough() throws {
        let frame = Data(#"""
        {"$type":"message","payload":{"$type":"network.bsky.jetstream.subscribeEvents#commit","seq":42,"did":"did:plc:alice","time":"2026-08-27T12:00:00Z","rev":"rev1","operation":"create","collection":"com.example.custom","rkey":"k1","record":{"$type":"com.example.custom","label":"first","label":"second"}}}
        """#.utf8)
        guard case let .message(.commit(commit)) = try JetstreamWire.decodeFrame(frame) else {
            Issue.record("expected .commit")
            return
        }
        let decoded = try #require(commit.decodedRecord())
        let data = try decoded.toData()
        #expect(data.objectValue?["label"] == .string("first"))
    }

    // MARK: - Subscription-level behavior

    @Test("subscription reports duplicate-key frames as malformedFrame without poisoning the cursor and continues")
    func subscriptionReportsDuplicateFrameWithoutAdvancingCursor() async throws {
        let poisoned = Data(#"""
        {"$type":"message","payload":{"$type":"network.bsky.jetstream.subscribeEvents#commit","seq":999999,"seq":10,"did":"did:plc:alice","did":"did:plc:bob","time":"2026-08-27T12:00:00Z","rev":"r1","operation":"create","collection":"app.bsky.feed.post","rkey":"k1"}}
        """#.utf8)
        let good1 = JetstreamStreamSemanticsTests.commit(seq: 5)
        let good2 = JetstreamStreamSemanticsTests.commit(seq: 6)

        let storage = InMemoryFirehoseCursorStorage()
        let factory = ScriptedWebSocketFactory(sessions: [
            ScriptedWebSocketSession(messages: [poisoned, good1, good2]),
        ])
        let config = JetstreamSubscriptionConfiguration(
            url: JetstreamStreamSemanticsTests.host,
            cursorStorage: storage,
            backoff: JetstreamStreamSemanticsTests.fastBackoff,
            sessionFactory: factory,
            httpTransport: JetstreamStreamSemanticsTests.StatusTransport(status: 426)
        )

        var elements: [JetstreamSubscriptionEvent] = []
        for try await element in JetstreamSubscription(configuration: config).events() {
            elements.append(element)
            if elements.count == 3 { break }
        }

        guard case let .ignoredFrame(ignored) = elements[0],
              case let .malformedFrame(detail) = ignored.reason
        else {
            Issue.record("expected first element to be .ignoredFrame(.malformedFrame), got \(elements[0])")
            return
        }
        #expect(ignored.sequence == nil)
        #expect(detail.contains("duplicate key \"seq\""))

        guard case let .event(firstGood) = elements[1], case let .event(secondGood) = elements[2] else {
            Issue.record("expected subsequent valid events to be delivered")
            return
        }
        #expect(firstGood.seq == 5)
        #expect(secondGood.seq == 6)
        // Cursor persisted after pulling good2 must be 5 (good1), never 999999 from the rejected frame.
        #expect(await storage.loadCursor() == 5)
    }
}
