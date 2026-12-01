package blue.catbird.petrel.bsky

import blue.catbird.petrel.core.types.ATProtocolDate
import blue.catbird.petrel.core.types.ATProtocolURI
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.generated.AppBskyActorDefsMutedWord
import blue.catbird.petrel.generated.AppBskyActorDefsPreferencesPreferencesUnion
import blue.catbird.petrel.generated.AppBskyActorDefsProfileView
import blue.catbird.petrel.generated.AppBskyActorDefsProfileViewBasic
import blue.catbird.petrel.generated.AppBskyActorDefsProfileViewDetailed
import blue.catbird.petrel.generated.AppBskyActorDefsStatusView
import blue.catbird.petrel.generated.AppBskyActorDefsViewerState
import blue.catbird.petrel.generated.AppBskyEmbedGallery
import blue.catbird.petrel.generated.AppBskyEmbedGalleryItemsUnion
import blue.catbird.petrel.generated.AppBskyEmbedGalleryView
import blue.catbird.petrel.generated.AppBskyEmbedGalleryViewItemsUnion
import blue.catbird.petrel.generated.AppBskyEmbedRecordViewBlocked
import blue.catbird.petrel.generated.AppBskyEmbedRecordViewRecord
import blue.catbird.petrel.generated.AppBskyEmbedRecordViewRecordUnion
import blue.catbird.petrel.generated.AppBskyEmbedRecordWithMediaMediaUnion
import blue.catbird.petrel.generated.AppBskyEmbedRecordWithMediaViewMediaUnion
import blue.catbird.petrel.generated.AppBskyFeedDefsGeneratorView
import blue.catbird.petrel.generated.AppBskyFeedDefsPostView
import blue.catbird.petrel.generated.AppBskyFeedDefsPostViewEmbedUnion
import blue.catbird.petrel.generated.AppBskyFeedPost
import blue.catbird.petrel.generated.AppBskyFeedPostEmbedUnion
import blue.catbird.petrel.generated.AppBskyGraphDefsListView
import blue.catbird.petrel.generated.AppBskyGraphDefsListViewBasic
import blue.catbird.petrel.generated.AppBskyLabelerDefsLabelerViewDetailed
import blue.catbird.petrel.generated.AppBskyNotificationListNotificationsNotification
import blue.catbird.petrel.generated.AppBskyRichtextFacet
import blue.catbird.petrel.generated.AppBskyRichtextFacetFeaturesUnion
import blue.catbird.petrel.generated.ChatBskyActorDefsProfileViewBasic
import blue.catbird.petrel.generated.ComAtprotoLabelDefsLabel
import blue.catbird.petrel.generated.ComAtprotoLabelDefsLabelValueDefinition
import blue.catbird.petrel.generated.ComAtprotoLabelDefsLabelValueDefinitionStrings
import blue.catbird.petrel.network.DEFAULT_JSON
import java.time.Instant
import java.time.OffsetDateTime
import java.util.Locale
import kotlinx.serialization.json.JsonElement

typealias Moderation = ModerationEngine

/**
 * UI action taken for a moderated subject in a specific [ModerationContext].
 */
enum class ModerationAction(val wireName: String) {
    BLUR("blur"),
    ALERT("alert"),
    INFORM("inform"),
}

/**
 * Surface in the client interface where moderation applies.
 */
enum class ModerationContext(val wireName: String) {
    PROFILE_LIST("profileList"),
    PROFILE_VIEW("profileView"),
    AVATAR("avatar"),
    BANNER("banner"),
    DISPLAY_NAME("displayName"),
    CONTENT_LIST("contentList"),
    CONTENT_VIEW("contentView"),
    CONTENT_MEDIA("contentMedia");

    companion object {
        val ALL: List<ModerationContext> = entries.toList()
    }
}

/**
 * Context-to-action behavior matrix for one moderation cause.
 */
data class ModerationBehavior(
    val profileList: ModerationAction? = null,
    val profileView: ModerationAction? = null,
    val avatar: ModerationAction? = null,
    val banner: ModerationAction? = null,
    val displayName: ModerationAction? = null,
    val contentList: ModerationAction? = null,
    val contentView: ModerationAction? = null,
    val contentMedia: ModerationAction? = null,
) {
    fun action(context: ModerationContext): ModerationAction? = when (context) {
        ModerationContext.PROFILE_LIST -> profileList
        ModerationContext.PROFILE_VIEW -> profileView
        ModerationContext.AVATAR -> avatar
        ModerationContext.BANNER -> banner
        ModerationContext.DISPLAY_NAME -> displayName
        ModerationContext.CONTENT_LIST -> contentList
        ModerationContext.CONTENT_VIEW -> contentView
        ModerationContext.CONTENT_MEDIA -> contentMedia
    }

    companion object {
        val BLOCK = ModerationBehavior(
            profileList = ModerationAction.BLUR,
            profileView = ModerationAction.ALERT,
            avatar = ModerationAction.BLUR,
            banner = ModerationAction.BLUR,
            displayName = null,
            contentList = ModerationAction.BLUR,
            contentView = ModerationAction.BLUR,
            contentMedia = null,
        )

        val MUTE = ModerationBehavior(
            profileList = ModerationAction.INFORM,
            profileView = ModerationAction.ALERT,
            avatar = null,
            banner = null,
            displayName = null,
            contentList = ModerationAction.BLUR,
            contentView = ModerationAction.INFORM,
            contentMedia = null,
        )

        val MUTE_WORD = ModerationBehavior(
            contentList = ModerationAction.BLUR,
            contentView = ModerationAction.BLUR,
        )

        val HIDE = ModerationBehavior(
            contentList = ModerationAction.BLUR,
            contentView = ModerationAction.BLUR,
        )

        val NOOP = ModerationBehavior()
    }
}

/**
 * Target resource type a label is attached to.
 */
enum class LabelTarget(val wireName: String) {
    ACCOUNT("account"),
    PROFILE("profile"),
    CONTENT("content"),
}

/**
 * Enforcement flag on an [InterpretedLabelValueDefinition].
 */
enum class LabelValueDefinitionFlag(val wireName: String) {
    NO_OVERRIDE("no-override"),
    ADULT("adult"),
    UNAUTHED("unauthed"),
    NO_SELF("no-self"),
}

/**
 * Viewer preference for a configurable label value.
 */
enum class LabelPreference(val wireName: String) {
    IGNORE("ignore"),
    WARN("warn"),
    HIDE("hide");

    companion object {
        fun parse(raw: String): LabelPreference? = when (raw) {
            "ignore" -> IGNORE
            "warn" -> WARN
            "hide" -> HIDE
            // `app.bsky.actor.defs#contentLabelPref` legacy wire alias `"show"` maps to `IGNORE`
            "show" -> IGNORE
            else -> null
        }
    }
}

/**
 * Per-target behavior bundle of a label definition.
 */
data class LabelTargetBehaviors(
    val account: ModerationBehavior = ModerationBehavior.NOOP,
    val profile: ModerationBehavior = ModerationBehavior.NOOP,
    val content: ModerationBehavior = ModerationBehavior.NOOP,
) {
    fun forTarget(target: LabelTarget): ModerationBehavior = when (target) {
        LabelTarget.ACCOUNT -> account
        LabelTarget.PROFILE -> profile
        LabelTarget.CONTENT -> content
    }
}

/**
 * Label value definition expanded into concrete per-target UI behaviors.
 */
data class InterpretedLabelValueDefinition(
    val identifier: String,
    val severity: String,
    val blurs: String,
    val defaultSetting: LabelPreference,
    val adultOnly: Boolean,
    val locales: List<ComAtprotoLabelDefsLabelValueDefinitionStrings>,
    val definedBy: DID?,
    val configurable: Boolean,
    val flags: List<LabelValueDefinitionFlag>,
    val behaviors: LabelTargetBehaviors,
)

/**
 * Subscribed labeler entry with per-label preference overrides.
 */
data class ModerationPrefsLabeler(
    val did: DID,
    val labels: Map<String, LabelPreference> = emptyMap(),
)

/**
 * Viewer moderation preferences consumed by [ModerationEngine].
 */
