package blue.catbird.petrel.auth.space

import java.security.MessageDigest

/**
 * ATProto Spaces LtHash (`SpaceSetHash`): 1,024 little-endian 16-bit lanes summed modulo `2^16`
 * from 2,048-byte BLAKE3 XOF hashes of `"$path/$cid"`, finalized with `SHA-256` over the 2,048-byte
 * little-endian state.
 */
class SpaceSetHash {
    private val lanes = IntArray(LANE_COUNT)

    fun add(path: String, cid: String) {
        addElement("$path/$cid".encodeToByteArray())
    }

    fun remove(path: String, cid: String) {
        removeElement("$path/$cid".encodeToByteArray())
    }

    fun addElement(input: ByteArray) {
        applyElement(input, subtract = false)
    }

    fun removeElement(input: ByteArray) {
        applyElement(input, subtract = true)
    }

    /**
     * Computes the 32-byte `SHA-256` commitment digest over the 2,048-byte little-endian lane array.
     */
    fun digest(): ByteArray {
        val raw = ByteArray(STATE_BYTES)
        for (i in 0 until LANE_COUNT) {
            val v = lanes[i]
            raw[i * 2] = (v and 0xFF).toByte()
            raw[i * 2 + 1] = ((v ushr 8) and 0xFF).toByte()
        }
        return MessageDigest.getInstance("SHA-256").digest(raw)
    }

    fun copy(): SpaceSetHash {
        val out = SpaceSetHash()
        System.arraycopy(lanes, 0, out.lanes, 0, LANE_COUNT)
        return out
    }

    private fun applyElement(input: ByteArray, subtract: Boolean) {
        val xof = blake3Xof(input, STATE_BYTES)
        if (subtract) {
            for (i in 0 until LANE_COUNT) {
                val lane = (xof[i * 2].toInt() and 0xFF) or ((xof[i * 2 + 1].toInt() and 0xFF) shl 8)
                lanes[i] = (lanes[i] - lane) and 0xFFFF
            }
        } else {
            for (i in 0 until LANE_COUNT) {
                val lane = (xof[i * 2].toInt() and 0xFF) or ((xof[i * 2 + 1].toInt() and 0xFF) shl 8)
                lanes[i] = (lanes[i] + lane) and 0xFFFF
            }
        }
    }

