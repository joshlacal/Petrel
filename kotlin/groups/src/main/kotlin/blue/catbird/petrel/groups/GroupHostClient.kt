package blue.catbird.petrel.groups

import blue.catbird.petrel.auth.dpop.DpopProof
import blue.catbird.petrel.auth.dpop.DpopSigner
import blue.catbird.petrel.auth.oauth.AuthenticationService
import blue.catbird.petrel.auth.oauth.OAuthAccount
import blue.catbird.petrel.auth.oauth.OAuthCallbackOutcome
import blue.catbird.petrel.auth.oauth.OAuthClient
import blue.catbird.petrel.auth.oauth.OAuthSession
import blue.catbird.petrel.auth.oauth.OAuthStartOptions
import blue.catbird.petrel.auth.oauth.PendingOAuthFlow
import blue.catbird.petrel.auth.service.HexCodec
import blue.catbird.petrel.auth.service.JwtBase64Url
import blue.catbird.petrel.auth.service.ServiceAuthSyntax
import blue.catbird.petrel.auth.service.StrictJson
import blue.catbird.petrel.auth.service.getServiceAuthToken
import blue.catbird.petrel.auth.service.setServiceProxy
import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.types.ATIdentifier
import blue.catbird.petrel.core.types.ATProtocolDate
import blue.catbird.petrel.core.types.ATProtocolURI
import blue.catbird.petrel.core.types.CID
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.Handle
import blue.catbird.petrel.core.types.NSID
import blue.catbird.petrel.core.types.SpaceRef
import blue.catbird.petrel.core.types.URI
import blue.catbird.petrel.generated.OrgAtgrpCancelJoinRequestInput
import blue.catbird.petrel.generated.OrgAtgrpDefsJoinRequest
import blue.catbird.petrel.generated.OrgAtgrpDenyJoinRequestInput
import blue.catbird.petrel.generated.OrgAtgrpInternalDefsAccountRef
import blue.catbird.petrel.generated.OrgAtgrpInternalDefsCollectionRef
import blue.catbird.petrel.generated.OrgAtgrpInternalDefsGroupViewBasic
import blue.catbird.petrel.generated.OrgAtgrpInternalDefsGroupViewDetailed
import blue.catbird.petrel.generated.OrgAtgrpInternalDefsJoinPolicy
import blue.catbird.petrel.generated.OrgAtgrpInternalDefsMemberView
import blue.catbird.petrel.generated.OrgAtgrpInternalDefsRoleBinding
import blue.catbird.petrel.generated.OrgAtgrpInternalDefsRoleView
import blue.catbird.petrel.generated.OrgAtgrpInternalDefsSpaceView
import blue.catbird.petrel.generated.OrgAtgrpLeaveGroupInput
import blue.catbird.petrel.generated.OrgAtgrpListJoinRequestsOutput
import blue.catbird.petrel.generated.OrgAtgrpRequestJoinInput
import blue.catbird.petrel.generated.OrgAtgrpRequestJoinOutput
import blue.catbird.petrel.identity.DidResolver
import blue.catbird.petrel.network.InternalPetrelApi
import blue.catbird.petrel.network.NetworkOrigin
import blue.catbird.petrel.network.PublicNetworkHttpClient
import blue.catbird.petrel.network.SsrfHostPolicy
import blue.catbird.petrel.oauth.scopes.ScopeSet
import io.ktor.client.HttpClient
import io.ktor.client.request.header
import io.ktor.client.request.preparePost
import io.ktor.client.request.setBody
import io.ktor.client.statement.HttpResponse
import io.ktor.client.statement.bodyAsChannel
import io.ktor.http.HttpHeaders
import io.ktor.utils.io.readAvailable
import java.io.ByteArrayOutputStream
import java.security.SecureRandom
import java.time.Instant
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.delay
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/**
 * Input parameters for [GroupHostClient.provisionGroup].
 */
data class ProvisionGroupRequest(
    val handle: Handle,
    val displayName: String,
    val scope: String,
    val description: String? = null,
    val joinPolicy: OrgAtgrpInternalDefsJoinPolicy? = null,
    val metaPublicRead: Boolean? = null,
    val stewards: List<DID>? = null,
)

/**
 * Result of [GroupHostClient.provisionGroup] after DID-document `#atproto_pds` confirmation and
 * OAuth session adoption.
 */
data class ProvisionedGroup(
    val did: DID,
    val meta: SpaceRef,
    val members: SpaceRef,
    val session: OAuthSession,
    val account: OAuthAccount,
)

/**
 * Output of `org.atgrp.internal.getGroup`.
 */
