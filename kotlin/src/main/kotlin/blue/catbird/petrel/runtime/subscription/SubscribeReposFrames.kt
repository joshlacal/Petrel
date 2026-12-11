package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposAccount
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposCommit
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposIdentity
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposInfo
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposMessageUnion
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposMessageUnionError
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposMessageUnionUnexpected
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposSync
import blue.catbird.petrel.network.DEFAULT_JSON

/**
 * Decodes one binary `com.atproto.sync.subscribeRepos` frame into its generated event model.
 *
 * The result is the value the generated `subscribeRepos` flow emits for the same bytes:
 * `null` where [parseBinaryFrame] returns `null` (the frame is dropped), a
 * [ComAtprotoSyncSubscribeReposMessageUnionError] for `op = -1`, a typed variant for a
 * known `t`, and [ComAtprotoSyncSubscribeReposMessageUnionUnexpected] for an unknown `t`
 * or a payload the generated serializer rejects. [CborLimitExceeded] is thrown under the
 * same conditions as [parseBinaryFrame].
 *
 * For well-formed known events the payload is decoded straight from CBOR into the model,
 * without an intermediate [kotlinx.serialization.json.JsonObject]. Every other case
 * (error frames, unknown types, malformed or over-limit input, shapes the direct decoder
 * does not cover) is answered by the [parseBinaryFrame] path, so outcomes match it.
 */
fun decodeSubscribeReposFrame(
    data: ByteArray,
    limits: CborLimits = CborLimits(),
): ComAtprotoSyncSubscribeReposMessageUnion? {
    if (data.size > limits.maxFrameBytes) {
        throw CborLimitExceeded(CborLimitExceeded.Reason.FRAME_SIZE)
    }
    if (data.isEmpty()) return null
    val direct = try {
        decodeSubscribeReposDirect(data, CborBudget(limits))
    } catch (e: Exception) {
        null
    }
    return direct ?: decodeSubscribeReposFrameViaJson(data, limits)
}

/** Direct CBOR → model decode for known message types; `null` means "use the JSON path". */
internal fun decodeSubscribeReposDirect(data: ByteArray, budget: CborBudget): ComAtprotoSyncSubscribeReposMessageUnion? {
    val (header, headerLength) = tryParseHeaderInPlace(data, budget) ?: return null
    if (header.op != 1) return null
    return when (header.t) {
        "#commit" -> ComAtprotoSyncSubscribeReposMessageUnion.Commit(
            decodeCborSliceToModel(ComAtprotoSyncSubscribeReposCommit.serializer(), data, headerLength, data.size, budget)
        )
        "#sync" -> ComAtprotoSyncSubscribeReposMessageUnion.Sync(
            decodeCborSliceToModel(ComAtprotoSyncSubscribeReposSync.serializer(), data, headerLength, data.size, budget)
        )
        "#identity" -> ComAtprotoSyncSubscribeReposMessageUnion.Identity(
            decodeCborSliceToModel(ComAtprotoSyncSubscribeReposIdentity.serializer(), data, headerLength, data.size, budget)
        )
        "#account" -> ComAtprotoSyncSubscribeReposMessageUnion.Account(
            decodeCborSliceToModel(ComAtprotoSyncSubscribeReposAccount.serializer(), data, headerLength, data.size, budget)
        )
        "#info" -> ComAtprotoSyncSubscribeReposMessageUnion.Info(
            decodeCborSliceToModel(ComAtprotoSyncSubscribeReposInfo.serializer(), data, headerLength, data.size, budget)
        )
        else -> null
    }
}

/**
 * The [parseBinaryFrame] + `DEFAULT_JSON` mapping used by the generated `subscribeRepos` flow
 * (`ComAtprotoSyncSubscribeRepos.kt`). Kept in step with that generated code by
 * `SubscribeReposFramesTest`.
 */
internal fun decodeSubscribeReposFrameViaJson(
    data: ByteArray,
    limits: CborLimits = CborLimits(),
): ComAtprotoSyncSubscribeReposMessageUnion? {
    val frame = parseBinaryFrame(data, limits) ?: return null
    return when (frame) {
        is CborFrame.Error -> ComAtprotoSyncSubscribeReposMessageUnionError(frame.name, frame.message)
        is CborFrame.Message -> try {
            when (frame.header.t) {
                "#commit" -> ComAtprotoSyncSubscribeReposMessageUnion.Commit(
                    DEFAULT_JSON.decodeFromJsonElement(ComAtprotoSyncSubscribeReposCommit.serializer(), frame.payload)
                )
                "#sync" -> ComAtprotoSyncSubscribeReposMessageUnion.Sync(
                    DEFAULT_JSON.decodeFromJsonElement(ComAtprotoSyncSubscribeReposSync.serializer(), frame.payload)
                )
                "#identity" -> ComAtprotoSyncSubscribeReposMessageUnion.Identity(
                    DEFAULT_JSON.decodeFromJsonElement(ComAtprotoSyncSubscribeReposIdentity.serializer(), frame.payload)
                )
                "#account" -> ComAtprotoSyncSubscribeReposMessageUnion.Account(
                    DEFAULT_JSON.decodeFromJsonElement(ComAtprotoSyncSubscribeReposAccount.serializer(), frame.payload)
                )
                "#info" -> ComAtprotoSyncSubscribeReposMessageUnion.Info(
                    DEFAULT_JSON.decodeFromJsonElement(ComAtprotoSyncSubscribeReposInfo.serializer(), frame.payload)
                )
                else -> ComAtprotoSyncSubscribeReposMessageUnionUnexpected(frame.header.t, frame.payload)
            }
        } catch (e: Throwable) {
            ComAtprotoSyncSubscribeReposMessageUnionUnexpected(frame.header.t, frame.payload)
        }
    }
}
