package blue.catbird.petrel.bsky

import blue.catbird.petrel.core.types.ATProtocolURI
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.Handle

typealias BskyAppURL = BskyAppUrl

/**
 * Bidirectional mapping between `at://` URIs and `https://bsky.app/...` web URLs.
 *
 * Supports profiles (`app.bsky.actor.profile` and bare `at://<actor>`), posts (`post`),
 * feed generators (`feed`), lists (`lists`), and starter packs (`starter-pack` / `start`).
 * Rejects non-`https` schemes, userinfo (`user:pass@host`), non-default ports, and `%2F`
 * path-smuggling sequences.
 */
object BskyAppUrl {
    const val DEFAULT_HOST: String = "bsky.app"

    private const val STARTER_PACK_COLLECTION = "app.bsky.graph.starterpack"

    private val RECORD_SEGMENTS: List<Pair<String, String>> = listOf(
        "app.bsky.feed.post" to "post",
        "app.bsky.feed.generator" to "feed",
        "app.bsky.graph.list" to "lists",
    )

    /** Returns the Bluesky web URL for an actor's profile (by handle or DID), or `null` if invalid. */
    fun profileUrl(actor: String, host: String = DEFAULT_HOST): String? {
        if (!DID.isValidDID(actor) && !Handle.isValid(actor)) return null
        return buildHttpsUrl(host, listOf("profile", actor))
    }

    /** Alias matching Swift/Rust `profileUrlWithHost`. */
    fun profileUrlWithHost(actor: String, host: String): String? = profileUrl(actor = actor, host = host)

    /**
     * Converts an `at://` URI string into an `https://<host>/...` web URL, or `null` if unsupported.
     */
    fun urlFor(uri: String, handle: String? = null, host: String = DEFAULT_HOST): String? {
        val parsed = runCatching { ATProtocolURI.parse(uri, ATProtocolURI.Grammar.RESTRICTED) }.getOrNull()
            ?: return null
        return urlFor(parsed, handle = handle, host = host)
    }

    /**
     * Converts [uri] into an `https://<host>/...` web URL (account, profile, post, feed generator,
     * list, or starter pack), optionally preferring [handle] over a DID authority.
     */
    fun urlFor(
        uri: ATProtocolURI,
        handle: String? = null,
        host: String = DEFAULT_HOST,
    ): String? {
        if (uri.isSpace) return null
        val actor = if (handle != null) {
            if (!Handle.isValid(handle)) return null
            handle
        } else {
            uri.authority
        }

        val collection = uri.collection ?: return buildHttpsUrl(host, listOf("profile", actor))
        if (collection == "app.bsky.actor.profile") {
            return buildHttpsUrl(host, listOf("profile", actor))
        }
        val rkey = uri.recordKey ?: return null
        if (collection == STARTER_PACK_COLLECTION) {
            return buildHttpsUrl(host, listOf("starter-pack", actor, rkey))
        }
        val segment = RECORD_SEGMENTS.firstOrNull { it.first == collection }?.second ?: return null
        return buildHttpsUrl(host, listOf("profile", actor, segment, rkey))
    }

    /**
     * Parses an `https://` Bluesky web URL back into an [ATProtocolURI] if it identifies a profile,
     * post, feed generator, list, or starter pack on one of [allowedHosts] (matched ASCII case-insensitively).
     */
    fun atUriFromUrl(
        url: String,
        allowedHosts: Set<String> = setOf(DEFAULT_HOST),
    ): ATProtocolURI? {
        if (!url.startsWith("https://", ignoreCase = true)) return null
        // Scheme must be lowercase or case-normalized https (RFC 3986 scheme is case-insensitive, url::Url lowercases it)
        val afterScheme = 8
        if (afterScheme >= url.length) return null

        var authorityEnd = afterScheme
        while (authorityEnd < url.length) {
            val c = url[authorityEnd]
            if (c == '/' || c == '?' || c == '#') break
            authorityEnd++
        }
        val authority = url.substring(afterScheme, authorityEnd)
        if (authority.isEmpty() || authority.contains('@')) {
            return null // Reject empty host and any userinfo (`user@host` or `user:pass@host`)
        }

        val rawHost: String
        val colonIdx = authority.indexOf(':')
        if (colonIdx >= 0) {
            // Only default HTTPS port :443 is permitted (url::Url normalizes :443 to None; non-default ports rejected)
            if (authority.indexOf(':', colonIdx + 1) >= 0) return null
            val portStr = authority.substring(colonIdx + 1)
            if (portStr != "443") return null
            rawHost = authority.substring(0, colonIdx)
        } else {
            rawHost = authority
        }
        if (rawHost.isEmpty()) return null
        val hostAllowed = allowedHosts.any { it.equals(rawHost, ignoreCase = true) }
        if (!hostAllowed) return null

        val pathEnd = run {
            val q = url.indexOf('?', authorityEnd)
            val h = url.indexOf('#', authorityEnd)
            when {
                q >= 0 && (h < 0 || q < h) -> q
                h >= 0 -> h
                else -> url.length
            }
        }
        val rawPath = url.substring(authorityEnd, pathEnd)
        val rawSegments = rawPath.split('/').filter { it.isNotEmpty() }
        if (rawSegments.size < 2) return null

        val segments = ArrayList<String>(rawSegments.size)
        for (seg in rawSegments) {
            val decoded = decodePathSegment(seg) ?: return null
            segments.add(decoded)
        }

        val actor: String
        val collection: String?
        val rkey: String?
        when {
            segments[0] == "profile" && segments.size == 2 -> {
                actor = segments[1]
                collection = null
                rkey = null
            }
            segments[0] == "profile" && segments.size == 4 -> {
                val col = RECORD_SEGMENTS.firstOrNull { it.second == segments[2] }?.first ?: return null
                actor = segments[1]
                collection = col
                rkey = segments[3]
            }
            (segments[0] == "starter-pack" || segments[0] == "start") && segments.size == 3 -> {
                actor = segments[1]
                collection = STARTER_PACK_COLLECTION
                rkey = segments[2]
            }
            else -> return null
        }

        if (!DID.isValidDID(actor) && !Handle.isValid(actor)) {
            return null
        }

        val atUriStr = if (collection != null && rkey != null) {
            "at://$actor/$collection/$rkey"
        } else {
            "at://$actor"
        }
        return runCatching {
            ATProtocolURI.parse(atUriStr, ATProtocolURI.Grammar.RESTRICTED)
        }.getOrNull()
    }

