package blue.catbird.petrel.bsky

import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.core.types.ATIdentifier
import blue.catbird.petrel.core.types.ATProtocolDate
import blue.catbird.petrel.core.types.ATProtocolURI
import blue.catbird.petrel.core.types.CID
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.NSID
import blue.catbird.petrel.core.types.URI
import blue.catbird.petrel.generated.AppBskyActorDefsMutedWord
import blue.catbird.petrel.generated.AppBskyActorDefsMutedWordTarget
import blue.catbird.petrel.generated.AppBskyActorDefsProfileViewBasic
import blue.catbird.petrel.generated.AppBskyActorDefsProfileViewDetailed
import blue.catbird.petrel.generated.AppBskyFeedDefsGeneratorView
import blue.catbird.petrel.generated.AppBskyFeedDefsPostView
import blue.catbird.petrel.generated.AppBskyGraphDefsListView
import blue.catbird.petrel.generated.AppBskyGraphDefsListViewBasic
import blue.catbird.petrel.generated.AppBskyLabelerGetServicesOutput
import blue.catbird.petrel.generated.AppBskyLabelerGetServicesOutputViewsUnion
import blue.catbird.petrel.generated.AppBskyNotificationListNotificationsNotification
import blue.catbird.petrel.generated.AppBskyRichtextFacet
import blue.catbird.petrel.generated.AppBskyRichtextFacetByteSlice
import blue.catbird.petrel.generated.AppBskyRichtextFacetFeaturesUnion
import blue.catbird.petrel.generated.AppBskyRichtextFacetTag
import blue.catbird.petrel.generated.ComAtprotoLabelDefsLabel
import blue.catbird.petrel.generated.ComAtprotoLabelDefsLabelValueDefinition
import blue.catbird.petrel.generated.ComAtprotoRepoStrongRef
import blue.catbird.petrel.network.DEFAULT_JSON
import blue.catbird.petrel.network.NetworkService
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.engine.mock.toByteArray
import io.ktor.client.plugins.contentnegotiation.ContentNegotiation
import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import io.ktor.serialization.kotlinx.json.json
import java.io.File
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put

class ModerationAndAgentTest {

    private companion object {
        const val FAKE_CID = "bafyreiclp443lavogvhj3d2ob2cxbfuscni2k5jk7bebjzg7khl3esabwq"
        const val RAW_BLOB_CID = "bafkreiclp443lavogvhj3d2ob2cxbfuscni2k5jk7bebjzg7khl3esabwq"
        const val TIMESTAMP = "2024-01-01T00:00:00.000Z"
        const val FAKE_LABELER = "did:plc:fake-labeler"
        const val ALICE_DID = "did:plc:z72i7hdynmk6r22z27h6tvur"
    }

    @Serializable
    private data class ExpectedBehaviors(
        val profileList: List<String>? = null,
        val profileView: List<String>? = null,
        val avatar: List<String>? = null,
        val banner: List<String>? = null,
        val displayName: List<String>? = null,
        val contentList: List<String>? = null,
        val contentView: List<String>? = null,
        val contentMedia: List<String>? = null,
    ) {
        fun forContext(ctx: ModerationContext): List<String>? = when (ctx) {
            ModerationContext.PROFILE_LIST -> profileList
            ModerationContext.PROFILE_VIEW -> profileView
            ModerationContext.AVATAR -> avatar
            ModerationContext.BANNER -> banner
            ModerationContext.DISPLAY_NAME -> displayName
            ModerationContext.CONTENT_LIST -> contentList
            ModerationContext.CONTENT_VIEW -> contentView
            ModerationContext.CONTENT_MEDIA -> contentMedia
        }
    }

    @Serializable
    private data class BehaviorUser(
        val blocking: Boolean,
        val blockingByList: Boolean,
        val blockedBy: Boolean,
        val muted: Boolean,
        val mutedByList: Boolean,
    )

    @Serializable
    private data class BehaviorConfig(
        val authed: Boolean? = null,
        val adultContentEnabled: Boolean? = null,
        val settings: Map<String, String>? = null,
    )

    @Serializable
    private data class BehaviorLabels(
        val post: List<String>? = null,
        val profile: List<String>? = null,
        val account: List<String>? = null,
        val quotedPost: List<String>? = null,
        val quotedAccount: List<String>? = null,
    )

    @Serializable
    private data class BehaviorScenario(
        val name: String,
        val cfg: String,
        val subject: String,
        val author: String,
        val quoteAuthor: String? = null,
        val labels: BehaviorLabels = BehaviorLabels(),
        val behaviors: ExpectedBehaviors = ExpectedBehaviors(),
    )

    @Serializable
    private data class BehaviorSuite(
        val users: Map<String, BehaviorUser>,
        val configurations: Map<String, BehaviorConfig>,
        val scenarios: List<BehaviorScenario>,
    )

