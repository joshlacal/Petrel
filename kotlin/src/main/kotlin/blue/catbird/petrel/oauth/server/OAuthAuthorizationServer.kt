package blue.catbird.petrel.oauth.server

import blue.catbird.petrel.auth.service.JwtBase64Url
import blue.catbird.petrel.auth.service.StrictJson
import blue.catbird.petrel.oauth.scopes.AtProtoScope
import blue.catbird.petrel.oauth.scopes.LexiconPermissionSet
import blue.catbird.petrel.oauth.scopes.OAuthScopeAdmissionException
import blue.catbird.petrel.oauth.scopes.OAuthScopeAdmissionPolicy
import blue.catbird.petrel.oauth.scopes.OAuthScopeTokenizer
import blue.catbird.petrel.oauth.scopes.ScopeEncoding
import blue.catbird.petrel.oauth.scopes.ScopeSet
import java.net.URI
import java.net.URLDecoder
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.UUID
import kotlinx.serialization.Serializable

/**
 * Published `/.well-known/oauth-authorization-server` metadata document (RFC 8414 + ATProto OAuth profile).
 */
@Serializable
data class OAuthPublishedServerMetadata(
    val issuer: String,
    val authorization_endpoint: String,
    val token_endpoint: String,
    val pushed_authorization_request_endpoint: String,
    val revocation_endpoint: String,
    val atproto_device_delegation_endpoint: String? = null,
    val jwks_uri: String? = null,
    val response_types_supported: List<String>,
    val response_modes_supported: List<String>,
    val grant_types_supported: List<String>,
    val code_challenge_methods_supported: List<String>,
    val token_endpoint_auth_methods_supported: List<String>,
    val token_endpoint_auth_signing_alg_values_supported: List<String>,
    val dpop_signing_alg_values_supported: List<String>,
    val scopes_supported: List<String>,
    val authorization_response_iss_parameter_supported: Boolean,
    val require_pushed_authorization_requests: Boolean,
    val client_id_metadata_document_supported: Boolean,
)

/**
 * Published `/.well-known/oauth-protected-resource` metadata document (RFC 9728).
 */
@Serializable
data class OAuthPublishedProtectedResourceMetadata(
    val resource: String,
    val authorization_servers: List<String>,
    val bearer_methods_supported: List<String>,
    val scopes_supported: List<String>,
)

/**
 * Complete, embeddable, framework-agnostic AT Protocol OAuth 2.1 Authorization Server:
 * - Metadata discovery (`/.well-known/oauth-authorization-server`, `/.well-known/oauth-protected-resource`, `/oauth/jwks`)
 * - Pushed Authorization Requests (`POST /oauth/par`) with mandatory `DPoP-Nonce` challenge & PKCE `S256`
 * - Hardened Browser Authorization Interface (`GET /oauth/authorize`, `POST /oauth/authorize/sign-in`, `POST /oauth/authorize/consent`, and direct `POST /oauth/authorize`) with per-flow HttpOnly CSRF cookies, `Origin` check, `X-Frame-Options: DENY`, and CSP `frame-ancestors 'none'`
 * - Token issuance & single-use rotating refresh tokens (`POST /oauth/token`) with replay family revocation
 * - Token revocation (`POST /oauth/revoke`) invalidating both refresh and access tokens immediately
 * - Loopback `http://localhost`, pre-registered, and SSRF-guarded `https://` client metadata + `jwks_uri` discovery
 * - Public (`none`) and confidential (`private_key_jwt`) client authentication
 */
