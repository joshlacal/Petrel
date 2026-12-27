import Foundation
@testable import Petrel
import Testing

@Suite("Moderation Label Hygiene")
struct ModerationLabelHygieneTests {
    private let labeler = "did:web:labeler.test"

    private func options(
        labels: [String: LabelPreference] = [:],
        labelers: [String: [String: LabelPreference]] = [:]
    ) throws -> ModerationOptions {
        try ModerationOptions(
            userDid: ModerationMock.did("did:web:alice.test"),
            prefs: ModerationPrefs(
                adultContentEnabled: true,
                labels: labels,
                labelers: labelers.map { try ModerationPrefsLabeler(did: ModerationMock.did($0.key), labels: $0.value) },
                mutedWords: [],
                hiddenPosts: []
            )
        )
    }

    private func expectNoModeration(_ decision: ModerationDecision, sourceLocation: SourceLocation = #_sourceLocation) {
        expectModerationResults(decision, ExpectedBehaviors(), sourceLocation: sourceLocation)
    }

    @Test("Skips negated labels")
    func skipsNegatedLabels() throws {
        let labelerDid = try ModerationMock.did(labeler)
        let uri = URI(uriString: "at://did:web:bob.test/app.bsky.feed.post/fake")
        let negated = ComAtprotoLabelDefs.Label(
            src: labelerDid,
            uri: uri,
            val: "!hide",
            neg: true,
            cts: ATProtocolDate(date: Date(timeIntervalSince1970: 1_700_000_000))
        )
        let active = ComAtprotoLabelDefs.Label(
            src: labelerDid,
            uri: uri,
            val: "porn",
            neg: false,
            cts: ATProtocolDate(date: Date(timeIntervalSince1970: 1_700_000_000))
        )

        var decision = try ModerationDecision(did: ModerationMock.did("did:web:bob.test"))
        let opts = try options(labels: ["porn": .warn], labelers: [labeler: [:]])
        decision.addLabel(.content, negated, options: opts)
        expectNoModeration(decision)

        decision.addLabel(.content, active, options: opts)
        #expect(decision.causes.count == 1)
        #expect(decision.causes.first?.labelCause?.label.val == "porn")
    }

    @Test("Skips expired labels at or before options.now")
    func skipsExpiredLabels() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let labelerDid = try ModerationMock.did(labeler)
        let uri = URI(uriString: "at://did:web:bob.test/app.bsky.feed.post/fake")
        let cts = ATProtocolDate(date: now.addingTimeInterval(-3600))

        let past = ComAtprotoLabelDefs.Label(
            src: labelerDid,
            uri: uri,
            val: "!hide",
            cts: cts,
            exp: ATProtocolDate(date: now.addingTimeInterval(-1))
        )
        let exact = ComAtprotoLabelDefs.Label(
            src: labelerDid,
            uri: uri,
            val: "!warn",
            cts: cts,
            exp: ATProtocolDate(date: now)
        )
        let future = ComAtprotoLabelDefs.Label(
            src: labelerDid,
            uri: uri,
            val: "porn",
            cts: cts,
            exp: ATProtocolDate(date: now.addingTimeInterval(1))
        )

        var opts = try options(labels: ["porn": .warn], labelers: [labeler: [:]])
        opts.now = now

        var decision = try ModerationDecision(did: ModerationMock.did("did:web:bob.test"))
        decision.addLabel(.content, past, options: opts)
        decision.addLabel(.content, exact, options: opts)
        expectNoModeration(decision)