    @Serializable
    private data class CustomLabelScenario(
        val blurs: String,
        val severity: String,
        val account: ExpectedBehaviors,
        val profile: ExpectedBehaviors,
        val post: ExpectedBehaviors,
    )

    @Serializable
    private data class VectorLabelBehaviors(
        val account: Map<String, String>? = null,
        val profile: Map<String, String>? = null,
        val content: Map<String, String>? = null,
    )

    @Serializable
    private data class VectorLabelDef(
        val identifier: String,
        val alias: List<String>? = null,
        val configurable: Boolean,
        val defaultSetting: String,
        val flags: List<String>,
        val severity: String,
        val blurs: String,
        val behaviors: VectorLabelBehaviors,
    )

    private fun vectorFile(rel: String): File {
        val candidates = listOf(
            File("../Tests/PetrelTests/Vectors/$rel"),
            File("Tests/PetrelTests/Vectors/$rel"),
        )
        return candidates.firstOrNull { it.isFile }
            ?: error("Missing vector file $rel (cwd=${System.getProperty("user.dir")})")
    }

    private fun expectUi(ui: ModerationUI, expected: List<String>?, label: String) {
        val flags = expected.orEmpty().toSet()
        assertEquals("inform" in flags, ui.inform, "$label: inform")
        assertEquals("alert" in flags, ui.alert, "$label: alert")
        assertEquals("blur" in flags, ui.blur, "$label: blur")
        assertEquals("filter" in flags, ui.filter, "$label: filter")
        assertEquals("noOverride" in flags, ui.noOverride, "$label: noOverride")
    }

    private fun expectResults(
        decision: ModerationDecision,
        expected: ExpectedBehaviors,
        name: String,
        contexts: List<ModerationContext>,
    ) {
        for (ctx in contexts) {
            expectUi(decision.ui(ctx), expected.forContext(ctx), "$name [${ctx.wireName}]")
        }
    }

    private fun mockLabelJson(value: String, uri: String, src: String): JsonObject = buildJsonObject {
        put("src", src)
        put("uri", uri)
        put("val", value)
        put("cts", TIMESTAMP)
    }

    private fun mockProfileJson(
        handle: String,
        displayName: String? = null,
        viewer: JsonObject? = null,
        labels: List<JsonObject>? = null,
    ): JsonObject = buildJsonObject {
        put("did", "did:web:$handle")
        put("handle", handle)
        if (displayName != null) put("displayName", displayName)
        if (viewer != null) put("viewer", viewer)
        if (labels != null) put("labels", JsonArray(labels))
    }

    private fun mockPostJson(text: String, langs: List<String>? = null): JsonObject = buildJsonObject {
        put("\$type", "app.bsky.feed.post")
        put("text", text)
        put("createdAt", TIMESTAMP)
        if (langs != null) put("langs", JsonArray(langs.map { JsonPrimitive(it) }))
    }

    private fun mockPostView(
        record: JsonElement,
        author: JsonObject,
        embed: JsonElement? = null,
        labels: List<JsonElement>? = null,
    ): AppBskyFeedDefsPostView {
        val did = author["did"]!!.jsonPrimitive.content
        val obj = buildJsonObject {
            put("\$type", "app.bsky.feed.defs#postView")
            put("uri", "at://$did/app.bsky.feed.post/fake")
            put("cid", FAKE_CID)
            put("author", author)
            put("record", record)
            put("indexedAt", TIMESTAMP)
            if (embed != null) put("embed", embed)
            if (labels != null) put("labels", JsonArray(labels))
        }
        return DEFAULT_JSON.decodeFromJsonElement(AppBskyFeedDefsPostView.serializer(), obj)
    }

    private fun mockEmbedRecordView(
        record: JsonObject,
        author: JsonObject,
        labels: List<JsonObject>? = null,
    ): JsonObject {
        val did = author["did"]!!.jsonPrimitive.content
        val viewRecord = buildJsonObject {
            put("\$type", "app.bsky.embed.record#viewRecord")
            put("uri", "at://$did/app.bsky.feed.post/fake")
            put("cid", FAKE_CID)
            put("author", author)
            put("value", record)
            put("indexedAt", TIMESTAMP)
            if (labels != null) put("labels", JsonArray(labels))
        }
        return buildJsonObject {
            put("\$type", "app.bsky.embed.record#view")
            put("record", viewRecord)
        }
    }

    private fun mockListViewBasicJson(name: String): JsonObject = buildJsonObject {
        put("uri", "at://did:plc:fake/app.bsky.graph.list/fake")
        put("cid", FAKE_CID)
        put("name", name)
        put("purpose", "app.bsky.graph.defs#modlist")
        put("indexedAt", TIMESTAMP)
    }