    private fun buildHttpsUrl(host: String, segments: List<String>): String? {
        if (!isValidWebHost(host)) return null
        val normalizedHost = host.lowercase(java.util.Locale.ROOT)
        val sb = StringBuilder("https://").append(normalizedHost)
        for (segment in segments) {
            sb.append('/').append(encodePathSegment(segment))
        }
        return sb.toString()
    }

    private fun isValidWebHost(host: String): Boolean {
        if (host.isEmpty()) return false
        for (c in host) {
            if (c == '/' || c == '?' || c == '#' || c == '@' || c == '\\' || c.code <= 0x20 || c.code == 0x7F) {
                return false
            }
        }
        val colon = host.indexOf(':')
        if (colon >= 0) {
            if (colon == 0 || host.indexOf(':', colon + 1) >= 0) return false
            val port = host.substring(colon + 1).toIntOrNull() ?: return false
            if (port !in 1..65535) return false
        }
        return true
    }

    /**
     * Percent-encodes a single URL path segment matching WHATWG `url::Url::path_segments_mut().extend(...)`:
     * ASCII alphanumerics and RFC 3986 path-segment safe chars (`- . _ ~ ! $ & ' ( ) * + , ; = : @`)
     * stay unencoded, while `%` (`%25`), `/`, `?`, `#`, spaces, controls, and non-ASCII bytes are percent-encoded.
     */
    private fun encodePathSegment(segment: String): String {
        val bytes = segment.encodeToByteArray()
        val sb = StringBuilder(bytes.size + 8)
        for (b in bytes) {
            val u = b.toInt() and 0xFF
            val safe = (u in 'a'.code..'z'.code) ||
                (u in 'A'.code..'Z'.code) ||
                (u in '0'.code..'9'.code) ||
                u == '-'.code || u == '.'.code || u == '_'.code || u == '~'.code ||
                u == '!'.code || u == '$'.code || u == '&'.code || u == '\''.code ||
                u == '('.code || u == ')'.code || u == '*'.code || u == '+'.code ||
                u == ','.code || u == ';'.code || u == '='.code || u == ':'.code ||
                u == '@'.code
            if (safe) {
                sb.append(u.toChar())
            } else {
                sb.append('%')
                sb.append(HEX_UPPER[(u ushr 4) and 0x0F])
                sb.append(HEX_UPPER[u and 0x0F])
            }
        }
        return sb.toString()
    }

    private fun decodePathSegment(raw: String): String? {
        val bytes = raw.encodeToByteArray()
        val out = ByteArray(bytes.size)
        var outLen = 0
        var i = 0
        while (i < bytes.size) {
            val b = bytes[i].toInt() and 0xFF
            if (b == '%'.code) {
                if (i + 2 >= bytes.size) return null
                val hi = hexNibble(bytes[i + 1].toInt() and 0xFF)
                val lo = hexNibble(bytes[i + 2].toInt() and 0xFF)
                if (hi < 0 || lo < 0) return null
                val decoded = (hi shl 4) or lo
                if (decoded == '/'.code) return null // Reject `%2F` path-segment smuggling
                out[outLen++] = decoded.toByte()
                i += 3
            } else {
                if (b == '/'.code) return null
                out[outLen++] = b.toByte()
                i += 1
            }
        }
        return try {
            out.decodeToString(startIndex = 0, endIndex = outLen, throwOnInvalidSequence = true)
        } catch (_: CharacterCodingException) {
            null
        }
    }

    private fun hexNibble(byte: Int): Int = when (byte) {
        in '0'.code..'9'.code -> byte - '0'.code
        in 'a'.code..'f'.code -> byte - 'a'.code + 10
        in 'A'.code..'F'.code -> byte - 'A'.code + 10
        else -> -1
    }

    private val HEX_UPPER = "0123456789ABCDEF".toCharArray()
}