data class ModerationPrefs(
    val adultContentEnabled: Boolean = false,
    val labels: Map<String, LabelPreference> = defaultLabelSettings(),
    val labelers: List<ModerationPrefsLabeler> = emptyList(),
    val mutedWords: List<AppBskyActorDefsMutedWord> = emptyList(),
    val hiddenPosts: List<ATProtocolURI> = emptyList(),
) {
    companion object {
        /** Default settings for user-configurable built-in global labels. */
        fun defaultLabelSettings(): Map<String, LabelPreference> = mapOf(
            "porn" to LabelPreference.HIDE,
            "sexual" to LabelPreference.WARN,
            "nudity" to LabelPreference.IGNORE,
            "graphic-media" to LabelPreference.WARN,
        )

        /**
         * Builds [ModerationPrefs] from `app.bsky.actor.getPreferences` items, including
         * optional always-subscribed [appLabelers] (defaults to `moderation.bsky.app`).
         */
        fun fromPreferences(
            preferences: List<AppBskyActorDefsPreferencesPreferencesUnion>,
            appLabelers: List<DID> = listOf(DID.parse(BSKY_LABELER_DID)),
        ): ModerationPrefs {
            var adultEnabled = false
            val globalLabels = LinkedHashMap<String, LabelPreference>(defaultLabelSettings())
            val labelerOverrides = LinkedHashMap<DID, MutableMap<String, LabelPreference>>()
            val subscribedDids = ArrayList<DID>()
            for (appDid in appLabelers) {
                if (appDid !in subscribedDids) subscribedDids.add(appDid)
            }
            val mutedWords = ArrayList<AppBskyActorDefsMutedWord>()
            val hiddenPosts = ArrayList<ATProtocolURI>()

            for (pref in preferences) {
                when (pref) {
                    is AppBskyActorDefsPreferencesPreferencesUnion.AdultContentPref -> {
                        adultEnabled = pref.value.enabled
                    }
                    is AppBskyActorDefsPreferencesPreferencesUnion.LabelersPref -> {
                        for (item in pref.value.labelers) {
                            if (item.did !in subscribedDids) {
                                subscribedDids.add(item.did)
                            }
                        }
                    }
                    is AppBskyActorDefsPreferencesPreferencesUnion.ContentLabelPref -> {
                        val parsed = LabelPreference.parse(pref.value.visibility) ?: continue
                        val normalizedLabel = if (pref.value.label == "gore") "graphic-media" else pref.value.label
                        val targetLabeler = pref.value.labelerDid
                        if (targetLabeler == null) {
                            globalLabels[normalizedLabel] = parsed
                        } else {
                            labelerOverrides.getOrPut(targetLabeler) { LinkedHashMap() }[normalizedLabel] = parsed
                        }
                    }
                    is AppBskyActorDefsPreferencesPreferencesUnion.MutedWordsPref -> {
                        mutedWords.clear()
                        mutedWords.addAll(pref.value.items)
                    }
                    is AppBskyActorDefsPreferencesPreferencesUnion.HiddenPostsPref -> {
                        hiddenPosts.clear()
                        hiddenPosts.addAll(pref.value.items)
                    }
                    else -> {}
                }
            }

            val resolvedLabelers = subscribedDids.map { did ->
                ModerationPrefsLabeler(
                    did = did,
                    labels = labelerOverrides[did]?.toMap().orEmpty(),
                )
            }

            return ModerationPrefs(
                adultContentEnabled = adultEnabled,
                labels = globalLabels,
                labelers = resolvedLabelers,
                mutedWords = mutedWords,
                hiddenPosts = hiddenPosts,
            )
        }
    }
}

/**
 * Complete viewer context passed to [ModerationEngine].
 */
data class ModerationOptions(
    val userDid: DID? = null,
    val prefs: ModerationPrefs = ModerationPrefs(),
    val labelDefs: Map<DID, List<InterpretedLabelValueDefinition>> = emptyMap(),
)

/**
 * Origin of a [ModerationCause].
 */
sealed class ModerationCauseSource {
    data object User : ModerationCauseSource()
    data class ListSource(val list: AppBskyGraphDefsListViewBasic) : ModerationCauseSource()
    data class Labeler(val did: DID) : ModerationCauseSource()
}

/**
 * Matched muted word and the concrete token/phrase predicate that triggered it.
 */
data class MuteWordMatch(
    val word: AppBskyActorDefsMutedWord,
    val predicate: String,
)

/**
 * Details of a moderation cause produced by an active label.
 */
data class LabelCause(
    val label: ComAtprotoLabelDefsLabel,
    val labelDef: InterpretedLabelValueDefinition,
    val target: LabelTarget,
    val setting: LabelPreference,
    val behavior: ModerationBehavior,
    val noOverride: Boolean,
)

/**
 * Cause kind without payload.
 */
enum class ModerationCauseType(val wireName: String) {
    BLOCKING("blocking"),
    BLOCKED_BY("blocked-by"),
    BLOCK_OTHER("block-other"),
    LABEL("label"),
    MUTED("muted"),
    MUTE_WORD("mute-word"),
    HIDDEN("hidden"),
}

/**
 * Cause kind with payload.
 */
sealed class ModerationCauseKind {
    data object Blocking : ModerationCauseKind()
    data object BlockedBy : ModerationCauseKind()
    data object BlockOther : ModerationCauseKind()
    data class Label(val cause: LabelCause) : ModerationCauseKind()
    data object Muted : ModerationCauseKind()
    data class MuteWord(val matches: List<MuteWordMatch>) : ModerationCauseKind()
    data object Hidden : ModerationCauseKind()
}

/**
 * One reason a subject is moderated.
 */
data class ModerationCause(
    val kind: ModerationCauseKind,
    val source: ModerationCauseSource,
    val priority: Int,
    val downgraded: Boolean = false,
) {
    val causeType: ModerationCauseType
        get() = when (kind) {
            ModerationCauseKind.Blocking -> ModerationCauseType.BLOCKING
            ModerationCauseKind.BlockedBy -> ModerationCauseType.BLOCKED_BY
            ModerationCauseKind.BlockOther -> ModerationCauseType.BLOCK_OTHER
            is ModerationCauseKind.Label -> ModerationCauseType.LABEL
            ModerationCauseKind.Muted -> ModerationCauseType.MUTED
            is ModerationCauseKind.MuteWord -> ModerationCauseType.MUTE_WORD
            ModerationCauseKind.Hidden -> ModerationCauseType.HIDDEN
        }

    val labelCause: LabelCause?
        get() = (kind as? ModerationCauseKind.Label)?.cause

    val matches: List<MuteWordMatch>
        get() = (kind as? ModerationCauseKind.MuteWord)?.matches.orEmpty()

    val isBlock: Boolean
        get() = kind is ModerationCauseKind.Blocking ||
            kind is ModerationCauseKind.BlockedBy ||
            kind is ModerationCauseKind.BlockOther
}

/**
 * Concrete UI instructions for one [ModerationContext].
 */
data class ModerationUI(
    val noOverride: Boolean = false,
    val filters: List<ModerationCause> = emptyList(),
    val blurs: List<ModerationCause> = emptyList(),
    val alerts: List<ModerationCause> = emptyList(),
    val informs: List<ModerationCause> = emptyList(),
) {
    val filter: Boolean get() = filters.isNotEmpty()
    val blur: Boolean get() = blurs.isNotEmpty()
    val alert: Boolean get() = alerts.isNotEmpty()
    val inform: Boolean get() = informs.isNotEmpty()
}

/**
 * Adapter interface for any profile view evaluated by [ModerationEngine].
 */
interface ModerationSubjectProfile {
    val did: DID
    val viewer: AppBskyActorDefsViewerState?
    val labels: List<ComAtprotoLabelDefsLabel>?
    val moderationStatus: AppBskyActorDefsStatusView?
}

/**
 * Adapter interface for any user list view evaluated by [ModerationEngine].
 */
interface ModerationSubjectUserList {
    val uri: ATProtocolURI
    val labels: List<ComAtprotoLabelDefsLabel>?
    val moderationCreator: AppBskyActorDefsProfileView?
}

private class ProfileViewBasicSubject(private val v: AppBskyActorDefsProfileViewBasic) : ModerationSubjectProfile {
    override val did: DID get() = v.did
    override val viewer: AppBskyActorDefsViewerState? get() = v.viewer
    override val labels: List<ComAtprotoLabelDefsLabel>? get() = v.labels
    override val moderationStatus: AppBskyActorDefsStatusView? get() = v.status
}

private class ProfileViewSubject(private val v: AppBskyActorDefsProfileView) : ModerationSubjectProfile {
    override val did: DID get() = v.did
    override val viewer: AppBskyActorDefsViewerState? get() = v.viewer
    override val labels: List<ComAtprotoLabelDefsLabel>? get() = v.labels
    override val moderationStatus: AppBskyActorDefsStatusView? get() = v.status
}