@Serializable
data class GroupHostGetGroupOutput(
    val group: OrgAtgrpInternalDefsGroupViewDetailed,
    val roles: List<OrgAtgrpInternalDefsRoleView>? = null,
    val bindings: List<OrgAtgrpInternalDefsRoleBinding>? = null,
    val spaces: List<OrgAtgrpInternalDefsSpaceView>? = null,
    val joinRequests: List<OrgAtgrpDefsJoinRequest>? = null,
)

/**
 * Output of `org.atgrp.internal.getActorGroups`.
 */
@Serializable
data class GroupHostActorGroupsPage(
    val cursor: String? = null,
    val groups: List<OrgAtgrpInternalDefsGroupViewBasic>,
)

/**
 * Output of `org.atgrp.internal.listMembers`.
 */
@Serializable
data class GroupHostMembersPage(
    val cursor: String? = null,
    val members: List<OrgAtgrpInternalDefsMemberView>,
)

/**
 * Record entry returned by `org.atgrp.internal.listSpaceRecords`.
 */
@Serializable
data class GroupHostSpaceRecord(
    val uri: String,
    val cid: CID,
    val repo: DID,
    val value: JsonElement,
    val createdAt: ATProtocolDate,
)

/**
 * Output of `org.atgrp.internal.listSpaceRecords`.
 */
@Serializable
data class GroupHostSpaceRecordsPage(
    val records: List<GroupHostSpaceRecord>,
    val cursor: String? = null,
)

/**
 * Output of `org.atgrp.internal.getGroupAuth`.
 * Raw [accessJwt] is omitted from [toString].
 */
@Serializable
data class GroupHostGroupAuthOutput(
    val did: DID,
    val accessJwt: String,
    val pds: URI,
    val collections: List<OrgAtgrpInternalDefsCollectionRef>,
    val expiresAt: ATProtocolDate,
    val scope: String? = null,
    val repoCollections: List<OrgAtgrpInternalDefsCollectionRef>? = null,
) {
    override fun toString(): String =
        "GroupHostGroupAuthOutput(did=$did, pds=$pds, expiresAt=$expiresAt, scope=$scope)"
}

/**
 * Client for interacting with an Atmosphere Groups (`group-host` / `org.atgrp.*`) host:
 * - [provisionGroup]: dual-authenticated app provisioning with mandatory DID-document `#atproto_pds`
 *   verification (with retry backoff) before adopting the OAuth session
 * - [startSignInAsGroup] / [completeSignInAsGroup]: group-account OAuth sign-in preserving `member`
 *   and validating `group-host` split-scope coverage (`separate_management` + `authority=self`)
 * - [createFounderAdmission]: minting founder admission JWTs for `org.atgrp.internal.redeemAdmission`
 * - `#atgrp` service-proxy helpers for group host queries and public `org.atgrp.*` endpoints
 */