class OAuthAuthorizationServer(
    val config: OAuthServerConfig,
    val store: OAuthServerStore = InMemoryOAuthServerStore(),
    private val accounts: OAuthAccountAuthenticator,
    private val clients: OAuthClientResolver = CompositeOAuthClientResolver(),
    private val clock: OAuthServerClock = SystemOAuthServerClock,
    /** Permission-set main definitions from Lexicons authenticated by the embedding application. */
    permissionSets: Map<String, LexiconPermissionSet> = emptyMap(),
) {
    private val permissionSets = permissionSets.toMap()
    private val rng = SecureRandom()
    internal val keyedDigest = OAuthKeyedDigest(config.serverSecret)
    internal val nonceService = OAuthDpopNonceService(
        secret = config.serverSecret,
        rotationSeconds = config.dpopNonceRotationSeconds,
        acceptedPreviousBuckets = config.dpopNonceAcceptedPreviousBuckets,
    )
    internal val dpopValidator = OAuthServerDpopValidator(
        nonceService = nonceService,
        keyedDigest = keyedDigest,
        store = store,
    )
    private val assertionValidator = OAuthClientAssertionValidator(
        issuer = config.issuer,
        keyedDigest = keyedDigest,
        store = store,
    )

    companion object {
        const val REQUEST_URI_PREFIX = "urn:ietf:params:oauth:request_uri:"
        private const val MAX_SIGN_IN_ATTEMPTS = 5

        val ROUTES: List<OAuthRoute> = listOf(
            OAuthRoute("GET", "/.well-known/oauth-authorization-server"),
            OAuthRoute("GET", "/.well-known/oauth-protected-resource"),
            OAuthRoute("GET", "/oauth/jwks"),
            OAuthRoute("POST", "/oauth/par"),
            OAuthRoute("GET", "/oauth/authorize"),
            OAuthRoute("POST", "/oauth/authorize"),
            OAuthRoute("POST", "/oauth/authorize/sign-in"),
            OAuthRoute("POST", "/oauth/authorize/consent"),
            OAuthRoute("POST", "/oauth/token"),
            OAuthRoute("POST", "/oauth/revoke"),
        )
    }

    @Serializable
    private data class OAuthErrorBody(
        val error: String,
        val error_description: String? = null,
    )

    @Serializable
    private data class ParResponseBody(
        val request_uri: String,
        val expires_in: Long,
    )

    @Serializable
    private data class TokenResponseBody(
        val access_token: String,
        val token_type: String,
        val expires_in: Long,
        val refresh_token: String? = null,
        val scope: String,
        val sub: String,
    )

    private class InvalidGrantScope(message: String) : Exception(message)

    internal fun effectiveGrant(requested: ScopeSet): Set<String> {
        val granted = mutableSetOf<String>()
        for (scope in requested.scopes) {
            if (scope is AtProtoScope.Include) {
                val nsid = scope.permission.parameters.single("nsid")
                val definition = permissionSets[nsid] ?: throw InvalidGrantScope("unknown permission set")
                if (definition.kind != "permission-set" || definition.permissions.size !in 1..256) {
                    throw InvalidGrantScope("invalid permission set")
                }
                val expansion = scope.permission.expansion(definition)
                if (expansion.rejections.isNotEmpty() || expansion.permissions.isEmpty()) {
                    throw InvalidGrantScope("permission set contains unsupported or out-of-authority entries")
                }
                expansion.permissions.mapTo(granted) { it.scopeString() }
            } else {
                granted.add(scope.wireScopeString())
            }
            if (granted.size > 256) throw InvalidGrantScope("expanded grant has too many permissions")
        }
        val effective = ScopeSet.fromRawScopes(granted)
        OAuthScopeAdmissionPolicy.enforceExpandedGrantBudget(effective)
        if (config.accessTokenFormat is OAuthAccessTokenFormat.SignedJwt && effective.scopeString().length > 4096) {
            throw InvalidGrantScope("grant is too large for a signed access token")
        }
        return effective.rawScopes
    }

    fun authorizationServerMetadata(): OAuthPublishedServerMetadata = OAuthPublishedServerMetadata(
        issuer = config.issuer,
        authorization_endpoint = "${config.issuer}/oauth/authorize",
        token_endpoint = "${config.issuer}/oauth/token",
        pushed_authorization_request_endpoint = "${config.issuer}/oauth/par",
        revocation_endpoint = "${config.issuer}/oauth/revoke",
        atproto_device_delegation_endpoint = if (config.deviceDelegationEnabled) {
            "${config.issuer}/oauth/device-delegation"
        } else {
            null
        },
        jwks_uri = if (config.accessTokenFormat is OAuthAccessTokenFormat.SignedJwt) "${config.issuer}/oauth/jwks" else null,
        response_types_supported = listOf("code"),
        response_modes_supported = listOf("query", "fragment"),
        grant_types_supported = if (config.deviceDelegationEnabled) {
            listOf("authorization_code", "refresh_token", blue.catbird.petrel.auth.oauth.OAuthDeviceDelegation.GRANT_TYPE)
        } else {
            listOf("authorization_code", "refresh_token")
        },
        code_challenge_methods_supported = listOf("S256"),
        token_endpoint_auth_methods_supported = listOf("none", "private_key_jwt"),
        token_endpoint_auth_signing_alg_values_supported = listOf("ES256", "ES256K"),
        dpop_signing_alg_values_supported = listOf("ES256", "ES256K"),
        scopes_supported = config.scopesSupported.sorted(),
        authorization_response_iss_parameter_supported = true,
        require_pushed_authorization_requests = true,
        client_id_metadata_document_supported = true,
    )

    fun protectedResourceMetadata(): OAuthPublishedProtectedResourceMetadata = OAuthPublishedProtectedResourceMetadata(
        resource = config.resource,
        authorization_servers = listOf(config.issuer),
        bearer_methods_supported = listOf("header"),
        scopes_supported = config.scopesSupported.sorted(),
    )

    fun jwks(): ServerJwks {
        val keys = ArrayList<ServerJwk>()
        if (config.accessTokenFormat is OAuthAccessTokenFormat.SignedJwt) {
            keys.add(
                ServerJwk.fromPublicKey(
                    publicKey = config.accessTokenFormat.keyPair.publicKey,
                    kid = config.accessTokenFormat.keyId,
                    includeUseAndAlg = true,
                ),
            )
        }
        keys.addAll(config.retiringVerificationKeys)
        return ServerJwks(keys = keys)
    }

    /**
     * Creates a paired [OAuthResourceServerVerifier] sharing this server's session store, nonces, and replay cache.
     */
    fun resourceVerifier(): OAuthResourceServerVerifier = OAuthResourceServerVerifier(
        issuer = config.issuer,
        resource = config.resource,
        sharedStore = store,
        keyedDigest = keyedDigest,
        verificationKeys = jwks().keys,
        nonceService = nonceService,
        dpopValidator = dpopValidator,
        clock = clock,
    )

    /**
     * Dispatches one framework-agnostic HTTP request to the matching OAuth 2.1 endpoint.
     */
    suspend fun handle(request: OAuthHttpRequest): OAuthHttpResponse = try {
        route(request)
    } catch (error: InvalidGrantScope) {
        jsonError(400, "invalid_scope", error.message)
    } catch (error: OAuthScopeAdmissionException) {
        jsonError(400, error.oauthErrorCode, error.message)
    } catch (_: OAuthStoreCapacityException) {
        jsonError(503, "temporarily_unavailable", "authorization storage is at capacity")
    }

    private suspend fun route(request: OAuthHttpRequest): OAuthHttpResponse {
        try {
            request.headers.validate()
        } catch (e: IllegalArgumentException) {
            return jsonError(400, "invalid_request", e.message)
        }

        val method = request.method.uppercase()
        val path = request.path
        return when (method to path) {
            "OPTIONS" to "/.well-known/oauth-authorization-server",
            "OPTIONS" to "/.well-known/oauth-protected-resource",
            "OPTIONS" to "/oauth/jwks",
            "OPTIONS" to "/oauth/par",
            "OPTIONS" to "/oauth/token",
            "OPTIONS" to "/oauth/revoke",
            -> corsPreflight()

            "GET" to "/.well-known/oauth-authorization-server" -> {
                val body = StrictJson.STRICT_JSON.encodeToString(
                    OAuthPublishedServerMetadata.serializer(),
                    authorizationServerMetadata(),
                )
                jsonResponse(200, body, includeNoStore = false)
            }

            "GET" to "/.well-known/oauth-protected-resource" -> {
                val body = StrictJson.STRICT_JSON.encodeToString(
                    OAuthPublishedProtectedResourceMetadata.serializer(),
                    protectedResourceMetadata(),
                )
                jsonResponse(200, body, includeNoStore = false)
            }

            "GET" to "/oauth/jwks" -> {
                val body = StrictJson.STRICT_JSON.encodeToString(ServerJwks.serializer(), jwks())
                jsonResponse(200, body, includeNoStore = false)
            }

            "POST" to "/oauth/par" -> handlePar(request)
            "GET" to "/oauth/authorize" -> handleAuthorizeGet(request)
            "POST" to "/oauth/authorize" -> handleAuthorizeSignIn(request, singlePost = true)
            "POST" to "/oauth/authorize/sign-in" -> handleAuthorizeSignIn(request)
            "POST" to "/oauth/authorize/consent" -> handleAuthorizeConsent(request)
            "POST" to "/oauth/token" -> handleToken(request)
            "POST" to "/oauth/revoke" -> handleRevoke(request)

            else -> {
                val knownPaths = setOf(
                    "/.well-known/oauth-authorization-server",
                    "/.well-known/oauth-protected-resource",
                    "/oauth/jwks",
                    "/oauth/par",
                    "/oauth/authorize",
                    "/oauth/authorize/sign-in",
                    "/oauth/authorize/consent",
                    "/oauth/token",
                    "/oauth/revoke",
                )
                if (path in knownPaths) {
                    jsonError(405, "invalid_request", "HTTP method not allowed")
                } else {
                    jsonError(404, "not_found", "unknown OAuth endpoint")
                }
            }
        }
    }

    // -------------------------------------------------------------------------
    // POST /oauth/par
    // -------------------------------------------------------------------------

    private suspend fun handlePar(request: OAuthHttpRequest): OAuthHttpResponse {
        val now = clock.nowEpochSeconds()
        val form = parseFormBody(request) ?: return jsonError(
            400,
            "invalid_request",
            "Content-Type must be application/x-www-form-urlencoded with valid unique fields",
        )
        val clientId = form["client_id"]?.takeIf { it.isNotEmpty() }
            ?: return jsonError(400, "invalid_request", "client_id is required")
        if ("request_uri" in form || "request" in form) {
            return jsonError(400, "invalid_request", "request_uri and request objects are not permitted in PAR")
        }

        // Validate DPoP proof & nonce BEFORE client resolution or single-use client_assertion jti consumption!
        val dpop = try {
            dpopValidator.validate(
                headers = request.headers,
                method = "POST",
                targetUrl = "${config.issuer}/oauth/par",
                nowEpochSeconds = now,
                requireNonce = config.requireDpopNonceOnPar,
            )
        } catch (e: OAuthServerDpopError.UseDpopNonce) {
            return jsonError(400, "use_dpop_nonce", e.message, nonceOverride = e.nextNonce)
        } catch (e: OAuthServerDpopError.InvalidDpopProof) {
            return jsonError(400, "invalid_dpop_proof", e.reason)
        }

        val resolvedClient = try {
            clients.resolve(clientId = clientId, revalidate = false, nowEpochSeconds = now)
        } catch (e: OAuthClientResolutionException.TemporarilyUnavailable) {
            return jsonError(503, "temporarily_unavailable", e.message)
        } catch (e: OAuthClientResolutionException) {
            return jsonError(400, "invalid_client", e.message)
        }

        val clientKey = try {
            assertionValidator.authenticate(
                resolvedClient = resolvedClient,
                clientAssertionType = form["client_assertion_type"],
                clientAssertion = form["client_assertion"],
                nowEpochSeconds = now,
            )
        } catch (e: OAuthClientResolutionException) {
            return jsonError(401, "invalid_client", e.message)
        }

        if (form["response_type"] != "code") {
            return jsonError(400, "unsupported_response_type", "response_type must be 'code'")
        }
        val redirectUri = form["redirect_uri"]?.takeIf { it.isNotEmpty() }
            ?: return jsonError(400, "invalid_request", "redirect_uri is required")
        if (!resolvedClient.metadata.matchesRedirectUri(redirectUri)) {
            return jsonError(400, "invalid_request", "redirect_uri does not match client metadata")
        }
        if (form["code_challenge_method"] != "S256") {
            return jsonError(400, "invalid_request", "code_challenge_method must be 'S256'")
        }
        val codeChallenge = form["code_challenge"]
        if (codeChallenge == null || !isValidPkceS256Challenge(codeChallenge)) {
            return jsonError(400, "invalid_request", "code_challenge must be a 43-character base64url S256 digest")
        }
        val dpopJktParam = form["dpop_jkt"]
        if (dpopJktParam != null && !OAuthKeyedDigest.constantTimeEquals(dpopJktParam, dpop.jkt)) {
            return jsonError(400, "invalid_dpop_proof", "dpop_jkt parameter does not match DPoP proof key")
        }
        val responseMode = form["response_mode"]?.let { raw ->
            OAuthResponseMode.parse(raw)
                ?: return jsonError(400, "invalid_request", "unsupported response_mode")
        } ?: OAuthResponseMode.QUERY

        val state = form["state"]
        if (state.isNullOrEmpty() || state.length > 1024 || state.any { it.code !in 0x20..0x7E }) {
            return jsonError(400, "invalid_request", "invalid state parameter")
        }
        val loginHint = form["login_hint"]?.takeIf { it.isNotEmpty() }
        if (loginHint != null && loginHint.length > 512) {
            return jsonError(400, "invalid_request", "login_hint exceeds maximum length")
        }

        val rawScope = form["scope"]?.trim().orEmpty()
        val admittedScopeSet = try {
            val requested = OAuthScopeTokenizer.tokenize(rawScope)
            val declared = ScopeSet.fromScopeString(resolvedClient.metadata.scope)
            OAuthScopeAdmissionPolicy.admit(requested, declared)
        } catch (e: OAuthScopeAdmissionException) {
            return jsonError(400, e.oauthErrorCode, e.message)
        }

        val granted = effectiveGrant(admittedScopeSet)
        val challengeDigest = keyedDigest.digest(codeChallenge, OAuthKeyedDigest.Purpose.PKCE)
        if (!store.reserveReplay("pkce", challengeDigest, now, now + 86_400)) {
            return jsonError(400, "invalid_request", "code_challenge must be unique per authorization")
        }

        val stateDigest = keyedDigest.digest("$clientId\u0000$state", OAuthKeyedDigest.Purpose.STATE)
        if (!store.reserveReplay("state", stateDigest, now, now + config.parTtlSeconds)) {
            return jsonError(400, "invalid_request", "state must be unique per active request")
        }

        val requestUri = REQUEST_URI_PREFIX + randomOpaqueToken()
        val record = OAuthStoredPar(
            requestUriDigest = keyedDigest.digest(requestUri, OAuthKeyedDigest.Purpose.REQUEST_URI),
            clientId = resolvedClient.metadata.clientId,
            redirectUri = redirectUri,
            requestedScope = admittedScopeSet.scopeString(),
            effectiveScopes = granted.toList(),
            codeChallenge = codeChallenge,
            state = state,
            responseMode = responseMode,
            dpopJkt = dpop.jkt,
            clientKey = clientKey,
            loginHint = loginHint,
            createdAtEpochSeconds = now,
            expiresAtEpochSeconds = now + config.parTtlSeconds,
        )
        store.storePar(record)

        val body = StrictJson.STRICT_JSON.encodeToString(
            ParResponseBody.serializer(),
            ParResponseBody(request_uri = requestUri, expires_in = config.parTtlSeconds),
        )
        return jsonResponse(201, body, includeNoStore = true)
    }

    // -------------------------------------------------------------------------
    // Browser Authorization Endpoints (/oauth/authorize, /sign-in, /consent)
    // -------------------------------------------------------------------------

    private suspend fun handleAuthorizeGet(request: OAuthHttpRequest): OAuthHttpResponse {
        val now = clock.nowEpochSeconds()
        val query = parseQueryParameters(request.query)
            ?: return htmlErrorPage(400, "Invalid request", "The authorization query string is malformed.")

        if (query.keys.any { it != "client_id" && it != "request_uri" }) {
            return htmlErrorPage(
                400,
                "Invalid request",
                "This server requires Pushed Authorization Requests; pass only client_id and request_uri.",
            )
        }
        val clientId = query["client_id"]?.takeIf { it.isNotEmpty() }
        val requestUri = query["request_uri"]?.takeIf { it.isNotEmpty() }
        if (clientId == null || requestUri == null || !requestUri.startsWith(REQUEST_URI_PREFIX)) {
            return htmlErrorPage(
                400,
                "Invalid request",
                "Both client_id and a valid PAR request_uri are required.",
            )
        }

        val parDigest = keyedDigest.digest(requestUri, OAuthKeyedDigest.Purpose.REQUEST_URI)
        val par = store.getPar(parDigest, now)
        if (par == null || !OAuthKeyedDigest.constantTimeEquals(par.clientId, clientId)) {
            return htmlErrorPage(
                400,
                "Request expired",
                "This authorization request has expired or was already used.",
            )
        }

        val resolvedClient = runCatching {
            clients.resolve(clientId = clientId, revalidate = false, nowEpochSeconds = now)
        }.getOrNull() ?: return htmlErrorPage(400, "Unknown application", "The application could not be verified.")

        val csrfToken = randomOpaqueToken()
        val cookieSecret = randomOpaqueToken()
        val flow = OAuthBrowserFlow(
            csrfToken = csrfToken,
            cookieSecretDigest = keyedDigest.digest(cookieSecret, OAuthKeyedDigest.Purpose.BROWSER_FLOW),
            requestUri = requestUri,
            requestUriDigest = parDigest,
            clientId = par.clientId,
            redirectUri = par.redirectUri,
            createdAtEpochSeconds = now,
            expiresAtEpochSeconds = now + config.browserFlowTtlSeconds,
        )
        store.storeBrowserFlow(flow)

        val cookieHeader = buildFlowCookie(
            csrfToken = csrfToken,
            value = cookieSecret,
            maxAgeSeconds = config.browserFlowTtlSeconds,
        )
        return renderSignInPage(
            status = 200,
            client = resolvedClient.metadata,
            csrfToken = csrfToken,
            identifierHint = par.loginHint,
            errorMessage = null,
            redirectUri = par.redirectUri,
            setCookie = cookieHeader,
        )
    }

    private suspend fun handleAuthorizeSignIn(request: OAuthHttpRequest, singlePost: Boolean = false): OAuthHttpResponse {
        val now = clock.nowEpochSeconds()
        val opened = openVerifiedFlow(request, now)
        if (opened is FlowCheckResult.Failure) return opened.response
        val active = (opened as FlowCheckResult.Success)

        if (singlePost) {
            val decision = active.fields["decision"]
            if (decision == "deny") {
                val consumed = store.consumePar(active.flow.requestUriDigest, now)
                    ?: return htmlErrorPage(400, "Request expired", "Authorization request expired.", active.flow.csrfToken)
                store.deleteBrowserFlow(active.flow.csrfToken)
                return buildAuthorizationRedirect(
                    par = consumed,
                    extraParams = listOf("error" to "access_denied", "error_description" to "the user denied the request"),
                    clearCsrfToken = active.flow.csrfToken,
                )
            }
            if (decision != "approve") {
                return htmlErrorPage(400, "Invalid request", "Invalid consent decision.")
            }
        }

        val identifier = active.fields["identifier"]?.trim().orEmpty()
        val password = active.fields["password"].orEmpty()
        if (identifier.isEmpty() || identifier.length > 512 || password.isEmpty() || password.length > 1024) {
            return renderSignInPage(
                status = 400,
                client = active.client.metadata,
                csrfToken = active.flow.csrfToken,
                identifierHint = active.par.loginHint,
                errorMessage = "Enter your handle or DID and password.",
                redirectUri = active.par.redirectUri,
                setCookie = null,
            )
        }

        if (!store.reserveSignInAttempt(active.flow.requestUriDigest, now, MAX_SIGN_IN_ATTEMPTS)) {
            return htmlErrorPage(429, "Too many sign-in attempts", "Return to the application and start again.", active.flow.csrfToken)
        }

        val account = accounts.authenticate(
            identifier = identifier,
            password = password,
            clientId = active.par.clientId,
            remoteAddress = request.remoteAddress,
        )
        if (account == null) {
            return renderSignInPage(
                status = 401,
                client = active.client.metadata,
                csrfToken = active.flow.csrfToken,
                identifierHint = identifier,
                errorMessage = "Invalid identifier or password.",
                redirectUri = active.par.redirectUri,
                setCookie = null,
            )
        }

        if (active.par.loginHint != null) {
            val hintedDid = accounts.resolveLoginHint(active.par.loginHint)
            if (hintedDid != null && hintedDid != account.did) {
                return renderSignInPage(
                    status = 403,
                    client = active.client.metadata,
                    csrfToken = active.flow.csrfToken,
                    identifierHint = active.par.loginHint,
                    errorMessage = "This application requested sign-in for a different account.",
                    redirectUri = active.par.redirectUri,
                    setCookie = null,
                )
            }
        }

        if (singlePost) {
            return completeConsentDecision(active.flow, active.client, account, "approve", now)
        }

        val updatedFlow = active.flow.copy(
            authenticatedSubject = account.did,
            authenticatedAtEpochSeconds = now,
        )
        store.updateBrowserFlow(updatedFlow)
        return renderConsentPage(
            client = active.client.metadata,
            account = account,
            csrfToken = updatedFlow.csrfToken,
            requestedScope = active.par.effectiveScopes.joinToString(" "),
            redirectUri = active.par.redirectUri,
        )
    }

    private suspend fun handleAuthorizeConsent(request: OAuthHttpRequest): OAuthHttpResponse {
        val now = clock.nowEpochSeconds()
        val opened = openVerifiedFlow(request, now)
        if (opened is FlowCheckResult.Failure) return opened.response
        val active = (opened as FlowCheckResult.Success)

        val subject = active.flow.authenticatedSubject
            ?: return renderSignInPage(
                status = 400,
                client = active.client.metadata,
                csrfToken = active.flow.csrfToken,
                identifierHint = active.par.loginHint,
                errorMessage = "Sign in to continue.",
                redirectUri = active.par.redirectUri,
                setCookie = null,
            )

        val decision = active.fields["decision"]
        if (decision != "approve" && decision != "deny") {
            return htmlErrorPage(400, "Invalid request", "Choose approve or deny.")
        }

        val account = accounts.getAccount(subject)
            ?: return htmlErrorPage(
                status = 403,
                title = "Account unavailable",
                message = "This account can no longer be used.",
                clearCsrfCookie = active.flow.csrfToken,
            )

        return completeConsentDecision(
            flow = active.flow,
            client = active.client,
            account = account,
            decision = decision,
            nowEpochSeconds = now,
        )
    }

    private suspend fun completeConsentDecision(
        flow: OAuthBrowserFlow,
        client: OAuthResolvedClient,
        account: OAuthServerAccount,
        decision: String,
        nowEpochSeconds: Long,
    ): OAuthHttpResponse {
        // Atomic linearization point: one PAR request_uri produces at most one code or one denial.
        val consumedPar = store.consumePar(flow.requestUriDigest, nowEpochSeconds)
            ?: return htmlErrorPage(
                status = 400,
                title = "Request expired",
                message = "This authorization request has expired or was already used.",
                clearCsrfCookie = flow.csrfToken,
            )
        store.deleteBrowserFlow(flow.csrfToken)

        if (decision != "approve") {
            return buildAuthorizationRedirect(
                par = consumedPar,
                extraParams = listOf("error" to "access_denied", "error_description" to "the user denied the request"),
                clearCsrfToken = flow.csrfToken,
            )
        }

        val code = randomOpaqueToken()
        val grantedList = consumedPar.effectiveScopes
        val storedCode = OAuthStoredAuthCode(
            codeDigest = keyedDigest.digest(code, OAuthKeyedDigest.Purpose.AUTH_CODE),
            sessionId = UUID.randomUUID().toString(),
            subject = account.did,
            handle = account.handle,
            clientId = consumedPar.clientId,
            redirectUri = consumedPar.redirectUri,
            requestedScope = consumedPar.requestedScope,
            grantedScopes = grantedList,
            codeChallenge = consumedPar.codeChallenge,
            dpopJkt = consumedPar.dpopJkt,
            clientKey = consumedPar.clientKey,
            refreshAllowed = "refresh_token" in client.metadata.grantTypes,
            expiresAtEpochSeconds = nowEpochSeconds + config.codeTtlSeconds,
        )
        store.storeAuthCode(storedCode, nowEpochSeconds)

        return buildAuthorizationRedirect(
            par = consumedPar,
            extraParams = listOf("code" to code),
            clearCsrfToken = flow.csrfToken,
        )
    }

    private sealed class FlowCheckResult {
        data class Success(
            val flow: OAuthBrowserFlow,
            val par: OAuthStoredPar,
            val client: OAuthResolvedClient,
            val fields: Map<String, String>,
        ) : FlowCheckResult()

        data class Failure(val response: OAuthHttpResponse) : FlowCheckResult()
    }

    private suspend fun openVerifiedFlow(request: OAuthHttpRequest, nowEpochSeconds: Long): FlowCheckResult {
        val fields = parseFormBody(request)
            ?: return FlowCheckResult.Failure(htmlErrorPage(400, "Invalid request", "The form submission could not be parsed."))

        val origins = request.headers.values("Origin")
        if (origins.isNotEmpty() && origins != listOf(config.issuer)) {
            return FlowCheckResult.Failure(
                htmlErrorPage(403, "Forbidden", "Cross-origin authorization form submission is forbidden."),
            )
        }

        val csrf = fields["csrf"]?.takeIf { it.isNotEmpty() }
            ?: return FlowCheckResult.Failure(htmlErrorPage(400, "Session expired", "Missing CSRF token."))

        val cookieName = flowCookieName(csrf)
        val cookieSecret = extractSingleCookie(request.headers, cookieName)
            ?: return FlowCheckResult.Failure(
                htmlErrorPage(400, "Session expired", "Your sign-in session expired.", clearCsrfCookie = csrf),
            )

        val flow = store.getBrowserFlow(csrf, nowEpochSeconds)
            ?: return FlowCheckResult.Failure(
                htmlErrorPage(400, "Session expired", "Your sign-in session expired.", clearCsrfCookie = csrf),
            )

        val presentedSecretDigest = keyedDigest.digest(cookieSecret, OAuthKeyedDigest.Purpose.BROWSER_FLOW)
        if (!OAuthKeyedDigest.constantTimeEquals(presentedSecretDigest, flow.cookieSecretDigest)) {
            return FlowCheckResult.Failure(
                htmlErrorPage(403, "Forbidden", "CSRF verification failed.", clearCsrfCookie = csrf),
            )
        }

        val par = store.getPar(flow.requestUriDigest, nowEpochSeconds)
            ?: return FlowCheckResult.Failure(
                htmlErrorPage(400, "Request expired", "This authorization request has expired.", clearCsrfCookie = csrf),
            )

        val resolvedClient = runCatching {
            clients.resolve(clientId = par.clientId, revalidate = false, nowEpochSeconds = nowEpochSeconds)
        }.getOrNull() ?: return FlowCheckResult.Failure(
            htmlErrorPage(400, "Unknown application", "The application could not be verified.", clearCsrfCookie = csrf),
        )

        return FlowCheckResult.Success(flow = flow, par = par, client = resolvedClient, fields = fields)
    }

    // -------------------------------------------------------------------------
    // POST /oauth/token
    // -------------------------------------------------------------------------

    private suspend fun handleToken(request: OAuthHttpRequest): OAuthHttpResponse {
        val now = clock.nowEpochSeconds()
        val form = parseFormBody(request) ?: return jsonError(
            400,
            "invalid_request",
            "Content-Type must be application/x-www-form-urlencoded",
        )
        val grantType = form["grant_type"]
            ?: return jsonError(400, "invalid_request", "grant_type is required")
        if (grantType != "authorization_code" && grantType != "refresh_token") {
            return jsonError(400, "unsupported_grant_type", "only authorization_code and refresh_token are supported")
        }

        // Validate DPoP proof & nonce FIRST so a nonce challenge never consumes client_assertion, code, or refresh_token!
        val dpop = try {
            dpopValidator.validate(
                headers = request.headers,
                method = "POST",
                targetUrl = "${config.issuer}/oauth/token",
                nowEpochSeconds = now,
                requireNonce = config.requireDpopNonceOnToken,
            )
        } catch (e: OAuthServerDpopError.UseDpopNonce) {
            return jsonError(400, "use_dpop_nonce", e.message, nonceOverride = e.nextNonce)
        } catch (e: OAuthServerDpopError.InvalidDpopProof) {
            return jsonError(400, "invalid_dpop_proof", e.reason)
        }

        val clientId = form["client_id"]?.takeIf { it.isNotEmpty() }
            ?: return jsonError(400, "invalid_request", "client_id is required")

        val refreshSession = if (grantType == "refresh_token") {
            val token = form["refresh_token"]?.takeIf { it.isNotEmpty() }
                ?: return jsonError(400, "invalid_request", "refresh_token is required")
            val digest = keyedDigest.digest(token, OAuthKeyedDigest.Purpose.REFRESH_TOKEN)
            val session = store.getSessionByRefreshToken(digest)
            if (session == null || !session.isActiveAt(now) ||
                !OAuthKeyedDigest.constantTimeEquals(session.clientId, clientId) ||
                !OAuthKeyedDigest.constantTimeEquals(session.dpopJkt, dpop.jkt)
            ) return jsonError(400, "invalid_grant", "refresh token is invalid")
            session
        } else null

        val resolvedClient = try {
            clients.resolve(clientId = clientId, revalidate = refreshSession?.clientKey != null, nowEpochSeconds = now)
        } catch (e: OAuthClientResolutionException.TemporarilyUnavailable) {
            return jsonError(503, "temporarily_unavailable", e.message)
        } catch (e: OAuthClientResolutionException) {
            return jsonError(401, "invalid_client", e.message)
        }

        val boundKey = refreshSession?.clientKey
        if (boundKey != null && resolvedClient.keySet?.keys?.none {
                it.kid == boundKey.keyId && it.thumbprint() == boundKey.thumbprint
            } != false
        ) {
            store.revokeSession(refreshSession.sessionId, now)
            return jsonError(400, "invalid_grant", "session signing key is no longer published")
        }

        val clientKey = try {
            assertionValidator.authenticate(
                resolvedClient = resolvedClient,
                clientAssertionType = form["client_assertion_type"],
                clientAssertion = form["client_assertion"],
                nowEpochSeconds = now,
            )
        } catch (e: OAuthClientResolutionException) {
            return jsonError(401, "invalid_client", e.message)
        }

        return when (grantType) {
            "authorization_code" -> exchangeAuthorizationCode(form, resolvedClient, clientKey, dpop, now)
            else -> rotateRefreshTokenGrant(form, resolvedClient, clientKey, dpop, now, checkNotNull(refreshSession))
        }
    }

    private suspend fun exchangeAuthorizationCode(
        form: Map<String, String>,
        resolvedClient: OAuthResolvedClient,
        clientKey: OAuthClientKeyBinding?,
        dpop: OAuthValidatedDpopProof,
        nowEpochSeconds: Long,
    ): OAuthHttpResponse {
        val code = form["code"]?.takeIf { it.isNotEmpty() }
            ?: return jsonError(400, "invalid_request", "code is required")
        val redirectUri = form["redirect_uri"]?.takeIf { it.isNotEmpty() }
            ?: return jsonError(400, "invalid_request", "redirect_uri is required")
        val codeVerifier = form["code_verifier"]?.takeIf { it.isNotEmpty() }
            ?: return jsonError(400, "invalid_request", "code_verifier is required")
        if (!isValidPkceVerifier(codeVerifier)) {
            return jsonError(400, "invalid_grant", "code_verifier must be 43..128 RFC 7636 unreserved characters")
        }

        val codeDigest = keyedDigest.digest(code, OAuthKeyedDigest.Purpose.AUTH_CODE)
        var mintedResponse: TokenResponseBody? = null

        val result = store.redeemAuthCode(
            codeDigest = codeDigest,
            nowEpochSeconds = nowEpochSeconds,
            verifyBinding = { stored ->
                OAuthKeyedDigest.constantTimeEquals(stored.clientId, resolvedClient.metadata.clientId) &&
                    OAuthKeyedDigest.constantTimeEquals(stored.redirectUri, redirectUri) &&
                    OAuthKeyedDigest.constantTimeEquals(stored.dpopJkt, dpop.jkt) &&
                    stored.clientKey == clientKey &&
                    verifyPkceS256(codeVerifier, stored.codeChallenge)
            },
            issuedTokens = { stored ->
                val isConfidential = stored.clientKey != null
                val sessionLifetime = if (isConfidential) {
                    config.confidentialClientSessionLifetimeSeconds
                } else {
                    config.publicClientSessionLifetimeSeconds
                }
                val sessionExpiresAt = nowEpochSeconds + sessionLifetime
                val minted = mintTokenPair(
                    subject = stored.subject,
                    clientId = stored.clientId,
                    requestedScope = stored.requestedScope,
                    grantedScopes = stored.grantedScopes,
                    dpopJkt = stored.dpopJkt,
                    isConfidential = isConfidential,
                    refreshAllowed = stored.refreshAllowed,
                    sessionExpiresAtEpochSeconds = sessionExpiresAt,
                    nowEpochSeconds = nowEpochSeconds,
                )
                mintedResponse = minted.first
                minted.second to sessionExpiresAt
            },
        )

        val redeemed = when (result) {
            is OAuthCodeRedeemResult.Redeemed -> result.code
            is OAuthCodeRedeemResult.Replayed ->
                return jsonError(400, "invalid_grant", "authorization code was already used; session revoked")
            is OAuthCodeRedeemResult.Invalid ->
                return jsonError(400, "invalid_grant", "invalid or expired authorization code")
        }

        if (accounts.getAccount(redeemed.subject) == null) {
            store.revokeSession(redeemed.sessionId, nowEpochSeconds)
            return jsonError(400, "invalid_grant", "account is no longer active")
        }

        val body = StrictJson.STRICT_JSON.encodeToString(TokenResponseBody.serializer(), mintedResponse!!)
        return jsonResponse(200, body, includeNoStore = true)
    }

    private suspend fun rotateRefreshTokenGrant(
        form: Map<String, String>,
        resolvedClient: OAuthResolvedClient,
        clientKey: OAuthClientKeyBinding?,
        dpop: OAuthValidatedDpopProof,
        nowEpochSeconds: Long,
        existing: OAuthStoredSession,
    ): OAuthHttpResponse {
        val refreshToken = form["refresh_token"]?.takeIf { it.isNotEmpty() }
            ?: return jsonError(400, "invalid_request", "refresh_token is required")
        if ("refresh_token" !in resolvedClient.metadata.grantTypes) {
            return jsonError(400, "unauthorized_client", "client did not declare refresh_token grant_type")
        }

        val refreshDigest = keyedDigest.digest(refreshToken, OAuthKeyedDigest.Purpose.REFRESH_TOKEN)
        // A changed permission set requires fresh consent.
        val currentGrant = try {
            effectiveGrant(ScopeSet.fromScopeString(existing.requestedScope))
        } catch (_: InvalidGrantScope) {
            emptySet()
        } catch (_: OAuthScopeAdmissionException) {
            emptySet()
        }
        if (currentGrant != existing.grantedScopes.toSet()) {
            store.revokeSession(existing.sessionId, nowEpochSeconds)
            return jsonError(400, "invalid_grant", "permissions have changed; new consent is required")
        }
        if (accounts.getAccount(existing.subject) == null) {
            store.revokeSession(existing.sessionId, nowEpochSeconds)
            return jsonError(400, "invalid_grant", "account is no longer active")
        }


        var mintedResponse: TokenResponseBody? = null
        val rotateResult = store.rotateRefreshToken(
            presentedRefreshDigest = refreshDigest,
            nowEpochSeconds = nowEpochSeconds,
            verifyBinding = { session ->
                OAuthKeyedDigest.constantTimeEquals(session.clientId, resolvedClient.metadata.clientId) &&
                    OAuthKeyedDigest.constantTimeEquals(session.dpopJkt, dpop.jkt) &&
                    session.clientKey == clientKey
            },
            mintReplacement = { session ->
                val minted = mintTokenPair(
                    subject = session.subject,
                    clientId = session.clientId,
                    requestedScope = session.requestedScope,
                    grantedScopes = session.grantedScopes,
                    dpopJkt = session.dpopJkt,
                    isConfidential = session.clientKey != null,
                    refreshAllowed = true,
                    sessionExpiresAtEpochSeconds = session.sessionExpiresAtEpochSeconds,
                    nowEpochSeconds = nowEpochSeconds,
                )
                mintedResponse = minted.first
                minted.second
            },
        )

        return when (rotateResult) {
            is OAuthRefreshRotateResult.Rotated -> {
                val body = StrictJson.STRICT_JSON.encodeToString(TokenResponseBody.serializer(), mintedResponse!!)
                jsonResponse(200, body, includeNoStore = true)
            }
            is OAuthRefreshRotateResult.Replayed ->
                jsonError(400, "invalid_grant", "refresh token was already used; session has been revoked")
            is OAuthRefreshRotateResult.Revoked ->
                jsonError(400, "invalid_grant", "refresh token has been revoked")
            is OAuthRefreshRotateResult.Invalid ->
                jsonError(400, "invalid_grant", "refresh token is invalid or expired")
        }
    }

    // -------------------------------------------------------------------------
    // POST /oauth/revoke (RFC 7009)
    // -------------------------------------------------------------------------

    private suspend fun handleRevoke(request: OAuthHttpRequest): OAuthHttpResponse {
        val now = clock.nowEpochSeconds()
        val form = parseFormBody(request) ?: return jsonError(
            400,
            "invalid_request",
            "Content-Type must be application/x-www-form-urlencoded",
        )
        val token = form["token"]?.takeIf { it.isNotEmpty() && it.length <= 8 * 1024 }
            ?: return jsonError(400, "invalid_request", "token is required")

        val presentedDpopJkt = if (request.headers.values("DPoP").isNotEmpty()) {
            try {
                dpopValidator.validate(
                    headers = request.headers,
                    method = "POST",
                    targetUrl = "${config.issuer}/oauth/revoke",
                    nowEpochSeconds = now,
                    requireNonce = false,
                ).jkt
            } catch (e: OAuthServerDpopError.UseDpopNonce) {
                return jsonError(400, "use_dpop_nonce", e.message, nonceOverride = e.nextNonce)
            } catch (e: OAuthServerDpopError.InvalidDpopProof) {
                return jsonError(400, "invalid_dpop_proof", e.reason)
            }
        } else {
            null
        }

        // Look up the session BEFORE resolving any remote client_id so /oauth/revoke cannot act as an SSRF oracle!
        val refreshDigest = keyedDigest.digest(token, OAuthKeyedDigest.Purpose.REFRESH_TOKEN)
        val accessDigest = keyedDigest.digest(token, OAuthKeyedDigest.Purpose.ACCESS_TOKEN)
        val session = store.lookupSessionByAnyToken(refreshDigest) ?: store.lookupSessionByAnyToken(accessDigest)

        if (session != null) {
            val callerClientId = form["client_id"]?.takeIf { it.isNotEmpty() }
            if (callerClientId == null || OAuthKeyedDigest.constantTimeEquals(callerClientId, session.clientId)) {
                val authorized = if (session.clientKey != null) {
                    val ownerClient = runCatching {
                        clients.resolve(session.clientId, revalidate = false, nowEpochSeconds = now)
                    }.getOrNull()
                    val verifiedKey = if (ownerClient != null && callerClientId != null) {
                        runCatching {
                            assertionValidator.authenticate(
                                resolvedClient = ownerClient,
                                clientAssertionType = form["client_assertion_type"],
                                clientAssertion = form["client_assertion"],
                                nowEpochSeconds = now,
                            )
                        }.getOrNull()
                    } else {
                        null
                    }
                    verifiedKey != null && (presentedDpopJkt == null || OAuthKeyedDigest.constantTimeEquals(presentedDpopJkt, session.dpopJkt))
                } else {
                    presentedDpopJkt == null || OAuthKeyedDigest.constantTimeEquals(presentedDpopJkt, session.dpopJkt)
                }

                if (authorized) {
                    store.revokeSession(session.sessionId, now)
                }
            }
        }

        return jsonResponse(200, "{}", includeNoStore = true)
    }

    // -------------------------------------------------------------------------
    // Token Minting & PKCE / Form / HTML Helpers
    // -------------------------------------------------------------------------

    private fun mintTokenPair(
        subject: String,
        clientId: String,
        requestedScope: String,
        grantedScopes: List<String>,
        dpopJkt: String,
        isConfidential: Boolean,
        refreshAllowed: Boolean,
        sessionExpiresAtEpochSeconds: Long,
        nowEpochSeconds: Long,
    ): Pair<TokenResponseBody, OAuthIssuedTokenDigests> {
        val accessExpiresAt = minOf(nowEpochSeconds + config.accessTokenTtlSeconds, sessionExpiresAtEpochSeconds)
        val effectiveTtl = maxOf(1L, accessExpiresAt - nowEpochSeconds)
        val grantedScopeString = ScopeSet.fromScopeString(grantedScopes.joinToString(" ")).scopeString()

        val accessToken = when (val fmt = config.accessTokenFormat) {
            is OAuthAccessTokenFormat.Opaque -> randomOpaqueToken()
            is OAuthAccessTokenFormat.SignedJwt -> {
                val header = SignedAccessTokenHeader(
                    typ = "at+jwt",
                    alg = fmt.keyPair.curve.jwtAlgorithm,
                    kid = fmt.keyId,
                )
                val claims = OAuthSignedAccessTokenClaims(
                    iss = config.issuer,
                    aud = config.resource.trimEnd('/'),
                    sub = subject,
                    client_id = clientId,
                    scope = grantedScopeString,
                    cnf = OAuthTokenConfirmationClaim(jkt = dpopJkt),
                    iat = nowEpochSeconds,
                    exp = accessExpiresAt,
                    jti = randomOpaqueToken(),
                )
                val hB64 = JwtBase64Url.encode(
                    StrictJson.STRICT_JSON.encodeToString(SignedAccessTokenHeader.serializer(), header).encodeToByteArray(),
                )
                val pB64 = JwtBase64Url.encode(
                    StrictJson.STRICT_JSON.encodeToString(OAuthSignedAccessTokenClaims.serializer(), claims).encodeToByteArray(),
                )
                val signingInput = "$hB64.$pB64"
                val sig = fmt.keyPair.sign(signingInput.encodeToByteArray())
                "$signingInput.${JwtBase64Url.encode(sig)}".also {
                    if (it.length > 8192) throw InvalidGrantScope("signed access token exceeds verifier limit")
                }
            }
        }

        val (refreshToken, refreshExpiresAt) = if (refreshAllowed) {
            val refreshTtl = if (isConfidential) {
                config.confidentialClientRefreshTtlSeconds
            } else {
                config.publicClientRefreshTtlSeconds
            }
            val exp = minOf(nowEpochSeconds + refreshTtl, sessionExpiresAtEpochSeconds)
            randomOpaqueToken() to exp
        } else {
            null to null
        }

        val response = TokenResponseBody(
            access_token = accessToken,
            token_type = "DPoP",
            expires_in = effectiveTtl,
            refresh_token = refreshToken,
            scope = ScopeSet.fromScopeString(requestedScope).scopeString(),
            sub = subject,
        )
        val digests = OAuthIssuedTokenDigests(
            accessTokenDigest = keyedDigest.digest(accessToken, OAuthKeyedDigest.Purpose.ACCESS_TOKEN),
            accessExpiresAtEpochSeconds = accessExpiresAt,
            refreshTokenDigest = refreshToken?.let { keyedDigest.digest(it, OAuthKeyedDigest.Purpose.REFRESH_TOKEN) },
            refreshExpiresAtEpochSeconds = refreshExpiresAt,
        )
        return response to digests
    }

    private fun randomOpaqueToken(): String {
        val bytes = ByteArray(32)
        rng.nextBytes(bytes)
        return JwtBase64Url.encode(bytes)
    }

    private fun isValidPkceS256Challenge(challenge: String): Boolean {
        if (challenge.length != 43) return false
        val decoded = runCatching { JwtBase64Url.decode(challenge, 32) }.getOrNull() ?: return false
        return decoded.size == 32
    }

    private fun isValidPkceVerifier(verifier: String): Boolean =
        verifier.length in 43..128 && verifier.all { ch ->
            ch in 'A'..'Z' || ch in 'a'..'z' || ch in '0'..'9' || ch == '-' || ch == '.' || ch == '_' || ch == '~'
        }

    private fun verifyPkceS256(verifier: String, expectedChallenge: String): Boolean {
        val computed = JwtBase64Url.encode(
            MessageDigest.getInstance("SHA-256").digest(verifier.encodeToByteArray()),
        )
        return OAuthKeyedDigest.constantTimeEquals(computed, expectedChallenge)
    }

    private fun parseFormBody(request: OAuthHttpRequest): Map<String, String>? {
        if (request.body.size > config.maxFormBodyBytes) return null
        val contentType = request.headers.single("Content-Type")
            ?.substringBefore(';')
            ?.trim()
            ?.lowercase()
        if (contentType != "application/x-www-form-urlencoded") return null
        val text = runCatching { request.body.decodeToString(throwOnInvalidSequence = true) }.getOrNull() ?: return null
        if (text.isEmpty()) return emptyMap()
        val out = LinkedHashMap<String, String>()
        for (segment in text.split('&')) {
            if (segment.isEmpty()) return null
            val eq = segment.indexOf('=')
            if (eq <= 0) return null
            val k = runCatching { URLDecoder.decode(segment.substring(0, eq), StandardCharsets.UTF_8) }.getOrNull() ?: return null
            val v = runCatching { URLDecoder.decode(segment.substring(eq + 1), StandardCharsets.UTF_8) }.getOrNull() ?: return null
            if (out.put(k, v) != null) return null // Reject duplicate form fields
        }
        return out
    }

    private fun parseQueryParameters(rawQuery: String?): Map<String, String>? {
        if (rawQuery.isNullOrEmpty()) return emptyMap()
        if (rawQuery.length > 8192) return null
        val out = LinkedHashMap<String, String>()
        for (segment in rawQuery.split('&')) {
            if (segment.isEmpty()) return null
            val eq = segment.indexOf('=')
            if (eq <= 0) return null
            val k = runCatching {
                URLDecoder.decode(segment.substring(0, eq).replace("+", "%2B"), StandardCharsets.UTF_8)
            }.getOrNull() ?: return null
            val v = runCatching {
                URLDecoder.decode(segment.substring(eq + 1).replace("+", "%2B"), StandardCharsets.UTF_8)
            }.getOrNull() ?: return null
            if (out.put(k, v) != null) return null
        }
        return out
    }

    private fun flowCookieName(csrfToken: String): String {
        val prefix = if (config.secureCookies) "__Host-oauth-flow" else "oauth-flow"
        val hashPrefix = MessageDigest.getInstance("SHA-256")
            .digest(csrfToken.encodeToByteArray())
            .take(8)
            .joinToString("") { "%02x".format(it.toInt() and 0xFF) }
        return "$prefix-$hashPrefix"
    }

    private fun buildFlowCookie(csrfToken: String, value: String, maxAgeSeconds: Long): String = buildString {
        append(flowCookieName(csrfToken)).append('=').append(value)
        append("; Path=/; Max-Age=").append(maxAgeSeconds)
        append("; HttpOnly; SameSite=Lax")
        if (config.secureCookies) append("; Secure")
    }

    private fun extractSingleCookie(headers: OAuthHttpHeaders, cookieName: String): String? {
        val matches = ArrayList<String>(1)
        for (cookieHeader in headers.values("Cookie")) {
            for (pair in cookieHeader.split(';')) {
                val trimmed = pair.trim()
                val eq = trimmed.indexOf('=')
                if (eq > 0 && trimmed.substring(0, eq) == cookieName) {
                    matches.add(trimmed.substring(eq + 1))
                }
            }
        }
        return if (matches.size == 1) matches[0] else null
    }

    private fun buildAuthorizationRedirect(
        par: OAuthStoredPar,
        extraParams: List<Pair<String, String>>,
        clearCsrfToken: String,
    ): OAuthHttpResponse {
        val params = ArrayList<Pair<String, String>>(extraParams.size + 2)
        params.addAll(extraParams)
        if (par.state != null) {
            params.add("state" to par.state)
        }
        params.add("iss" to config.issuer)
        val encoded = params.joinToString("&") { (k, v) ->
            "${ScopeEncoding.encodeFormComponent(k)}=${ScopeEncoding.encodeFormComponent(v)}"
        }
        val location = when (par.responseMode) {
            OAuthResponseMode.QUERY -> {
                val sep = if (par.redirectUri.contains('?')) '&' else '?'
                "${par.redirectUri}$sep$encoded"
            }
            OAuthResponseMode.FRAGMENT -> "${par.redirectUri}#$encoded"
        }
        val headers = OAuthHttpHeaders(
            listOf(
                "Location" to location,
                "Cache-Control" to "no-store",
                "Referrer-Policy" to "no-referrer",
                "Set-Cookie" to buildFlowCookie(clearCsrfToken, "", maxAgeSeconds = 0),
            ),
        )
        return OAuthHttpResponse(status = 303, headers = headers, body = ByteArray(0))
    }

    private fun renderSignInPage(
        status: Int,
        client: OAuthClientMetadataDocument,
        csrfToken: String,
        identifierHint: String?,
        errorMessage: String?,
        redirectUri: String,
        setCookie: String?,
    ): OAuthHttpResponse {
        val clientLabel = htmlEscape(
            if (client.clientId in config.trustedClientIds && !client.clientName.isNullOrBlank()) {
                client.clientName
            } else if (client.isLoopbackDevelopmentClient) {
                "Local development client (localhost)"
            } else {
                runCatching { URI(client.clientId).host }.getOrNull() ?: client.clientId
            },
        )
        val escapedService = htmlEscape(config.serviceName)
        val escapedCsrf = htmlEscape(csrfToken)
        val escapedHint = htmlEscape(identifierHint.orEmpty())
        val errorHtml = if (errorMessage != null) {
            """<p role="alert" class="error">${htmlEscape(errorMessage)}</p>"""
        } else {
            ""
        }

        val html = """
            <!doctype html>
            <html lang="en">
            <head>
              <meta charset="utf-8">
              <meta name="viewport" content="width=device-width, initial-scale=1">
              <title>Sign in — $escapedService</title>
            </head>
            <body>
              <main>
                <h1>Sign in to $escapedService</h1>
                <p>Authorize <strong>$clientLabel</strong></p>
                $errorHtml
                <form method="post" action="/oauth/authorize/sign-in">
                  <input type="hidden" name="csrf" value="$escapedCsrf">
                  <label>Handle or DID <input type="text" name="identifier" value="$escapedHint" autocomplete="username" required></label>
                  <label>Password <input type="password" name="password" autocomplete="current-password" required></label>
                  <button type="submit">Continue</button>
                </form>
              </main>
            </body>
            </html>
        """.trimIndent()
        return htmlResponse(status = status, html = html, redirectUri = redirectUri, setCookie = setCookie)
    }

    private fun renderConsentPage(
        client: OAuthClientMetadataDocument,
        account: OAuthServerAccount,
        csrfToken: String,
        requestedScope: String,
        redirectUri: String,
    ): OAuthHttpResponse {
        val clientLabel = htmlEscape(
            if (client.isLoopbackDevelopmentClient) {
                "Local development client (localhost)"
            } else {
                runCatching { URI(client.clientId).host }.getOrNull() ?: client.clientId
            },
        )
        val accountLabel = htmlEscape(account.handle ?: account.did)
        val escapedCsrf = htmlEscape(csrfToken)
        val scopesList = ScopeSet.fromScopeString(requestedScope).rawScopes.joinToString("") { scope ->
            "<li><code>${htmlEscape(scope)}</code></li>"
        }
        val html = """
            <!doctype html>
            <html lang="en">
            <head>
              <meta charset="utf-8">
              <meta name="viewport" content="width=device-width, initial-scale=1">
              <title>Authorize application — ${htmlEscape(config.serviceName)}</title>
            </head>
            <body>
              <main>
                <h1>Authorize $clientLabel</h1>
                <p>Signed in as <strong>$accountLabel</strong> (<code>${htmlEscape(account.did)}</code>)</p>
                <h2>Requested permissions</h2>
                <ul>$scopesList</ul>
                <form method="post" action="/oauth/authorize/consent">
                  <input type="hidden" name="csrf" value="$escapedCsrf">
                  <button type="submit" name="decision" value="approve">Authorize</button>
                  <button type="submit" name="decision" value="deny">Deny</button>
                </form>
              </main>
            </body>
            </html>
        """.trimIndent()
        return htmlResponse(status = 200, html = html, redirectUri = redirectUri, setCookie = null)
    }

    private fun htmlErrorPage(
        status: Int,
        title: String,
        message: String,
        clearCsrfCookie: String? = null,
    ): OAuthHttpResponse {
        val html = """
            <!doctype html>
            <html lang="en">
            <head><meta charset="utf-8"><title>${htmlEscape(title)}</title></head>
            <body><main><h1>${htmlEscape(title)}</h1><p>${htmlEscape(message)}</p></main></body>
            </html>
        """.trimIndent()
        val clearCookie = clearCsrfCookie?.let { buildFlowCookie(it, "", maxAgeSeconds = 0) }
        return htmlResponse(status = status, html = html, redirectUri = null, setCookie = clearCookie)
    }

    private fun htmlResponse(
        status: Int,
        html: String,
        redirectUri: String?,
        setCookie: String?,
    ): OAuthHttpResponse {
        val cspFormAction = buildString {
            append("'self'")
            formActionOrigin(redirectUri)?.let { append(' ').append(it) }
        }
        val headers = OAuthHttpHeaders(
            listOf(
                "Content-Type" to "text/html; charset=utf-8",
                "Cache-Control" to "no-store",
                "Pragma" to "no-cache",
                "Content-Security-Policy" to "default-src 'none'; img-src https: data:; form-action $cspFormAction; frame-ancestors 'none'; base-uri 'none'",
                "X-Frame-Options" to "DENY",
                "X-Content-Type-Options" to "nosniff",
                "Referrer-Policy" to "no-referrer",
            ),
        )
        if (setCookie != null) {
            headers.add("Set-Cookie", setCookie)
        }
        return OAuthHttpResponse(status = status, headers = headers, body = html.encodeToByteArray())
    }

    private fun formActionOrigin(redirectUri: String?): String? {
        if (redirectUri == null) return null
        val uri = runCatching { URI(redirectUri) }.getOrNull() ?: return null
        val scheme = uri.scheme?.lowercase() ?: return null
        if (scheme == "http" || scheme == "https") {
            val host = uri.host ?: return null
            val portPart = if (uri.port > 0) ":${uri.port}" else ""
            return "$scheme://$host$portPart"
        }
        return "$scheme:"
    }

    private fun htmlEscape(raw: String): String = buildString(raw.length) {
        for (ch in raw) {
            when (ch) {
                '&' -> append("&amp;")
                '<' -> append("&lt;")
                '>' -> append("&gt;")
                '"' -> append("&quot;")
                '\'' -> append("&#39;")
                else -> append(ch)
            }
        }
    }

    private fun jsonResponse(status: Int, jsonBody: String, includeNoStore: Boolean): OAuthHttpResponse {
        val nonce = nonceService.currentNonce(clock.nowEpochSeconds())
        val headers = OAuthHttpHeaders(
            listOf(
                "Content-Type" to "application/json",
                "DPoP-Nonce" to nonce,
                "Access-Control-Allow-Origin" to "*",
                "Access-Control-Expose-Headers" to "DPoP-Nonce, WWW-Authenticate",
            ),
        )
        if (includeNoStore) {
            headers.set("Cache-Control", "no-store")
            headers.set("Pragma", "no-cache")
        }
        return OAuthHttpResponse(status = status, headers = headers, body = jsonBody.encodeToByteArray())
    }

    private fun jsonError(
        status: Int,
        code: String,
        description: String?,
        nonceOverride: String? = null,
    ): OAuthHttpResponse {
        val nonce = nonceOverride ?: nonceService.currentNonce(clock.nowEpochSeconds())
        val headers = OAuthHttpHeaders(
            listOf(
                "Content-Type" to "application/json",
                "Cache-Control" to "no-store",
                "Pragma" to "no-cache",
                "DPoP-Nonce" to nonce,
                "Access-Control-Allow-Origin" to "*",
                "Access-Control-Expose-Headers" to "DPoP-Nonce, WWW-Authenticate",
            ),
        )
        val body = StrictJson.STRICT_JSON.encodeToString(
            OAuthErrorBody.serializer(),
            OAuthErrorBody(error = code, error_description = description),
        ).encodeToByteArray()
        return OAuthHttpResponse(status = status, headers = headers, body = body)
    }

    private fun corsPreflight(): OAuthHttpResponse = OAuthHttpResponse(
        status = 204,
        headers = OAuthHttpHeaders(
            listOf(
                "Access-Control-Allow-Origin" to "*",
                "Access-Control-Allow-Methods" to "GET, POST, OPTIONS",
                "Access-Control-Allow-Headers" to "Content-Type, Authorization, DPoP",
                "Access-Control-Expose-Headers" to "DPoP-Nonce, WWW-Authenticate",
                "Access-Control-Max-Age" to "86400",
            ),
        ),
        body = ByteArray(0),
    )
}
