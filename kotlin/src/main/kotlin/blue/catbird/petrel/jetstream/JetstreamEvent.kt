package blue.catbird.petrel.jetstream

import blue.catbird.petrel.core.types.validateDidRange
import blue.catbird.petrel.core.types.validateNsidRange
import blue.catbird.petrel.core.types.validateRecordKeyRange
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposAccount
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposIdentity
import blue.catbird.petrel.network.DEFAULT_JSON
import blue.catbird.petrel.runtime.subscription.StreamTerminalException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.longOrNull

/** Record operation carried by a Jetstream commit event. */
enum class JetstreamOperation(val wireName: String) {
    CREATE("create"),
    UPDATE("update"),
    DELETE("delete");

    companion object {
        fun fromWire(value: String): JetstreamOperation? = entries.firstOrNull { it.wireName == value }
    }
}

/**
 * One event from a Jetstream `/subscribe` stream. [timeUs] is the Jetstream cursor
 * (microseconds since the Unix epoch). It never decreases within a stream, but it is a timestamp
 * and not an identifier: several events can carry the same value.
 */
sealed interface JetstreamEvent {
    val did: String
    val timeUs: Long

    /**
     * The frame's `cursor` field, when the server sends one: a resume position the server reports
     * separately from [timeUs]. Null when the frame has no cursor or it is not a positive integer.
     */
    val cursor: Long?

    /** A record create, update or delete. [record] and [cid] are absent for deletes. */
    data class Commit(
        override val did: String,
        override val timeUs: Long,
        val rev: String,
        val operation: JetstreamOperation,
        val collection: String,
        val rkey: String,
        val record: JsonObject?,
        val cid: String?,
        override val cursor: Long? = null,
    ) : JetstreamEvent

    /** Identity change; [identity] is `null` when the detail object does not match the lexicon. */
    data class Identity(
        override val did: String,
        override val timeUs: Long,
        val identity: ComAtprotoSyncSubscribeReposIdentity?,
        val raw: JsonObject?,
        override val cursor: Long? = null,
    ) : JetstreamEvent

    /** Account status change; [account] is `null` when the detail object does not match the lexicon. */
    data class Account(
        override val did: String,
        override val timeUs: Long,
        val account: ComAtprotoSyncSubscribeReposAccount?,
        val raw: JsonObject?,
        override val cursor: Long? = null,
    ) : JetstreamEvent

    /** A well-formed event of a kind this client does not know, or a commit missing required fields. */
    data class Unrecognized(
        override val did: String,
        override val timeUs: Long,
        val kind: String,
        val reason: String,
        val raw: JsonObject,
        override val cursor: Long? = null,
    ) : JetstreamEvent
}

/**
 * What tells this event apart from another one with the same [JetstreamEvent.timeUs]. A resume
 * replays the cursor timestamp inclusively, so the subscription drops an event there only when
 * this key was already delivered.
 */
internal fun JetstreamEvent.replayKey(): String = when (this) {
    is JetstreamEvent.Commit -> "commit $did $rev ${operation.wireName} $collection $rkey"
    is JetstreamEvent.Identity -> "identity $did ${identity?.seq ?: contentDigest(raw)}"
    is JetstreamEvent.Account -> "account $did ${account?.seq ?: contentDigest(raw)}"
    is JetstreamEvent.Unrecognized -> "unrecognized $kind $did ${contentDigest(raw)}"
}

private fun contentDigest(raw: JsonObject?): String {
    if (raw == null) return "-"
    val hash = java.security.MessageDigest.getInstance("SHA-256").digest(raw.toString().toByteArray())
    return hash.joinToString("") { "%02x".format(it) }
}

/** The server sent a frame that is not a Jetstream event (not JSON, or no `did`/`time_us`/`kind`). */
class JetstreamProtocolException(message: String) : StreamTerminalException(message)