    @Test
    fun moderationBehaviorsMatrixMatchesOfficialVectors() {
        val suite = DEFAULT_JSON.decodeFromString<BehaviorSuite>(
            vectorFile("moderation/behaviors.json").readText()
        )
        assertEquals(8, suite.users.size)
        assertEquals(13, suite.configurations.size)
        assertEquals(67, suite.scenarios.size)

        val now = ATProtocolDate.parse(TIMESTAMP)
        fun buildProfile(name: String, account: List<String>?, profile: List<String>?): JsonObject {
            val u = suite.users.getValue(name)
            val labels = ArrayList<JsonObject>()
            for (v in account.orEmpty()) labels.add(mockLabelJson(v, "did:web:$name", FAKE_LABELER))
            for (v in profile.orEmpty()) {
                labels.add(mockLabelJson(v, "at://did:web:$name/app.bsky.actor.profile/self", FAKE_LABELER))
            }
            val viewer = buildJsonObject {
                put("muted", u.muted || u.mutedByList)
                put("blockedBy", u.blockedBy)
                if (u.mutedByList) put("mutedByList", mockListViewBasicJson("Fake List"))
                if (u.blocking || u.blockingByList) {
                    put("blocking", "at://did:web:self.test/app.bsky.graph.block/fake")
                }
                if (u.blockingByList) put("blockingByList", mockListViewBasicJson("Fake List"))
            }
            return mockProfileJson("$name.test", viewer = viewer, labels = labels)
        }

        for (scenario in suite.scenarios.filter { !it.name.startsWith("//") }) {
            val cfg = suite.configurations.getValue(scenario.cfg)
            val labelPrefs = cfg.settings.orEmpty().mapValues { (_, v) -> LabelPreference.parse(v)!! }
            val userDid = if (cfg.authed == false) null else DID.parse("did:web:self.test")
            val opts = ModerationOptions(
                userDid = userDid,
                prefs = ModerationPrefs(
                    adultContentEnabled = cfg.adultContentEnabled ?: false,
                    labels = labelPrefs,
                    labelers = listOf(ModerationPrefsLabeler(DID.parse(FAKE_LABELER))),
                ),
            )

            if (scenario.subject == "profile") {
                val profJson = buildProfile(scenario.author, scenario.labels.account, scenario.labels.profile)
                val prof = DEFAULT_JSON.decodeFromJsonElement(AppBskyActorDefsProfileViewBasic.serializer(), profJson)
                val decision = ModerationEngine.moderateProfile(prof, opts, now)
                expectResults(decision, scenario.behaviors, scenario.name, ModerationContext.ALL)
            } else {
                val author = buildProfile(scenario.author, scenario.labels.account, scenario.labels.profile)
                val authorDid = author["did"]!!.jsonPrimitive.content
                val postUri = "at://$authorDid/app.bsky.feed.post/fake"
                val embed = scenario.quoteAuthor?.let { qa ->
                    val qLabels = scenario.labels.quotedPost.orEmpty().map { mockLabelJson(it, postUri, FAKE_LABELER) }
                    mockEmbedRecordView(
                        mockPostJson("Quoted post text", listOf("en")),
                        buildProfile(qa, scenario.labels.quotedAccount, null),
                        qLabels,
                    )
                }
                val postLabels = scenario.labels.post.orEmpty().map { mockLabelJson(it, postUri, FAKE_LABELER) }
                val pv = mockPostView(mockPostJson("Post text", listOf("en")), author, embed, postLabels)
                val decision = ModerationEngine.moderatePost(pv, opts, now)
                val postContexts = listOf(
                    ModerationContext.AVATAR,
                    ModerationContext.BANNER,
                    ModerationContext.DISPLAY_NAME,
                    ModerationContext.CONTENT_LIST,
                    ModerationContext.CONTENT_VIEW,
                    ModerationContext.CONTENT_MEDIA,
                )
                expectResults(decision, scenario.behaviors, scenario.name, postContexts)
            }
        }
    }

