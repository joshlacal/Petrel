package blue.catbird.petrel.benchmark

import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import kotlinx.benchmark.Benchmark
import kotlinx.benchmark.BenchmarkMode
import kotlinx.benchmark.BenchmarkTimeUnit
import kotlinx.benchmark.Mode
import kotlinx.benchmark.OutputTimeUnit
import kotlinx.benchmark.Scope
import kotlinx.benchmark.Setup
import kotlinx.benchmark.State

@State(Scope.Thread)
@BenchmarkMode(Mode.AverageTime)
@OutputTimeUnit(BenchmarkTimeUnit.MICROSECONDS)
open class K256VerificationBenchmark {
    private lateinit var publicKey: ATProtoCrypto.PublicKey
    private lateinit var signature: ByteArray
    private val message = ByteArray(233) { (it * 17 + 5).toByte() }

    @Setup
    fun setup() {
        val key = ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.K256, ByteArray(32) { (it + 1).toByte() })
        publicKey = key.publicKey
        signature = key.sign(message)
        check(publicKey.verify(message, signature))
    }

    @Benchmark
    fun verify(): Boolean = publicKey.verify(message, signature)
}