private class ProfileViewDetailedSubject(private val v: AppBskyActorDefsProfileViewDetailed) : ModerationSubjectProfile {
    override val did: DID get() = v.did
    override val viewer: AppBskyActorDefsViewerState? get() = v.viewer
    override val labels: List<ComAtprotoLabelDefsLabel>? get() = v.labels
    override val moderationStatus: AppBskyActorDefsStatusView? get() = v.status
}

private class ChatProfileViewBasicSubject(private val v: ChatBskyActorDefsProfileViewBasic) : ModerationSubjectProfile {
    override val did: DID get() = v.did
    override val viewer: AppBskyActorDefsViewerState? get() = v.viewer
    override val labels: List<ComAtprotoLabelDefsLabel>? get() = v.labels
    override val moderationStatus: AppBskyActorDefsStatusView? get() = null
}

private class ListViewBasicSubject(private val v: AppBskyGraphDefsListViewBasic) : ModerationSubjectUserList {
    override val uri: ATProtocolURI get() = v.uri
    override val labels: List<ComAtprotoLabelDefsLabel>? get() = v.labels
    override val moderationCreator: AppBskyActorDefsProfileView? get() = null
}

private class ListViewSubject(private val v: AppBskyGraphDefsListView) : ModerationSubjectUserList {
    override val uri: ATProtocolURI get() = v.uri
    override val labels: List<ComAtprotoLabelDefsLabel>? get() = v.labels
    override val moderationCreator: AppBskyActorDefsProfileView? get() = v.creator
}

/**
 * Outcome of evaluating a subject against [ModerationOptions].
 */
class ModerationDecision(
    var did: DID? = null,
    var isMe: Boolean = false,
    causes: List<ModerationCause> = emptyList(),
) {
    private val mutableCauses: MutableList<ModerationCause> = causes.toMutableList()

    val causes: List<ModerationCause>
        get() = mutableCauses.toList()

    val blocked: Boolean
        get() = blockCause != null

    val muted: Boolean
        get() = muteCause != null

    val blockCause: ModerationCause?
        get() = mutableCauses.firstOrNull { it.isBlock }

    val muteCause: ModerationCause?
        get() = mutableCauses.firstOrNull { it.causeType == ModerationCauseType.MUTED }

    val labelCauses: List<ModerationCause>
        get() = mutableCauses.filter { it.causeType == ModerationCauseType.LABEL }

    /** Returns a copy with all causes marked `downgraded = true` (coming from embedded/quoted content). */
    fun downgraded(): ModerationDecision = ModerationDecision(
        did = did,
        isMe = isMe,
        causes = mutableCauses.map { it.copy(downgraded = true) },
    )

    /** Resolves concrete [ModerationUI] instructions for [context]. */
    fun ui(context: ModerationContext): ModerationUI {
        var noOverride = false
        val filters = ArrayList<ModerationCause>()
        val blurs = ArrayList<ModerationCause>()
        val alerts = ArrayList<ModerationCause>()
        val informs = ArrayList<ModerationCause>()

        val isListing = context == ModerationContext.PROFILE_LIST || context == ModerationContext.CONTENT_LIST

        fun applyAction(action: ModerationAction?, cause: ModerationCause, causeNoOverride: Boolean) {
            when (action) {
                ModerationAction.BLUR -> {
                    blurs.add(cause)
                    if (causeNoOverride) {
                        noOverride = true
                    }
                }
                ModerationAction.ALERT -> alerts.add(cause)
                ModerationAction.INFORM -> informs.add(cause)
                null -> {}
            }
        }

        for (cause in mutableCauses) {
            when (val kind = cause.kind) {
                ModerationCauseKind.Blocking,
                ModerationCauseKind.BlockedBy,
                ModerationCauseKind.BlockOther -> {
                    if (isMe) continue
                    if (isListing) filters.add(cause)
                    if (!cause.downgraded) {
                        applyAction(ModerationBehavior.BLOCK.action(context), cause, causeNoOverride = true)
                    }
                }
                ModerationCauseKind.Muted -> {
                    if (isMe) continue
                    if (isListing) filters.add(cause)
                    if (!cause.downgraded) {
                        applyAction(ModerationBehavior.MUTE.action(context), cause, causeNoOverride = false)
                    }
                }
                is ModerationCauseKind.MuteWord -> {
                    if (isMe) continue
                    if (context == ModerationContext.CONTENT_LIST) {
                        filters.add(cause)
                    }
                    if (!cause.downgraded) {
                        applyAction(ModerationBehavior.MUTE_WORD.action(context), cause, causeNoOverride = false)
                    }
                }
                ModerationCauseKind.Hidden -> {
                    if (isListing) filters.add(cause)
                    if (!cause.downgraded) {
                        applyAction(ModerationBehavior.HIDE.action(context), cause, causeNoOverride = false)
                    }
                }
                is ModerationCauseKind.Label -> {
                    val label = kind.cause
                    val filtersHere =
                        (context == ModerationContext.PROFILE_LIST && label.target == LabelTarget.ACCOUNT) ||
                            (context == ModerationContext.CONTENT_LIST &&
                                (label.target == LabelTarget.ACCOUNT || label.target == LabelTarget.CONTENT))
                    if (filtersHere && label.setting == LabelPreference.HIDE && !isMe) {
                        filters.add(cause)
                    }
                    if (!cause.downgraded) {
                        applyAction(
                            label.behavior.action(context),
                            cause,
                            causeNoOverride = label.noOverride && !isMe,
                        )
                    }
                }
            }
        }

        return ModerationUI(
            noOverride = noOverride,
            filters = sortByPriorityStable(filters),
            blurs = sortByPriorityStable(blurs),
            alerts = alerts,
            informs = informs,
        )
    }

    fun addHidden(hidden: Boolean) {
        if (hidden) {
            mutableCauses.add(ModerationCause(ModerationCauseKind.Hidden, ModerationCauseSource.User, priority = 6))
        }
    }

    fun addMutedWord(matches: List<MuteWordMatch>) {
        if (matches.isNotEmpty()) {
            mutableCauses.add(
                ModerationCause(ModerationCauseKind.MuteWord(matches), ModerationCauseSource.User, priority = 6)
            )
        }
    }

    fun addBlocking(blocking: Boolean) {
        if (blocking) {
            mutableCauses.add(ModerationCause(ModerationCauseKind.Blocking, ModerationCauseSource.User, priority = 3))
        }
    }

    fun addBlockingByList(list: AppBskyGraphDefsListViewBasic?) {
        if (list != null) {
            mutableCauses.add(
                ModerationCause(ModerationCauseKind.Blocking, ModerationCauseSource.ListSource(list), priority = 3)
            )
        }
    }

    fun addBlockedBy(blockedBy: Boolean) {
        if (blockedBy) {
            mutableCauses.add(ModerationCause(ModerationCauseKind.BlockedBy, ModerationCauseSource.User, priority = 4))
        }
    }

    fun addBlockOther(blockOther: Boolean) {
        if (blockOther) {
            mutableCauses.add(
                ModerationCause(ModerationCauseKind.BlockOther, ModerationCauseSource.User, priority = 4)
            )
        }
    }

    fun addMuted(muted: Boolean) {
        if (muted) {
            mutableCauses.add(ModerationCause(ModerationCauseKind.Muted, ModerationCauseSource.User, priority = 6))
        }
    }

    fun addMutedByList(list: AppBskyGraphDefsListViewBasic?) {
        if (list != null) {
            mutableCauses.add(
                ModerationCause(ModerationCauseKind.Muted, ModerationCauseSource.ListSource(list), priority = 6)
            )
        }
    }

    fun addLabel(
        target: LabelTarget,
        label: ComAtprotoLabelDefsLabel,
        options: ModerationOptions,
        now: ATProtocolDate = currentAtProtocolDate(),
    ) {
        addLabelWithTime(target, label, options, now)
    }

    fun addLabels(
        target: LabelTarget,
        labels: List<ComAtprotoLabelDefsLabel>,
        options: ModerationOptions,
        now: ATProtocolDate = currentAtProtocolDate(),
    ) {
        addLabelsWithTime(target, labels, options, now)
    }

    internal fun addLabelsWithTime(
        target: LabelTarget,
        labels: List<ComAtprotoLabelDefsLabel>,
        options: ModerationOptions,
        now: ATProtocolDate?,
    ) {
        if (labels.isEmpty()) return
        if (labels.size == 1) {
            addLabelWithTime(target, labels[0], options, now)
            return
        }
        data class LabelKey(val src: DID, val uri: String, val value: String)
        val latest = HashMap<LabelKey, Pair<Int, ComAtprotoLabelDefsLabel>>(labels.size)
        for ((idx, label) in labels.withIndex()) {
            val key = LabelKey(label.src, label.uri.value, label.`val`)
            val prev = latest[key]
            val replace = if (prev == null) {
                true
            } else {
                prev.second.cts.toComparableInstant() <= label.cts.toComparableInstant()
            }
            if (replace) {
                latest[key] = idx to label
            }
        }
        val ordered = latest.values.sortedBy { it.first }
        for ((_, label) in ordered) {
            addLabelWithTime(target, label, options, now)
        }
    }

    internal fun addLabelWithTime(
        target: LabelTarget,
        label: ComAtprotoLabelDefsLabel,
        options: ModerationOptions,
        now: ATProtocolDate?,
    ) {
        if (label.neg == true) return
        if (label.exp != null) {
            if (now == null || label.exp.toComparableInstant() <= now.toComparableInstant()) {
                return
            }
        }

        // Built-in definitions always take precedence over custom labeler definitions.
        val builtins = ModerationEngine.builtinLabelDefinitions()
        val labelVal = label.`val`
        val labelDef = builtins[labelVal] ?: if (isCustomLabelValue(labelVal)) {
            options.labelDefs[label.src]?.firstOrNull { it.identifier == labelVal }
        } else {
            null
        } ?: return

        val isSelf = did != null && did == label.src
        val labeler = if (isSelf) {
            null
        } else {
            options.prefs.labelers.firstOrNull { it.did == label.src }
        }
        if (!isSelf && labeler == null) return
        if (isSelf && LabelValueDefinitionFlag.NO_SELF in labelDef.flags) return

        val isAdultGated = LabelValueDefinitionFlag.ADULT in labelDef.flags && !options.prefs.adultContentEnabled

        var setting = labelDef.defaultSetting
        if (labelDef.configurable) {
            setting = when {
                isAdultGated -> LabelPreference.HIDE
                labeler?.labels?.get(labelDef.identifier) != null -> labeler.labels.getValue(labelDef.identifier)
                options.prefs.labels[labelDef.identifier] != null -> options.prefs.labels.getValue(labelDef.identifier)
                else -> setting
            }
        }

        if (setting == LabelPreference.IGNORE) return
        if (LabelValueDefinitionFlag.UNAUTHED in labelDef.flags && options.userDid != null) return

        val behavior = labelDef.behaviors.forTarget(target)
        val noOverride = LabelValueDefinitionFlag.NO_OVERRIDE in labelDef.flags || isAdultGated

        val priority = when {
            noOverride -> 1
            setting == LabelPreference.HIDE -> 2
            behavior.profileView == ModerationAction.BLUR || behavior.contentView == ModerationAction.BLUR -> 5
            behavior.contentList == ModerationAction.BLUR || behavior.contentMedia == ModerationAction.BLUR -> 7
            else -> 8
        }

        val source = if (labeler != null && !isSelf) {
            ModerationCauseSource.Labeler(labeler.did)
        } else {
            ModerationCauseSource.User
        }

        mutableCauses.add(
            ModerationCause(
                kind = ModerationCauseKind.Label(
                    LabelCause(
                        label = label,
                        labelDef = labelDef,
                        target = target,
                        setting = setting,
                        behavior = behavior,
                        noOverride = noOverride,
                    )
                ),
                source = source,
                priority = priority,
            )
        )
    }

    companion object {
        fun merge(decisions: List<ModerationDecision?>): ModerationDecision {
            var resolvedDid: DID? = null
            var resolvedIsMe = false
            var hasIdentity = false
            val allCauses = ArrayList<ModerationCause>()
            for (d in decisions) {
                if (d == null) continue
                if (!hasIdentity) {
                    resolvedDid = d.did
                    resolvedIsMe = d.isMe
                    hasIdentity = true
                }
                allCauses.addAll(d.causes)
            }
            return ModerationDecision(did = resolvedDid, isMe = resolvedIsMe, causes = allCauses)
        }
    }
}