    @Test
    fun moderationCustomLabelsQuotepostsAndBuiltinsMatchVectors() {
        val custom = DEFAULT_JSON.decodeFromString<List<CustomLabelScenario>>(
            vectorFile("moderation/custom-labels.json").readText()
        )
        val quotes = DEFAULT_JSON.decodeFromString<List<CustomLabelScenario>>(
            vectorFile("moderation/quoteposts.json").readText()
        )
        assertEquals(9, custom.size)
        assertEquals(9, quotes.size)

        val now = ATProtocolDate.parse(TIMESTAMP)
        val labelerStr = "did:web:labeler.test"
        val labelerDid = DID.parse(labelerStr)

        fun customOptions(blurs: String, severity: String): ModerationOptions {
            val def = ComAtprotoLabelDefsLabelValueDefinition(
                identifier = "custom",
                severity = severity,
                blurs = blurs,
                defaultSetting = "warn",
                locales = emptyList(),
            )
            val interpreted = ModerationEngine.interpretLabelValueDefinition(def, labelerDid)
            return ModerationOptions(
                userDid = DID.parse("did:web:alice.test"),
                prefs = ModerationPrefs(
                    adultContentEnabled = true,
                    labels = emptyMap(),
                    labelers = listOf(ModerationPrefsLabeler(labelerDid, mapOf("custom" to LabelPreference.HIDE))),
                ),
                labelDefs = mapOf(labelerDid to listOf(interpreted)),
            )
        }

        for (row in custom) {
            val opts = customOptions(row.blurs, row.severity)
            for ((target, expected) in listOf("post" to row.post, "profile" to row.profile, "account" to row.account)) {
                val decision = when (target) {
                    "post" -> ModerationEngine.moderatePost(
                        mockPostView(
                            mockPostJson("Hello"),
                            mockProfileJson("bob.test", "Bob"),
                            labels = listOf(mockLabelJson("custom", "at://did:web:bob.test/app.bsky.feed.post/fake", labelerStr)),
                        ),
                        opts,
                        now,
                    )
                    "profile" -> ModerationEngine.moderateProfile(
                        DEFAULT_JSON.decodeFromJsonElement(
                            AppBskyActorDefsProfileViewBasic.serializer(),
                            mockProfileJson(
                                "bob.test",
                                "Bob",
                                labels = listOf(mockLabelJson("custom", "at://did:web:bob.test/app.bsky.actor.profile/self", labelerStr)),
                            ),
                        ),
                        opts,
                        now,
                    )
                    else -> ModerationEngine.moderateProfile(
                        DEFAULT_JSON.decodeFromJsonElement(
                            AppBskyActorDefsProfileViewBasic.serializer(),
                            mockProfileJson("bob.test", "Bob", labels = listOf(mockLabelJson("custom", "did:web:bob.test", labelerStr))),
                        ),
                        opts,
                        now,
                    )
                }
                expectResults(decision, expected, "custom(${row.blurs},${row.severity},$target)", ModerationContext.ALL)
            }
        }

        for (row in quotes) {
            val opts = customOptions(row.blurs, row.severity)
            for ((target, expected) in listOf("post" to row.post, "profile" to row.profile, "account" to row.account)) {
                val postLabels = if (target == "post") {
                    listOf(mockLabelJson("custom", "at://did:web:carla.test/app.bsky.feed.post/fake", labelerStr))
                } else null
                val profLabels = when (target) {
                    "profile" -> listOf(mockLabelJson("custom", "at://did:web:carla.test/app.bsky.actor.profile/self", labelerStr))
                    "account" -> listOf(mockLabelJson("custom", "did:web:carla.test", labelerStr))
                    else -> null
                }
                val pv = mockPostView(
                    mockPostJson("Hello"),
                    mockProfileJson("bob.test", "Bob"),
                    embed = mockEmbedRecordView(
                        mockPostJson("Quoted post text", listOf("en")),
                        mockProfileJson("carla.test", "Carla", labels = profLabels),
                        labels = postLabels,
                    ),
                )
                expectResults(
                    ModerationEngine.moderatePost(pv, opts, now),
                    expected,
                    "quote(${row.blurs},${row.severity},$target)",
                    ModerationContext.ALL,
                )
            }
        }

        // Built-in labels.json verification
        val vectorDefs = DEFAULT_JSON.decodeFromString<List<VectorLabelDef>>(
            vectorFile("moderation/labels.json").readText()
        )
        assertEquals(7, vectorDefs.size)
        val builtins = ModerationEngine.builtinLabelDefinitions()
        val expectedIds = HashSet<String>()
        for (def in vectorDefs) {
            val ids = listOf(def.identifier) + def.alias.orEmpty()
            expectedIds.addAll(ids)
            for (id in ids) {
                val actual = builtins[id] ?: error("Missing built-in definition $id")
                assertEquals(def.configurable, actual.configurable)
                assertEquals(def.defaultSetting, actual.defaultSetting.wireName)
                assertEquals(def.flags, actual.flags.map { it.wireName })
                for (ctx in ModerationContext.ALL) {
                    assertEquals(def.behaviors.account?.get(ctx.wireName), actual.behaviors.account.action(ctx)?.wireName)
                    assertEquals(def.behaviors.profile?.get(ctx.wireName), actual.behaviors.profile.action(ctx)?.wireName)
                    assertEquals(def.behaviors.content?.get(ctx.wireName), actual.behaviors.content.action(ctx)?.wireName)
                }
            }
        }
        assertEquals(expectedIds, builtins.keys)
    }

