package blue.catbird.petrel.auth.gateway

import blue.catbird.petrel.oauth.scopes.ScopeIdentifiers
import blue.catbird.petrel.oauth.scopes.SpacePermission
import java.net.URLDecoder
import java.nio.charset.StandardCharsets

/**
 * Decides whether the scopes a gateway reports cover the scopes an upgrade asked for.
 *
 * Scopes compare as exact strings, with two allowances:
 * 1. An authorization server replaces a `space:` scope's own-account authority (`self`, the
 *    default when no `authority` is given) with the account's DID in the token it issues, so a
 *    request for `space:<type>?action=read` is granted as `space:<type>?action=read&authority=<did>`.
 * 2. A `group-host` authorization server splits a combined `space:` scope that names both
 *    `collection` and `manage` into separate record and management scopes (`separateManagement`),
 *    so both halves together cover the combined request when each matches for `accountDid`.
 *
 * Every other difference (a missing action or collection, another account's DID, a wildcard
 * authority the request did not name) is not a match.
 */
object GatewayScopeGrantMatching {
    /** Whether [granted] covers every scope in [required] for [accountDid]. */
    fun grants(
        granted: Set<String>,
        coverAll: Set<String>,
        accountDid: String,
    ): Boolean = coverAll.all { required -> grants(granted, cover = required, accountDid = accountDid) }

    /** Whether [granted] covers the single scope [cover] for [accountDid]. */
    fun grants(
        granted: Set<String>,
        cover: String,
        accountDid: String,
    ): Boolean {
        if (cover in granted) {
            return true
        }
        val wanted = canonicalSpaceScope(cover, accountDid) ?: return false
        if (granted.any { canonicalSpaceScope(it, accountDid) == wanted }) {
            return true
        }
        if (!ScopeIdentifiers.isDid(accountDid)) return false
        val parsed = runCatching { SpacePermission.parse(cover) }.getOrNull() ?: return false
        val parts = parsed.withResolvedAuthority(accountDid).separateManagement()
        val grantedSpace = granted.mapNotNull { token ->
            runCatching { SpacePermission.parse(token).withResolvedAuthority(accountDid) }.getOrNull()
        }
        return parts.all { part ->
            grantedSpace.any { it.sameGrant(part) }
        }
    }

    /**
     * A `space:` scope as its type plus sorted parameters, with an absent or `self`
     * authority written as [accountDid]. `null` for any other scope, or one with a
     * parameter that is not `name=value`.
     */
    fun canonicalSpaceScope(
        scope: String,
        accountDid: String,
    ): String? {
        if (!scope.startsWith("space:") || accountDid.isEmpty()) {
            return null
        }
        val parts = scope.split('?', limit = 2)
        val spaceType = parts[0]
        if (spaceType.length <= "space:".length) {
            return null
        }
        val parameters = mutableListOf<String>()
        var hasAuthority = false
        if (parts.size == 2) {
            if (parts[1].isEmpty()) {
                return null
            }
            for (pair in parts[1].split('&')) {
                val fields = pair.split('=', limit = 2)
                if (fields.size != 2 || fields[0].isEmpty()) {
                    return null
                }
                val rawValue = fields[1]
                val decodedValue = decodePercentStrict(rawValue) ?: return null
                if (decodedValue.isEmpty()) {
                    return null
                }
                val name = fields[0]
                if (name == "authority") {
                    if (hasAuthority) return null
                    hasAuthority = true
                    val normalizedAuthority = if (decodedValue == "self") accountDid else decodedValue
                    parameters += "authority=$normalizedAuthority"
                } else {
                    parameters += "$name=$decodedValue"
                }
            }
        }
        if (!hasAuthority) {
            parameters += "authority=$accountDid"
        }
        return "$spaceType?${parameters.sorted().joinToString("&")}"
    }

    private fun decodePercentStrict(value: String): String? {
        var i = 0
        while (i < value.length) {
            if (value[i] == '%') {
                if (i + 2 >= value.length ||
                    !isHexDigit(value[i + 1]) ||
                    !isHexDigit(value[i + 2])
                ) {
                    return null
                }
                i += 3
            } else {
                i += 1
            }
        }
        // Preserve literal '+' rather than turning it into space (RFC 3986 percent-decoding, not application/x-www-form-urlencoded).
        val protectedPlus = value.replace("+", "%2B")
        return runCatching { URLDecoder.decode(protectedPlus, StandardCharsets.UTF_8.name()) }.getOrNull()
    }

    private fun isHexDigit(c: Char): Boolean =
        c in '0'..'9' || c in 'a'..'f' || c in 'A'..'F'
}