/**
 * Full Bluesky label, actor, post, and muted-word moderation engine matching `@atproto/api`,
 * Petrel Swift (`Moderation`), and Petrel Rust (`petrel_bsky::Moderation`).
 */
object ModerationEngine {

    private val BUILTIN_DEFS: Map<String, InterpretedLabelValueDefinition> by lazy {
        buildBuiltinLabelDefinitions()
    }

    private val MUTE_WORD_LANGUAGE_EXCEPTIONS = setOf("ja", "zh", "ko", "th", "vi")

    /**
     * Built-in label definitions (`!hide`, `!warn`, `!no-unauthenticated`, `porn`, `sexual`,
     * `nudity`, `graphic-media`, `gore`).
     */
    fun builtinLabelDefinitions(): Map<String, InterpretedLabelValueDefinition> = BUILTIN_DEFS

    /**
     * Expands a single `com.atproto.label.defs#labelValueDefinition` into concrete UI behaviors.
     */
    fun interpretLabelValueDefinition(
        definition: ComAtprotoLabelDefsLabelValueDefinition,
        definedBy: DID? = null,
    ): InterpretedLabelValueDefinition {
        val adultOnly = definition.adultOnly == true
        val alertOrInform = when (definition.severity) {
            "alert" -> ModerationAction.ALERT
            "inform" -> ModerationAction.INFORM
            else -> null
        }

        val behaviors = when (definition.blurs) {
            "content" -> LabelTargetBehaviors(
                account = ModerationBehavior(
                    profileList = alertOrInform,
                    profileView = alertOrInform,
                    contentList = ModerationAction.BLUR,
                    contentView = if (adultOnly) ModerationAction.BLUR else alertOrInform,
                ),
                profile = ModerationBehavior(
                    profileList = alertOrInform,
                    profileView = alertOrInform,
                ),
                content = ModerationBehavior(
                    contentList = ModerationAction.BLUR,
                    contentView = if (adultOnly) ModerationAction.BLUR else alertOrInform,
                ),
            )
            "media" -> LabelTargetBehaviors(
                account = ModerationBehavior(
                    profileList = alertOrInform,
                    profileView = alertOrInform,
                    avatar = ModerationAction.BLUR,
                    banner = ModerationAction.BLUR,
                ),
                profile = ModerationBehavior(
                    profileList = alertOrInform,
                    profileView = alertOrInform,
                    avatar = ModerationAction.BLUR,
                    banner = ModerationAction.BLUR,
                ),
                content = ModerationBehavior(
                    contentMedia = ModerationAction.BLUR,
                ),
            )
            "none" -> LabelTargetBehaviors(
                account = ModerationBehavior(
                    profileList = alertOrInform,
                    profileView = alertOrInform,
                    contentList = alertOrInform,
                    contentView = alertOrInform,
                ),
                profile = ModerationBehavior(
                    profileList = alertOrInform,
                    profileView = alertOrInform,
                ),
                content = ModerationBehavior(
                    contentList = alertOrInform,
                    contentView = alertOrInform,
                ),
            )
            else -> LabelTargetBehaviors()
        }

        val defaultSetting = when (definition.defaultSetting) {
            "hide" -> LabelPreference.HIDE
            "ignore" -> LabelPreference.IGNORE
            else -> LabelPreference.WARN
        }

        val flags = buildList {
            add(LabelValueDefinitionFlag.NO_SELF)
            if (adultOnly) add(LabelValueDefinitionFlag.ADULT)
        }

        return InterpretedLabelValueDefinition(
            identifier = definition.identifier,
            severity = definition.severity,
            blurs = definition.blurs,
            defaultSetting = defaultSetting,
            adultOnly = adultOnly,
            locales = definition.locales,
            definedBy = definedBy,
            configurable = true,
            flags = flags,
            behaviors = behaviors,
        )
    }

    /**
     * Expands every custom label definition published by [labelerView].
     */
    fun interpretLabelValueDefinitions(
        labelerView: AppBskyLabelerDefsLabelerViewDetailed,
    ): List<InterpretedLabelValueDefinition> =
        labelerView.policies.labelValueDefinitions.orEmpty().map { def ->
            interpretLabelValueDefinition(def, definedBy = labelerView.creator.did)
        }

    // -----------------------------------------------------------------------
    // Subject Entry Points
    // -----------------------------------------------------------------------

    fun moderateProfile(
        subject: ModerationSubjectProfile,
        options: ModerationOptions,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): ModerationDecision = ModerationDecision.merge(
        listOf(
            decideAccount(subject, options, now),
            decideProfile(subject, options, now),
        )
    )

    fun moderateProfile(
        subject: AppBskyActorDefsProfileViewBasic,
        options: ModerationOptions,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): ModerationDecision = moderateProfile(ProfileViewBasicSubject(subject), options, now)