    @Test
    fun moderationRecordedFixturesNegationExpirySubjectsAndMuteWords() {
        // 1. Recorded AppView labeler-services.json & profile.json
        val servicesOut = DEFAULT_JSON.decodeFromString<AppBskyLabelerGetServicesOutput>(
            vectorFile("bsky-recorded/labeler-services.json").readText()
        )
        val detailed = (servicesOut.views.first() as AppBskyLabelerGetServicesOutputViewsUnion.LabelerViewDetailed).value
        assertEquals(BSKY_LABELER_DID, detailed.creator.did.value)
        val definitions = ModerationEngine.interpretLabelValueDefinitions(detailed)
        assertTrue(definitions.size >= 10)
        val customHide = definitions.first {
            it.blurs == "content" &&
                it.defaultSetting == LabelPreference.HIDE &&
                it.identifier !in ModerationPrefs.defaultLabelSettings()
        }
        val recordedPost = mockPostView(
            mockPostJson("hello"),
            mockProfileJson("bob.test"),
            labels = listOf(mockLabelJson(customHide.identifier, "at://did:web:bob.test/app.bsky.feed.post/fake", BSKY_LABELER_DID)),
        )
        val informedOpts = ModerationOptions(
            prefs = ModerationPrefs(labelers = listOf(ModerationPrefsLabeler(detailed.creator.did))),
            labelDefs = mapOf(detailed.creator.did to definitions),
        )
        val uiInformed = ModerationEngine.moderatePost(recordedPost, informedOpts, ATProtocolDate.parse(TIMESTAMP))
            .ui(ModerationContext.CONTENT_LIST)
        assertTrue(uiInformed.filter && uiInformed.blur)

        val profile = DEFAULT_JSON.decodeFromString<AppBskyActorDefsProfileViewDetailed>(
            vectorFile("bsky-recorded/profile.json").readText()
        )
        assertEquals("bsky.app", profile.handle.value)
        assertEquals(ALICE_DID, profile.did.value)
        val profDecision = ModerationEngine.moderateProfile(profile, ModerationOptions())
        for (ctx in ModerationContext.ALL) {
            val ui = profDecision.ui(ctx)
            assertFalse(ui.filter || ui.blur || ui.alert || ui.inform)
        }

        // 2. Label negation & expiration
        val labelerDid = DID.parse("did:web:labeler.test")
        val opts = ModerationOptions(prefs = ModerationPrefs(labelers = listOf(ModerationPrefsLabeler(labelerDid))))
        val now = ATProtocolDate(Instant.ofEpochSecond(1_000).toString())
        fun mkLabel(v: String, ctsSec: Long, neg: Boolean? = null, expSec: Long? = null) = ComAtprotoLabelDefsLabel(
            src = labelerDid,
            uri = URI.parse("at://did:web:bob.test/app.bsky.feed.post/fake"),
            `val` = v,
            neg = neg,
            cts = ATProtocolDate(Instant.ofEpochSecond(ctsSec).toString()),
            exp = expSec?.let { ATProtocolDate(Instant.ofEpochSecond(it).toString()) },
        )

        val postNegated = mockPostView(
            mockPostJson("Hello", listOf("en")),
            mockProfileJson("bob.test"),
            labels = listOf(
                DEFAULT_JSON.encodeToJsonElement(ComAtprotoLabelDefsLabel.serializer(), mkLabel("!hide", 100)),
                DEFAULT_JSON.encodeToJsonElement(ComAtprotoLabelDefsLabel.serializer(), mkLabel("!hide", 200, neg = true)),
                DEFAULT_JSON.encodeToJsonElement(ComAtprotoLabelDefsLabel.serializer(), mkLabel("!hide", 50)),
                DEFAULT_JSON.encodeToJsonElement(ComAtprotoLabelDefsLabel.serializer(), mkLabel("!warn", 100, expSec = 1_000)),
            ),
        )
        assertTrue(ModerationEngine.moderatePost(postNegated, opts, now).causes.isEmpty())

        // 3. Mute words: punctuation splitting, slash protection (`and/or` != `andor`), CJK `ja`, tag target, video alt
        val ts = ATProtocolDate.parse(TIMESTAMP)
        val muteSuper = AppBskyActorDefsMutedWord(value = "super", targets = listOf(AppBskyActorDefsMutedWordTarget.CONTENT))
        assertEquals(1, ModerationEngine.matchMuteWords(listOf(muteSuper), "This is super-bad!", now = ts).size)

        val muteAndOr = AppBskyActorDefsMutedWord(value = "andor", targets = listOf(AppBskyActorDefsMutedWordTarget.CONTENT))
        assertTrue(ModerationEngine.matchMuteWords(listOf(muteAndOr), "This and/or that", now = ts).isEmpty())

        val muteCjk = AppBskyActorDefsMutedWord(value = "希", targets = listOf(AppBskyActorDefsMutedWordTarget.CONTENT))
        assertEquals(
            1,
            ModerationEngine.matchMuteWords(listOf(muteCjk), "希望", languages = listOf("ja"), now = ts).size,
        )

        val muteTag = AppBskyActorDefsMutedWord(value = "secret", targets = listOf(AppBskyActorDefsMutedWordTarget.TAG))
        val tagFacet = AppBskyRichtextFacet(
            AppBskyRichtextFacetByteSlice(0, 7),
            listOf(AppBskyRichtextFacetFeaturesUnion.Tag(AppBskyRichtextFacetTag("secret"))),
        )
        assertEquals(
            1,
            ModerationEngine.matchMuteWords(listOf(muteTag), "#secret post", facets = listOf(tagFacet), now = ts).size,
        )

        // Notification, GeneratorView, ListViewBasic, ListView
        val notif = DEFAULT_JSON.decodeFromJsonElement(
            AppBskyNotificationListNotificationsNotification.serializer(),
            buildJsonObject {
                put("uri", "at://did:web:bob.test/app.bsky.feed.post/fake")
                put("cid", FAKE_CID)
                put("author", mockProfileJson("bob.test", viewer = buildJsonObject { put("muted", true) }))
                put("reason", "reply")
                put("record", mockPostJson("Reply", listOf("en")))
                put("isRead", false)
                put("indexedAt", TIMESTAMP)
                put("labels", JsonArray(listOf(mockLabelJson("!hide", "at://did:web:bob.test/app.bsky.feed.post/fake", labelerDid.value))))
            },
        )
        val dNotif = ModerationEngine.moderateNotification(notif, opts, ts)
        assertEquals(listOf(ModerationCauseType.LABEL, ModerationCauseType.MUTED), dNotif.causes.map { it.causeType })

        val gen = DEFAULT_JSON.decodeFromJsonElement(
            AppBskyFeedDefsGeneratorView.serializer(),
            buildJsonObject {
                put("uri", "at://did:web:bob.test/app.bsky.feed.generator/fake")
                put("cid", FAKE_CID)
                put("did", "did:web:feed.test")
                put("creator", mockProfileJson("bob.test", viewer = buildJsonObject { put("blocking", "at://did:web:alice.test/app.bsky.graph.block/1") }))
                put("displayName", "Feed")
                put("indexedAt", TIMESTAMP)
            },
        )
        assertTrue(ModerationEngine.moderateFeedGenerator(gen, opts, ts).blocked)

        val listBasic = DEFAULT_JSON.decodeFromJsonElement(
            AppBskyGraphDefsListViewBasic.serializer(),
            buildJsonObject {
                put("uri", "at://did:web:bob.test/app.bsky.graph.list/fake")
                put("cid", FAKE_CID)
                put("name", "List")
                put("purpose", "app.bsky.graph.defs#curatelist")
                put("labels", JsonArray(listOf(mockLabelJson("!warn", "at://did:web:bob.test/app.bsky.graph.list/fake", labelerDid.value))))
            },
        )
        assertTrue(ModerationEngine.moderateUserList(listBasic, opts, ts).ui(ModerationContext.CONTENT_LIST).blur)

        val listFull = DEFAULT_JSON.decodeFromJsonElement(
            AppBskyGraphDefsListView.serializer(),
            buildJsonObject {
                put("uri", "at://did:web:bob.test/app.bsky.graph.list/fake")
                put("cid", FAKE_CID)
                put("creator", mockProfileJson("bob.test", viewer = buildJsonObject { put("muted", true) }))
                put("name", "List")
                put("purpose", "app.bsky.graph.defs#curatelist")
                put("indexedAt", TIMESTAMP)
            },
        )
        assertTrue(ModerationEngine.moderateUserList(listFull, opts, ts).muted)
    }

