package blue.catbird.petrel.core.crypto

import fr.acinq.secp256k1.Secp256k1

/**
 * Thrown when a K-256 (secp256k1) private-key operation needs bitcoin-core libsecp256k1 and
 * the native library cannot be loaded. Petrel never falls back to software arithmetic for
 * private keys. Verification, key decoding and application-managed signers keep working.
 */
class NativeSecp256k1UnavailableException internal constructor(
    message: String,
    cause: Throwable?,
) : IllegalStateException(message, cause)

/** Loads libsecp256k1 once and reports a missing native library as a typed error. */
internal object Secp256k1Native {
    private const val VERSION = "0.24.0"
    internal const val JVM_ARTIFACT = "fr.acinq.secp256k1:secp256k1-kmp-jni-jvm-{linux,darwin,mingw}:$VERSION"
    internal const val ANDROID_ARTIFACT = "fr.acinq.secp256k1:secp256k1-kmp-jni-android:$VERSION"

    private val defaultLoader: () -> Secp256k1 = { Secp256k1.get() }

    @Volatile
    private var loader: () -> Secp256k1 = defaultLoader

    @Volatile
    private var loaded: Secp256k1? = null

    fun get(): Secp256k1 {
        loaded?.let { return it }
        synchronized(this) {
            loaded?.let { return it }
            val instance = try {
                loader()
            } catch (error: Exception) {
                throw unavailable(error)
            } catch (error: LinkageError) {
                throw unavailable(error)
            }
            loaded = instance
            return instance
        }
    }

    private fun unavailable(cause: Throwable) = NativeSecp256k1UnavailableException(
        "K-256 (secp256k1) private-key operations require the native libsecp256k1 library, which could not be " +
            "loaded (${cause.javaClass.simpleName}: ${cause.message}). Add $JVM_ARTIFACT on desktop or server JVMs " +
            "(bundles Linux x86_64/aarch64, macOS x86_64/arm64 and Windows x86_64) or $ANDROID_ARTIFACT on Android. " +
            "Petrel does not fall back to software signing.",
        cause,
    )

    /** Test seam: replaces the loader and drops any cached instance. */
    internal fun replaceLoaderForTesting(replacement: () -> Secp256k1) {
        synchronized(this) {
            loader = replacement
            loaded = null
        }
    }

    internal fun resetLoaderForTesting() = replaceLoaderForTesting(defaultLoader)
}