    fun moderateProfile(
        subject: AppBskyActorDefsProfileView,
        options: ModerationOptions,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): ModerationDecision = moderateProfile(ProfileViewSubject(subject), options, now)

    fun moderateProfile(
        subject: AppBskyActorDefsProfileViewDetailed,
        options: ModerationOptions,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): ModerationDecision = moderateProfile(ProfileViewDetailedSubject(subject), options, now)

    fun moderateProfile(
        subject: ChatBskyActorDefsProfileViewBasic,
        options: ModerationOptions,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): ModerationDecision = moderateProfile(ChatProfileViewBasicSubject(subject), options, now)

    fun moderatePost(
        subject: AppBskyFeedDefsPostView,
        options: ModerationOptions,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): ModerationDecision {
        val authorSubject = ProfileViewBasicSubject(subject.author)
        return ModerationDecision.merge(
            listOf(
                decidePostSubject(subject, options, now),
                decideEmbed(subject.embed, options, now)?.downgraded(),
                decideAccount(authorSubject, options, now),
                decideProfile(authorSubject, options, now),
            )
        )
    }

    fun moderateNotification(
        subject: AppBskyNotificationListNotificationsNotification,
        options: ModerationOptions,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): ModerationDecision {
        val authorSubject = ProfileViewSubject(subject.author)
        val decision = ModerationDecision(
            did = subject.author.did,
            isMe = isViewer(subject.author.did, options),
        )
        decision.addLabelsWithTime(LabelTarget.CONTENT, subject.labels.orEmpty(), options, now)
        return ModerationDecision.merge(
            listOf(
                decision,
                decideAccount(authorSubject, options, now),
                decideProfile(authorSubject, options, now),
            )
        )
    }

    fun moderateFeedGenerator(
        subject: AppBskyFeedDefsGeneratorView,
        options: ModerationOptions,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): ModerationDecision {
        val creatorSubject = ProfileViewSubject(subject.creator)
        val decision = ModerationDecision(
            did = subject.creator.did,
            isMe = isViewer(subject.creator.did, options),
        )
        decision.addLabelsWithTime(LabelTarget.CONTENT, subject.labels.orEmpty(), options, now)
        return ModerationDecision.merge(
            listOf(
                decision,
                decideAccount(creatorSubject, options, now),
                decideProfile(creatorSubject, options, now),
            )
        )
    }

    fun moderateUserList(
        subject: ModerationSubjectUserList,
        options: ModerationOptions,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): ModerationDecision {
        val creator = subject.moderationCreator
        if (creator != null) {
            val creatorSubject = ProfileViewSubject(creator)
            val decision = ModerationDecision(
                did = creator.did,
                isMe = isViewer(creator.did, options),
            )
            decision.addLabelsWithTime(LabelTarget.CONTENT, subject.labels.orEmpty(), options, now)
            return ModerationDecision.merge(
                listOf(
                    decision,
                    decideAccount(creatorSubject, options, now),
                    decideProfile(creatorSubject, options, now),
                )
            )
        }
        val creatorDid = runCatching { DID.parse(subject.uri.authority) }.getOrNull()
        val isMe = creatorDid != null && isViewer(creatorDid, options)
        val decision = ModerationDecision(did = creatorDid, isMe = isMe)
        decision.addLabelsWithTime(LabelTarget.CONTENT, subject.labels.orEmpty(), options, now)
        return decision
    }

    fun moderateUserList(
        subject: AppBskyGraphDefsListViewBasic,
        options: ModerationOptions,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): ModerationDecision = moderateUserList(ListViewBasicSubject(subject), options, now)

    fun moderateUserList(
        subject: AppBskyGraphDefsListView,
        options: ModerationOptions,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): ModerationDecision = moderateUserList(ListViewSubject(subject), options, now)

    fun moderateStatus(
        subject: ModerationSubjectProfile,
        options: ModerationOptions,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): ModerationDecision {
        val decision = ModerationDecision(
            did = subject.did,
            isMe = isViewer(subject.did, options),
        )
        val status = subject.moderationStatus
        if (status != null) {
            decision.addLabelsWithTime(LabelTarget.CONTENT, status.labels.orEmpty(), options, now)
        }
        return ModerationDecision.merge(
            listOf(
                decision,
                decideAccount(subject, options, now),
                decideProfile(subject, options, now),
            )
        )
    }

    fun moderateStatus(
        subject: AppBskyActorDefsProfileViewBasic,
        options: ModerationOptions,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): ModerationDecision = moderateStatus(ProfileViewBasicSubject(subject), options, now)

    fun moderateStatus(
        subject: AppBskyActorDefsProfileView,
        options: ModerationOptions,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): ModerationDecision = moderateStatus(ProfileViewSubject(subject), options, now)

    fun moderateStatus(
        subject: AppBskyActorDefsProfileViewDetailed,
        options: ModerationOptions,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): ModerationDecision = moderateStatus(ProfileViewDetailedSubject(subject), options, now)

    // -----------------------------------------------------------------------
    // Muted Words Engine
    // -----------------------------------------------------------------------

    /**
     * Finds muted words matching [text] (and optional [facets] / [outlineTags]).
     */
    fun matchMuteWords(
        mutedWords: List<AppBskyActorDefsMutedWord>,
        text: String,
        facets: List<AppBskyRichtextFacet>? = null,
        outlineTags: List<String>? = null,
        languages: List<String>? = null,
        actor: ModerationSubjectProfile? = null,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): List<MuteWordMatch> {
        if (mutedWords.isEmpty()) return emptyList()

        val firstLang = languages?.firstOrNull().orEmpty()
        val exception = firstLang in MUTE_WORD_LANGUAGE_EXCEPTIONS

        val tags = ArrayList<IntArray>()
        for (tag in outlineTags.orEmpty()) {
            tags.add(codePointsOf(tag.lowercase(Locale.ROOT)))
        }
        for (facet in facets.orEmpty()) {
            for (feature in facet.features) {
                if (feature is AppBskyRichtextFacetFeaturesUnion.Tag) {
                    tags.add(codePointsOf(feature.value.tag.lowercase(Locale.ROOT)))
                }
            }
        }

        val postTextCps = codePointsOf(text.lowercase(Locale.ROOT))
        val postUtf16Len = utf16LengthOfScalars(postTextCps)
        var postWords: List<IntArray>? = null
        val matches = ArrayList<MuteWordMatch>()
        val nowInstant = now.toComparableInstant()

        for (muteWord in mutedWords) {
            val mutedWordCps = codePointsOf(muteWord.value.lowercase(Locale.ROOT))
            if (mutedWordCps.isEmpty()) continue
            val mutedUtf16Len = utf16LengthOfScalars(mutedWordCps)

            val expiresAt = muteWord.expiresAt
            if (expiresAt != null && expiresAt.toComparableInstant() < nowInstant) {
                continue
            }
            if (muteWord.actorTarget == "exclude-following" && actor?.viewer?.following != null) {
                continue
            }

            val targetsTag = muteWord.targets.any { it.value == "tag" }
            val targetsContent = muteWord.targets.any { it.value == "content" }

            if (targetsTag && tags.any { it.contentEquals(mutedWordCps) }) {
                matches.add(MuteWordMatch(word = muteWord, predicate = muteWord.value))
                continue
            }
            if (!targetsContent) continue

            if ((mutedUtf16Len == 1 || exception) && containsCodePointSlice(postTextCps, mutedWordCps)) {
                matches.add(MuteWordMatch(word = muteWord, predicate = muteWord.value))
                continue
            }
            if (mutedUtf16Len > postUtf16Len) continue

            if (mutedWordCps.contentEquals(postTextCps)) {
                matches.add(MuteWordMatch(word = muteWord, predicate = muteWord.value))
                continue
            }

            val hasWsOrPunct = mutedWordCps.any { cp ->
                BskyUnicodeAndTlds.isEcmascriptWhitespace(cp) || BskyUnicodeAndTlds.isUnicodePunctuation(cp)
            }
            if (hasWsOrPunct && containsCodePointSlice(postTextCps, mutedWordCps)) {
                matches.add(MuteWordMatch(word = muteWord, predicate = muteWord.value))
                continue
            }

            val words = postWords ?: splitOnWhitespace(postTextCps).also { postWords = it }
            val predicate = matchingWord(words, mutedWordCps, mutedUtf16Len)
            if (predicate != null) {
                matches.add(MuteWordMatch(word = muteWord, predicate = predicate))
            }
        }
        return matches
    }