    companion object {
        const val LANE_COUNT: Int = 1024
        const val STATE_BYTES: Int = 2048

        /** Computes the 2,048-byte BLAKE3 XOF output for a single element key. */
        fun elementHash(input: ByteArray): ByteArray = blake3Xof(input, STATE_BYTES)

        fun elementHash(path: String, cid: String): ByteArray =
            blake3Xof("$path/$cid".encodeToByteArray(), STATE_BYTES)

        // Pure-Kotlin standard BLAKE3 (unkeyed mode + arbitrary-length XOF)
        private const val BLOCK_LEN = 64
        private const val CHUNK_LEN = 1024

        private const val FLAG_CHUNK_START = 1 shl 0
        private const val FLAG_CHUNK_END = 1 shl 1
        private const val FLAG_PARENT = 1 shl 2
        private const val FLAG_ROOT = 1 shl 3

        private val IV = intArrayOf(
            0x6A09E667,
            0xBB67AE85.toInt(),
            0x3C6EF372,
            0xA54FF53A.toInt(),
            0x510E527F,
            0x9B05688C.toInt(),
            0x1F83D9AB,
            0x5BE0CD19,
        )

        private val MSG_PERMUTATION = intArrayOf(2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8)

        internal fun blake3Xof(input: ByteArray, outputLen: Int): ByteArray {
            val hasher = Blake3Hasher()
            hasher.update(input)
            return hasher.finalize(outputLen)
        }

        private fun g(state: IntArray, a: Int, b: Int, c: Int, d: Int, mx: Int, my: Int) {
            state[a] = state[a] + state[b] + mx
            state[d] = Integer.rotateRight(state[d] xor state[a], 16)
            state[c] = state[c] + state[d]
            state[b] = Integer.rotateRight(state[b] xor state[c], 12)
            state[a] = state[a] + state[b] + my
            state[d] = Integer.rotateRight(state[d] xor state[a], 8)
            state[c] = state[c] + state[d]
            state[b] = Integer.rotateRight(state[b] xor state[c], 7)
        }

        private fun round(state: IntArray, m: IntArray) {
            g(state, 0, 4, 8, 12, m[0], m[1])
            g(state, 1, 5, 9, 13, m[2], m[3])
            g(state, 2, 6, 10, 14, m[4], m[5])
            g(state, 3, 7, 11, 15, m[6], m[7])

            g(state, 0, 5, 10, 15, m[8], m[9])
            g(state, 1, 6, 11, 12, m[10], m[11])
            g(state, 2, 7, 8, 13, m[12], m[13])
            g(state, 3, 4, 9, 14, m[14], m[15])
        }

        private fun permute(m: IntArray) {
            val copy = m.copyOf()
            for (i in 0 until 16) {
                m[i] = copy[MSG_PERMUTATION[i]]
            }
        }

        private fun compress(
            chainingValue: IntArray,
            blockWords: IntArray,
            counter: Long,
            blockLen: Int,
            flags: Int,
        ): IntArray {
            val state = intArrayOf(
                chainingValue[0], chainingValue[1], chainingValue[2], chainingValue[3],
                chainingValue[4], chainingValue[5], chainingValue[6], chainingValue[7],
                IV[0], IV[1], IV[2], IV[3],
                counter.toInt(), (counter ushr 32).toInt(), blockLen, flags,
            )
            val m = blockWords.copyOf()
            round(state, m); permute(m)
            round(state, m); permute(m)
            round(state, m); permute(m)
            round(state, m); permute(m)
            round(state, m); permute(m)
            round(state, m); permute(m)
            round(state, m)
            for (i in 0 until 8) {
                state[i] = state[i] xor state[i + 8]
                state[i + 8] = state[i + 8] xor chainingValue[i]
            }
            return state
        }

        private fun wordsFromLeBytes(bytes: ByteArray, offset: Int = 0): IntArray {
            val words = IntArray(16)
            for (i in 0 until 16) {
                val base = offset + i * 4
                words[i] = (bytes[base].toInt() and 0xFF) or
                    ((bytes[base + 1].toInt() and 0xFF) shl 8) or
                    ((bytes[base + 2].toInt() and 0xFF) shl 16) or
                    ((bytes[base + 3].toInt() and 0xFF) shl 24)
            }
            return words
        }

        private class Output(
            val inputChainingValue: IntArray,
            val blockWords: IntArray,
            val counter: Long,
            val blockLen: Int,
            val flags: Int,
        ) {
            fun chainingValue(): IntArray =
                compress(inputChainingValue, blockWords, counter, blockLen, flags).copyOf(8)

            fun rootOutputBytes(outLen: Int): ByteArray {
                val out = ByteArray(outLen)
                var outOff = 0
                var outputBlockCounter = 0L
                while (outOff < outLen) {
                    val words = compress(
                        inputChainingValue,
                        blockWords,
                        outputBlockCounter,
                        blockLen,
                        flags or FLAG_ROOT,
                    )
                    outputBlockCounter++
                    val take = minOf(64, outLen - outOff)
                    for (i in 0 until take) {
                        val word = words[i ushr 2]
                        out[outOff + i] = ((word ushr ((i and 3) * 8)) and 0xFF).toByte()
                    }
                    outOff += take
                }
                return out
            }
        }

        private class ChunkState(
            val keyWords: IntArray,
            val chunkCounter: Long,
        ) {
            var chainingValue: IntArray = keyWords.copyOf()
            val block = ByteArray(BLOCK_LEN)
            var blockLen: Int = 0
            var blocksCompressed: Int = 0

            fun len(): Int = BLOCK_LEN * blocksCompressed + blockLen

            private fun startFlag(): Int = if (blocksCompressed == 0) FLAG_CHUNK_START else 0

            fun update(input: ByteArray, start: Int, count: Int) {
                var off = start
                var rem = count
                while (rem > 0) {
                    if (blockLen == BLOCK_LEN) {
                        val words = wordsFromLeBytes(block)
                        chainingValue = compress(
                            chainingValue,
                            words,
                            chunkCounter,
                            BLOCK_LEN,
                            startFlag(),
                        ).copyOf(8)
                        blocksCompressed++
                        block.fill(0)
                        blockLen = 0
                    }
                    val want = BLOCK_LEN - blockLen
                    val take = minOf(want, rem)
                    System.arraycopy(input, off, block, blockLen, take)
                    blockLen += take
                    off += take
                    rem -= take
                }
            }

            fun output(): Output {
                val words = wordsFromLeBytes(block)
                return Output(
                    inputChainingValue = chainingValue,
                    blockWords = words,
                    counter = chunkCounter,
                    blockLen = blockLen,
                    flags = startFlag() or FLAG_CHUNK_END,
                )
            }
        }

        private class Blake3Hasher {
            private val keyWords = IV.copyOf()
            private var chunkState = ChunkState(keyWords, 0L)
            private val cvStack = Array(54) { IntArray(8) }
            private var cvStackLen = 0

            private fun pushStack(cv: IntArray) {
                cvStack[cvStackLen++] = cv
            }

            private fun popStack(): IntArray = cvStack[--cvStackLen]

            private fun parentOutput(leftChildCv: IntArray, rightChildCv: IntArray): Output {
                val blockWords = IntArray(16)
                System.arraycopy(leftChildCv, 0, blockWords, 0, 8)
                System.arraycopy(rightChildCv, 0, blockWords, 8, 8)
                return Output(
                    inputChainingValue = keyWords,
                    blockWords = blockWords,
                    counter = 0L,
                    blockLen = BLOCK_LEN,
                    flags = FLAG_PARENT,
                )
            }

            private fun addChunkChainingValue(firstCv: IntArray, totalChunksInit: Long) {
                var newCv = firstCv
                var totalChunks = totalChunksInit
                while ((totalChunks and 1L) == 0L) {
                    newCv = parentOutput(popStack(), newCv).chainingValue()
                    totalChunks = totalChunks ushr 1
                }
                pushStack(newCv)
            }

            fun update(input: ByteArray) {
                var off = 0
                var rem = input.size
                while (rem > 0) {
                    if (chunkState.len() == CHUNK_LEN) {
                        val chunkCv = chunkState.output().chainingValue()
                        val totalChunks = chunkState.chunkCounter + 1L
                        addChunkChainingValue(chunkCv, totalChunks)
                        chunkState = ChunkState(keyWords, totalChunks)
                    }
                    val want = CHUNK_LEN - chunkState.len()
                    val take = minOf(want, rem)
                    chunkState.update(input, off, take)
                    off += take
                    rem -= take
                }
            }

            fun finalize(outLen: Int): ByteArray {
                var output = chunkState.output()
                var parentNodesRemaining = cvStackLen
                while (parentNodesRemaining > 0) {
                    parentNodesRemaining--
                    output = parentOutput(cvStack[parentNodesRemaining], output.chainingValue())
                }
                return output.rootOutputBytes(outLen)
            }
        }
    }
}
