package blue.catbird.petrel.auth.service

import blue.catbird.petrel.core.crypto.ATProtoCrypto

/**
 * Identifier syntax checks used by AT Protocol service authentication.
 */
object ServiceAuthSyntax {
    internal const val MAXIMUM_DID_BYTES: Int = 2048
    internal const val MAXIMUM_NSID_BYTES: Int = 317
    internal const val MAXIMUM_FRAGMENT_BYTES: Int = 512

    private val RESERVED_TLDS = setOf(
        "alt",
        "arpa",
        "example",
        "internal",
        "invalid",
        "local",
        "localhost",
        "onion",
    )

    /**
     * Generic DID syntax: `did:<lowercase-method>:<id>`, not ending in `:` or `%`.
     */
    fun isGenericDid(value: String): Boolean {
        val bytes = value.encodeToByteArray()
        if (bytes.size > MAXIMUM_DID_BYTES || bytes.size < 7 || !value.startsWith("did:")) {
            return false
        }
        var index = 4
        val methodStart = index
        while (index < bytes.size && bytes[index].toInt() in 'a'.code..'z'.code) {
            index++
        }
        if (index == methodStart || index >= bytes.size || bytes[index].toInt() != ':'.code) {
            return false
        }
        index++
        if (index >= bytes.size) {
            return false
        }
        for (i in index until bytes.size) {
            val b = bytes[i].toInt() and 0xFF
            val ok = (b in 'a'.code..'z'.code) ||
                (b in 'A'.code..'Z'.code) ||
                (b in '0'.code..'9'.code) ||
                b == '.'.code || b == '_'.code || b == ':'.code || b == '%'.code || b == '-'.code
            if (!ok) return false
        }
        val last = bytes[bytes.size - 1].toInt() and 0xFF
        return last != ':'.code && last != '%'.code
    }

    /**
     * Service-auth DID syntax enforcing method rules for `did:plc`, `did:web`, and `did:key`.
     */
    fun isDid(value: String, allowDevelopmentHosts: Boolean = false): Boolean {
        if (!isGenericDid(value)) return false
        val firstColon = value.indexOf(':')
        val secondColon = value.indexOf(':', firstColon + 1)
        if (firstColon != 3 || secondColon < 5) return false
        val method = value.substring(4, secondColon)
        val identifier = value.substring(secondColon + 1)
        return when (method) {
            "plc" -> {
                identifier.length == 24 && identifier.all { c ->
                    (c in 'a'..'z') || (c in '2'..'7')
                }
            }
            "web" -> isWebDidIdentifier(identifier, allowDevelopmentHosts)
            "key" -> runCatching { ATProtoCrypto.decodeDidKey(value) }.isSuccess
            else -> false
        }
    }

    private fun isWebDidIdentifier(identifier: String, allowDevelopmentHosts: Boolean): Boolean {
        if (identifier.contains(':')) return false
        val lower = identifier.lowercase()
        val portSepIdx = lower.indexOf("%3a")
        if (portSepIdx >= 0) {
            val host = identifier.substring(0, portSepIdx)
            val port = identifier.substring(portSepIdx + 3)
            if (!allowDevelopmentHosts ||
                host != "localhost" ||
                port.isEmpty() ||
                !port.all { it in '0'..'9' } ||
                (port.length > 1 && port.startsWith('0'))
            ) {
                return false
            }
            val portNum = port.toIntOrNull() ?: return false
            return portNum in 1..65535
        }
        if (identifier.contains('%')) return false
        if (identifier == "localhost") return allowDevelopmentHosts
        return isHostname(identifier, allowDevelopmentHosts)
    }

    private fun isHostname(name: String, allowDevelopmentHosts: Boolean): Boolean {
        if (name.length > 253) return false
        val labels = name.split('.')
        if (labels.size < 2) return false
        for (label in labels) {
            if (label.isEmpty() ||
                label.length > 63 ||
                !label.all { (it in 'a'..'z') || (it in '0'..'9') || it == '-' } ||
                label.first() == '-' ||
                label.last() == '-'
            ) {
                return false
            }
        }
        val tld = labels.last()
        if (tld.first() in '0'..'9') return false
        if (tld in RESERVED_TLDS) return false
        if (tld == "test" && !allowDevelopmentHosts) return false
        return true
    }

    /**
     * Splits `did` or `did#fragment`, validating both parts.
     */
    fun splitDidReference(
        value: String,
        allowDevelopmentHosts: Boolean = false,
    ): Pair<String, String?>? {
        val hashIdx = value.indexOf('#')
        return if (hashIdx >= 0) {
            val did = value.substring(0, hashIdx)
            val fragment = value.substring(hashIdx + 1)
            if (isDid(did, allowDevelopmentHosts) && isFragment(fragment)) {
                did to fragment
            } else {
                null
            }
        } else if (isDid(value, allowDevelopmentHosts)) {
            value to null
        } else {
            null
        }
    }

    fun isFragment(value: String): Boolean {
        val bytes = value.encodeToByteArray()
        return bytes.isNotEmpty() &&
            bytes.size <= MAXIMUM_FRAGMENT_BYTES &&
            bytes.all { b ->
                val c = b.toInt() and 0xFF
                (c in 'a'.code..'z'.code) ||
                    (c in 'A'.code..'Z'.code) ||
                    (c in '0'.code..'9'.code) ||
                    c == '.'.code || c == '_'.code || c == '~'.code ||
                    c == ':'.code || c == '%'.code || c == '-'.code
            }
    }

    fun isKeyId(value: String): Boolean =
        value.startsWith('#') && isFragment(value.substring(1))

    fun isNsid(value: String): Boolean {
        if (value.length > MAXIMUM_NSID_BYTES || value.any { it.code > 0x7F }) {
            return false
        }
        val segments = value.split('.')
        if (segments.size < 3) return false
        for (i in 0 until segments.lastIndex) {
            val seg = segments[i]
            if (seg.isEmpty() ||
                seg.length > 63 ||
                !seg.all { (it in 'a'..'z') || (it in 'A'..'Z') || (it in '0'..'9') || it == '-' } ||
                seg.first() == '-' ||
                seg.last() == '-'
            ) {
                return false
            }
            if (i == 0 && seg.first() in '0'..'9') {
                return false
            }
        }
        val name = segments.last()
        return name.isNotEmpty() &&
            name.length <= 63 &&
            name.all { (it in 'a'..'z') || (it in 'A'..'Z') || (it in '0'..'9') } &&
            name.first() !in '0'..'9'
    }

    fun isPrintableAscii(value: String, maximumBytes: Int): Boolean {
        val bytes = value.encodeToByteArray()
        return bytes.isNotEmpty() &&
            bytes.size <= maximumBytes &&
            bytes.all { b -> (b.toInt() and 0xFF) in 0x21..0x7E }
    }
}