        decision.addLabel(.content, future, options: opts)
        #expect(decision.causes.count == 1)
        #expect(decision.causes.first?.labelCause?.label.val == "porn")
    }

    @Test("Skips exact duplicate labels while preserving distinct issuer, URI, value, or target")
    func skipsExactDuplicateLabels() throws {
        let labelerA = try ModerationMock.did(labeler)
        let labelerB = try ModerationMock.did("did:web:other-labeler.test")
        let uriA = URI(uriString: "at://did:web:bob.test/app.bsky.feed.post/1")
        let uriB = URI(uriString: "at://did:web:bob.test/app.bsky.feed.post/2")
        let cts = ATProtocolDate(date: Date(timeIntervalSince1970: 1_700_000_000))

        let opts = try options(
            labels: ["porn": .warn, "sexual": .warn],
            labelers: [labeler: [:], "did:web:other-labeler.test": [:]]
        )

        var decision = try ModerationDecision(did: ModerationMock.did("did:web:bob.test"))
        let first = ComAtprotoLabelDefs.Label(src: labelerA, uri: uriA, val: "porn", cts: cts)
        let duplicate = ComAtprotoLabelDefs.Label(src: labelerA, uri: uriA, val: "porn", cts: cts)
        let differentIssuer = ComAtprotoLabelDefs.Label(src: labelerB, uri: uriA, val: "porn", cts: cts)
        let differentURI = ComAtprotoLabelDefs.Label(src: labelerA, uri: uriB, val: "porn", cts: cts)
        let differentValue = ComAtprotoLabelDefs.Label(src: labelerA, uri: uriA, val: "sexual", cts: cts)

        decision.addLabel(.content, first, options: opts)
        decision.addLabel(.content, duplicate, options: opts)
        #expect(decision.causes.count == 1)

        decision.addLabel(.content, differentIssuer, options: opts)
        decision.addLabel(.content, differentURI, options: opts)
        decision.addLabel(.content, differentValue, options: opts)
        decision.addLabel(.account, first, options: opts)
        #expect(decision.causes.count == 5)
    }

    @Test("Public moderateAccount evaluates account labels without profile-record labels")
    func moderateAccountEntryPoint() throws {
        let accountOnlyProfile = try ModerationMock.profileViewBasic(
            handle: "bob.test",
            displayName: "Bob",
            labels: [
                ModerationMock.label(val: "!hide", uri: "did:web:bob.test", src: labeler),
                ModerationMock.label(
                    val: "porn",
                    uri: "at://did:web:bob.test/app.bsky.actor.profile/self",
                    src: labeler
                ),
            ]
        )

        let decision = try Moderation.moderateAccount(
            accountOnlyProfile,
            options: options(labels: ["porn": .warn], labelers: [labeler: [:]])
        )
        #expect(decision.causes.count == 1)
        #expect(decision.causes.first?.labelCause?.label.val == "!hide")
        #expect(decision.causes.first?.labelCause?.target == .account)
    }

    @Test("Public moderateQuotedPost evaluates quoted post and its author")
    func moderateQuotedPostEntryPoint() throws {
        let quoted: AppBskyEmbedRecord.ViewRecord = try ModerationMock.decode([
            "$type": "app.bsky.embed.record#viewRecord",
            "uri": "at://did:web:bob.test/app.bsky.feed.post/quoted",
            "cid": ModerationMock.fakeCID,
            "author": ModerationMock.profile(
                handle: "bob.test",
                displayName: "Bob",
                labels: [ModerationMock.label(val: "sexual", uri: "did:web:bob.test", src: labeler)]
            ),
            "value": ModerationMock.post(text: "Quoted hello", langs: nil),
            "labels": [
                ModerationMock.label(
                    val: "porn",
                    uri: "at://did:web:bob.test/app.bsky.feed.post/quoted",
                    src: labeler
                ),
            ],
            "indexedAt": ModerationMock.timestamp,
        ])

        let decision = try Moderation.moderateQuotedPost(
            quoted,
            options: options(labels: ["porn": .hide, "sexual": .warn], labelers: [labeler: [:]])
        )
        #expect(decision.ui(.contentList).filter)
        #expect(decision.ui(.contentMedia).blur)
        #expect(decision.ui(.avatar).blur)
        #expect(decision.causes.allSatisfy { !$0.downgraded })
    }
}