    /** Overload accepting [AppBskyActorDefsProfileViewBasic] directly for `actor`. */
    fun matchMuteWords(
        mutedWords: List<AppBskyActorDefsMutedWord>,
        text: String,
        facets: List<AppBskyRichtextFacet>? = null,
        outlineTags: List<String>? = null,
        languages: List<String>? = null,
        actor: AppBskyActorDefsProfileViewBasic?,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): List<MuteWordMatch> = matchMuteWords(
        mutedWords = mutedWords,
        text = text,
        facets = facets,
        outlineTags = outlineTags,
        languages = languages,
        actor = actor?.let(::ProfileViewBasicSubject),
        now = now,
    )

    fun hasMutedWord(
        mutedWords: List<AppBskyActorDefsMutedWord>,
        text: String,
        facets: List<AppBskyRichtextFacet>? = null,
        outlineTags: List<String>? = null,
        languages: List<String>? = null,
        actor: ModerationSubjectProfile? = null,
        now: ATProtocolDate = currentAtProtocolDate(),
    ): Boolean = matchMuteWords(mutedWords, text, facets, outlineTags, languages, actor, now).isNotEmpty()

    // -----------------------------------------------------------------------
    // Internal Helpers
    // -----------------------------------------------------------------------

    private fun isViewer(did: DID, options: ModerationOptions): Boolean =
        options.userDid != null && options.userDid == did

    private fun isProfileRecordLabel(label: ComAtprotoLabelDefsLabel): Boolean =
        label.uri.value.endsWith("/app.bsky.actor.profile/self")

    private fun decideAccount(
        subject: ModerationSubjectProfile,
        options: ModerationOptions,
        now: ATProtocolDate?,
    ): ModerationDecision {
        val decision = ModerationDecision(
            did = subject.did,
            isMe = isViewer(subject.did, options),
        )
        addViewerState(subject.viewer, decision)
        val accountLabels = subject.labels.orEmpty().filter { label ->
            !isProfileRecordLabel(label) || label.`val` == "!no-unauthenticated"
        }
        decision.addLabelsWithTime(LabelTarget.ACCOUNT, accountLabels, options, now)
        return decision
    }

    private fun decideProfile(
        subject: ModerationSubjectProfile,
        options: ModerationOptions,
        now: ATProtocolDate?,
    ): ModerationDecision {
        val decision = ModerationDecision(
            did = subject.did,
            isMe = isViewer(subject.did, options),
        )
        val profileLabels = subject.labels.orEmpty().filter(::isProfileRecordLabel)
        decision.addLabelsWithTime(LabelTarget.PROFILE, profileLabels, options, now)
        return decision
    }

    private fun addViewerState(viewer: AppBskyActorDefsViewerState?, decision: ModerationDecision) {
        if (viewer == null) return
        if (viewer.muted == true) {
            if (viewer.mutedByList != null) {
                decision.addMutedByList(viewer.mutedByList)
            } else {
                decision.addMuted(true)
            }
        }
        if (viewer.blocking != null) {
            if (viewer.blockingByList != null) {
                decision.addBlockingByList(viewer.blockingByList)
            } else {
                decision.addBlocking(true)
            }
        }
        decision.addBlockedBy(viewer.blockedBy == true)
    }

    private fun decidePostSubject(
        subject: AppBskyFeedDefsPostView,
        options: ModerationOptions,
        now: ATProtocolDate,
    ): ModerationDecision {
        val decision = ModerationDecision(
            did = subject.author.did,
            isMe = isViewer(subject.author.did, options),
        )
        decision.addLabelsWithTime(LabelTarget.CONTENT, subject.labels.orEmpty(), options, now)
        decision.addHidden(isPostHidden(subject, options.prefs.hiddenPosts))
        if (!decision.isMe) {
            decision.addMutedWord(matchAllPostMuteWords(subject, options.prefs.mutedWords, now))
        }
        return decision
    }

    private fun quotedRecord(embed: AppBskyFeedDefsPostViewEmbedUnion?): AppBskyEmbedRecordViewRecordUnion? =
        when (embed) {
            is AppBskyFeedDefsPostViewEmbedUnion.AppBskyEmbedRecordView -> embed.value.record
            is AppBskyFeedDefsPostViewEmbedUnion.AppBskyEmbedRecordWithMediaView -> embed.value.record.record
            else -> null
        }

    private fun decideEmbed(
        embed: AppBskyFeedDefsPostViewEmbedUnion?,
        options: ModerationOptions,
        now: ATProtocolDate?,
    ): ModerationDecision? = when (val quoted = quotedRecord(embed)) {
        is AppBskyEmbedRecordViewRecordUnion.ViewRecord -> decideQuotedPost(quoted.value, options, now)
        is AppBskyEmbedRecordViewRecordUnion.ViewBlocked -> decideBlockedQuotedPost(quoted.value, options)
        else -> null
    }

    private fun decideQuotedPost(
        subject: AppBskyEmbedRecordViewRecord,
        options: ModerationOptions,
        now: ATProtocolDate?,
    ): ModerationDecision {
        val authorSubject = ProfileViewBasicSubject(subject.author)
        val decision = ModerationDecision(
            did = subject.author.did,
            isMe = isViewer(subject.author.did, options),
        )
        decision.addLabelsWithTime(LabelTarget.CONTENT, subject.labels.orEmpty(), options, now)
        return ModerationDecision.merge(
            listOf(
                decision,
                decideAccount(authorSubject, options, now),
                decideProfile(authorSubject, options, now),
            )
        )
    }

    private fun decideBlockedQuotedPost(
        subject: AppBskyEmbedRecordViewBlocked,
        options: ModerationOptions,
    ): ModerationDecision {
        val decision = ModerationDecision(
            did = subject.author.did,
            isMe = isViewer(subject.author.did, options),
        )
        addViewerState(subject.author.viewer, decision)
        return decision
    }

    private fun isPostHidden(subject: AppBskyFeedDefsPostView, hiddenPosts: List<ATProtocolURI>): Boolean {
        if (hiddenPosts.isEmpty()) return false
        val hiddenSet = hiddenPosts.mapTo(HashSet(hiddenPosts.size)) { it.value }
        if (subject.uri.value in hiddenSet) return true
        val quoted = quotedRecord(subject.embed)
        if (quoted is AppBskyEmbedRecordViewRecordUnion.ViewRecord) {
            return quoted.value.uri.value in hiddenSet
        }
        return false
    }

    private fun decodePostRecord(element: JsonElement): AppBskyFeedPost? = runCatching {
        DEFAULT_JSON.decodeFromJsonElement(AppBskyFeedPost.serializer(), element)
    }.getOrNull()

    private fun languageTags(post: AppBskyFeedPost?): List<String> =
        post?.langs?.map { it.value }.orEmpty()

    private fun linkCardText(title: String, description: String): String = "$title $description"

    private fun matchAllPostMuteWords(
        subject: AppBskyFeedDefsPostView,
        mutedWords: List<AppBskyActorDefsMutedWord>,
        now: ATProtocolDate,
    ): List<MuteWordMatch> {
        if (mutedWords.isEmpty()) return emptyList()
        val postAuthor = ProfileViewBasicSubject(subject.author)
        val post = decodePostRecord(subject.record)

        if (post != null) {
            val langs = languageTags(post)
            val textMatches = matchMuteWords(
                mutedWords = mutedWords,
                text = post.text,
                facets = post.facets,
                outlineTags = post.tags,
                languages = langs,
                actor = postAuthor,
                now = now,
            )
            if (textMatches.isNotEmpty()) return textMatches

            val alts: List<String> = when (val emb = post.embed) {
                is AppBskyFeedPostEmbedUnion.Images -> emb.value.images.map { it.alt }
                is AppBskyFeedPostEmbedUnion.Gallery -> galleryAlts(emb.value)
                is AppBskyFeedPostEmbedUnion.Video -> listOfNotNull(emb.value.alt)
                is AppBskyFeedPostEmbedUnion.RecordWithMedia -> when (val media = emb.value.media) {
                    is AppBskyEmbedRecordWithMediaMediaUnion.Images -> media.value.images.map { it.alt }
                    is AppBskyEmbedRecordWithMediaMediaUnion.Gallery -> galleryAlts(media.value)
                    is AppBskyEmbedRecordWithMediaMediaUnion.Video -> listOfNotNull(media.value.alt)
                    else -> emptyList()
                }
                else -> emptyList()
            }
            val altMatches = firstAltMuteMatch(mutedWords, alts, langs, postAuthor, now)
            if (altMatches.isNotEmpty()) return altMatches

            val rwm = post.embed as? AppBskyFeedPostEmbedUnion.RecordWithMedia
            val extMedia = rwm?.value?.media as? AppBskyEmbedRecordWithMediaMediaUnion.External
            if (extMedia != null) {
                val extMatches = matchMuteWords(
                    mutedWords = mutedWords,
                    text = linkCardText(extMedia.value.external.title, extMedia.value.external.description),
                    languages = emptyList(),
                    actor = postAuthor,
                    now = now,
                )
                if (extMatches.isNotEmpty()) return extMatches
            }
        }

        return matchEmbedMuteWords(subject, post, mutedWords, now)
    }