    @Test
    fun bskyAgentPostReplyQuoteLikeRepostFollowBlockAndDeleteRecord() = runBlocking {
        data class RecordedCall(
            val method: String,
            val path: String,
            val query: String,
            val headers: Map<String, String>,
            val bodyText: String,
        )

        val calls = ArrayList<RecordedCall>()
        val aliceDid = DID.parse("did:plc:alice1111111111111111111")
        val bobDid = DID.parse("did:plc:bob222222222222222222222")
        val rootRef = ComAtprotoRepoStrongRef(
            uri = ATProtocolURI.parse("at://did:plc:bob222222222222222222222/app.bsky.feed.post/3kroot"),
            cid = CID.parse(FAKE_CID),
        )
        val parentRef = ComAtprotoRepoStrongRef(
            uri = ATProtocolURI.parse("at://did:plc:bob222222222222222222222/app.bsky.feed.post/3kparent"),
            cid = CID.parse(FAKE_CID),
        )

        val engine = MockEngine { req ->
            val bodyBytes = req.body.toByteArray()
            val hdrs = LinkedHashMap<String, String>()
            req.headers.forEach { k, values -> hdrs[k] = values.joinToString(", ") }
            val bodyText = bodyBytes.decodeToString()
            calls.add(RecordedCall(req.method.value, req.url.encodedPath, req.url.encodedQuery, hdrs, bodyText))

            val jsonHeaders = headersOf(HttpHeaders.ContentType, ContentType.Application.Json.toString())
            when (req.url.encodedPath) {
                "/xrpc/com.atproto.identity.resolveHandle" -> {
                    val h = req.url.parameters["handle"]
                    if (h == "bob.test") {
                        respond("""{"did":"${bobDid.value}"}""", HttpStatusCode.OK, jsonHeaders)
                    } else {
                        respond("""{"error":"InvalidRequest","message":"Unable to resolve handle"}""", HttpStatusCode.BadRequest, jsonHeaders)
                    }
                }
                "/xrpc/com.atproto.repo.createRecord" -> {
                    val obj = DEFAULT_JSON.parseToJsonElement(bodyText).jsonObject
                    val col = obj["collection"]!!.jsonPrimitive.content
                    respond(
                        """{"uri":"at://${aliceDid.value}/$col/3kcreated","cid":"$FAKE_CID"}""",
                        HttpStatusCode.OK,
                        jsonHeaders,
                    )
                }
                "/xrpc/com.atproto.repo.getRecord" -> {
                    val rkey = req.url.parameters["rkey"]
                    if (rkey == "3kparent") {
                        val replyPost = buildJsonObject {
                            put("uri", parentRef.uri.value)
                            put("cid", FAKE_CID)
                            put(
                                "value",
                                buildJsonObject {
                                    put("\$type", "app.bsky.feed.post")
                                    put("text", "Parent reply")
                                    put("createdAt", TIMESTAMP)
                                    put(
                                        "reply",
                                        buildJsonObject {
                                            put("root", buildJsonObject { put("uri", rootRef.uri.value); put("cid", rootRef.cid.value) })
                                            put("parent", buildJsonObject { put("uri", rootRef.uri.value); put("cid", rootRef.cid.value) })
                                        },
                                    )
                                },
                            )
                        }
                        respond(replyPost.toString(), HttpStatusCode.OK, jsonHeaders)
                    } else {
                        respond("""{"error":"RecordNotFound","message":"Record not found"}""", HttpStatusCode.BadRequest, jsonHeaders)
                    }
                }
                "/xrpc/com.atproto.repo.deleteRecord" -> {
                    respond("""{}""", HttpStatusCode.OK, jsonHeaders)
                }
                "/xrpc/com.atproto.repo.uploadBlob" -> {
                    val ct = req.headers[HttpHeaders.ContentType] ?: req.body.contentType?.toString() ?: "application/octet-stream"
                    respond(
                        """{"blob":{"${'$'}type":"blob","ref":{"${'$'}link":"$RAW_BLOB_CID"},"mimeType":"$ct","size":${bodyBytes.size}}}""",
                        HttpStatusCode.OK,
                        jsonHeaders,
                    )
                }
                "/xrpc/app.bsky.graph.muteActor",
                "/xrpc/app.bsky.graph.unmuteActor",
                "/xrpc/app.bsky.notification.updateSeen" -> {
                    respond("", HttpStatusCode.OK)
                }
                else -> respond("""{}""", HttpStatusCode.OK, jsonHeaders)
            }
        }

        val httpClient = HttpClient(engine) {
            install(ContentNegotiation) { json(DEFAULT_JSON) }
        }
        val net = NetworkService(baseUrl = "https://pds.example.com", client = httpClient).apply {
            authenticatedDID = aliceDid.value
            authorizationHeader = "Bearer test-token"
        }
        val client = ATProtoClient(net)
        val agent = BskyAgent(client)
        net.defaultHeadersProvider = { mapOf("Atproto-Accept-Labelers" to "stale", "X-Other" to "preserved") }
        repeat(3) { agent.configureLabelers() }
        agent.configureLabelers(listOf(DID.parse("did:plc:customlabeler1111111111")))
        val headers = net.defaultHeadersProvider!!.invoke()
        assertEquals("preserved", headers["X-Other"])
        assertEquals(1, headers.keys.count { it.equals("atproto-accept-labelers", ignoreCase = true) })

        val invalidRecords = listOf(
            buildJsonObject { put("\$type", 3) },
            buildJsonObject { put("\$type", "app.bsky.feed.like") },
        )
        for (record in invalidRecords) {
            assertFailsWith<BskyAgentException.InvalidInput> {
                agent.createRecord(record, collection = "app.bsky.feed.post")
            }
            assertFailsWith<BskyAgentException.InvalidInput> {
                agent.putRecord(JsonObject.serializer(), record, rkey = "test", collection = "app.bsky.feed.post")
            }
        }
        assertTrue(calls.isEmpty())

        // 1. Post with auto-detected @mention, URL, #hashtag, and $CASHTAG + $type check
        val postRef = agent.post("Hello @bob.test check https://bsky.app #atproto \$BTC!")
        assertEquals("at://${aliceDid.value}/app.bsky.feed.post/3kcreated", postRef.uri.value)
        val createPostCall = calls.last { it.path == "/xrpc/com.atproto.repo.createRecord" }
        assertEquals(
            "$BSKY_LABELER_DID;redact, did:plc:customlabeler1111111111",
            createPostCall.headers["atproto-accept-labelers"],
        )
        val postRecordJson = DEFAULT_JSON.parseToJsonElement(createPostCall.bodyText).jsonObject["record"]!!.jsonObject
        assertEquals("app.bsky.feed.post", postRecordJson["\$type"]!!.jsonPrimitive.content)
        assertEquals(4, postRecordJson["facets"]!!.jsonArray.size)

        // 2. Reply resolves parent's thread root automatically via getRecord
        agent.reply(text = "Replying in thread", parent = parentRef)
        val replyRecordJson = DEFAULT_JSON.parseToJsonElement(calls.last().bodyText).jsonObject["record"]!!.jsonObject
        val replyObj = replyRecordJson["reply"]!!.jsonObject
        assertEquals(rootRef.uri.value, replyObj["root"]!!.jsonObject["uri"]!!.jsonPrimitive.content)
        assertEquals(parentRef.uri.value, replyObj["parent"]!!.jsonObject["uri"]!!.jsonPrimitive.content)

        // 3. Quote (plain record embed & recordWithMedia)
        agent.quote(text = "Quoting!", quoted = postRef)
        val quoteEmbed = DEFAULT_JSON.parseToJsonElement(calls.last().bodyText)
            .jsonObject["record"]!!.jsonObject["embed"]!!.jsonObject
        assertEquals("app.bsky.embed.record", quoteEmbed["\$type"]!!.jsonPrimitive.content)

        agent.quote(
            text = "Quoting with card!",
            quoted = postRef,
            media = PostEmbedBuilder.external(URI.parse("https://catbird.blue"), "Catbird", "Bluesky client"),
        )
        val rwmEmbed = DEFAULT_JSON.parseToJsonElement(calls.last().bodyText)
            .jsonObject["record"]!!.jsonObject["embed"]!!.jsonObject
        assertEquals("app.bsky.embed.recordWithMedia", rwmEmbed["\$type"]!!.jsonPrimitive.content)

        // 4. Like, repost, follow, block + $type verification + collection-validated delete
        val likeRef = agent.like(postRef)
        assertEquals(
            "app.bsky.feed.like",
            DEFAULT_JSON.parseToJsonElement(calls.last().bodyText).jsonObject["record"]!!.jsonObject["\$type"]!!.jsonPrimitive.content,
        )
        assertFailsWith<BskyAgentException.InvalidInput> {
            agent.deleteLike(postRef.uri) // wrong collection rejected
        }
        agent.unlike(likeRef.uri)

        val repostRef = agent.repost(postRef)
        assertEquals(
            "app.bsky.feed.repost",
            DEFAULT_JSON.parseToJsonElement(calls.last().bodyText).jsonObject["record"]!!.jsonObject["\$type"]!!.jsonPrimitive.content,
        )
        agent.unrepost(repostRef.uri)

        val followRef = agent.follow(bobDid)
        assertEquals(
            "app.bsky.graph.follow",
            DEFAULT_JSON.parseToJsonElement(calls.last().bodyText).jsonObject["record"]!!.jsonObject["\$type"]!!.jsonPrimitive.content,
        )
        agent.unfollow(followRef.uri)

        val blockRef = agent.block(bobDid)
        assertEquals(
            "app.bsky.graph.block",
            DEFAULT_JSON.parseToJsonElement(calls.last().bodyText).jsonObject["record"]!!.jsonObject["\$type"]!!.jsonPrimitive.content,
        )
        agent.unblock(blockRef.uri)

        // Cross-account deleteRecord rejected
        assertFailsWith<BskyAgentException.InvalidInput> {
            agent.deleteRecord(parentRef.uri)
        }
        agent.deleteRecord(NSID.parse("app.bsky.feed.post"), "3kcreated")

        // 5. Blob upload, mute/unmute, updateSeenNotifications
        val blob = agent.uploadBlob(byteArrayOf(1, 2, 3, 4), "image/png")
        assertEquals("image/png", blob.mimeType)
        assertEquals(4, blob.size)

        agent.mute(ATIdentifier.DIDIdentifier(bobDid))
        agent.unmute(ATIdentifier.DIDIdentifier(bobDid))
        agent.updateSeenNotifications()

        // 6. Unauthenticated agent throws NotAuthenticated
        net.authenticatedDID = null
        assertFailsWith<BskyAgentException.NotAuthenticated> {
            agent.post("Should fail")
        }
    }
}
