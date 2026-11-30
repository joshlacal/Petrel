package blue.catbird.petrel.bsky

import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.core.types.ATIdentifier
import blue.catbird.petrel.core.types.ATProtocolDate
import blue.catbird.petrel.core.types.ATProtocolURI
import blue.catbird.petrel.core.types.Blob
import blue.catbird.petrel.core.types.CID
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.Language
import blue.catbird.petrel.core.types.NSID
import blue.catbird.petrel.core.types.RecordKey
import blue.catbird.petrel.core.types.URI
import blue.catbird.petrel.generated.AppBskyActorDefsPreferencesPreferencesUnion
import blue.catbird.petrel.generated.AppBskyActorGetPreferencesOutput
import blue.catbird.petrel.generated.AppBskyEmbedDefsAspectRatio
import blue.catbird.petrel.generated.AppBskyEmbedExternal
import blue.catbird.petrel.generated.AppBskyEmbedExternalExternal
import blue.catbird.petrel.generated.AppBskyEmbedImages
import blue.catbird.petrel.generated.AppBskyEmbedImagesImage
import blue.catbird.petrel.generated.AppBskyEmbedRecord
import blue.catbird.petrel.generated.AppBskyEmbedRecordWithMedia
import blue.catbird.petrel.generated.AppBskyEmbedRecordWithMediaMediaUnion
import blue.catbird.petrel.generated.AppBskyEmbedVideo
import blue.catbird.petrel.generated.AppBskyEmbedVideoCaption
import blue.catbird.petrel.generated.AppBskyFeedDefsPostView
import blue.catbird.petrel.generated.AppBskyFeedLike
import blue.catbird.petrel.generated.AppBskyFeedPost
import blue.catbird.petrel.generated.AppBskyFeedPostEmbedUnion
import blue.catbird.petrel.generated.AppBskyFeedPostLabelsUnion
import blue.catbird.petrel.generated.AppBskyFeedPostReplyRef
import blue.catbird.petrel.generated.AppBskyFeedRepost
import blue.catbird.petrel.generated.AppBskyGraphBlock
import blue.catbird.petrel.generated.AppBskyGraphFollow
import blue.catbird.petrel.generated.AppBskyLabelerGetServicesOutput
import blue.catbird.petrel.generated.AppBskyLabelerGetServicesOutputViewsUnion
import blue.catbird.petrel.generated.ComAtprotoIdentityResolveHandleOutput
import blue.catbird.petrel.generated.ComAtprotoLabelDefsSelfLabel
import blue.catbird.petrel.generated.ComAtprotoLabelDefsSelfLabels
import blue.catbird.petrel.generated.ComAtprotoRepoCreateRecordInput
import blue.catbird.petrel.generated.ComAtprotoRepoCreateRecordOutput
import blue.catbird.petrel.generated.ComAtprotoRepoDeleteRecordInput
import blue.catbird.petrel.generated.ComAtprotoRepoDeleteRecordOutput
import blue.catbird.petrel.generated.ComAtprotoRepoGetRecordOutput
import blue.catbird.petrel.generated.ComAtprotoRepoGetRecordParameters
import blue.catbird.petrel.generated.ComAtprotoRepoPutRecordInput
import blue.catbird.petrel.generated.ComAtprotoRepoPutRecordOutput
import blue.catbird.petrel.generated.ComAtprotoRepoStrongRef
import blue.catbird.petrel.generated.ComAtprotoRepoUploadBlobOutput
import blue.catbird.petrel.generated.createRecord
import blue.catbird.petrel.generated.deleteRecord
import blue.catbird.petrel.generated.getRecord
import blue.catbird.petrel.generated.putRecord
import blue.catbird.petrel.network.ATProtoResponse
import blue.catbird.petrel.network.DEFAULT_JSON
import kotlinx.serialization.KSerializer
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.serializer

/** DID of the official Bluesky moderation service (`moderation.bsky.app`). */
const val BSKY_LABELER_DID: String = "did:plc:ar7c4by46qjdydhdevvrndac"

/**
 * Errors raised by [BskyAgent] operations.
 */
sealed class BskyAgentException(message: String, cause: Throwable? = null) : RuntimeException(message, cause) {
    class NotAuthenticated : BskyAgentException("Not signed in: no active account DID is configured")

    class InvalidInput(message: String, cause: Throwable? = null) : BskyAgentException(message, cause)

    class InvalidResponse(
        val nsid: String,
        val reason: String,
    ) : BskyAgentException("$nsid returned an unusable response: $reason")

    class Xrpc(
        val nsid: String,
        val statusCode: Int,
        val error: String? = null,
        val serverMessage: String? = null,
    ) : BskyAgentException(
        buildString {
            append("$nsid failed with HTTP $statusCode")
            if (!error.isNullOrEmpty()) append(" ($error)")
            if (!serverMessage.isNullOrEmpty()) append(": $serverMessage")
        }
    )
}

/**
 * Target service for the `atproto-proxy` HTTP header (`<did>#<serviceId>`).
 */
