import Foundation
import Petrel
import PetrelFirehose
@testable import PetrelJetstream
import PetrelStreamingTestSupport
import Testing
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Wire fields the domain model used to drop: v2 `witnessedAt` and the legacy `cursor`.
/// Every frame here is synthetic.
@Suite("Jetstream wire fields kept in the domain model")
struct JetstreamWireFieldTests {
    // 2026-12-10T16:02:50Z == 1_796_918_570 s.
    static let witnessedUS: Int64 = 1_796_918_570_421_020
    static let displayUS: Int64 = 1_796_918_570_000_007

    static func v2(_ type: String, extra: String, witnessed: String? = #""witnessedAt":"2026-12-10T16:02:50.421020Z","#) -> Data {
        Data("""
        {"$type":"message","payload":{"$type":"network.bsky.jetstream.subscribeEvents#\(type)",\
        "seq":29455193873,"did":"did:plc:abc123","time":"2026-12-10T16:02:50.000007Z",\(witnessed ?? "")\
        \(extra)}}
        """.utf8)
    }

    static let commitBody = #""rev":"3n4daukzcjx2z","operation":"create","collection":"app.bsky.feed.post","rkey":"3n4daujwvr22w","cid":"bafyreib2rxk3rh6kzwq","record":{"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-12-10T16:02:50.000Z"}"#
    static let identityBody = #""identity":{"did":"did:plc:abc123","seq":36355460894,"time":"2026-12-10T16:00:38.655Z"}"#
    static let accountBody = #""account":{"active":true,"did":"did:plc:abc123","seq":36355460895,"time":"2026-12-10T16:00:38.655Z"}"#
    static let syncBody = #""sync":{"did":"did:plc:abc123","seq":36355460896,"rev":"3n4daukzcjx2z","blocks":{"$bytes":""},"time":"2026-12-10T16:00:38.655Z"}"#

    // MARK: v2 witnessedAt

    @Test("v2 witnessedAt is kept on every sequenced kind, separate from time")
    func v2WitnessedAtAllKinds() throws {
        guard case let .message(.commit(commit)) = try JetstreamWire.decodeFrame(Self.v2("commit", extra: Self.commitBody)) else {
            Issue.record("expected commit"); return
        }
        #expect(commit.witnessedAtUS == Self.witnessedUS)
        #expect(commit.timeUS == Self.displayUS)
        #expect(commit.seq == 29_455_193_873)
        #expect(commit.legacyCursor == nil)

        guard case let .message(.identity(identity)) = try JetstreamWire.decodeFrame(Self.v2("identity", extra: Self.identityBody)) else {
            Issue.record("expected identity"); return
        }
        #expect(identity.witnessedAtUS == Self.witnessedUS)
        #expect(identity.timeUS == Self.displayUS)

        guard case let .message(.account(account)) = try JetstreamWire.decodeFrame(Self.v2("account", extra: Self.accountBody)) else {
            Issue.record("expected account"); return
        }
        #expect(account.witnessedAtUS == Self.witnessedUS)

        guard case let .message(.sync(sync)) = try JetstreamWire.decodeFrame(Self.v2("sync", extra: Self.syncBody)) else {
            Issue.record("expected sync"); return
        }
        #expect(sync.witnessedAtUS == Self.witnessedUS)
    }

    @Test("v2 frames without a usable witnessedAt still decode, with nil")
    func v2WitnessedAtAbsentOrInvalid() throws {
        for witnessed in [nil, #""witnessedAt":12345,"#, #""witnessedAt":"not a time","#, #""witnessedAt":null,"#] {
            guard case let .message(.commit(commit)) = try JetstreamWire.decodeFrame(Self.v2("commit", extra: Self.commitBody, witnessed: witnessed)) else {
                Issue.record("expected commit for \(witnessed ?? "absent")"); continue
            }
            #expect(commit.witnessedAtUS == nil)
            #expect(commit.timeUS == Self.displayUS)
        }
    }

    @Test("a repeated v2 witnessedAt is not a new rejection; the first value wins")
    func v2WitnessedAtDuplicate() throws {
        let dup = #""witnessedAt":"2026-12-10T16:02:50.421020Z","witnessedAt":"2026-12-10T16:02:51.000000Z","#
        guard case let .message(.commit(commit)) = try JetstreamWire.decodeFrame(Self.v2("commit", extra: Self.commitBody, witnessed: dup)) else {
            Issue.record("expected commit"); return
        }
        #expect(commit.witnessedAtUS == Self.witnessedUS)
    }

    // MARK: legacy cursor

    static func legacy(kind: String, body: String, cursor: String? = #""cursor":28462861146,"#) -> Data {
        Data("""
        {"did":"did:plc:abc123","time_us":1796918438985603,\(cursor ?? "")"kind":"\(kind)",\(body)}
        """.utf8)
    }

    static let legacyCommitBody = #""commit":{"rev":"3n4daukzcjx2z","operation":"create","collection":"app.bsky.feed.post","rkey":"3n4daujwvr22w","cid":"bafyreib2rxk3rh6kzwq","record":{"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-12-10T16:02:50.000Z"}}"#