@OptIn(InternalPetrelApi::class)
class GroupHostClient(
    val hostDid: DID,
    hostUrl: String,
    private val didResolver: DidResolver = DidResolver(),
    httpClient: HttpClient? = null,
    private val allowDevelopmentHosts: Boolean = false,
    private val pdsVerificationBackoffMillis: LongArray = DEFAULT_PDS_VERIFICATION_BACKOFF_MILLIS,
    private val delayMillis: suspend (Long) -> Unit = { ms -> if (ms > 0L) delay(ms) },
    private val clockEpochSeconds: () -> Long = { Instant.now().epochSecond },
) {
    private val configuredHttpClient: HttpClient? = httpClient?.let(PublicNetworkHttpClient::withoutRedirects)
    private val defaultHttpClient: HttpClient by lazy {
        PublicNetworkHttpClient.create(
            allowDevelopmentLoopback = allowDevelopmentHosts,
            followRedirects = false,
        )
    }
    val hostOrigin: String = DpopProof.canonicalOrigin(hostUrl, allowFragment = false)
        ?: throw GroupHostException.InvalidConfiguration("Invalid group-host origin URL: $hostUrl")

    /** Canonical `atproto-proxy` service reference for this host (`<hostDid>#atgrp`). */
    val atgrpProxyRef: String = "${hostDid.value}#$ATGRP_SERVICE_FRAGMENT"

    init {
        val parsedOrigin = NetworkOrigin.parse(hostOrigin)
            ?: throw GroupHostException.InvalidConfiguration("Invalid group-host origin URL: $hostUrl")
        val allowLoopback = allowDevelopmentHosts && parsedOrigin.isLoopback
        if (!parsedOrigin.isSecure && !allowLoopback) {
            throw GroupHostException.InvalidConfiguration("Group host URL must use HTTPS unless allowDevelopmentHosts=true")
        }
        if (SsrfHostPolicy.isBlockedTargetHost(parsedOrigin.host, allowLoopback = allowLoopback)) {
            throw GroupHostException.InvalidConfiguration("Group host URL targets a disallowed network address: $hostOrigin")
        }
    }

    /**
     * Configures [client] so all `org.atgrp.*` XRPC requests automatically attach
     * `atproto-proxy: <hostDid>#atgrp`.
     */
    fun configureAtgrpProxy(client: ATProtoClient) {
        client.setServiceProxy(atgrpProxyRef, "org.atgrp")
    }

    // -----------------------------------------------------------------------
    // Dual-Authenticated Provisioning (`org.atgrp.internal.provisionGroup`)
    // -----------------------------------------------------------------------

    /**
     * Provisions a new group on this host on behalf of the founder authenticated in [founderClient]
     * and adopts the returned DPoP-bound group OAuth session into [appOAuthClient] (or
     * [appAuthService] when provided).
     *
     * Security guarantees:
     * 1. Acquires a founder service-auth JWT via `founderClient.getServiceAuthToken(aud = "<hostDid>#atgrp", lxm = "org.atgrp.internal.provisionGroup")`.
     * 2. Authenticates the app with an ephemeral P-256 DPoP proof (NO `ath`) and, for confidential
     *    clients, a fresh `client_assertion` per attempt (retried automatically on `use_dpop_nonce`
     *    with both a fresh `jti` and a fresh client assertion). Public clients omit assertion fields.
     * 3. **Mandatory DID-document `#atproto_pds` check** with retry backoff (~5.5s default) BEFORE
     *    adopting the returned OAuth session. On mismatch or resolution failure, revokes the
     *    returned token best-effort, deletes the ephemeral DPoP key, and fails closed.
     */
    suspend fun provisionGroup(
        founderClient: ATProtoClient,
        appOAuthClient: OAuthClient,
        request: ProvisionGroupRequest,
        appAuthService: AuthenticationService? = null,
        setAsCurrent: Boolean = true,
    ): ProvisionedGroup {
        val parsedScope = runCatching { ScopeSet.parse(request.scope) }.getOrNull()
            ?: throw GroupHostException.InvalidScope("Malformed OAuth scope string")
        if (!parsedScope.includesAtproto()) {
            throw GroupHostException.InvalidScope("Provisioning scope must include 'atproto'")
        }

        val founderServiceAuth = founderClient.getServiceAuthToken(
            audience = atgrpProxyRef,
            lexiconMethod = PROVISION_GROUP_NSID,
            nowEpochSeconds = clockEpochSeconds(),
        )

        val ephemeralKey = appOAuthClient.createEphemeralDpopKey()
        val endpointUrl = "$hostOrigin/xrpc/$PROVISION_GROUP_NSID"

        var adopted = false
        var rawSessionBytesForRevoke: ByteArray? = null
        try {
            val (response, bodyBytes) = appOAuthClient.executeDpopProtectedPost(
                key = ephemeralKey,
                targetUrl = endpointUrl,
                assertionAudience = hostOrigin,
                extraHeaders = mapOf(
                    HttpHeaders.Authorization to founderServiceAuth.bearerAuthorizationHeader(),
                ),
            ) { auth ->
                val wireInput = WireProvisionGroupInput(
                    handle = request.handle,
                    displayName = request.displayName,
                    description = request.description,
                    joinPolicy = request.joinPolicy,
                    metaPublicRead = request.metaPublicRead,
                    stewards = request.stewards?.map { OrgAtgrpInternalDefsAccountRef(did = it) },
                    scope = parsedScope.scopeString(),
                    clientId = auth.clientId,
                    clientAssertionType = auth.clientAssertionType,
                    clientAssertion = auth.clientAssertion,
                )
                WIRE_JSON.encodeToString(WireProvisionGroupInput.serializer(), wireInput)
            }

            if (response.status.value !in 200..299) {
                throw GroupHostException.classifyHttpError(
                    statusCode = response.status.value,
                    body = runCatching { bodyBytes.decodeToString() }.getOrNull(),
                )
            }

            val output = try {
                StrictJson.decode(bodyBytes, WireProvisionGroupOutput.serializer()).first
            } catch (e: Exception) {
                throw GroupHostException.MalformedResponse(
                    "Invalid org.atgrp.internal.provisionGroup response: ${e.message}",
                    e,
                )
            }
            val sessionObj = output.session as? JsonObject
                ?: throw GroupHostException.MalformedResponse("provisionGroup 'session' must be a JSON object")
            val sessionBytes = WIRE_JSON.encodeToString(JsonObject.serializer(), sessionObj).encodeToByteArray()
            rawSessionBytesForRevoke = sessionBytes

            if (output.did.value == founderServiceAuth.issuer) {
                throw GroupHostException.MalformedResponse("provisionGroup returned founder DID as group DID")
            }

            // Mandatory DID document #atproto_pds check with retry backoff BEFORE adopting session!
            verifyGroupPdsBinding(output.did)

            val adoption = if (appAuthService != null) {
                appAuthService.adoptOAuthSession(
                    did = output.did.value,
                    pdsUrl = hostOrigin,
                    expectedIssuer = hostOrigin,
                    key = ephemeralKey,
                    tokenResponseBytes = sessionBytes,
                    handle = request.handle.value,
                    authorizationServer = null,
                    setAsCurrent = setAsCurrent,
                )
            } else {
                appOAuthClient.adoptOAuthSession(
                    did = output.did.value,
                    pdsUrl = hostOrigin,
                    expectedIssuer = hostOrigin,
                    key = ephemeralKey,
                    tokenResponseBytes = sessionBytes,
                    handle = request.handle.value,
                    authorizationServer = null,
                    setAsCurrent = setAsCurrent,
                )
            }
            adopted = true

            return ProvisionedGroup(
                did = output.did,
                meta = output.meta,
                members = output.members,
                session = adoption.session,
                account = adoption.account,
            )
        } catch (t: Throwable) {
            if (!adopted) {
                rawSessionBytesForRevoke?.let { tokenBytes ->
                    runCatching {
                        appOAuthClient.revokeTokenWithEphemeralKeyBestEffort(
                            key = ephemeralKey,
                            pdsUrl = hostOrigin,
                            tokenResponseBytes = tokenBytes,
                            expectedIssuer = hostOrigin,
                        )
                    }
                }
                runCatching { appOAuthClient.discardEphemeralDpopKey(ephemeralKey) }
            }
            throw t
        }
    }

    private suspend fun verifyGroupPdsBinding(groupDid: DID) {
        var lastObservedPds: String? = null
        var lastError: Throwable? = null
        val delays = if (pdsVerificationBackoffMillis.isEmpty()) longArrayOf(0L) else pdsVerificationBackoffMillis

        for (waitMs in delays) {
            if (waitMs > 0L) delayMillis(waitMs)
            try {
                val doc = didResolver.resolve(groupDid)
                val pds = doc.pdsEndpointOrNull(allowDevelopmentHosts = allowDevelopmentHosts)
                lastObservedPds = pds
                if (pds == hostOrigin) {
                    return
                }
            } catch (t: Throwable) {
                if (t is kotlin.coroutines.cancellation.CancellationException) throw t
                lastError = t
            }
        }
        throw GroupHostException.PdsVerificationFailed(
            groupDid = groupDid.value,
            expectedPds = hostOrigin,
            observedPds = lastObservedPds,
            cause = lastError,
        )
    }

    // -----------------------------------------------------------------------
    // Group OAuth Sign-In (`signInAsGroup`)
    // -----------------------------------------------------------------------

    /**
     * Starts an OAuth 2.1 authorization flow to sign in as a group account hosted on this host.
     *
     * When [groupIdentifier] (group DID or handle) is provided, starts an identifier-first flow
     * (or server-first with `login_hint` when [useHostDiscovery] is `true`); otherwise discovers
     * this group host directly.
     */
    suspend fun startSignInAsGroup(
        oauthClient: OAuthClient,
        groupIdentifier: String? = null,
        scope: String? = null,
        statePrefix: String? = null,
        useHostDiscovery: Boolean = true,
    ): PendingOAuthFlow {
        val options = OAuthStartOptions(scope = scope, statePrefix = statePrefix)
        return if (!useHostDiscovery && !groupIdentifier.isNullOrBlank()) {
            oauthClient.startAuthorizationForIdentifier(groupIdentifier, options)
        } else {
            oauthClient.startAuthorizationForServer(
                serverUrl = hostOrigin,
                loginHint = groupIdentifier?.takeIf { it.isNotBlank() },
                options = options,
            )
        }
    }

    /**
     * Completes a group-account OAuth callback, returning the verified session (including the
     * approving member's DID in `session.member` when returned by `group-host`).
     *
     * When [expectedScope] is supplied, checks that the granted scope covers [expectedScope]
     * against the group's DID — accepting `group-host`'s `separate_management` split and
     * `authority=self` → `<group-did>` resolution, and throwing
     * [GroupHostException.InsufficientGroupScope] if required permissions were withheld.
     */
    suspend fun completeSignInAsGroup(
        oauthClient: OAuthClient,
        callbackUrl: String,
        expectedScope: String? = null,
    ): OAuthCallbackOutcome {
        val wanted = expectedScope?.let {
            runCatching { ScopeSet.parse(it) }.getOrNull()
                ?: throw GroupHostException.InvalidScope("Malformed expected scope")
        }
        val outcome = oauthClient.completeAuthorization(callbackUrl)
        if (wanted != null) {
            val granted = ScopeSet.fromScopeString(outcome.session.scope)
            if (!granted.covers(wanted, subjectDid = outcome.session.did)) {
                // Best-effort revoke + clear persisted session/DPoP key so an under-scoped group
                // session is never left active in storage.
                runCatching { oauthClient.logout(outcome.session.did) }
                throw GroupHostException.InsufficientGroupScope(
                    requestedScope = expectedScope,
                    grantedScope = outcome.session.scope,
                )
            }
        }
        return outcome
    }

    // -----------------------------------------------------------------------
    // `#atgrp` Proxy Helpers (Internal & Public Group Host Endpoints)
    // -----------------------------------------------------------------------

    suspend fun getGroup(
        client: ATProtoClient,
        groupDid: DID,
    ): GroupHostGetGroupOutput = performProxiedGet(
        client = client,
        endpoint = "org.atgrp.internal.getGroup",
        queryParams = listOf("group" to groupDid.value),
    )

    suspend fun getActorGroups(
        client: ATProtoClient,
        actor: ATIdentifier,
        limit: Int? = null,
        cursor: String? = null,
    ): GroupHostActorGroupsPage = performProxiedGet(
        client = client,
        endpoint = "org.atgrp.internal.getActorGroups",
        queryParams = buildList {
            add("actor" to actor.toString())
            if (limit != null) add("limit" to limit.toString())
            if (cursor != null) add("cursor" to cursor)
        },
    )

    suspend fun listMembers(
        client: ATProtoClient,
        groupDid: DID,
        query: String? = null,
        limit: Int? = null,
        cursor: String? = null,
    ): GroupHostMembersPage = performProxiedGet(
        client = client,
        endpoint = "org.atgrp.internal.listMembers",
        queryParams = buildList {
            add("group" to groupDid.value)
            if (query != null) add("q" to query)
            if (limit != null) add("limit" to limit.toString())
            if (cursor != null) add("cursor" to cursor)
        },
    )

    suspend fun listSpaceRecords(
        client: ATProtoClient,
        groupDid: DID,
        space: SpaceRef,
        collection: NSID? = null,
        limit: Int? = null,
        cursor: String? = null,
        field: String? = null,
        equals: String? = null,
        uri: ATProtocolURI? = null,
    ): GroupHostSpaceRecordsPage = performProxiedGet(
        client = client,
        endpoint = "org.atgrp.internal.listSpaceRecords",
        queryParams = buildList {
            add("group" to groupDid.value)
            add("space" to space.value)
            if (collection != null) add("collection" to collection.value)
            if (limit != null) add("limit" to limit.toString())
            if (cursor != null) add("cursor" to cursor)
            if (field != null) add("field" to field)
            if (equals != null) add("equals" to equals)
            if (uri != null) add("uri" to uri.value)
        },
    )

    suspend fun redeemAdmission(
        client: ATProtoClient,
        admissionToken: String,
    ): DID {
        val output: WireRedeemAdmissionOutput = performProxiedPost(
            client = client,
            endpoint = REDEEM_ADMISSION_NSID,
            bodyJson = WIRE_JSON.encodeToString(
                WireRedeemAdmissionInput.serializer(),
                WireRedeemAdmissionInput(token = admissionToken),
            ),
        )
        return output.issuer
    }

    /**
     * Calls `org.atgrp.internal.getGroupAuth` directly against this group host using the caller's
     * personal service-auth JWT (`aud=<hostDid>#atgrp`, `lxm=org.atgrp.internal.getGroupAuth`)
     * AND a fresh DPoP proof bound to [dpopSigner] (NO `ath`), automatically retrying once on
     * `use_dpop_nonce` with a fresh `jti` and fresh service-auth token.
     */
    suspend fun getGroupAuth(
        memberClient: ATProtoClient,
        groupDid: DID,
        space: SpaceRef,
        dpopSigner: DpopSigner,
        httpClient: HttpClient? = null,
    ): GroupHostGroupAuthOutput {
        val targetUrl = "$hostOrigin/xrpc/$GET_GROUP_AUTH_NSID"
        val bodyJson = WIRE_JSON.encodeToString(
            WireGetGroupAuthInput.serializer(),
            WireGetGroupAuthInput(group = groupDid, space = space),
        )
        val perCallTransport = httpClient?.let(PublicNetworkHttpClient::withoutRedirects)
        val transport = perCallTransport ?: configuredHttpClient ?: defaultHttpClient

        try {
            var nonce: String? = null
            for (attempt in 0..1) {
                val serviceAuth = memberClient.getServiceAuthToken(
                    audience = atgrpProxyRef,
                    lexiconMethod = GET_GROUP_AUTH_NSID,
                    nowEpochSeconds = clockEpochSeconds(),
                )
                val dpopProof = DpopProof.create(
                    signer = dpopSigner,
                    method = "POST",
                    targetUrl = targetUrl,
                    nowEpochSeconds = clockEpochSeconds(),
                    accessToken = null,
                    nonce = nonce,
                )

                val (resp, bodyBytes) = try {
                    transport.preparePost(targetUrl) {
                        header(HttpHeaders.ContentType, "application/json")
                        header(HttpHeaders.Accept, "application/json")
                        header(HttpHeaders.Authorization, serviceAuth.bearerAuthorizationHeader())
                        header("DPoP", dpopProof)
                        setBody(bodyJson)
                    }.execute { it to readBoundedBytes(it, MAX_GROUP_AUTH_RESPONSE_BYTES) }
                } catch (e: CancellationException) {
                    throw e
                } catch (t: Throwable) {
                    throw GroupHostException.MalformedResponse("getGroupAuth transport failed: ${t.message}", t)
                }

                if (resp.status.value in 300..399) {
                    throw GroupHostException.MalformedResponse("Unexpected redirect HTTP ${resp.status.value} from $GET_GROUP_AUTH_NSID")
                }

                val updatedNonce = runCatching {
                    DpopProof.extractNonceHeader(resp.headers.getAll("DPoP-Nonce").orEmpty())
                }.getOrNull()
                if (attempt == 0 && updatedNonce != null && isUseDpopNonceChallenge(resp, bodyBytes)) {
                    nonce = updatedNonce
                    continue
                }

                if (resp.status.value !in 200..299) {
                    throw GroupHostException.classifyHttpError(
                        statusCode = resp.status.value,
                        body = runCatching { bodyBytes.decodeToString() }.getOrNull(),
                    )
                }

                val output = try {
                    StrictJson.decode(bodyBytes, GroupHostGroupAuthOutput.serializer()).first
                } catch (e: Exception) {
                    throw GroupHostException.MalformedResponse("Invalid $GET_GROUP_AUTH_NSID response: ${e.message}", e)
                }
                if (output.did != groupDid) {
                    throw GroupHostException.MalformedResponse(
                        "$GET_GROUP_AUTH_NSID returned DID '${output.did}' != requested '$groupDid'",
                    )
                }
                return output
            }
            error("unreachable")
        } finally {
            perCallTransport?.close()
        }
    }

    // Public `org.atgrp.*` endpoints routed through per-request `#atgrp` proxy (no global client mutation):

    suspend fun requestJoin(
        client: ATProtoClient,
        groupDid: DID,
        message: String? = null,
    ): OrgAtgrpRequestJoinOutput = performProxiedPost(
        client = client,
        endpoint = "org.atgrp.requestJoin",
        bodyJson = WIRE_JSON.encodeToString(
            OrgAtgrpRequestJoinInput.serializer(),
            OrgAtgrpRequestJoinInput(group = groupDid, message = message),
        ),
    )

    suspend fun cancelJoinRequest(client: ATProtoClient, groupDid: DID) {
        performProxiedPostUnit(
            client = client,
            endpoint = "org.atgrp.cancelJoinRequest",
            bodyJson = WIRE_JSON.encodeToString(
                OrgAtgrpCancelJoinRequestInput.serializer(),
                OrgAtgrpCancelJoinRequestInput(group = groupDid),
            ),
        )
    }

    suspend fun leaveGroup(client: ATProtoClient, groupDid: DID) {
        performProxiedPostUnit(
            client = client,
            endpoint = "org.atgrp.leaveGroup",
            bodyJson = WIRE_JSON.encodeToString(
                OrgAtgrpLeaveGroupInput.serializer(),
                OrgAtgrpLeaveGroupInput(group = groupDid),
            ),
        )
    }

    suspend fun listJoinRequests(
        client: ATProtoClient,
        groupDid: DID,
        limit: Int? = null,
        cursor: String? = null,
    ): OrgAtgrpListJoinRequestsOutput = performProxiedGet(
        client = client,
        endpoint = "org.atgrp.listJoinRequests",
        queryParams = buildList {
            add("group" to groupDid.value)
            if (limit != null) add("limit" to limit.toString())
            if (cursor != null) add("cursor" to cursor)
        },
    )

    suspend fun denyJoinRequest(client: ATProtoClient, groupDid: DID, member: DID) {
        performProxiedPostUnit(
            client = client,
            endpoint = "org.atgrp.denyJoinRequest",
            bodyJson = WIRE_JSON.encodeToString(
                OrgAtgrpDenyJoinRequestInput.serializer(),
                OrgAtgrpDenyJoinRequestInput(group = groupDid, member = member),
            ),
        )
    }

    private suspend inline fun <reified T> performProxiedGet(
        client: ATProtoClient,
        endpoint: String,
        queryParams: List<Pair<String, String>>,
    ): T {
        val resp = client.networkService.performRequest<T>(
            method = "GET",
            endpoint = endpoint,
            queryItems = queryParams,
            headers = mapOf(
                "Accept" to "application/json",
                "atproto-proxy" to atgrpProxyRef,
            ),
            body = null,
        )
        if (resp.responseCode !in 200..299) {
            throw GroupHostException.classifyHttpError(resp.responseCode, resp.errorBody)
        }
        return resp.data ?: throw GroupHostException.MalformedResponse("$endpoint returned empty payload")
    }

    private suspend inline fun <reified T> performProxiedPost(
        client: ATProtoClient,
        endpoint: String,
        bodyJson: String,
    ): T {
        val resp = client.networkService.performRequest<T>(
            method = "POST",
            endpoint = endpoint,
            queryItems = null,
            headers = mapOf(
                "Content-Type" to "application/json",
                "Accept" to "application/json",
                "atproto-proxy" to atgrpProxyRef,
            ),
            body = bodyJson,
        )
        if (resp.responseCode !in 200..299) {
            throw GroupHostException.classifyHttpError(resp.responseCode, resp.errorBody)
        }
        return resp.data ?: throw GroupHostException.MalformedResponse("$endpoint returned empty payload")
    }

    private suspend fun performProxiedPostUnit(
        client: ATProtoClient,
        endpoint: String,
        bodyJson: String,
    ) {
        val resp = client.networkService.performRequest<Unit>(
            method = "POST",
            endpoint = endpoint,
            queryItems = null,
            headers = mapOf(
                "Content-Type" to "application/json",
                "atproto-proxy" to atgrpProxyRef,
            ),
            body = bodyJson,
        )
        if (resp.responseCode !in 200..299) {
            throw GroupHostException.classifyHttpError(resp.responseCode, resp.errorBody)
        }
    }

    @Serializable
    private data class WireProvisionGroupInput(
        val handle: Handle,
        val displayName: String,
        val description: String? = null,
        val joinPolicy: OrgAtgrpInternalDefsJoinPolicy? = null,
        val metaPublicRead: Boolean? = null,
        val stewards: List<OrgAtgrpInternalDefsAccountRef>? = null,
        val scope: String,
        val clientId: String,
        val clientAssertionType: String? = null,
        val clientAssertion: String? = null,
    )

    @Serializable
    private data class WireProvisionGroupOutput(
        val did: DID,
        val meta: SpaceRef,
        val members: SpaceRef,
        val session: JsonElement,
    )

    @Serializable
    private data class WireRedeemAdmissionInput(
        val token: String,
    )

    @Serializable
    private data class WireRedeemAdmissionOutput(
        val issuer: DID,
    )

    @Serializable
    private data class WireGetGroupAuthInput(
        val group: DID,
        val space: SpaceRef,
    )

    @Serializable
    private data class FounderAdmissionHeader(
        val alg: String,
        val typ: String,
        val kid: String? = null,
    )

    @Serializable
    private data class FounderAdmissionClaims(
        val iss: String,
        val aud: String,
        val lxm: String,
        val sub: String,
        val iat: Long,
        val exp: Long,
        val jti: String,
    )

    companion object {
        const val ATGRP_SERVICE_FRAGMENT: String = "atgrp"
        const val PROVISION_GROUP_NSID: String = "org.atgrp.internal.provisionGroup"
        const val REDEEM_ADMISSION_NSID: String = "org.atgrp.internal.redeemAdmission"
        const val GET_GROUP_AUTH_NSID: String = "org.atgrp.internal.getGroupAuth"
        const val DEFAULT_ADMISSION_LIFETIME_SECS: Long = 60L
        const val MAX_ADMISSION_LIFETIME_SECS: Long = 60L
        private const val MAX_GROUP_AUTH_RESPONSE_BYTES: Int = 256 * 1024

        private fun isUseDpopNonceChallenge(response: HttpResponse, bodyBytes: ByteArray): Boolean {
            if (response.status.value != 400 && response.status.value != 401) return false
            if (DpopProof.wwwAuthenticateHasError(
                    response.headers.getAll(HttpHeaders.WWWAuthenticate).orEmpty(),
                    "use_dpop_nonce",
                )
            ) {
                return true
            }
            val bodyError = runCatching {
                val obj = WIRE_JSON.parseToJsonElement(bodyBytes.decodeToString()) as? JsonObject
                (obj?.get("error") as? JsonPrimitive)?.takeIf { it.isString }?.content
            }.getOrNull()
            return bodyError == "use_dpop_nonce"
        }

        private suspend fun readBoundedBytes(response: HttpResponse, maxBytes: Int): ByteArray {
            val declared = response.headers[HttpHeaders.ContentLength]?.toLongOrNull()
            if (declared != null && declared > maxBytes) {
                throw GroupHostException.MalformedResponse("Response size $declared exceeds limit $maxBytes")
            }
            val channel = response.bodyAsChannel()
            val out = ByteArrayOutputStream()
            val buf = ByteArray(8192)
            var total = 0
            while (!channel.isClosedForRead) {
                val n = channel.readAvailable(buf, 0, buf.size)
                if (n < 0) break
                if (n > 0) {
                    total += n
                    if (total > maxBytes) {
                        throw GroupHostException.MalformedResponse("Response size exceeds limit $maxBytes")
                    }
                    out.write(buf, 0, n)
                }
            }
            return out.toByteArray()
        }

        /** Default retry delays totaling 5.5s waiting for DID-document `#atproto_pds` propagation. */
        val DEFAULT_PDS_VERIFICATION_BACKOFF_MILLIS: LongArray = longArrayOf(0L, 250L, 500L, 1000L, 1500L, 2250L)

        private val WIRE_JSON = Json {
            encodeDefaults = false
            explicitNulls = false
            ignoreUnknownKeys = true
        }
        private val SECURE_RANDOM = SecureRandom()

        /**
         * Mints a signed founder admission compact JWT for `org.atgrp.internal.redeemAdmission`:
         * shaped as ATProto service auth (`iss = appDid`, `aud = "<hostDid>#atgrp"`,
         * `lxm = "org.atgrp.internal.redeemAdmission"`, `sub = founderDid`, `iat`, `exp`, `jti`),
         * signed with the app's `#atproto` key (`ES256` or `ES256K`, low-S compact signature).
         */
        fun createFounderAdmission(
            appDid: DID,
            hostDid: DID,
            founderDid: DID,
            appSigningKey: ATProtoCrypto.KeyPair,
            keyId: String? = "#atproto",
            nonce: String? = null,
            nowEpochSeconds: Long = Instant.now().epochSecond,
            lifetimeSeconds: Long = DEFAULT_ADMISSION_LIFETIME_SECS,
        ): String {
            require(lifetimeSeconds in 1L..MAX_ADMISSION_LIFETIME_SECS) {
                "Founder admission lifetime must be 1..$MAX_ADMISSION_LIFETIME_SECS seconds"
            }
            if (keyId != null) {
                require(ServiceAuthSyntax.isKeyId(keyId)) {
                    "Founder admission keyId must be a DID document fragment starting with #"
                }
            }
            val jti = nonce ?: run {
                val bytes = ByteArray(16)
                SECURE_RANDOM.nextBytes(bytes)
                HexCodec.encode(bytes)
            }
            require(ServiceAuthSyntax.isPrintableAscii(jti, 256)) {
                "Founder admission nonce must be 1-256 printable ASCII characters"
            }
            val exp = Math.addExact(nowEpochSeconds, lifetimeSeconds)
            val header = FounderAdmissionHeader(
                alg = appSigningKey.curve.jwtAlgorithm,
                typ = "JWT",
                kid = keyId,
            )
            val claims = FounderAdmissionClaims(
                iss = appDid.value,
                aud = "${hostDid.value}#$ATGRP_SERVICE_FRAGMENT",
                lxm = REDEEM_ADMISSION_NSID,
                sub = founderDid.value,
                iat = nowEpochSeconds,
                exp = exp,
                jti = jti,
            )
            val hBytes = WIRE_JSON.encodeToString(FounderAdmissionHeader.serializer(), header).encodeToByteArray()
            val cBytes = WIRE_JSON.encodeToString(FounderAdmissionClaims.serializer(), claims).encodeToByteArray()
            val signingInput = "${JwtBase64Url.encode(hBytes)}.${JwtBase64Url.encode(cBytes)}"
            val sig = appSigningKey.sign(signingInput.encodeToByteArray())
            return "$signingInput.${JwtBase64Url.encode(sig)}"
        }
    }
}
