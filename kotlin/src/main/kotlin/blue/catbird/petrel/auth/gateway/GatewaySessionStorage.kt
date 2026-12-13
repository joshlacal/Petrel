package blue.catbird.petrel.auth.gateway

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * Persistent storage for confidential-gateway session IDs and staged progressive
 * scope-upgrade records, keyed by DID.
 *
 * Mirrors the iOS `KeychainStorage` methods that back [ConfidentialGatewayStrategy]:
 *   - `saveGatewaySession(_:for:)`
 *   - `getGatewaySession(for:)`
 *   - `deleteGatewaySession(for:)`
 *   - `compareAndSwapGatewaySession(expectedOldSession:newSession:for:)`
 *   - `savePendingGatewayUpgradeData(_:for:)`
 *   - `getPendingGatewayUpgradeData(for:)`
 *   - `deletePendingGatewayUpgradeData(for:)`
 *
 * Android implementations should back this with Android Keystore-encrypted preferences
 * so the session UUID and staged candidate session are encrypted at rest.
 */
interface GatewaySessionStorage {
    /** Save the gateway session id for the given DID (overwrites any existing value). */
    suspend fun saveSession(did: String, sessionId: String)

    /** Retrieve the gateway session id for the given DID, or null if none exists. */
    suspend fun getSession(did: String): String?

    /** Remove the gateway session id for the given DID. Idempotent. */
    suspend fun deleteSession(did: String)

    /** Return every DID that currently has a stored gateway session. */
    suspend fun getAllDids(): List<String>

    /**
     * Atomically replaces the stored gateway session for [did] with [newSession]
     * only when the currently stored session equals [expectedOldSession] (or is already [newSession]).
     */
    suspend fun compareAndSwapSession(
        did: String,
        expectedOldSession: String,
        newSession: String,
    ): Boolean {
        val current = getSession(did)
        if (current == newSession) {
            return true
        }
        if (current != expectedOldSession) {
            return false
        }
        saveSession(did, newSession)
        return true
    }

    /** Persist serialized progressive scope-upgrade state for [did]. */
    suspend fun savePendingUpgradeData(did: String, data: String) {}

    /** Read serialized progressive scope-upgrade state for [did], or null if none exists. */
    suspend fun getPendingUpgradeData(did: String): String? = null

    /** Delete any serialized progressive scope-upgrade state for [did]. Idempotent. */
    suspend fun deletePendingUpgradeData(did: String) {}
}

/**
 * Tracks which account is "current" across the SDK — the analogue of iOS's
 * `AccountManaging.getCurrentAccount()` / `setCurrentAccount(did:)`.
 *
 * Android apps typically back this with encrypted storage so the
 * selection survives process death.
 */
interface CurrentAccount {
    suspend fun getCurrentDid(): String?
    suspend fun setCurrentDid(did: String?)
}

/**
 * In-memory reference implementation of both [GatewaySessionStorage] and
 * [CurrentAccount]. Intended for tests and for clients that don't need
 * persistence. NOT suitable for production use — sessions are lost on
 * process restart.
 */
class InMemoryGatewaySessionStorage : GatewaySessionStorage, CurrentAccount {
    private val mutex = Mutex()
    private val sessions = mutableMapOf<String, String>()
    private val pendingUpgrades = mutableMapOf<String, String>()
    private var currentDid: String? = null

    override suspend fun saveSession(did: String, sessionId: String) = mutex.withLock {
        sessions[did] = sessionId
    }

    override suspend fun getSession(did: String): String? = mutex.withLock {
        sessions[did]
    }

    override suspend fun deleteSession(did: String) = mutex.withLock {
        sessions.remove(did)
        Unit
    }

    override suspend fun getAllDids(): List<String> = mutex.withLock {
        sessions.keys.toList()
    }

    override suspend fun compareAndSwapSession(
        did: String,
        expectedOldSession: String,
        newSession: String,
    ): Boolean = mutex.withLock {
        val current = sessions[did]
        when (current) {
            newSession -> true
            expectedOldSession -> {
                sessions[did] = newSession
                true
            }
            else -> false
        }
    }

    override suspend fun savePendingUpgradeData(did: String, data: String) = mutex.withLock {
        pendingUpgrades[did] = data
    }

    override suspend fun getPendingUpgradeData(did: String): String? = mutex.withLock {
        pendingUpgrades[did]
    }

    override suspend fun deletePendingUpgradeData(did: String) = mutex.withLock {
        pendingUpgrades.remove(did)
        Unit
    }

    override suspend fun getCurrentDid(): String? = mutex.withLock { currentDid }

    override suspend fun setCurrentDid(did: String?) = mutex.withLock {
        currentDid = did
    }
}
