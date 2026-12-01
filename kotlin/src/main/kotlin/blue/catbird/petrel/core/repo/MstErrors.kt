package blue.catbird.petrel.core.repo

import blue.catbird.petrel.core.cbor.CidV1

/** Failure while reading or editing a Merkle Search Tree. */
sealed class MstException(message: String) : IllegalArgumentException(message)

/**
 * A node the operation needs is not in the supplied block set. On a partial block set
 * (a proof or a commit diff) this means "not proven", never "absent".
 */
class MstBlockMissingException(val cid: CidV1) : MstException("MST node block $cid is not in the supplied block set")

/** A node violates the MST encoding or canonical structure rules. */
class MstStructureException(message: String) : MstException(message)

/** An edit names a key that is absent (delete/update) or already present (add). */
class MstKeyException(message: String) : MstException(message)

/** Repository paths (`collection/rkey`) accepted as MST keys, as in the reference implementation. */
internal object MstKeys {
    const val MAX_KEY_BYTES = 1024

    fun requireValid(key: String) {
        if (!isValid(key)) throw MstKeyException("Invalid MST key: ${key.take(80)}")
    }

    fun isValid(key: String): Boolean {
        if (key.isEmpty() || key.length > MAX_KEY_BYTES) return false
        val slash = key.indexOf('/')
        if (slash <= 0 || slash == key.length - 1 || key.indexOf('/', slash + 1) != -1) return false
        return key.all { it == '/' || it.isLetterOrDigitAscii() || it in "_~-:." }
    }

    private fun Char.isLetterOrDigitAscii(): Boolean = this in 'a'..'z' || this in 'A'..'Z' || this in '0'..'9'

    /** Length of the shared prefix in UTF-8 bytes, the unit MST `p` fields count. */
    fun commonPrefixLength(a: String, b: String): Int {
        val ab = a.toByteArray(Charsets.UTF_8)
        val bb = b.toByteArray(Charsets.UTF_8)
        var i = 0
        while (i < minOf(ab.size, bb.size) && ab[i] == bb[i]) i++
        return i
    }
}
