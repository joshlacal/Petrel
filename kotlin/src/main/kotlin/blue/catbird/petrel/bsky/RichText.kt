package blue.catbird.petrel.bsky

import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.URI
import blue.catbird.petrel.generated.AppBskyFeedPost
import blue.catbird.petrel.generated.AppBskyFeedPostEntity
import blue.catbird.petrel.generated.AppBskyRichtextFacet
import blue.catbird.petrel.generated.AppBskyRichtextFacetByteSlice
import blue.catbird.petrel.generated.AppBskyRichtextFacetFeaturesUnion
import blue.catbird.petrel.generated.AppBskyRichtextFacetLink
import blue.catbird.petrel.generated.AppBskyRichtextFacetMention
import blue.catbird.petrel.generated.AppBskyRichtextFacetTag
import java.util.TreeSet

/**
 * Kind of rich-text entity detected in plain text.
 */
sealed class RichTextDetectionKind {
    /** An `@handle` mention (`handle` omits the leading `@`). */
    data class Mention(val handle: String) : RichTextDetectionKind()

    /** A URL (`https://` prepended automatically for bare domains). */
    data class Link(val uri: String) : RichTextDetectionKind()

    /** A `#hashtag` (without `#`) or uppercased `$CASHTAG` (including `$`). */
    data class Tag(val tag: String) : RichTextDetectionKind()
}

/**
 * A detected rich-text span indexed by UTF-8 byte offsets `[byteStart, byteEnd)`.
 */
data class RichTextDetection(
    val byteStart: Int,
    val byteEnd: Int,
    val kind: RichTextDetectionKind,
)

/**
 * One contiguous text segment produced by [RichText.segments].
 */
data class RichTextSegment(
    val text: String,
    val facet: AppBskyRichtextFacet? = null,
) {
    /** Raw link feature attached to this segment, if any. Prefer [safeLinkUri] before opening in a browser/UI. */
    val link: AppBskyRichtextFacetLink?
        get() = facet?.features?.firstNotNullOfOrNull {
            (it as? AppBskyRichtextFacetFeaturesUnion.Link)?.value
        }

    /** Mention feature attached to this segment, if any. */
    val mention: AppBskyRichtextFacetMention?
        get() = facet?.features?.firstNotNullOfOrNull {
            (it as? AppBskyRichtextFacetFeaturesUnion.Mention)?.value
        }

    /** Hashtag/cashtag feature attached to this segment, if any. */
    val tag: AppBskyRichtextFacetTag?
        get() = facet?.features?.firstNotNullOfOrNull {
            (it as? AppBskyRichtextFacetFeaturesUnion.Tag)?.value
        }

    val isLink: Boolean get() = link != null
    val isMention: Boolean get() = mention != null
    val isTag: Boolean get() = tag != null

    /**
     * Returns the link URI only if it parses as a safe `http://` or `https://` URL with a
     * non-empty host and no ASCII control/whitespace characters, rejecting dangerous schemes
     * such as `javascript:`, `data:`, `vbscript:`, `file:`, and `mailto:`.
     */
    fun safeLinkUri(): String? {
        val raw = link?.uri?.value ?: return null
        for (i in raw.indices) {
            val code = raw[i].code
            if (code <= 0x20 || code == 0x7F) return null
        }
        val parsed = parseHttpLikeUrl(raw) ?: return null
        if (parsed.host.isEmpty()) return null
        return raw
    }

    companion object {
        fun plain(text: String): RichTextSegment = RichTextSegment(text, null)
        fun withFacet(text: String, facet: AppBskyRichtextFacet): RichTextSegment = RichTextSegment(text, facet)
    }
}

/**
 * Post text paired with UTF-8 byte-indexed `app.bsky.richtext.facet` annotations.
 *
 * Matches Petrel Swift (`RichText`) and Petrel Rust (`petrel_bsky::RichText`) across
 * mention/URL/hashtag/cashtag detection, UTF-8 byte slicing, mid-codepoint edits,
 * newline sanitization, and display link shortening.
 */