data class ServiceProxy(
    val did: DID,
    val serviceId: String,
) {
    init {
        require(
            serviceId.isNotEmpty() &&
                serviceId.all { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' || it == '_' || it == '-' }
        ) {
            "Service identifier must be a plain fragment such as bsky_chat"
        }
    }

    val headerValue: String
        get() = "${did.value}#$serviceId"

    companion object {
        fun bskyChat(): ServiceProxy = ServiceProxy(DID.parse("did:web:api.bsky.chat"), "bsky_chat")
        fun bskyAppView(): ServiceProxy = ServiceProxy(DID.parse("did:web:api.bsky.app"), "bsky_appview")
        fun chat(did: DID): ServiceProxy = ServiceProxy(did, "bsky_chat")
        fun labeler(did: DID): ServiceProxy = ServiceProxy(did, "atproto_labeler")
    }
}

/**
 * Entry in the `atproto-accept-labelers` request header.
 */
data class XrpcLabeler(
    val did: DID,
    val redact: Boolean = false,
) {
    fun formatHeaderToken(): String = if (redact) "${did.value};redact" else did.value

    companion object {
        fun deduplicated(items: List<XrpcLabeler>): List<XrpcLabeler> {
            val byDid = LinkedHashMap<DID, Boolean>()
            for (item in items) {
                val existing = byDid[item.did]
                byDid[item.did] = (existing == true) || item.redact
            }
            return byDid.map { (did, redact) -> XrpcLabeler(did, redact) }
        }

        fun formatHeaderValue(items: List<XrpcLabeler>): String =
            deduplicated(items).joinToString(", ") { it.formatHeaderToken() }
    }
}

private class LabelerHeaders(
    val upstream: (() -> Map<String, String>)?,
    private val value: String,
) : () -> Map<String, String> {
    override fun invoke(): Map<String, String> = buildMap {
        for ((name, header) in upstream?.invoke().orEmpty()) {
            if (!name.equals("atproto-accept-labelers", ignoreCase = true)) put(name, header)
        }
        if (value.isNotEmpty()) put("atproto-accept-labelers", value)
    }
}

/**
 * Media attachment of a [PostEmbedBuilder].
 */
sealed class PostEmbedMedia {
    data class Images(val images: List<AppBskyEmbedImagesImage>) : PostEmbedMedia()
    data class Video(val video: AppBskyEmbedVideo) : PostEmbedMedia()
    data class External(val external: AppBskyEmbedExternalExternal) : PostEmbedMedia()
}

/**
 * Fluent builder for `app.bsky.feed.post` embeds (images, video, external card, quote, or quote+media).
 */
data class PostEmbedBuilder(
    val media: PostEmbedMedia? = null,
    val quote: ComAtprotoRepoStrongRef? = null,
) {
    fun quoting(record: ComAtprotoRepoStrongRef): PostEmbedBuilder = copy(quote = record)

    fun toPostEmbedUnion(): AppBskyFeedPostEmbedUnion? = when {
        quote != null && media == null -> AppBskyFeedPostEmbedUnion.Record(AppBskyEmbedRecord(quote))
        quote == null && media != null -> when (media) {
            is PostEmbedMedia.Images -> AppBskyFeedPostEmbedUnion.Images(AppBskyEmbedImages(media.images))
            is PostEmbedMedia.Video -> AppBskyFeedPostEmbedUnion.Video(media.video)
            is PostEmbedMedia.External -> AppBskyFeedPostEmbedUnion.External(AppBskyEmbedExternal(media.external))
        }
        quote != null && media != null -> {
            val mediaUnion = when (media) {
                is PostEmbedMedia.Images ->
                    AppBskyEmbedRecordWithMediaMediaUnion.Images(AppBskyEmbedImages(media.images))
                is PostEmbedMedia.Video ->
                    AppBskyEmbedRecordWithMediaMediaUnion.Video(media.video)
                is PostEmbedMedia.External ->
                    AppBskyEmbedRecordWithMediaMediaUnion.External(AppBskyEmbedExternal(media.external))
            }
            AppBskyFeedPostEmbedUnion.RecordWithMedia(
                AppBskyEmbedRecordWithMedia(
                    record = AppBskyEmbedRecord(quote),
                    media = mediaUnion,
                )
            )
        }
        else -> null
    }

    companion object {
        const val MAX_IMAGES: Int = 4

        fun images(images: List<AppBskyEmbedImagesImage>): PostEmbedBuilder {
            if (images.isEmpty() || images.size > MAX_IMAGES) {
                throw BskyAgentException.InvalidInput(
                    "A post embeds between 1 and $MAX_IMAGES images, got ${images.size}"
                )
            }
            return PostEmbedBuilder(media = PostEmbedMedia.Images(images))
        }

        fun external(
            uri: URI,
            title: String,
            description: String,
            thumb: Blob? = null,
        ): PostEmbedBuilder = PostEmbedBuilder(
            media = PostEmbedMedia.External(
                AppBskyEmbedExternalExternal(
                    uri = uri,
                    title = title,
                    description = description,
                    thumb = thumb,
                )
            )
        )

        fun video(
            video: Blob,
            alt: String? = null,
            aspectRatio: AppBskyEmbedDefsAspectRatio? = null,
            captions: List<AppBskyEmbedVideoCaption>? = null,
        ): PostEmbedBuilder = PostEmbedBuilder(
            media = PostEmbedMedia.Video(
                AppBskyEmbedVideo(
                    video = video,
                    captions = captions,
                    alt = alt,
                    aspectRatio = aspectRatio,
                )
            )
        )

        fun quote(record: ComAtprotoRepoStrongRef): PostEmbedBuilder =
            PostEmbedBuilder(quote = record)
    }
}

/**
 * Ergonomic high-level Bluesky helper client over [ATProtoClient].
 *
 * Provides one-line `post`, `reply`, `quote`, `like`, `unlike`, `repost`, `unrepost`,
 * `follow`, `unfollow`, `block`, `unblock`, `deleteRecord`, `uploadBlob`, `resolveHandle`,
 * labeler configuration, and [ModerationOptions] loading.
 */
class BskyAgent(
    val client: ATProtoClient,
    private val accountDid: DID? = null,
    val appLabelers: List<DID> = listOf(DID.parse(BSKY_LABELER_DID)),
    private val didProvider: (suspend () -> DID?)? = null,
) {
    /** Resolves the signed-in account DID or throws [BskyAgentException.NotAuthenticated]. */
    suspend fun did(): DID {
        val resolved = accountDid
            ?: didProvider?.invoke()
            ?: client.getDid()?.let(DID::parse)
            ?: client.getActiveDid()?.let(DID::parse)
        return resolved ?: throw BskyAgentException.NotAuthenticated()
    }

    // -----------------------------------------------------------------------
    // Labelers & Moderation Options
    // -----------------------------------------------------------------------

    /** Builds deduplicated `atproto-accept-labelers` entries combining [appLabelers] (`;redact`) and [userLabelers]. */
    fun acceptedLabelers(userLabelers: List<DID> = emptyList()): List<XrpcLabeler> {
        val combined = ArrayList<XrpcLabeler>(appLabelers.size + userLabelers.size)
        for (did in appLabelers) combined.add(XrpcLabeler(did, redact = true))
        for (did in userLabelers) combined.add(XrpcLabeler(did, redact = false))
        return XrpcLabeler.deduplicated(combined)
    }

    /** Installs `atproto-accept-labelers` onto [client]'s default request headers. */
    fun configureLabelers(userLabelers: List<DID> = emptyList()) {
        val headerVal = XrpcLabeler.formatHeaderValue(acceptedLabelers(userLabelers))
        val previous = client.networkService.defaultHeadersProvider
        val upstream = if (previous is LabelerHeaders) previous.upstream else previous
        client.networkService.defaultHeadersProvider = LabelerHeaders(upstream, headerVal)
    }

    /** Fetches and interprets custom label definitions for [labelers] plus [appLabelers]. */
    suspend fun getLabelDefinitions(
        labelers: List<DID> = emptyList(),
    ): Map<DID, List<InterpretedLabelValueDefinition>> {
        val dids = LinkedHashSet<DID>()
        dids.addAll(appLabelers)
        dids.addAll(labelers)
        if (dids.isEmpty()) return emptyMap()

        val queryItems = ArrayList<Pair<String, String>>(dids.size + 1)
        for (d in dids) queryItems.add("dids" to d.value)
        queryItems.add("detailed" to "true")

        val nsid = "app.bsky.labeler.getServices"
        val response: ATProtoResponse<AppBskyLabelerGetServicesOutput> = client.networkService.performRequest(
            method = "GET",
            endpoint = nsid,
            queryItems = queryItems,
            headers = mapOf("Accept" to "application/json"),
        )
        val output = unwrapResponse(nsid, response)
        val result = LinkedHashMap<DID, List<InterpretedLabelValueDefinition>>()
        for (view in output.views) {
            if (view is AppBskyLabelerGetServicesOutputViewsUnion.LabelerViewDetailed) {
                result[view.value.creator.did] = ModerationEngine.interpretLabelValueDefinitions(view.value)
            }
        }
        return result
    }

    /** Fetches raw `app.bsky.actor.getPreferences` items. */
    suspend fun getPreferences(): List<AppBskyActorDefsPreferencesPreferencesUnion> {
        val nsid = "app.bsky.actor.getPreferences"
        val response: ATProtoResponse<AppBskyActorGetPreferencesOutput> = client.networkService.performRequest(
            method = "GET",
            endpoint = nsid,
            headers = mapOf("Accept" to "application/json"),
        )
        return unwrapResponse(nsid, response).preferences
    }

    /** Loads preferences, active DID, and custom label definitions into [ModerationOptions]. */
    suspend fun moderationOptions(): ModerationOptions {
        val rawPrefs = getPreferences()
        val prefs = ModerationPrefs.fromPreferences(rawPrefs, appLabelers = appLabelers)
        val userDid = try {
            did()
        } catch (_: BskyAgentException.NotAuthenticated) {
            null
        }
        val defs = getLabelDefinitions(prefs.labelers.map { it.did })
        return ModerationOptions(
            userDid = userDid,
            prefs = prefs,
            labelDefs = defs,
        )
    }

    // -----------------------------------------------------------------------
    // Generic Repository Record Helpers
    // -----------------------------------------------------------------------

    /**
     * Creates a record in the signed-in account's repository, ensuring `"$type"` is present.
     */
    suspend fun <T> createRecord(
        serializer: KSerializer<T>,
        record: T,
        collection: String? = null,
        rkey: String? = null,
        validate: Boolean? = null,
        swapCommit: CID? = null,
    ): ComAtprotoRepoStrongRef {
        val repoDid = did()
        val (recordObj, resolvedCollection) = encodeRecordJson(serializer, record, collection)
        if (rkey != null && !RecordKey.isValidRecordKey(rkey)) {
            throw BskyAgentException.InvalidInput("Not a valid record key: $rkey")
        }
        val nsid = "com.atproto.repo.createRecord"
        val input = ComAtprotoRepoCreateRecordInput(
            repo = ATIdentifier.DIDIdentifier(repoDid),
            collection = NSID.parse(resolvedCollection),
            rkey = rkey,
            validate = validate,
            record = recordObj,
            swapCommit = swapCommit,
        )
        val output: ComAtprotoRepoCreateRecordOutput = unwrapResponse(
            nsid,
            client.com.atproto.repo.createRecord(input),
        )
        return ComAtprotoRepoStrongRef(uri = output.uri, cid = output.cid)
    }

    /** Reified convenience overload for [createRecord]. */
    suspend inline fun <reified T> createRecord(
        record: T,
        collection: String? = null,
        rkey: String? = null,
        validate: Boolean? = null,
        swapCommit: CID? = null,
    ): ComAtprotoRepoStrongRef = createRecord(
        serializer = DEFAULT_JSON.serializersModule.serializer(),
        record = record,
        collection = collection,
        rkey = rkey,
        validate = validate,
        swapCommit = swapCommit,
    )

    /**
     * Creates or replaces a record at [rkey] in the signed-in account's repository.
     */
    suspend fun <T> putRecord(
        serializer: KSerializer<T>,
        record: T,
        rkey: String,
        collection: String? = null,
        validate: Boolean? = null,
        swapRecord: CID? = null,
        swapCommit: CID? = null,
    ): ComAtprotoRepoStrongRef {
        val repoDid = did()
        if (!RecordKey.isValidRecordKey(rkey)) {
            throw BskyAgentException.InvalidInput("Not a valid record key: $rkey")
        }
        val (recordObj, resolvedCollection) = encodeRecordJson(serializer, record, collection)
        val nsid = "com.atproto.repo.putRecord"
        val input = ComAtprotoRepoPutRecordInput(
            repo = ATIdentifier.DIDIdentifier(repoDid),
            collection = NSID.parse(resolvedCollection),
            rkey = rkey,
            validate = validate,
            record = recordObj,
            swapRecord = swapRecord,
            swapCommit = swapCommit,
        )
        val output: ComAtprotoRepoPutRecordOutput = unwrapResponse(
            nsid,
            client.com.atproto.repo.putRecord(input),
        )
        return ComAtprotoRepoStrongRef(uri = output.uri, cid = output.cid)
    }

    /** Reads a record at [uri], returning `null` when not found (`RecordNotFound` / HTTP 404). */
    suspend fun getRecord(uri: ATProtocolURI, cid: CID? = null): ComAtprotoRepoGetRecordOutput? {
        val collection = uri.collection
        val rkey = uri.recordKey
        if (collection == null || rkey == null) {
            throw BskyAgentException.InvalidInput("Not a record URI: ${uri.value}")
        }
        val nsid = "com.atproto.repo.getRecord"
        val response = client.com.atproto.repo.getRecord(
            ComAtprotoRepoGetRecordParameters(
                repo = ATIdentifier.parse(uri.authority),
                collection = NSID.parse(collection),
                rkey = rkey,
                cid = cid,
            )
        )
        if (response.responseCode in 200..299 && response.data != null) {
            return response.data
        }
        val xrpcErr = parseXrpcError(response.errorBody)
        if (response.responseCode == 404 || (response.responseCode == 400 && xrpcErr.first == "RecordNotFound")) {
            return null
        }
        throw toXrpcException(nsid, response)
    }

    /** Deletes a record identified by [uri]. */
    suspend fun deleteRecord(
        uri: ATProtocolURI,
        swapRecord: CID? = null,
        swapCommit: CID? = null,
    ) {
        val activeDid = did()
        val collection = uri.collection
        val rkey = uri.recordKey
        if (collection == null || rkey == null) {
            throw BskyAgentException.InvalidInput("Not a record URI: ${uri.value}")
        }
        val repo = if (DID.isValidDID(uri.authority)) {
            if (uri.authority != activeDid.value) {
                throw BskyAgentException.InvalidInput(
                    "Cannot delete record owned by ${uri.authority} while authenticated as ${activeDid.value}"
                )
            }
            ATIdentifier.DIDIdentifier(activeDid)
        } else {
            ATIdentifier.parse(uri.authority)
        }
        val nsid = "com.atproto.repo.deleteRecord"
        val response: ATProtoResponse<ComAtprotoRepoDeleteRecordOutput> = client.com.atproto.repo.deleteRecord(
            ComAtprotoRepoDeleteRecordInput(
                repo = repo,
                collection = NSID.parse(collection),
                rkey = rkey,
                swapRecord = swapRecord,
                swapCommit = swapCommit,
            )
        )
        unwrapUnitOrDataResponse(nsid, response)
    }

    /** Deletes a record in the signed-in account's repository by [collection] and [rkey]. */
    suspend fun deleteRecord(
        collection: NSID,
        rkey: String,
        swapRecord: CID? = null,
        swapCommit: CID? = null,
    ) {
        if (!RecordKey.isValidRecordKey(rkey)) {
            throw BskyAgentException.InvalidInput("Not a valid record key: $rkey")
        }
        val repoDid = did()
        val nsid = "com.atproto.repo.deleteRecord"
        val response: ATProtoResponse<ComAtprotoRepoDeleteRecordOutput> = client.com.atproto.repo.deleteRecord(
            ComAtprotoRepoDeleteRecordInput(
                repo = ATIdentifier.DIDIdentifier(repoDid),
                collection = collection,
                rkey = rkey,
                swapRecord = swapRecord,
                swapCommit = swapCommit,
            )
        )
        unwrapUnitOrDataResponse(nsid, response)
    }

    // -----------------------------------------------------------------------
    // Posts, Replies & Quotes
    // -----------------------------------------------------------------------

    /**
     * Publishes a Bluesky post from plain [text], automatically detecting links, hashtags, cashtags,
     * and resolving `@handle` mentions via `com.atproto.identity.resolveHandle`.
     */
    suspend fun post(
        text: String,
        reply: AppBskyFeedPostReplyRef? = null,
        embed: PostEmbedBuilder? = null,
        langs: List<String>? = null,
        labels: List<String>? = null,
        tags: List<String>? = null,
        createdAt: ATProtocolDate? = null,
        rkey: String? = null,
    ): ComAtprotoRepoStrongRef {
        val rt = RichText.fromText(text)
        rt.detectFacets { handle -> resolveHandle(handle) }
        return post(
            richText = rt,
            reply = reply,
            embed = embed,
            langs = langs,
            labels = labels,
            tags = tags,
            createdAt = createdAt,
            rkey = rkey,
        )
    }

    /** Alias matching Rust `post_text`. */
    suspend fun postText(
        text: String,
        reply: AppBskyFeedPostReplyRef? = null,
        embed: PostEmbedBuilder? = null,
        langs: List<String>? = null,
        labels: List<String>? = null,
        tags: List<String>? = null,
        createdAt: ATProtocolDate? = null,
    ): ComAtprotoRepoStrongRef = post(
        text = text,
        reply = reply,
        embed = embed,
        langs = langs,
        labels = labels,
        tags = tags,
        createdAt = createdAt,
    )

    /** Publishes a Bluesky post from prebuilt [RichText]. */
    suspend fun post(
        richText: RichText,
        reply: AppBskyFeedPostReplyRef? = null,
        embed: PostEmbedBuilder? = null,
        langs: List<String>? = null,
        labels: List<String>? = null,
        tags: List<String>? = null,
        createdAt: ATProtocolDate? = null,
        rkey: String? = null,
    ): ComAtprotoRepoStrongRef {
        val record = buildPostRecord(
            richText = richText,
            reply = reply,
            embed = embed,
            langs = langs,
            labels = labels,
            tags = tags,
            createdAt = createdAt,
        )
        return postRecord(record, rkey = rkey)
    }

    /** Publishes a preconstructed [AppBskyFeedPost] record. */
    suspend fun postRecord(
        record: AppBskyFeedPost,
        rkey: String? = null,
    ): ComAtprotoRepoStrongRef = createRecord(
        serializer = AppBskyFeedPost.serializer(),
        record = record,
        collection = AppBskyFeedPost.TYPE_IDENTIFIER,
        rkey = rkey,
    )

    /** Deletes a post record (`app.bsky.feed.post`). */
    suspend fun deletePost(postUri: ATProtocolURI) {
        requireCollection(postUri, AppBskyFeedPost.TYPE_IDENTIFIER)
        deleteRecord(postUri)
    }

    /**
     * Resolves an [AppBskyFeedPostReplyRef] for [parent] by fetching the parent post record
     * to preserve its thread `root` (or using [parent] as `root` for a top-level post).
     */
    suspend fun replyRef(parent: ComAtprotoRepoStrongRef): AppBskyFeedPostReplyRef {
        requireCollection(parent.uri, AppBskyFeedPost.TYPE_IDENTIFIER)
        val raw = getRecord(parent.uri)
            ?: throw BskyAgentException.InvalidInput("The post being replied to does not exist: ${parent.uri.value}")
        val rootElement = (raw.value as? JsonObject)
            ?.get("reply")
            ?.let { it as? JsonObject }
            ?.get("root")
        if (rootElement != null) {
            val rootRef = runCatching {
                DEFAULT_JSON.decodeFromJsonElement(ComAtprotoRepoStrongRef.serializer(), rootElement)
            }.getOrNull()
            if (rootRef != null) {
                return AppBskyFeedPostReplyRef(root = rootRef, parent = parent)
            }
        }
        return AppBskyFeedPostReplyRef(root = parent, parent = parent)
    }

    /** Builds an [AppBskyFeedPostReplyRef] directly from a [AppBskyFeedDefsPostView] without a network round-trip. */
    fun replyRefFromView(parent: AppBskyFeedDefsPostView): AppBskyFeedPostReplyRef {
        val parentRef = ComAtprotoRepoStrongRef(uri = parent.uri, cid = parent.cid)
        val decoded = runCatching {
            DEFAULT_JSON.decodeFromJsonElement(AppBskyFeedPost.serializer(), parent.record)
        }.getOrNull()
        val existingRoot = decoded?.reply?.root
        return AppBskyFeedPostReplyRef(root = existingRoot ?: parentRef, parent = parentRef)
    }

    /**
     * Replies to [parent] (using explicit [root] when provided, or fetching [parent]'s thread root automatically).
     */
    suspend fun reply(
        text: String,
        parent: ComAtprotoRepoStrongRef,
        root: ComAtprotoRepoStrongRef? = null,
        embed: PostEmbedBuilder? = null,
        langs: List<String>? = null,
        labels: List<String>? = null,
        tags: List<String>? = null,
        createdAt: ATProtocolDate? = null,
    ): ComAtprotoRepoStrongRef {
        val ref = if (root != null) {
            AppBskyFeedPostReplyRef(root = root, parent = parent)
        } else {
            replyRef(parent)
        }
        return post(
            text = text,
            reply = ref,
            embed = embed,
            langs = langs,
            labels = labels,
            tags = tags,
            createdAt = createdAt,
        )
    }

    /** Replies directly to an [AppBskyFeedDefsPostView] without an extra `getRecord` round-trip. */
    suspend fun reply(
        text: String,
        parent: AppBskyFeedDefsPostView,
        embed: PostEmbedBuilder? = null,
        langs: List<String>? = null,
        labels: List<String>? = null,
        tags: List<String>? = null,
        createdAt: ATProtocolDate? = null,
    ): ComAtprotoRepoStrongRef = post(
        text = text,
        reply = replyRefFromView(parent),
        embed = embed,
        langs = langs,
        labels = labels,
        tags = tags,
        createdAt = createdAt,
    )

    /**
     * Quote-posts [quoted] with [text] (and optional [media], producing `app.bsky.embed.recordWithMedia` when combined).
     */
    suspend fun quote(
        text: String,
        quoted: ComAtprotoRepoStrongRef,
        media: PostEmbedBuilder? = null,
        reply: AppBskyFeedPostReplyRef? = null,
        langs: List<String>? = null,
        labels: List<String>? = null,
        tags: List<String>? = null,
        createdAt: ATProtocolDate? = null,
    ): ComAtprotoRepoStrongRef {
        val combinedEmbed = media?.quoting(quoted) ?: PostEmbedBuilder.quote(quoted)
        return post(
            text = text,
            reply = reply,
            embed = combinedEmbed,
            langs = langs,
            labels = labels,
            tags = tags,
            createdAt = createdAt,
        )
    }

    // -----------------------------------------------------------------------
    // Social Graph & Feed Interactions (Like, Repost, Follow, Block, Mute)
    // -----------------------------------------------------------------------

    /** Likes [subject] (`app.bsky.feed.like`). */
    suspend fun like(
        subject: ComAtprotoRepoStrongRef,
        via: ComAtprotoRepoStrongRef? = null,
        createdAt: ATProtocolDate = currentAtProtocolDate(),
    ): ComAtprotoRepoStrongRef {
        val record = AppBskyFeedLike(subject = subject, createdAt = createdAt, via = via)
        return createRecord(AppBskyFeedLike.serializer(), record, AppBskyFeedLike.TYPE_IDENTIFIER)
    }

    /** Deletes a like record (`app.bsky.feed.like`). */
    suspend fun deleteLike(likeUri: ATProtocolURI) {
        requireCollection(likeUri, AppBskyFeedLike.TYPE_IDENTIFIER)
        deleteRecord(likeUri)
    }

    /** Alias for [deleteLike]. */
    suspend fun unlike(likeUri: ATProtocolURI): Unit = deleteLike(likeUri)

    /** Reposts [subject] (`app.bsky.feed.repost`). */
    suspend fun repost(
        subject: ComAtprotoRepoStrongRef,
        via: ComAtprotoRepoStrongRef? = null,
        createdAt: ATProtocolDate = currentAtProtocolDate(),
    ): ComAtprotoRepoStrongRef {
        val record = AppBskyFeedRepost(subject = subject, createdAt = createdAt, via = via)
        return createRecord(AppBskyFeedRepost.serializer(), record, AppBskyFeedRepost.TYPE_IDENTIFIER)
    }

    /** Deletes a repost record (`app.bsky.feed.repost`). */
    suspend fun deleteRepost(repostUri: ATProtocolURI) {
        requireCollection(repostUri, AppBskyFeedRepost.TYPE_IDENTIFIER)
        deleteRecord(repostUri)
    }

    /** Alias for [deleteRepost]. */
    suspend fun unrepost(repostUri: ATProtocolURI): Unit = deleteRepost(repostUri)

    /** Follows [subject] (`app.bsky.graph.follow`). */
    suspend fun follow(
        subject: DID,
        via: ComAtprotoRepoStrongRef? = null,
        createdAt: ATProtocolDate = currentAtProtocolDate(),
    ): ComAtprotoRepoStrongRef {
        val record = AppBskyGraphFollow(subject = subject, createdAt = createdAt, via = via)
        return createRecord(AppBskyGraphFollow.serializer(), record, AppBskyGraphFollow.TYPE_IDENTIFIER)
    }

    /** Deletes a follow record (`app.bsky.graph.follow`). */
    suspend fun deleteFollow(followUri: ATProtocolURI) {
        requireCollection(followUri, AppBskyGraphFollow.TYPE_IDENTIFIER)
        deleteRecord(followUri)
    }

    /** Alias for [deleteFollow]. */
    suspend fun unfollow(followUri: ATProtocolURI): Unit = deleteFollow(followUri)

    /** Blocks [subject] (`app.bsky.graph.block`). */
    suspend fun block(
        subject: DID,
        createdAt: ATProtocolDate = currentAtProtocolDate(),
    ): ComAtprotoRepoStrongRef {
        val record = AppBskyGraphBlock(subject = subject, createdAt = createdAt)
        return createRecord(AppBskyGraphBlock.serializer(), record, AppBskyGraphBlock.TYPE_IDENTIFIER)
    }

    /** Deletes a block record (`app.bsky.graph.block`). */
    suspend fun deleteBlock(blockUri: ATProtocolURI) {
        requireCollection(blockUri, AppBskyGraphBlock.TYPE_IDENTIFIER)
        deleteRecord(blockUri)
    }

    /** Alias for [deleteBlock]. */
    suspend fun unblock(blockUri: ATProtocolURI): Unit = deleteBlock(blockUri)

    /** Mutes an actor (`app.bsky.graph.muteActor`). */
    suspend fun mute(actor: ATIdentifier) {
        postEmptyProcedure("app.bsky.graph.muteActor", buildJsonObject { put("actor", JsonPrimitive(actor.toString())) })
    }

    /** Unmutes an actor (`app.bsky.graph.unmuteActor`). */
    suspend fun unmute(actor: ATIdentifier) {
        postEmptyProcedure("app.bsky.graph.unmuteActor", buildJsonObject { put("actor", JsonPrimitive(actor.toString())) })
    }

    /** Marks notifications seen up to [seenAt] (`app.bsky.notification.updateSeen`). */
    suspend fun updateSeenNotifications(seenAt: ATProtocolDate = currentAtProtocolDate()) {
        postEmptyProcedure("app.bsky.notification.updateSeen", buildJsonObject { put("seenAt", JsonPrimitive(seenAt.value)) })
    }

    // -----------------------------------------------------------------------
    // Blobs & Handle Resolution
    // -----------------------------------------------------------------------

    /** Uploads raw blob bytes via `com.atproto.repo.uploadBlob` with explicit [mimeType]. */
    suspend fun uploadBlob(data: ByteArray, mimeType: String): Blob {
        did() // Ensure authenticated before uploading
        if (mimeType.isBlank() || mimeType.contains('\r') || mimeType.contains('\n')) {
            throw BskyAgentException.InvalidInput("A blob requires a valid media type such as image/png")
        }
        val nsid = "com.atproto.repo.uploadBlob"
        val response: ATProtoResponse<ComAtprotoRepoUploadBlobOutput> = client.networkService.performRequest(
            method = "POST",
            endpoint = nsid,
            headers = mapOf(
                "Content-Type" to mimeType,
                "Accept" to "application/json",
            ),
            body = data,
        )
        return unwrapResponse(nsid, response).blob
    }

    /**
     * Resolves a handle to its [DID] via `com.atproto.identity.resolveHandle`, returning `null` on HTTP 400.
     */
    suspend fun resolveHandle(handle: String): DID? {
        val nsid = "com.atproto.identity.resolveHandle"
        val response: ATProtoResponse<ComAtprotoIdentityResolveHandleOutput> = client.networkService.performRequest(
            method = "GET",
            endpoint = nsid,
            queryItems = listOf("handle" to handle),
            headers = mapOf("Accept" to "application/json"),
        )
        if (response.responseCode == 400) return null
        return unwrapResponse(nsid, response).did
    }

    // -----------------------------------------------------------------------
    // Internal Helpers
    // -----------------------------------------------------------------------

    private suspend fun postEmptyProcedure(nsid: String, payload: JsonObject) {
        did()
        val response: ATProtoResponse<Unit> = client.networkService.performRequest(
            method = "POST",
            endpoint = nsid,
            headers = mapOf(
                "Content-Type" to "application/json",
                "Accept" to "application/json",
            ),
            body = DEFAULT_JSON.encodeToString(JsonObject.serializer(), payload),
        )
        unwrapUnitOrDataResponse(nsid, response)
    }

    private fun buildPostRecord(
        richText: RichText,
        reply: AppBskyFeedPostReplyRef?,
        embed: PostEmbedBuilder?,
        langs: List<String>?,
        labels: List<String>?,
        tags: List<String>?,
        createdAt: ATProtocolDate?,
    ): AppBskyFeedPost {
        val parsedLangs = if (!langs.isNullOrEmpty()) {
            langs.map { raw ->
                try {
                    Language.parse(raw)
                } catch (e: IllegalArgumentException) {
                    throw BskyAgentException.InvalidInput("Invalid BCP-47 language tag: $raw", e)
                }
            }
        } else {
            null
        }

        val selfLabels = if (!labels.isNullOrEmpty()) {
            AppBskyFeedPostLabelsUnion.SelfLabels(
                ComAtprotoLabelDefsSelfLabels(
                    values = labels.map { ComAtprotoLabelDefsSelfLabel(it) }
                )
            )
        } else {
            null
        }

        return AppBskyFeedPost(
            text = richText.text,
            facets = richText.recordFacets(),
            reply = reply,
            embed = embed?.toPostEmbedUnion(),
            langs = parsedLangs,
            labels = selfLabels,
            tags = tags,
            createdAt = createdAt ?: currentAtProtocolDate(),
        )
    }

    private fun <T> encodeRecordJson(
        serializer: KSerializer<T>,
        record: T,
        collection: String?,
    ): Pair<JsonObject, String> {
        val element: JsonElement = try {
            DEFAULT_JSON.encodeToJsonElement(serializer, record)
        } catch (e: Exception) {
            throw BskyAgentException.InvalidInput("The record could not be encoded: ${e.message}", e)
        }
        val obj = element as? JsonObject
            ?: throw BskyAgentException.InvalidInput("A record must encode to a JSON object")

        val embeddedType = obj["\$type"]?.let {
            (it as? JsonPrimitive)?.takeIf { tag -> tag.isString }?.content
                ?: throw BskyAgentException.InvalidInput("The record \$type must be a string")
        }
        if (collection != null && embeddedType != null && embeddedType != collection) {
            throw BskyAgentException.InvalidInput("Record type $embeddedType does not match collection $collection")
        }
        val resolvedCollection = collection ?: embeddedType
            ?: throw BskyAgentException.InvalidInput("The record has no \$type; pass collection explicitly")
        if (!NSID.isValidNSID(resolvedCollection)) {
            throw BskyAgentException.InvalidInput("Not a valid collection NSID: $resolvedCollection")
        }

        val withType = if (obj.containsKey("\$type")) {
            obj
        } else {
            val map = LinkedHashMap<String, JsonElement>(obj.size + 1)
            map["\$type"] = JsonPrimitive(resolvedCollection)
            map.putAll(obj)
            JsonObject(map)
        }
        return withType to resolvedCollection
    }

    private fun requireCollection(uri: ATProtocolURI, expectedCollection: String) {
        if (uri.collection != expectedCollection || uri.recordKey == null) {
            throw BskyAgentException.InvalidInput(
                "Expected a $expectedCollection record URI, got ${uri.value}"
            )
        }
    }

    private fun <T> unwrapResponse(nsid: String, response: ATProtoResponse<T>): T {
        if (response.responseCode in 200..299) {
            return response.data ?: throw BskyAgentException.InvalidResponse(
                nsid = nsid,
                reason = "Response body was empty or failed schema decoding",
            )
        }
        throw toXrpcException(nsid, response)
    }

    private fun <T> unwrapUnitOrDataResponse(nsid: String, response: ATProtoResponse<T>) {
        if (response.responseCode in 200..299) return
        throw toXrpcException(nsid, response)
    }

    private fun <T> toXrpcException(nsid: String, response: ATProtoResponse<T>): BskyAgentException.Xrpc {
        val (errCode, errMsg) = parseXrpcError(response.errorBody)
        return BskyAgentException.Xrpc(
            nsid = nsid,
            statusCode = response.responseCode,
            error = errCode,
            serverMessage = errMsg ?: response.errorBody,
        )
    }

    private fun parseXrpcError(errorBody: String?): Pair<String?, String?> {
        if (errorBody.isNullOrBlank()) return null to null
        val obj = runCatching { DEFAULT_JSON.parseToJsonElement(errorBody).jsonObject }.getOrNull()
            ?: return null to null
        val err = (obj["error"] as? JsonPrimitive)?.takeIf { it.isString }?.content
        val msg = (obj["message"] as? JsonPrimitive)?.takeIf { it.isString }?.content
        return err to msg
    }
}