    private fun firstAltMuteMatch(
        mutedWords: List<AppBskyActorDefsMutedWord>,
        alts: List<String>,
        languages: List<String>,
        actor: ModerationSubjectProfile,
        now: ATProtocolDate,
    ): List<MuteWordMatch> {
        for (alt in alts) {
            val matches = matchMuteWords(
                mutedWords = mutedWords,
                text = alt,
                languages = languages,
                actor = actor,
                now = now,
            )
            if (matches.isNotEmpty()) return matches
        }
        return emptyList()
    }

    private fun matchEmbedMuteWords(
        subject: AppBskyFeedDefsPostView,
        post: AppBskyFeedPost?,
        mutedWords: List<AppBskyActorDefsMutedWord>,
        now: ATProtocolDate,
    ): List<MuteWordMatch> {
        val postAuthor = ProfileViewBasicSubject(subject.author)
        return when (val emb = subject.embed) {
            is AppBskyFeedDefsPostViewEmbedUnion.AppBskyEmbedRecordView -> {
                val rec = emb.value.record as? AppBskyEmbedRecordViewRecordUnion.ViewRecord ?: return emptyList()
                val quotedPost = decodePostRecord(rec.value.value) ?: return emptyList()
                matchQuotedPostMuteWords(quotedPost, ProfileViewBasicSubject(rec.value.author), mutedWords, now)
            }
            is AppBskyFeedDefsPostViewEmbedUnion.AppBskyEmbedExternalView -> matchMuteWords(
                mutedWords = mutedWords,
                text = linkCardText(emb.value.external.title, emb.value.external.description),
                languages = emptyList(),
                actor = postAuthor,
                now = now,
            )
            is AppBskyFeedDefsPostViewEmbedUnion.AppBskyEmbedVideoView -> {
                firstAltMuteMatch(
                    mutedWords = mutedWords,
                    alts = listOfNotNull(emb.value.alt),
                    languages = languageTags(post),
                    actor = postAuthor,
                    now = now,
                )
            }
            is AppBskyFeedDefsPostViewEmbedUnion.AppBskyEmbedRecordWithMediaView -> {
                val rec = emb.value.record.record as? AppBskyEmbedRecordViewRecordUnion.ViewRecord
                if (rec != null) {
                    val quoted = decodePostRecord(rec.value.value)
                    if (quoted != null) {
                        val matches = matchQuotedPostMuteWords(
                            quoted,
                            ProfileViewBasicSubject(rec.value.author),
                            mutedWords,
                            now,
                        )
                        if (matches.isNotEmpty()) return matches
                    }
                }
                val langs = languageTags(post)
                when (val media = emb.value.media) {
                    is AppBskyEmbedRecordWithMediaViewMediaUnion.View ->
                        firstAltMuteMatch(mutedWords, media.value.images.map { it.alt }, langs, postAuthor, now)
                    is AppBskyEmbedRecordWithMediaViewMediaUnion.AppBskyEmbedGalleryView ->
                        firstAltMuteMatch(mutedWords, galleryViewAlts(media.value), langs, postAuthor, now)
                    is AppBskyEmbedRecordWithMediaViewMediaUnion.AppBskyEmbedVideoView ->
                        firstAltMuteMatch(mutedWords, listOfNotNull(media.value.alt), langs, postAuthor, now)
                    is AppBskyEmbedRecordWithMediaViewMediaUnion.AppBskyEmbedExternalView ->
                        matchMuteWords(
                            mutedWords = mutedWords,
                            text = linkCardText(media.value.external.title, media.value.external.description),
                            languages = emptyList(),
                            actor = postAuthor,
                            now = now,
                        )
                    is AppBskyEmbedRecordWithMediaViewMediaUnion.Unexpected -> emptyList()
                }
            }
            else -> emptyList()
        }
    }

    private fun matchQuotedPostMuteWords(
        embeddedPost: AppBskyFeedPost,
        embedAuthor: ModerationSubjectProfile,
        mutedWords: List<AppBskyActorDefsMutedWord>,
        now: ATProtocolDate,
    ): List<MuteWordMatch> {
        val langs = languageTags(embeddedPost)
        val textMatches = matchMuteWords(
            mutedWords = mutedWords,
            text = embeddedPost.text,
            facets = embeddedPost.facets,
            outlineTags = embeddedPost.tags,
            languages = langs,
            actor = embedAuthor,
            now = now,
        )
        if (textMatches.isNotEmpty()) return textMatches

        return when (val emb = embeddedPost.embed) {
            is AppBskyFeedPostEmbedUnion.Images ->
                firstAltMuteMatch(mutedWords, emb.value.images.map { it.alt }, langs, embedAuthor, now)
            is AppBskyFeedPostEmbedUnion.Gallery ->
                firstAltMuteMatch(mutedWords, galleryAlts(emb.value), langs, embedAuthor, now)
            is AppBskyFeedPostEmbedUnion.Video ->
                firstAltMuteMatch(mutedWords, listOfNotNull(emb.value.alt), langs, embedAuthor, now)
            is AppBskyFeedPostEmbedUnion.External ->
                matchMuteWords(
                    mutedWords = mutedWords,
                    text = linkCardText(emb.value.external.title, emb.value.external.description),
                    languages = emptyList(),
                    actor = embedAuthor,
                    now = now,
                )
            is AppBskyFeedPostEmbedUnion.RecordWithMedia -> when (val media = emb.value.media) {
                is AppBskyEmbedRecordWithMediaMediaUnion.External ->
                    matchMuteWords(
                        mutedWords = mutedWords,
                        text = linkCardText(media.value.external.title, media.value.external.description),
                        languages = emptyList(),
                        actor = embedAuthor,
                        now = now,
                    )
                is AppBskyEmbedRecordWithMediaMediaUnion.Images ->
                    firstAltMuteMatch(mutedWords, media.value.images.map { it.alt }, emptyList(), embedAuthor, now)
                is AppBskyEmbedRecordWithMediaMediaUnion.Gallery ->
                    firstAltMuteMatch(mutedWords, galleryAlts(media.value), emptyList(), embedAuthor, now)
                is AppBskyEmbedRecordWithMediaMediaUnion.Video ->
                    firstAltMuteMatch(mutedWords, listOfNotNull(media.value.alt), langs, embedAuthor, now)
                is AppBskyEmbedRecordWithMediaMediaUnion.Unexpected -> emptyList()
            }
            else -> emptyList()
        }
    }

    private fun galleryAlts(gallery: AppBskyEmbedGallery): List<String> =
        gallery.items.mapNotNull { (it as? AppBskyEmbedGalleryItemsUnion.Image)?.value?.alt }

    private fun galleryViewAlts(gallery: AppBskyEmbedGalleryView): List<String> =
        gallery.items.mapNotNull { (it as? AppBskyEmbedGalleryViewItemsUnion.ViewImage)?.value?.alt }