    @Test("legacy cursor field is exposed; seq stays time_us")
    func legacyCursorAllKinds() throws {
        guard case let .message(.commit(commit)) = try JetstreamWire.decodeLegacyFrame(Self.legacy(kind: "commit", body: Self.legacyCommitBody)) else {
            Issue.record("expected commit"); return
        }
        #expect(commit.legacyCursor == 28_462_861_146)
        #expect(commit.seq == 1_796_918_438_985_603)
        #expect(commit.timeUS == 1_796_918_438_985_603)
        #expect(commit.witnessedAtUS == nil)

        guard case let .message(.identity(identity)) = try JetstreamWire.decodeLegacyFrame(Self.legacy(kind: "identity", body: Self.identityBody)) else {
            Issue.record("expected identity"); return
        }
        #expect(identity.legacyCursor == 28_462_861_146)
        #expect(identity.seq == 1_796_918_438_985_603)

        guard case let .message(.account(account)) = try JetstreamWire.decodeLegacyFrame(Self.legacy(kind: "account", body: Self.accountBody)) else {
            Issue.record("expected account"); return
        }
        #expect(account.legacyCursor == 28_462_861_146)
    }

    @Test("legacy frames without a usable cursor still decode, with nil")
    func legacyCursorAbsentOrInvalid() throws {
        for cursor in [nil, #""cursor":"28462861146","#, #""cursor":1.5,"#, #""cursor":-3,"#, #""cursor":null,"#] {
            guard case let .message(.commit(commit)) = try JetstreamWire.decodeLegacyFrame(Self.legacy(kind: "commit", body: Self.legacyCommitBody, cursor: cursor)) else {
                Issue.record("expected commit for \(cursor ?? "absent")"); continue
            }
            #expect(commit.legacyCursor == nil)
            #expect(commit.seq == 1_796_918_438_985_603)
        }
    }

    @Test("a repeated legacy cursor is not a new rejection; the first value wins")
    func legacyCursorDuplicate() throws {
        let dup = #""cursor":28462861146,"cursor":1,"#
        guard case let .message(.commit(commit)) = try JetstreamWire.decodeLegacyFrame(Self.legacy(kind: "commit", body: Self.legacyCommitBody, cursor: dup)) else {
            Issue.record("expected commit"); return
        }
        #expect(commit.legacyCursor == 28_462_861_146)
    }

    @Test("legacy resume still sends time_us, not the frame's cursor field")
    func legacyResumeUsesTimeUS() async throws {
        func frame(_ timeUS: Int64, cursor: Int64) -> Data {
            Data("""
            {"did":"did:plc:abc123","time_us":\(timeUS),"cursor":\(cursor),"kind":"commit",\(Self.legacyCommitBody.replacingOccurrences(of: "3n4daujwvr22w", with: "rk\(timeUS)"))}
            """.utf8)
        }
        let first = ScriptedWebSocketSession(messages: [frame(100, cursor: 7), frame(200, cursor: 8)], then: URLError(.networkConnectionLost))
        let second = ScriptedWebSocketSession(messages: [frame(200, cursor: 8), frame(300, cursor: 9)])
        let factory = ScriptedWebSocketFactory(sessions: [first, second])
        let configuration = JetstreamLegacyAPITests.configuration(factory)

        var cursors: [Int64?] = []
        for try await event in JetstreamSubscription(configuration: configuration).events() {
            if case let .event(.commit(commit)) = event {
                cursors.append(commit.legacyCursor)
            }
            if cursors.count == 3 {
                break
            }
        }
        #expect(cursors == [7, 8, 9])
        #expect(await factory.cursors == [nil, "200"])
    }

    // MARK: archive rows

    @Test("archive rows carry their witnessed_at column")
    func archiveRowWitnessedAt() throws {
        func row(kind: UInt8, payload: Data = Data()) -> SegmentEvent {
            SegmentEvent(
                seq: 5, witnessedAtUS: 1_700_000_000_000_001, indexedAtUS: 1_600_000_000_000_000,
                kind: kind, collection: "app.bsky.feed.post", did: "did:plc:abc123",
                rkey: "3n4daujwvr22w", rev: "3n4daukzcjx2z", payload: payload
            )
        }
        guard case let .commit(commit) = try row(kind: 3).toJetstreamEventDecoded() else {
            Issue.record("expected commit"); return
        }
        #expect(commit.witnessedAtUS == 1_700_000_000_000_001)
        #expect(commit.timeUS == 1_600_000_000_000_000)
        #expect(commit.legacyCursor == nil)
    }

    // MARK: public initializers

    @Test("the original initializers still compile and leave the new fields nil")
    func originalInitializers() {
        let commit = JetstreamCommitEvent(
            seq: 1, did: "did:plc:abc123", timeUS: 2, rev: "r", operation: .create,
            collection: "app.bsky.feed.post", rkey: "k"
        )
        #expect(commit.witnessedAtUS == nil)
        #expect(commit.legacyCursor == nil)
        let identity = JetstreamIdentityEvent(seq: 1, did: "did:plc:abc123", timeUS: 2, identity: nil)
        #expect(identity.witnessedAtUS == nil)
        #expect(identity.legacyCursor == nil)
        let account = JetstreamAccountEvent(seq: 1, did: "did:plc:abc123", timeUS: 2, account: nil)
        #expect(account.witnessedAtUS == nil)
        let sync = JetstreamSyncEvent(seq: 1, did: "did:plc:abc123", timeUS: 2, sync: nil)
        #expect(sync.witnessedAtUS == nil)

        let full = JetstreamCommitEvent(
            seq: 1, did: "did:plc:abc123", timeUS: 2, rev: "r", operation: .create,
            collection: "app.bsky.feed.post", rkey: "k", cid: nil, recordJSON: nil,
            witnessedAtUS: 3, legacyCursor: 4
        )
        #expect(full.witnessedAtUS == 3)
        #expect(full.legacyCursor == 4)
    }
}