/** A frame exceeded [JetstreamConfig.maxFrameBytes]. */
class JetstreamFrameTooLargeException(val size: Int, val limit: Int) :
    StreamTerminalException("Jetstream frame of $size bytes exceeds the $limit-byte limit")

internal object JetstreamWire {
    private const val MAX_KIND_LENGTH = 64
    private const val MAX_REV_LENGTH = 64
    private const val MAX_CID_LENGTH = 512
    private val lenient = Json(DEFAULT_JSON) { ignoreUnknownKeys = true }

    fun decode(text: String): JetstreamEvent {
        val root = try {
            Json.parseToJsonElement(text) as? JsonObject
        } catch (e: Exception) {
            null
        } ?: throw JetstreamProtocolException("Jetstream frame is not a JSON object")
        val did = root.string("did")
        val timeUs = (root["time_us"] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull?.takeIf { it > 0 }
        val kind = root.string("kind")
        if (did == null || validateDidRange(did) < 0 || timeUs == null || kind == null || !isBoundedAsciiToken(kind, MAX_KIND_LENGTH)) {
            throw JetstreamProtocolException("Jetstream event without valid did, time_us or kind")
        }
        val cursor = (root["cursor"] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull?.takeIf { it > 0 }
        return when (kind) {
            "commit" -> decodeCommit(root, did, timeUs, cursor)
            "identity" -> {
                val detail = root["identity"] as? JsonObject
                JetstreamEvent.Identity(did, timeUs, detail?.let { decodeOrNull(ComAtprotoSyncSubscribeReposIdentity.serializer(), it) }, detail, cursor)
            }
            "account" -> {
                val detail = root["account"] as? JsonObject
                JetstreamEvent.Account(did, timeUs, detail?.let { decodeOrNull(ComAtprotoSyncSubscribeReposAccount.serializer(), it) }, detail, cursor)
            }
            else -> JetstreamEvent.Unrecognized(did, timeUs, kind, "unknown event kind", root, cursor)
        }
    }

    private fun decodeCommit(root: JsonObject, did: String, timeUs: Long, cursor: Long?): JetstreamEvent {
        fun unrecognized(reason: String) = JetstreamEvent.Unrecognized(did, timeUs, "commit", reason, root, cursor)
        val commit = root["commit"] as? JsonObject ?: return unrecognized("commit event without a commit object")
        val rev = commit.string("rev") ?: return unrecognized("commit without rev")
        if (!isBoundedAsciiToken(rev, MAX_REV_LENGTH)) return unrecognized("commit with invalid rev")
        val operation = commit.string("operation")?.let(JetstreamOperation::fromWire)
            ?: return unrecognized("commit without a valid operation")
        val collection = commit.string("collection") ?: return unrecognized("commit without collection")
        if (validateNsidRange(collection) < 0) return unrecognized("commit with invalid collection")
        val rkey = commit.string("rkey") ?: return unrecognized("commit without rkey")
        if (!validateRecordKeyRange(rkey)) return unrecognized("commit with invalid rkey")
        val cid = commit.string("cid")
        if (cid != null && !isBoundedAsciiToken(cid, MAX_CID_LENGTH)) return unrecognized("commit with invalid cid")
        return JetstreamEvent.Commit(
            did = did,
            timeUs = timeUs,
            rev = rev,
            operation = operation,
            collection = collection,
            rkey = rkey,
            record = commit["record"] as? JsonObject,
            cid = cid,
            cursor = cursor,
        )
    }

    private fun isBoundedAsciiToken(value: String, maxLength: Int): Boolean =
        value.length in 1..maxLength && value.all { it.code in 0x21..0x7E }

    private fun <T> decodeOrNull(serializer: kotlinx.serialization.KSerializer<T>, value: JsonObject): T? =
        try {
            lenient.decodeFromJsonElement(serializer, value)
        } catch (e: Exception) {
            null
        }

    private fun JsonObject.string(key: String): String? =
        (this[key] as? JsonPrimitive)?.takeIf { it.isString }?.content
}