    private fun buildBuiltinLabelDefinitions(): Map<String, InterpretedLabelValueDefinition> {
        val blurEverything = ModerationBehavior(
            profileList = ModerationAction.BLUR,
            profileView = ModerationAction.BLUR,
            avatar = ModerationAction.BLUR,
            banner = ModerationAction.BLUR,
            displayName = ModerationAction.BLUR,
            contentList = ModerationAction.BLUR,
            contentView = ModerationAction.BLUR,
            contentMedia = null,
        )
        val blurProfileIdentity = ModerationBehavior(
            avatar = ModerationAction.BLUR,
            banner = ModerationAction.BLUR,
            displayName = ModerationAction.BLUR,
        )
        val blurContent = ModerationBehavior(
            contentList = ModerationAction.BLUR,
            contentView = ModerationAction.BLUR,
        )
        val blurProfileMedia = ModerationBehavior(
            avatar = ModerationAction.BLUR,
            banner = ModerationAction.BLUR,
        )
        val mediaBehaviors = LabelTargetBehaviors(
            account = blurProfileMedia,
            profile = blurProfileMedia,
            content = ModerationBehavior(contentMedia = ModerationAction.BLUR),
        )

        fun mediaDef(
            identifier: String,
            defaultSetting: LabelPreference,
            flags: List<LabelValueDefinitionFlag>,
        ) = InterpretedLabelValueDefinition(
            identifier = identifier,
            severity = "none",
            blurs = "media",
            defaultSetting = defaultSetting,
            adultOnly = false,
            locales = emptyList(),
            definedBy = null,
            configurable = true,
            flags = flags,
            behaviors = mediaBehaviors,
        )

        val defs = listOf(
            InterpretedLabelValueDefinition(
                identifier = "!hide",
                severity = "alert",
                blurs = "content",
                defaultSetting = LabelPreference.HIDE,
                adultOnly = false,
                locales = emptyList(),
                definedBy = null,
                configurable = false,
                flags = listOf(LabelValueDefinitionFlag.NO_OVERRIDE, LabelValueDefinitionFlag.NO_SELF),
                behaviors = LabelTargetBehaviors(
                    account = blurEverything,
                    profile = blurProfileIdentity,
                    content = blurContent,
                ),
            ),
            InterpretedLabelValueDefinition(
                identifier = "!warn",
                severity = "none",
                blurs = "content",
                defaultSetting = LabelPreference.WARN,
                adultOnly = false,
                locales = emptyList(),
                definedBy = null,
                configurable = false,
                flags = listOf(LabelValueDefinitionFlag.NO_SELF),
                behaviors = LabelTargetBehaviors(
                    account = ModerationBehavior(
                        profileList = ModerationAction.BLUR,
                        profileView = ModerationAction.BLUR,
                        avatar = ModerationAction.BLUR,
                        banner = ModerationAction.BLUR,
                        displayName = null,
                        contentList = ModerationAction.BLUR,
                        contentView = ModerationAction.BLUR,
                        contentMedia = null,
                    ),
                    profile = blurProfileIdentity,
                    content = blurContent,
                ),
            ),
            InterpretedLabelValueDefinition(
                identifier = "!no-unauthenticated",
                severity = "none",
                blurs = "content",
                defaultSetting = LabelPreference.HIDE,
                adultOnly = false,
                locales = emptyList(),
                definedBy = null,
                configurable = false,
                flags = listOf(LabelValueDefinitionFlag.NO_OVERRIDE, LabelValueDefinitionFlag.UNAUTHED),
                behaviors = LabelTargetBehaviors(
                    account = blurEverything,
                    profile = blurProfileIdentity,
                    content = blurContent,
                ),
            ),
            mediaDef("porn", LabelPreference.HIDE, listOf(LabelValueDefinitionFlag.ADULT)),
            mediaDef("sexual", LabelPreference.WARN, listOf(LabelValueDefinitionFlag.ADULT)),
            mediaDef("nudity", LabelPreference.IGNORE, emptyList()),
            mediaDef("graphic-media", LabelPreference.WARN, listOf(LabelValueDefinitionFlag.ADULT)),
            mediaDef("gore", LabelPreference.WARN, listOf(LabelValueDefinitionFlag.ADULT)),
        )
        return defs.associateBy { it.identifier }
    }
}

// ---------------------------------------------------------------------------
// Internal Scalar & Timestamp Utilities
// ---------------------------------------------------------------------------

internal fun currentAtProtocolDate(): ATProtocolDate = ATProtocolDate(Instant.now().toString())

internal fun ATProtocolDate.toComparableInstant(): Instant =
    OffsetDateTime.parse(value).toInstant()

private fun isCustomLabelValue(value: String): Boolean =
    value.isNotEmpty() && value.all { it in 'a'..'z' || it == '-' }

private fun sortByPriorityStable(causes: List<ModerationCause>): List<ModerationCause> {
    if (causes.size <= 1) return causes
    return causes.withIndex()
        .sortedWith(compareBy<IndexedValue<ModerationCause>> { it.value.priority }.thenBy { it.index })
        .map { it.value }
}

private fun codePointsOf(s: String): IntArray {
    if (s.isEmpty()) return IntArray(0)
    val count = s.codePointCount(0, s.length)
    val out = IntArray(count)
    var u16 = 0
    var idx = 0
    while (u16 < s.length) {
        val cp = Character.codePointAt(s, u16)
        out[idx++] = cp
        u16 += Character.charCount(cp)
    }
    return out
}

private fun codePointsToString(cps: IntArray, start: Int = 0, end: Int = cps.size): String {
    if (start >= end) return ""
    val sb = StringBuilder(end - start)
    for (i in start until end) {
        sb.appendCodePoint(cps[i])
    }
    return sb.toString()
}

private fun utf16LengthOfScalars(cps: IntArray, start: Int = 0, end: Int = cps.size): Int {
    var total = 0
    for (i in start until end) {
        total += Character.charCount(cps[i])
    }
    return total
}

private fun containsCodePointSlice(haystack: IntArray, needle: IntArray): Boolean {
    if (needle.isEmpty() || haystack.size < needle.size) return false
    val lastStart = haystack.size - needle.size
    outer@ for (i in 0..lastStart) {
        for (j in needle.indices) {
            if (haystack[i + j] != needle[j]) continue@outer
        }
        return true
    }
    return false
}

private fun sliceEquals(a: IntArray, aStart: Int, aEnd: Int, b: IntArray): Boolean {
    if (aEnd - aStart != b.size) return false
    for (i in b.indices) {
        if (a[aStart + i] != b[i]) return false
    }
    return true
}

private fun splitOnWhitespace(cps: IntArray): List<IntArray> {
    val words = ArrayList<IntArray>()
    var start = 0
    for (i in cps.indices) {
        if (BskyUnicodeAndTlds.isEcmascriptWhitespace(cps[i])) {
            words.add(cps.copyOfRange(start, i))
            start = i + 1
        }
    }
    words.add(cps.copyOfRange(start, cps.size))
    return words
}

private fun splitOnPunctuation(cps: IntArray, start: Int, end: Int): List<IntArray> {
    val parts = ArrayList<IntArray>()
    var cur = ArrayList<Int>()
    var inPunct = false
    for (i in start until end) {
        val cp = cps[i]
        if (BskyUnicodeAndTlds.isUnicodePunctuation(cp)) {
            if (!inPunct) {
                parts.add(cur.toIntArray())
                cur = ArrayList()
                inPunct = true
            }
        } else {
            inPunct = false
            cur.add(cp)
        }
    }
    parts.add(cur.toIntArray())
    return parts
}

private fun replacingPunctuationWithSpace(cps: IntArray, start: Int, end: Int): IntArray {
    val out = ArrayList<Int>(end - start)
    var inPunct = false
    for (i in start until end) {
        val cp = cps[i]
        if (BskyUnicodeAndTlds.isUnicodePunctuation(cp)) {
            if (!inPunct) {
                out.add(' '.code)
                inPunct = true
            }
        } else {
            inPunct = false
            out.add(cp)
        }
    }
    return out.toIntArray()
}

private fun matchingWord(words: List<IntArray>, mutedWord: IntArray, mutedUtf16Len: Int): String? {
    for (word in words) {
        if (word.contentEquals(mutedWord)) {
            return codePointsToString(word)
        }

        var trimStart = 0
        var trimEnd = word.size
        while (trimStart < trimEnd && BskyUnicodeAndTlds.isUnicodePunctuation(word[trimStart])) {
            trimStart++
        }
        while (trimEnd > trimStart && BskyUnicodeAndTlds.isUnicodePunctuation(word[trimEnd - 1])) {
            trimEnd--
        }

        if (sliceEquals(word, trimStart, trimEnd, mutedWord)) {
            return codePointsToString(word)
        }
        if (mutedUtf16Len > utf16LengthOfScalars(word, trimStart, trimEnd)) {
            continue
        }

        var hasInnerPunct = false
        var hasSlash = false
        for (i in trimStart until trimEnd) {
            if (word[i] == '/'.code) hasSlash = true
            if (BskyUnicodeAndTlds.isUnicodePunctuation(word[i])) hasInnerPunct = true
        }
        if (hasInnerPunct && !hasSlash) {
            val spaced = replacingPunctuationWithSpace(word, trimStart, trimEnd)
            if (spaced.contentEquals(mutedWord)) {
                return codePointsToString(word)
            }
            val contiguous = spaced.filter { !BskyUnicodeAndTlds.isEcmascriptWhitespace(it) }.toIntArray()
            if (contiguous.contentEquals(mutedWord)) {
                return codePointsToString(word)
            }
            for (part in splitOnPunctuation(word, trimStart, trimEnd)) {
                if (part.contentEquals(mutedWord)) {
                    return codePointsToString(word)
                }
            }
        }
    }
    return null
}
