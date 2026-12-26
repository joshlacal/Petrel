import Foundation
@testable import Petrel
import Testing

/// Port of `tests/moderation.test.ts`.
@Suite("Moderation")
struct ModerationTests {
    private let labeler = "did:web:labeler.test"

    private func options(
        adultContentEnabled: Bool = true,
        labels: [String: LabelPreference] = [:],
        labelers: [String: [String: LabelPreference]] = [:],
        labelDefs: [JSONObject] = []
    ) throws -> ModerationOptions {
        let labelerDid = try ModerationMock.did(labeler)
        let definitions = try labelDefs.map {
            try Moderation.interpretLabelValueDefinition(
                ModerationMock.decode(ComAtprotoLabelDefs.LabelValueDefinition.self, $0),
                definedBy: labelerDid
            )
        }
        return try ModerationOptions(
            userDid: ModerationMock.did("did:web:alice.test"),
            prefs: ModerationPrefs(
                adultContentEnabled: adultContentEnabled,
                labels: labels,
                labelers: labelers.map { try ModerationPrefsLabeler(did: ModerationMock.did($0.key), labels: $0.value) },
                mutedWords: [],
                hiddenPosts: []
            ),
            labelDefs: definitions.isEmpty ? [:] : [labelerDid: definitions]
        )
    }

    private func definition(
        _ identifier: String,
        blurs: String,
        severity: String,
        defaultSetting: String,
        adultOnly: Bool? = nil
    ) -> JSONObject {
        var definition: JSONObject = [
            "identifier": identifier,
            "blurs": blurs,
            "severity": severity,
            "defaultSetting": defaultSetting,
            "locales": [Any](),
        ]
        if let adultOnly { definition["adultOnly"] = adultOnly }
        return definition
    }

    private func bobProfile(labelSource: String, value: String) throws -> AppBskyActorDefs.ProfileViewBasic {
        try ModerationMock.profileViewBasic(
            handle: "bob.test",
            displayName: "Bob",
            labels: [
                ModerationMock.label(
                    val: value,
                    uri: "at://did:web:bob.test/app.bsky.actor.profile/self",
                    src: labelSource
                ),
            ]
        )
    }

    /// A post by Bob carrying the given label values from the test labeler.
    private func bobPost(labels values: [String]) throws -> AppBskyFeedDefs.PostView {
        try ModerationMock.postView(
            record: ModerationMock.post(text: "Hello", langs: nil),
            author: ModerationMock.profile(handle: "bob.test", displayName: "Bob"),
            labels: values.map {
                ModerationMock.label(val: $0, uri: "at://did:web:bob.test/app.bsky.post/fake", src: labeler)
            }
        )
    }

    private func expectNoModeration(_ decision: ModerationDecision, sourceLocation: SourceLocation = #_sourceLocation) {
        expectModerationResults(decision, ExpectedBehaviors(), sourceLocation: sourceLocation)
    }

    @Test("Applies self-labels on profiles according to the global preferences")
    func selfLabelsOnProfiles() throws {
        // porn (hide)
        let hidden = try Moderation.moderateProfile(
            bobProfile(labelSource: "did:web:bob.test", value: "porn"),
            options: options(labels: ["porn": .hide])
        )
        expectModerationResult(hidden.ui(.avatar), ["blur"], "post avatar")

        // porn (ignore)
        let ignored = try Moderation.moderateProfile(
            bobProfile(labelSource: "did:web:bob.test", value: "porn"),
            options: options(labels: ["porn": .ignore])
        )
        expectModerationResult(ignored.ui(.avatar), [], "post avatar")
    }

    @Test("Ignores labels from unsubscribed moderators or ignored labels for a moderator")
    func unsubscribedOrIgnoredLabelers() throws {
        // porn (moderator disabled)
        let unsubscribed = try Moderation.moderateProfile(
            bobProfile(labelSource: labeler, value: "porn"),
            options: options(labels: ["porn": .hide])
        )
        expectNoModeration(unsubscribed)

        // porn (label group disabled)
        let ignored = try Moderation.moderateProfile(
            bobProfile(labelSource: labeler, value: "porn"),
            options: options(labels: ["porn": .ignore], labelers: [labeler: ["porn": .ignore]])
        )
        expectNoModeration(ignored)
    }

    @Test("Can manually apply hiding")
    func manualHiding() throws {
        var decision = try Moderation.moderatePost(
            bobPost(labels: []),
            options: options(labelers: [labeler: [:]])
        )
        decision.addHidden(true)
        expectModerationResult(decision.ui(.contentList), ["filter", "blur"], "contentList")
        expectModerationResult(decision.ui(.contentView), ["blur"], "contentView")
    }