class RichText private constructor(
    var text: String,
    facets: List<AppBskyRichtextFacet>,
    alreadyNormalized: Boolean,
) {
    var facets: List<AppBskyRichtextFacet> = if (alreadyNormalized) {
        facets
    } else {
        facets.filter { it.index.byteStart <= it.index.byteEnd }.sortedBy { it.index.byteStart }
    }

    constructor(
        text: String,
        facets: List<AppBskyRichtextFacet>? = null,
        entities: List<AppBskyFeedPostEntity>? = null,
        cleanNewlines: Boolean = false,
    ) : this(
        text = text,
        facets = resolveInitialFacets(text, facets, entities),
        alreadyNormalized = false,
    ) {
        if (cleanNewlines) {
            val cleaned = sanitized(cleanNewlines = true)
            this.text = cleaned.text
            this.facets = cleaned.facets
        }
    }

    /** Copy this [RichText] instance. */
    fun copy(
        text: String = this.text,
        facets: List<AppBskyRichtextFacet> = this.facets,
    ): RichText = RichText(text = text, facets = facets.toList(), alreadyNormalized = false)

    /** Length of [text] in UTF-8 bytes. */
    val utf8Length: Int
        get() = utf8ByteCount(text)

    /** Length of [text] in Unicode extended grapheme clusters (UAX #29 including GB9c). */
    val graphemeLength: Int
        get() = BskyUnicodeAndTlds.countGraphemes(text)

    /** `true` when [text] exceeds 300 graphemes or 3000 UTF-8 bytes (`app.bsky.feed.post`). */
    val exceedsPostLimits: Boolean
        get() = utf8Length > MAX_POST_UTF8_BYTES || graphemeLength > MAX_POST_GRAPHEMES

    /** Facets formatted for a record (`null` when empty). */
    fun recordFacets(): List<AppBskyRichtextFacet>? = facets.ifEmpty { null }

    /** Extracts the leniently UTF-8-decoded slice between two byte offsets (clamped). */
    fun slice(byteStart: Int, byteEnd: Int): String =
        sliceUtf8Bytes(text.encodeToByteArray(), byteStart, byteEnd)

    /** Slices using the full-width offsets carried by a Lexicon facet. */
    fun slice(byteStart: Long, byteEnd: Long): String {
        val bytes = text.encodeToByteArray()
        return sliceUtf8Bytes(bytes, byteStart.coerceIn(0L, bytes.size.toLong()).toInt(),
            byteEnd.coerceIn(0L, bytes.size.toLong()).toInt())
    }

    /**
     * Splits [text] into annotated and plain [RichTextSegment] runs whose concatenated text equals [text].
     */
    fun segments(): List<RichTextSegment> {
        if (facets.isEmpty()) {
            return listOf(RichTextSegment.plain(text))
        }
        val bytes = text.encodeToByteArray()
        val len = bytes.size
        val out = ArrayList<RichTextSegment>(facets.size * 2 + 1)
        var textCursor = 0
        for (facet in facets) {
            if (!facet.index.fits(len)) continue
            val start = facet.index.byteStart.toInt()
            val end = facet.index.byteEnd.toInt()
            if (start < textCursor || end <= start || end > len ||
                !isUtf8CharBoundary(bytes, start) || !isUtf8CharBoundary(bytes, end)
            ) continue

            if (textCursor < start) {
                out.add(RichTextSegment.plain(sliceUtf8Bytes(bytes, textCursor, start)))
            }
            val piece = sliceUtf8Bytes(bytes, start, end)
            out.add(if (BskyUnicodeAndTlds.isBlank(piece)) {
                RichTextSegment.plain(piece)
            } else {
                RichTextSegment.withFacet(piece, facet)
            })
            textCursor = end
        }

        if (textCursor < len) {
            out.add(RichTextSegment.plain(sliceUtf8Bytes(bytes, textCursor, len)))
        }
        return out
    }

    /**
     * Inserts [insertText] at [byteIndex] (clamped), shifting and expanding facets accurately
     * even if [byteIndex] lands inside a multi-byte UTF-8 character.
     */
    fun insert(insertText: String, byteIndex: Int): RichText {
        if (insertText.isEmpty()) return this
        val bytesLen = utf8Length
        val clamped = byteIndex.coerceIn(0, bytesLen)
        val (newText, remap) = spliceUtf8Bytes(text, clamped, clamped, insertText)
        text = newText
        if (facets.isEmpty()) return this

        facets = facets.mapNotNull { facet ->
            if (!facet.index.fits(bytesLen)) return@mapNotNull null
            val start = facet.index.byteStart.toInt()
            val end = facet.index.byteEnd.toInt()
            val newStart: Int
            val newEnd: Int
            when {
                clamped <= start -> {
                    newStart = if (start >= remap.postCut) start + remap.tailDelta else remap.repEnd
                    newEnd = if (end >= remap.postCut) end + remap.tailDelta else remap.afterCutNew
                }
                clamped < end -> {
                    newStart = if (start <= remap.preCut) start else remap.preCut
                    newEnd = if (end >= remap.postCut) end + remap.tailDelta else remap.afterCutNew
                }
                else -> {
                    newStart = if (start <= remap.preCut) start else remap.preCut
                    newEnd = if (end <= remap.preCut) end else remap.repStart
                }
            }
            facet.copy(index = AppBskyRichtextFacetByteSlice(byteStart = newStart.toLong(), byteEnd = newEnd.toLong()))
        }
        return this
    }

    /**
     * Deletes bytes in `[byteStart, byteEnd)` (clamped), adjusting or dropping affected facets.
     */
    fun delete(byteStart: Int, byteEnd: Int): RichText {
        val bytesLen = utf8Length
        val removeStart = byteStart.coerceIn(0, bytesLen)
        val removeEnd = byteEnd.coerceIn(0, bytesLen)
        if (removeStart >= removeEnd) return this

        val (newText, remap) = spliceUtf8Bytes(text, removeStart, removeEnd, "")
        text = newText
        if (facets.isEmpty()) return this

        val updated = ArrayList<AppBskyRichtextFacet>(facets.size)
        for (facet in facets) {
            if (!facet.index.fits(bytesLen)) continue
            var start = facet.index.byteStart.toInt()
            var end = facet.index.byteEnd.toInt()
            when {
                removeStart <= start && removeEnd >= end -> continue
                removeStart > end -> {
                    if (start > remap.preCut) start = remap.preCut
                    if (end > remap.preCut) end = remap.repStart
                }
                removeStart > start && removeStart <= end && removeEnd > end -> {
                    if (start > remap.preCut) start = remap.preCut
                    end = remap.repStart
                }
                removeStart >= start && removeEnd <= end -> {
                    if (start > remap.preCut) start = remap.preCut
                    end = if (end >= remap.postCut) end + remap.tailDelta else remap.afterCutNew
                }
                removeStart < start && removeEnd >= start && removeEnd <= end -> {
                    start = remap.afterCutNew
                    end = if (end >= remap.postCut) end + remap.tailDelta else remap.afterCutNew
                }
                removeEnd < start -> {
                    start = if (start >= remap.postCut) start + remap.tailDelta else remap.afterCutNew
                    end = if (end >= remap.postCut) end + remap.tailDelta else remap.afterCutNew
                }
            }
            if (start < end) {
                updated.add(
                    facet.copy(index = AppBskyRichtextFacetByteSlice(byteStart = start.toLong(), byteEnd = end.toLong()))
                )
            }
        }
        facets = updated
        return this
    }

    /** Appends plain unannotated text. */
    fun append(piece: String): RichText = insert(piece, utf8Length)

    /** Appends text annotated with a link facet. */
    fun appendLink(displayText: String, uri: URI): RichText =
        appendFaceted(displayText, AppBskyRichtextFacetFeaturesUnion.Link(AppBskyRichtextFacetLink(uri)))

    /** Appends text annotated with a link facet parsed from [uri]. */
    fun appendLink(displayText: String, uri: String): RichText =
        appendLink(displayText, URI.parse(uri))

    /** Appends text annotated with a mention facet. */
    fun appendMention(displayText: String, did: DID): RichText =
        appendFaceted(displayText, AppBskyRichtextFacetFeaturesUnion.Mention(AppBskyRichtextFacetMention(did)))

    /** Appends text annotated with a mention facet parsed from [did]. */
    fun appendMention(displayText: String, did: String): RichText =
        appendMention(displayText, DID.parse(did))

    /** Appends text annotated with a hashtag facet (`tag` should omit leading `#`). */
    fun appendTag(displayText: String, tag: String): RichText =
        appendFaceted(displayText, AppBskyRichtextFacetFeaturesUnion.Tag(AppBskyRichtextFacetTag(tag.removePrefix("#"))))

    private fun appendFaceted(displayText: String, feature: AppBskyRichtextFacetFeaturesUnion): RichText {
        if (displayText.isEmpty()) return this
        val start = utf8Length
        text += displayText
        val end = utf8Length
        val updated = ArrayList<AppBskyRichtextFacet>(facets.size + 1)
        updated.addAll(facets)
        updated.add(
            AppBskyRichtextFacet(
                index = AppBskyRichtextFacetByteSlice(byteStart = start.toLong(), byteEnd = end.toLong()),
                features = listOf(feature),
            )
        )
        facets = updated
        return this
    }

    /**
     * Detects mentions, links, hashtags, and cashtags in [text], resolving mentioned handles via [resolveMention].
     */
    suspend fun detectFacets(resolveMention: suspend (String) -> DID?): List<AppBskyRichtextFacet> {
        val detections = detect(text)
        val uniqueHandles = TreeSet<String>()
        for (det in detections) {
            if (det.kind is RichTextDetectionKind.Mention) {
                uniqueHandles.add(det.kind.handle)
            }
        }
        val resolved = HashMap<String, DID>(uniqueHandles.size)
        for (handle in uniqueHandles) {
            val did = resolveMention(handle)
            if (did != null) {
                resolved[handle] = did
            }
        }
        facets = facetsFromDetections(detections, resolved)
        return facets
    }

    /**
     * Replaces [facets] with detected links, hashtags, and cashtags only (leaving mentions unannotated).
     */
    fun detectFacetsWithoutResolution(): List<AppBskyRichtextFacet> {
        val detections = detect(text)
        facets = facetsFromDetections(detections, emptyMap())
        return facets
    }

    /**
     * Returns a cleaned copy with runs of 3+ line breaks collapsed to `\n\n` in `O(N + F log R)` time,
     * remapping facet byte offsets accurately.
     */
    fun sanitized(cleanNewlines: Boolean = true): RichText {
        if (!cleanNewlines) return copy()
        val runs = findAllExcessNewlineRuns(text)
        if (runs.isEmpty()) return copy()

        val bytes = text.encodeToByteArray()
        val outBytes = java.io.ByteArrayOutputStream(bytes.size)
        var cursor = 0
        val runStarts = IntArray(runs.size)
        val runEnds = IntArray(runs.size)
        val runDeltas = IntArray(runs.size)
        var cumulativeDelta = 0

        for ((idx, run) in runs.withIndex()) {
            val (runStart, runEnd) = run
            outBytes.write(bytes, cursor, runStart - cursor)
            outBytes.write('\n'.code)
            outBytes.write('\n'.code)
            runStarts[idx] = runStart
            runEnds[idx] = runEnd
            runDeltas[idx] = cumulativeDelta
            cumulativeDelta += 2 - (runEnd - runStart)
            cursor = runEnd
        }
        outBytes.write(bytes, cursor, bytes.size - cursor)
        val newText = outBytes.toByteArray().decodeToString()

        val newFacets = ArrayList<AppBskyRichtextFacet>(facets.size)
        for (facet in facets) {
            if (!facet.index.fits(bytes.size)) continue
            val mappedStart = remapSanitizedStart(facet.index.byteStart.toInt(), runStarts, runEnds, runDeltas, cumulativeDelta)
            val mappedEnd = remapSanitizedEnd(facet.index.byteEnd.toInt(), runStarts, runEnds, runDeltas, cumulativeDelta)
            if (mappedStart < mappedEnd) {
                newFacets.add(
                    facet.copy(
                        index = AppBskyRichtextFacetByteSlice(byteStart = mappedStart.toLong(), byteEnd = mappedEnd.toLong())
                    )
                )
            }
        }
        return RichText(text = newText, facets = newFacets, alreadyNormalized = true)
    }

    /**
     * Returns a copy whose link facet display text is shortened via [shortenedUrl] while preserving full facet URIs.
     */
    fun shorteningLinks(): RichText {
        val result = copy()
        val originalLength = result.utf8Length
        val mutableFacets = result.facets.filter { it.index.fits(originalLength) }.toMutableList()
        for (pos in mutableFacets.indices) {
            val isLink = mutableFacets[pos].features.any { it is AppBskyRichtextFacetFeaturesUnion.Link }
            if (!isLink) continue
            val textLen = result.utf8Length
            val start = mutableFacets[pos].index.byteStart.toInt()
            val end = mutableFacets[pos].index.byteEnd.toInt()
            if (start < 0 || start >= end || end > textLen) continue

            val shown = sliceUtf8Bytes(result.text.encodeToByteArray(), start, end)
            val shortened = shortenedUrl(shown)
            if (shortened == shown) continue

            val (newText, remap) = spliceUtf8Bytes(result.text, start, end, shortened)
            result.text = newText

            for (other in mutableFacets.indices) {
                val candidate = mutableFacets[other]
                val otherStart = candidate.index.byteStart.toInt()
                val otherEnd = candidate.index.byteEnd.toInt()
                when {
                    other == pos -> {
                        mutableFacets[other] = candidate.copy(
                            index = AppBskyRichtextFacetByteSlice(remap.repStart.toLong(), remap.repEnd.toLong())
                        )
                    }
                    otherStart >= end -> {
                        val ns = if (otherStart >= remap.postCut) otherStart + remap.tailDelta else remap.afterCutNew
                        val ne = if (otherEnd >= remap.postCut) otherEnd + remap.tailDelta else remap.afterCutNew
                        mutableFacets[other] = candidate.copy(
                            index = AppBskyRichtextFacetByteSlice(ns.toLong(), ne.toLong())
                        )
                    }
                    otherStart <= start && otherEnd >= end -> {
                        val ns = if (otherStart <= remap.preCut) otherStart else remap.preCut
                        val ne = if (otherEnd >= remap.postCut) otherEnd + remap.tailDelta else remap.afterCutNew
                        mutableFacets[other] = candidate.copy(
                            index = AppBskyRichtextFacetByteSlice(ns.toLong(), ne.toLong())
                        )
                    }
                }
            }
        }
        result.facets = mutableFacets
        return result
    }

    override fun equals(other: Any?): Boolean =
        this === other || (other is RichText && text == other.text && facets == other.facets)

    override fun hashCode(): Int = 31 * text.hashCode() + facets.hashCode()

    override fun toString(): String = "RichText(text=${text.length} chars, facets=${facets.size})"

    companion object {
        const val MAX_POST_GRAPHEMES: Int = 300
        const val MAX_POST_UTF8_BYTES: Int = 3000

        /** Creates [RichText] from plain text with no facets. */
        fun fromText(text: String): RichText = RichText(text = text, facets = emptyList(), alreadyNormalized = true)

        /** Creates [RichText] from an `app.bsky.feed.post` record (converting legacy entities if needed). */
        fun fromPost(post: AppBskyFeedPost): RichText =
            RichText(text = post.text, facets = post.facets, entities = post.entities, cleanNewlines = false)

        /** Counts Unicode extended grapheme clusters in [text]. */
        fun countGraphemes(text: String): Int = BskyUnicodeAndTlds.countGraphemes(text)

        /** Returns the set of all delegated lowercase IANA top-level domains. */
        fun allTlds(): Set<String> = BskyUnicodeAndTlds.ALL_TLDS

        /** Returns `true` if [domain] ends with a dot followed by a delegated lowercase IANA TLD. */
        fun isValidDomain(domain: String): Boolean = BskyUnicodeAndTlds.isValidDomain(domain)

        /**
         * Detects mentions, links, hashtags, and cashtags in [text], sorted by UTF-8 `byteStart`.
         */
        fun detect(text: String): List<RichTextDetection> {
            if (text.isEmpty()) return emptyList()
            val scalars = extractScalars(text)
            val out = ArrayList<RichTextDetection>()
            detectMentions(scalars, out)
            detectUrls(scalars, out)
            detectTags(scalars, out)
            detectCashtags(scalars, out)
            out.sortBy { it.byteStart }
            return out
        }

        /**
         * Convenience helper constructing [RichText] and resolving detected facets in one call.
         */
        suspend fun detectAndResolve(
            text: String,
            resolveMention: suspend (String) -> DID? = { null },
        ): RichText {
            val rt = fromText(text)
            rt.detectFacets(resolveMention)
            return rt
        }

        /**
         * Shortens an HTTP/HTTPS URL for display (dropping scheme and truncating paths > 15 scalars to 13 + `...`).
         */
        fun shortenedUrl(rawUrl: String): String {
            val parsed = parseHttpLikeUrl(rawUrl) ?: return rawUrl
            if (parsed.host.isEmpty()) return rawUrl
            val hostWithPort = if (parsed.nonDefaultPort != null) {
                "${parsed.host.lowercase(java.util.Locale.ROOT)}:${parsed.nonDefaultPort}"
            } else {
                parsed.host.lowercase(java.util.Locale.ROOT)
            }
            val sb = StringBuilder()
            if (parsed.path.isNotEmpty() && parsed.path != "/") {
                sb.append(parsed.path)
            }
            if (parsed.query != null) {
                sb.append('?').append(parsed.query)
            }
            if (parsed.fragment != null) {
                sb.append('#').append(parsed.fragment)
            }
            val tail = sb.toString()
            val cpCount = tail.codePointCount(0, tail.length)
            return if (cpCount > 15) {
                val endIdx = tail.offsetByCodePoints(0, 13)
                "$hostWithPort${tail.substring(0, endIdx)}..."
            } else {
                "$hostWithPort$tail"
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Internal UTF-8 & Scalar Detection Helpers
// ---------------------------------------------------------------------------

private data class ParsedHttpUrl(
    val scheme: String,
    val host: String,
    val nonDefaultPort: Int?,
    val path: String,
    val query: String?,
    val fragment: String?,
)

private fun parseHttpLikeUrl(rawUrl: String): ParsedHttpUrl? {
    val schemeSep = rawUrl.indexOf("://")
    if (schemeSep <= 0) return null
    val scheme = rawUrl.substring(0, schemeSep).lowercase(java.util.Locale.ROOT)
    if (scheme != "http" && scheme != "https") return null
    val afterScheme = schemeSep + 3
    if (afterScheme >= rawUrl.length) return null

    var authorityEnd = afterScheme
    while (authorityEnd < rawUrl.length) {
        val c = rawUrl[authorityEnd]
        if (c == '/' || c == '?' || c == '#') break
        authorityEnd++
    }
    val rawAuthority = rawUrl.substring(afterScheme, authorityEnd)
    val atIdx = rawAuthority.lastIndexOf('@')
    val hostPort = if (atIdx >= 0) rawAuthority.substring(atIdx + 1) else rawAuthority
    if (hostPort.isEmpty()) return null

    val host: String
    val port: Int?
    if (hostPort.startsWith('[')) {
        val close = hostPort.indexOf(']')
        if (close <= 1) return null
        host = hostPort.substring(0, close + 1)
        if (close + 1 == hostPort.length) {
            port = null
        } else if (hostPort[close + 1] == ':') {
            val portStr = hostPort.substring(close + 2)
            port = if (portStr.isEmpty()) null else portStr.toIntOrNull()?.takeIf { it in 1..65535 } ?: return null
        } else {
            return null
        }
    } else {
        val colon = hostPort.indexOf(':')
        if (colon < 0) {
            host = hostPort
            port = null
        } else {
            if (hostPort.indexOf(':', colon + 1) >= 0) return null
            host = hostPort.substring(0, colon)
            val portStr = hostPort.substring(colon + 1)
            port = if (portStr.isEmpty()) null else portStr.toIntOrNull()?.takeIf { it in 1..65535 } ?: return null
        }
    }
    if (host.isEmpty()) return null
    val defaultPort = if (scheme == "https") 443 else 80
    val nonDefaultPort = if (port != null && port != defaultPort) port else null

    val hashIdx = rawUrl.indexOf('#', authorityEnd)
    val queryIdx = rawUrl.indexOf('?', authorityEnd)
    val hasQuery = queryIdx >= 0 && (hashIdx < 0 || queryIdx < hashIdx)

    val pathEnd = when {
        hasQuery -> queryIdx
        hashIdx >= 0 -> hashIdx
        else -> rawUrl.length
    }
    val rawPath = rawUrl.substring(authorityEnd, pathEnd)
    val path = rawPath.ifEmpty { "/" }
    val query = if (hasQuery) {
        val qEnd = if (hashIdx >= 0) hashIdx else rawUrl.length
        rawUrl.substring(queryIdx + 1, qEnd)
    } else {
        null
    }
    val fragment = if (hashIdx >= 0) rawUrl.substring(hashIdx + 1) else null

    return ParsedHttpUrl(
        scheme = scheme,
        host = host,
        nonDefaultPort = nonDefaultPort,
        path = path,
        query = query,
        fragment = fragment,
    )
}

private fun utf8ByteCount(text: String): Int {
    var bytes = 0
    var i = 0
    while (i < text.length) {
        val ch = text[i]
        if (ch.code < 0x80) {
            bytes += 1
            i += 1
        } else if (ch.isHighSurrogate() && i + 1 < text.length && text[i + 1].isLowSurrogate()) {
            bytes += 4
            i += 2
        } else {
            bytes += if (ch.code < 0x800) 2 else 3
            i += 1
        }
    }
    return bytes
}

private fun sliceUtf8Bytes(bytes: ByteArray, byteStart: Int, byteEnd: Int): String {
    val start = byteStart.coerceIn(0, bytes.size)
    val end = byteEnd.coerceIn(start, bytes.size)
    if (start >= end) return ""
    return bytes.decodeToString(startIndex = start, endIndex = end, throwOnInvalidSequence = false)
}

private data class SpliceRemap(
    val preCut: Int,
    val postCut: Int,
    val repStart: Int,
    val repEnd: Int,
    val afterCutNew: Int,
    val tailDelta: Int,
)

private fun isUtf8CharBoundary(bytes: ByteArray, idx: Int): Boolean {
    if (idx <= 0 || idx >= bytes.size) return true
    return (bytes[idx].toInt() and 0xC0) != 0x80
}

private fun floorUtf8CharBoundary(bytes: ByteArray, idx: Int): Int {
    var i = idx.coerceIn(0, bytes.size)
    while (i > 0 && !isUtf8CharBoundary(bytes, i)) {
        i--
    }
    return i
}

private fun ceilUtf8CharBoundary(bytes: ByteArray, idx: Int): Int {
    var i = idx.coerceIn(0, bytes.size)
    while (i < bytes.size && !isUtf8CharBoundary(bytes, i)) {
        i++
    }
    return i
}

private fun spliceUtf8Bytes(text: String, rs: Int, re: Int, replacement: String): Pair<String, SpliceRemap> {
    val bytes = text.encodeToByteArray()
    val preCut = floorUtf8CharBoundary(bytes, rs)
    val postCut = ceilUtf8CharBoundary(bytes, re)
    val replacementBytes = replacement.encodeToByteArray()

    val middleLossy: String
    val prefixLossyLen: Int
    if (preCut == rs && postCut == re) {
        middleLossy = replacement
        prefixLossyLen = 0
    } else {
        val middleRaw = ByteArray((rs - preCut) + replacementBytes.size + (postCut - re))
        bytes.copyInto(middleRaw, destinationOffset = 0, startIndex = preCut, endIndex = rs)
        replacementBytes.copyInto(middleRaw, destinationOffset = rs - preCut)
        bytes.copyInto(
            middleRaw,
            destinationOffset = (rs - preCut) + replacementBytes.size,
            startIndex = re,
            endIndex = postCut,
        )
        middleLossy = middleRaw.decodeToString(throwOnInvalidSequence = false)
        prefixLossyLen = bytes.decodeToString(
            startIndex = preCut,
            endIndex = rs,
            throwOnInvalidSequence = false,
        ).encodeToByteArray().size
    }

    val prefixStr = bytes.decodeToString(startIndex = 0, endIndex = preCut)
    val suffixStr = bytes.decodeToString(startIndex = postCut, endIndex = bytes.size)
    val out = prefixStr + middleLossy + suffixStr

    val middleUtf8Len = utf8ByteCount(middleLossy)
    val afterCutNew = preCut + middleUtf8Len
    val repStart = (preCut + prefixLossyLen).coerceAtMost(afterCutNew)
    val repEnd = (repStart + replacementBytes.size).coerceAtMost(afterCutNew)
    val tailDelta = afterCutNew - postCut

    return out to SpliceRemap(
        preCut = preCut,
        postCut = postCut,
        repStart = repStart,
        repEnd = repEnd,
        afterCutNew = afterCutNew,
        tailDelta = tailDelta,
    )
}

private fun AppBskyRichtextFacetByteSlice.fits(byteLength: Int): Boolean =
    byteStart >= 0 && byteStart <= byteEnd && byteEnd <= byteLength

private fun resolveInitialFacets(
    text: String,
    facets: List<AppBskyRichtextFacet>?,
    entities: List<AppBskyFeedPostEntity>?,
): List<AppBskyRichtextFacet> {
    val initial = if (!facets.isNullOrEmpty()) {
        facets
    } else if (!entities.isNullOrEmpty()) {
        facetsFromEntities(entities, text)
    } else {
        emptyList()
    }
    return initial.filter { it.index.byteStart <= it.index.byteEnd }.sortedBy { it.index.byteStart }
}

private fun facetsFromEntities(entities: List<AppBskyFeedPostEntity>, text: String): List<AppBskyRichtextFacet> {
    val utf16ToUtf8 = IntArray(text.length + 1)
    var utf8 = 0
    var i = 0
    while (i < text.length) {
        val ch = text[i]
        if (ch.isHighSurrogate() && i + 1 < text.length && text[i + 1].isLowSurrogate()) {
            utf16ToUtf8[i] = utf8
            utf16ToUtf8[i + 1] = utf8
            utf8 += 4
            i += 2
        } else {
            utf16ToUtf8[i] = utf8
            utf8 += when {
                ch.code < 0x80 -> 1
                ch.code < 0x800 -> 2
                else -> 3
            }
            i += 1
        }
    }
    utf16ToUtf8[text.length] = utf8

    fun mapOffset(atUtf16: Long): Int = utf16ToUtf8[atUtf16.coerceIn(0L, text.length.toLong()).toInt()]

    val out = ArrayList<AppBskyRichtextFacet>(entities.size)
    for (entity in entities) {
        if (entity.index.start < 0 || entity.index.end < 0) continue
        val feature: AppBskyRichtextFacetFeaturesUnion = when (entity.type) {
            "link" -> {
                val uri = runCatching { URI.parse(entity.value) }.getOrNull() ?: continue
                AppBskyRichtextFacetFeaturesUnion.Link(AppBskyRichtextFacetLink(uri))
            }
            "mention" -> {
                val did = runCatching { DID.parse(entity.value) }.getOrNull() ?: continue
                AppBskyRichtextFacetFeaturesUnion.Mention(AppBskyRichtextFacetMention(did))
            }
            else -> continue
        }
        val byteStart = mapOffset(entity.index.start)
        val byteEnd = mapOffset(entity.index.end)
        out.add(
            AppBskyRichtextFacet(
                index = AppBskyRichtextFacetByteSlice(byteStart = byteStart.toLong(), byteEnd = byteEnd.toLong()),
                features = listOf(feature),
            )
        )
    }
    return out
}

private fun facetsFromDetections(
    detections: List<RichTextDetection>,
    mentions: Map<String, DID>,
): List<AppBskyRichtextFacet> {
    val out = ArrayList<AppBskyRichtextFacet>(detections.size)
    for (detection in detections) {
        val feature: AppBskyRichtextFacetFeaturesUnion = when (val kind = detection.kind) {
            is RichTextDetectionKind.Mention -> {
                val did = mentions[kind.handle] ?: continue
                AppBskyRichtextFacetFeaturesUnion.Mention(AppBskyRichtextFacetMention(did))
            }
            is RichTextDetectionKind.Link -> {
                val uri = runCatching { URI.parse(kind.uri) }.getOrNull() ?: continue
                AppBskyRichtextFacetFeaturesUnion.Link(AppBskyRichtextFacetLink(uri))
            }
            is RichTextDetectionKind.Tag -> {
                AppBskyRichtextFacetFeaturesUnion.Tag(AppBskyRichtextFacetTag(kind.tag))
            }
        }
        out.add(
            AppBskyRichtextFacet(
                index = AppBskyRichtextFacetByteSlice(
                    byteStart = detection.byteStart.toLong(),
                    byteEnd = detection.byteEnd.toLong(),
                ),
                features = listOf(feature),
            )
        )
    }
    return out
}

private class ScalarView(
    val text: String,
    val codePoints: IntArray,
    val utf8Offsets: IntArray,
    val utf16Offsets: IntArray,
    val totalUtf8Bytes: Int,
) {
    val size: Int get() = codePoints.size

    fun byteEndOf(scalarIndex: Int): Int =
        if (scalarIndex < size) utf8Offsets[scalarIndex] else totalUtf8Bytes

    fun utf16EndOf(scalarIndex: Int): Int =
        if (scalarIndex < size) utf16Offsets[scalarIndex] else text.length

    fun substringScalars(startScalar: Int, endScalar: Int): String =
        text.substring(utf16EndOf(startScalar), utf16EndOf(endScalar))
}

private fun extractScalars(text: String): ScalarView {
    val cpCount = text.codePointCount(0, text.length)
    val codePoints = IntArray(cpCount)
    val utf8Offsets = IntArray(cpCount)
    val utf16Offsets = IntArray(cpCount)

    var scalarIdx = 0
    var u16 = 0
    var u8 = 0
    while (u16 < text.length) {
        val cp = Character.codePointAt(text, u16)
        codePoints[scalarIdx] = cp
        utf8Offsets[scalarIdx] = u8
        utf16Offsets[scalarIdx] = u16
        val chars = Character.charCount(cp)
        u16 += chars
        u8 += when {
            cp < 0x80 -> 1
            cp < 0x800 -> 2
            cp < 0x10000 -> 3
            else -> 4
        }
        scalarIdx++
    }
    return ScalarView(text, codePoints, utf8Offsets, utf16Offsets, u8)
}

private fun isAsciiAlpha(cp: Int): Boolean = cp in 'a'.code..'z'.code || cp in 'A'.code..'Z'.code
private fun isAsciiDigit(cp: Int): Boolean = cp in '0'.code..'9'.code
private fun isAsciiAlnum(cp: Int): Boolean = isAsciiAlpha(cp) || isAsciiDigit(cp)
private fun isAsciiWord(cp: Int): Boolean = isAsciiAlnum(cp) || cp == '_'.code
private fun isHandleChar(cp: Int): Boolean = isAsciiAlnum(cp) || cp == '.'.code || cp == '-'.code

private fun isTagExcluded(cp: Int): Boolean = when (cp) {
    0x00AD, 0x2060, 0x200A, 0x200B, 0x200C, 0x200D, 0x20E2 -> true
    else -> false
}

private fun isNewlineGapChar(cp: Int): Boolean = when (cp) {
    0x00AD, 0x2060, 0x200D, 0x200C, 0x200B -> true
    else -> BskyUnicodeAndTlds.isEcmascriptWhitespace(cp)
}

private fun findAllExcessNewlineRuns(text: String): List<Pair<Int, Int>> {
    if (text.isEmpty()) return emptyList()
    val scalars = extractScalars(text)
    val runs = ArrayList<Pair<Int, Int>>()
    var i = 0
    while (i < scalars.size) {
        val cp = scalars.codePoints[i]
        if (cp != '\r'.code && cp != '\n'.code) {
            i += 1
            continue
        }
        var pos = i + 1
        var breaks = 0
        while (pos < scalars.size) {
            var scan = pos
            while (
                scan < scalars.size &&
                scalars.codePoints[scan] != '\r'.code &&
                scalars.codePoints[scan] != '\n'.code &&
                isNewlineGapChar(scalars.codePoints[scan])
            ) {
                scan += 1
            }
            if (scan < scalars.size && (scalars.codePoints[scan] == '\r'.code || scalars.codePoints[scan] == '\n'.code)) {
                breaks += 1
                pos = scan + 1
            } else {
                break
            }
        }
        if (breaks >= 2) {
            runs.add(scalars.utf8Offsets[i] to scalars.byteEndOf(pos))
        }
        i = pos
    }
    return runs
}

private fun partitionPointRunsEndLe(runEnds: IntArray, pos: Int): Int {
    var lo = 0
    var hi = runEnds.size
    while (lo < hi) {
        val mid = (lo + hi) ushr 1
        if (runEnds[mid] <= pos) lo = mid + 1 else hi = mid
    }
    return lo
}

private fun partitionPointRunsEndLt(runEnds: IntArray, pos: Int): Int {
    var lo = 0
    var hi = runEnds.size
    while (lo < hi) {
        val mid = (lo + hi) ushr 1
        if (runEnds[mid] < pos) lo = mid + 1 else hi = mid
    }
    return lo
}

private fun remapSanitizedStart(
    pos: Int,
    runStarts: IntArray,
    runEnds: IntArray,
    runDeltas: IntArray,
    totalDelta: Int,
): Int {
    val idx = partitionPointRunsEndLe(runEnds, pos)
    return if (idx < runStarts.size) {
        val rs = runStarts[idx]
        val deltaBefore = runDeltas[idx]
        if (pos < rs) pos + deltaBefore else rs + deltaBefore + 2
    } else {
        pos + totalDelta
    }
}

private fun remapSanitizedEnd(
    pos: Int,
    runStarts: IntArray,
    runEnds: IntArray,
    runDeltas: IntArray,
    totalDelta: Int,
): Int {
    val idx = partitionPointRunsEndLt(runEnds, pos)
    return if (idx < runStarts.size) {
        val rs = runStarts[idx]
        val deltaBefore = runDeltas[idx]
        if (pos <= rs) pos + deltaBefore else rs + deltaBefore
    } else {
        pos + totalDelta
    }
}

private fun hasValidPrefix(scalars: ScalarView, idx: Int, allowOpenParen: Boolean): Boolean {
    if (idx == 0) return true
    val prev = scalars.codePoints[idx - 1]
    return BskyUnicodeAndTlds.isEcmascriptWhitespace(prev) || (allowOpenParen && prev == '('.code)
}

private fun detectMentions(scalars: ScalarView, out: MutableList<RichTextDetection>) {
    var i = 0
    while (i < scalars.size) {
        if (scalars.codePoints[i] != '@'.code || !hasValidPrefix(scalars, i, allowOpenParen = true)) {
            i += 1
            continue
        }
        val handleStart = i + 1
        var maxEnd = handleStart
        while (maxEnd < scalars.size && isHandleChar(scalars.codePoints[maxEnd])) {
            maxEnd += 1
        }
        if (maxEnd == handleStart) {
            i += 1
            continue
        }
        var matchedEnd = -1
        for (end in maxEnd downTo handleStart + 1) {
            val prevWord = isAsciiWord(scalars.codePoints[end - 1])
            val nextWord = end < scalars.size && isAsciiWord(scalars.codePoints[end])
            if (prevWord != nextWord) {
                matchedEnd = end
                break
            }
        }
        if (matchedEnd >= 0) {
            val handle = scalars.substringScalars(handleStart, matchedEnd)
            val isTestDomain = handle.contains('.') &&
                handle.substringAfterLast('.').equals("test", ignoreCase = true)
            if (BskyUnicodeAndTlds.isValidDomain(handle) || isTestDomain) {
                out.add(
                    RichTextDetection(
                        byteStart = scalars.utf8Offsets[i],
                        byteEnd = scalars.byteEndOf(matchedEnd),
                        kind = RichTextDetectionKind.Mention(handle),
                    )
                )
            }
            i = matchedEnd
        } else {
            i += 1
        }
    }
}

private fun detectUrls(scalars: ScalarView, out: MutableList<RichTextDetection>) {
    var i = 0
    while (i < scalars.size) {
        if (!hasValidPrefix(scalars, i, allowOpenParen = true)) {
            i += 1
            continue
        }
        val startByte = scalars.utf8Offsets[i]
        val startU16 = scalars.utf16Offsets[i]

        val matchedSchemeBytes: Int = when {
            scalars.text.regionMatches(startU16, "http://", 0, 7, ignoreCase = true) -> 7
            scalars.text.regionMatches(startU16, "https://", 0, 8, ignoreCase = true) -> 8
            else -> -1
        }

        val linkEndScalar: Int
        val domainOpt: String?
        if (matchedSchemeBytes > 0) {
            var end = i
            while (end < scalars.size && !BskyUnicodeAndTlds.isEcmascriptWhitespace(scalars.codePoints[end])) {
                end += 1
            }
            val endByte = scalars.byteEndOf(end)
            if (endByte > startByte + matchedSchemeBytes) {
                linkEndScalar = end
                domainOpt = null
            } else {
                i += 1
                continue
            }
        } else {
            if (!isAsciiAlpha(scalars.codePoints[i])) {
                i += 1
                continue
            }
            var pos = i + 1
            while (pos < scalars.size && isAsciiAlnum(scalars.codePoints[pos])) {
                pos += 1
            }
            var labels = 0
            while (
                pos < scalars.size &&
                scalars.codePoints[pos] == '.'.code &&
                pos + 1 < scalars.size &&
                isAsciiAlnum(scalars.codePoints[pos + 1])
            ) {
                pos += 1
                while (pos < scalars.size && isAsciiAlnum(scalars.codePoints[pos])) {
                    pos += 1
                }
                labels += 1
            }
            if (labels == 0) {
                i += 1
                continue
            }
            val domain = scalars.substringScalars(i, pos)
            var end = pos
            while (end < scalars.size && !BskyUnicodeAndTlds.isEcmascriptWhitespace(scalars.codePoints[end])) {
                end += 1
            }
            linkEndScalar = end
            domainOpt = domain
        }

        val endByte = scalars.byteEndOf(linkEndScalar)
        var uri = scalars.substringScalars(i, linkEndScalar)
        if (!uri.startsWith("http://") && !uri.startsWith("https://")) {
            val domain = domainOpt
            if (domain == null) {
                i = linkEndScalar
                continue
            }
            if (!BskyUnicodeAndTlds.isValidDomain(domain)) {
                i += 1
                continue
            }
            uri = "https://$uri"
        }

        var trimmedEndByte = endByte
        val lastChar = uri.lastOrNull()
        if (lastChar != null && (lastChar == '.' || lastChar == ',' || lastChar == ';' || lastChar == ':' || lastChar == '!' || lastChar == '?')) {
            uri = uri.dropLast(1)
            trimmedEndByte -= 1
        }
        if (uri.endsWith(')') && !uri.contains('(')) {
            uri = uri.dropLast(1)
            trimmedEndByte -= 1
        }

        out.add(
            RichTextDetection(
                byteStart = startByte,
                byteEnd = trimmedEndByte,
                kind = RichTextDetectionKind.Link(uri),
            )
        )
        i = linkEndScalar
    }
}

private fun detectTags(scalars: ScalarView, out: MutableList<RichTextDetection>) {
    var i = 0
    while (i < scalars.size) {
        val cp = scalars.codePoints[i]
        if ((cp != '#'.code && cp != '＃'.code) || !hasValidPrefix(scalars, i, allowOpenParen = false)) {
            i += 1
            continue
        }
        val bodyStart = i + 1
        if (bodyStart >= scalars.size || scalars.codePoints[bodyStart] == 0xFE0F) {
            i += 1
            continue
        }
        var end = bodyStart
        var hasNonDigitNonPunct = false
        while (end < scalars.size) {
            val c = scalars.codePoints[end]
            if (BskyUnicodeAndTlds.isEcmascriptWhitespace(c) || isTagExcluded(c)) {
                break
            }
            if (!isAsciiDigit(c) && !BskyUnicodeAndTlds.isUnicodePunctuation(c)) {
                hasNonDigitNonPunct = true
            }
            end += 1
        }
        if (end == bodyStart || !hasNonDigitNonPunct) {
            i += 1
            continue
        }
        var trimmedEnd = end
        while (trimmedEnd > bodyStart && BskyUnicodeAndTlds.isUnicodePunctuation(scalars.codePoints[trimmedEnd - 1])) {
            trimmedEnd -= 1
        }
        if (trimmedEnd > bodyStart) {
            val trimmed = scalars.substringScalars(bodyStart, trimmedEnd)
            val tagEndByte = scalars.byteEndOf(trimmedEnd)
            val rawStartByte = scalars.utf8Offsets[bodyStart]
            val tagUtf8Len = tagEndByte - rawStartByte
            if (BskyUnicodeAndTlds.countGraphemes(trimmed) <= 64 && tagUtf8Len <= 640) {
                out.add(
                    RichTextDetection(
                        byteStart = scalars.utf8Offsets[i],
                        byteEnd = tagEndByte,
                        kind = RichTextDetectionKind.Tag(trimmed),
                    )
                )
            }
        }
        i = end
    }
}

private fun detectCashtags(scalars: ScalarView, out: MutableList<RichTextDetection>) {
    var i = 0
    while (i < scalars.size) {
        if (scalars.codePoints[i] != '$'.code || !hasValidPrefix(scalars, i, allowOpenParen = true)) {
            i += 1
            continue
        }
        val tickerStart = i + 1
        if (tickerStart >= scalars.size || !isAsciiAlpha(scalars.codePoints[tickerStart])) {
            i += 1
            continue
        }
        var end = tickerStart + 1
        while (end < scalars.size && end - tickerStart < 5 && isAsciiAlnum(scalars.codePoints[end])) {
            end += 1
        }
        val boundaryOk = end == scalars.size ||
            BskyUnicodeAndTlds.isEcmascriptWhitespace(scalars.codePoints[end]) ||
            when (scalars.codePoints[end]) {
                '.'.code, ','.code, ';'.code, ':'.code, '!'.code, '?'.code,
                ')'.code, '"'.code, '\''.code, '’'.code -> true
                else -> false
            }
        if (boundaryOk) {
            val ticker = scalars.substringScalars(tickerStart, end).uppercase(java.util.Locale.ROOT)
            out.add(
                RichTextDetection(
                    byteStart = scalars.utf8Offsets[i],
                    byteEnd = scalars.byteEndOf(end),
                    kind = RichTextDetectionKind.Tag("$$ticker"),
                )
            )
            i = end
        } else {
            i += 1
        }
    }
}