    @Test("Prioritizes filters and blurs correctly on merge")
    func prioritizesFiltersAndBlurs() throws {
        let decision = try Moderation.moderatePost(
            bobPost(labels: ["porn", "!hide"]),
            options: options(labels: ["porn": .hide], labelers: [labeler: [:]])
        )
        let list = decision.ui(.contentList)
        #expect(list.filters.map { $0.labelCause?.label.val } == ["!hide", "porn"])
        #expect(list.blurs.first?.labelCause?.label.val == "!hide")
        #expect(decision.ui(.contentMedia).blurs.first?.labelCause?.label.val == "porn")
    }

    @Test("Prioritizes custom label definitions")
    func prioritizesCustomDefinitions() throws {
        let decision = try Moderation.moderatePost(
            bobPost(labels: ["porn"]),
            options: options(
                labels: ["porn": .warn],
                labelers: [labeler: ["porn": .warn]],
                labelDefs: [definition("porn", blurs: "none", severity: "inform", defaultSetting: "warn")]
            )
        )
        expectModerationResults(
            decision,
            ExpectedBehaviors(contentList: ["inform"], contentView: ["inform"])
        )
    }

    @Test("Doesnt allow custom behaviors to override imperative labels")
    func imperativeLabelsCannotBeRedefined() throws {
        let decision = try Moderation.moderatePost(
            bobPost(labels: ["!hide"]),
            options: options(
                labelers: [labeler: [:]],
                labelDefs: [definition("!hide", blurs: "none", severity: "inform", defaultSetting: "warn")]
            )
        )
        expectModerationResults(
            decision,
            ExpectedBehaviors(
                contentList: ["filter", "blur", "noOverride"],
                contentView: ["blur", "noOverride"]
            )
        )
    }

    @Test("Ignores invalid label value names")
    func ignoresInvalidLabelValueNames() throws {
        let decision = try Moderation.moderatePost(
            bobPost(labels: ["BadLabel", "bad/label"]),
            options: options(
                labelers: [labeler: ["BadLabel": .hide, "bad/label": .hide]],
                labelDefs: [
                    definition("BadLabel", blurs: "content", severity: "inform", defaultSetting: "warn"),
                    definition("bad/label", blurs: "content", severity: "inform", defaultSetting: "warn"),
                ]
            )
        )
        expectNoModeration(decision)
    }

    @Test("Custom labels can set the default setting")
    func customLabelsSetDefaultSetting() throws {
        let opts = try options(
            labelers: [labeler: [:]],
            labelDefs: [
                definition("default-hide", blurs: "content", severity: "inform", defaultSetting: "hide"),
                definition("default-warn", blurs: "content", severity: "inform", defaultSetting: "warn"),
                definition("default-ignore", blurs: "content", severity: "inform", defaultSetting: "ignore"),
            ]
        )

        let hide = try Moderation.moderatePost(bobPost(labels: ["default-hide"]), options: opts)
        expectModerationResults(
            hide,
            ExpectedBehaviors(contentList: ["filter", "blur"], contentView: ["inform"])
        )

        let warn = try Moderation.moderatePost(bobPost(labels: ["default-warn"]), options: opts)
        expectModerationResults(
            warn,
            ExpectedBehaviors(contentList: ["blur"], contentView: ["inform"])
        )

        let ignore = try Moderation.moderatePost(bobPost(labels: ["default-ignore"]), options: opts)
        expectNoModeration(ignore)
    }

    @Test("Custom labels can require adult content to be enabled")
    func customLabelsCanRequireAdultContent() throws {
        let decision = try Moderation.moderatePost(
            bobPost(labels: ["adult"]),
            options: options(
                adultContentEnabled: false,
                labels: ["adult": .ignore],
                labelers: [labeler: ["adult": .ignore]],
                labelDefs: [
                    definition("adult", blurs: "content", severity: "inform", defaultSetting: "hide", adultOnly: true),
                ]
            )
        )
        expectModerationResults(
            decision,
            ExpectedBehaviors(
                contentList: ["filter", "blur", "noOverride"],
                contentView: ["blur", "noOverride"]
            )
        )
    }

    @Test("Adult content disabled forces the preference to hide")
    func adultContentDisabledForcesHide() throws {
        let decision = try Moderation.moderatePost(
            bobPost(labels: ["porn"]),
            options: options(
                adultContentEnabled: false,
                labels: ["porn": .ignore],
                labelers: [labeler: [:]]
            )
        )
        expectModerationResults(
            decision,
            ExpectedBehaviors(contentList: ["filter"], contentMedia: ["blur", "noOverride"])
        )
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
            src: labelerDid, uri: uri, val: "!hide", cts: cts,
            exp: ATProtocolDate(date: now.addingTimeInterval(-1))
        )
        let exact = ComAtprotoLabelDefs.Label(
            src: labelerDid, uri: uri, val: "!warn", cts: cts,
            exp: ATProtocolDate(date: now)
        )
        let future = ComAtprotoLabelDefs.Label(
            src: labelerDid, uri: uri, val: "porn", cts: cts,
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
