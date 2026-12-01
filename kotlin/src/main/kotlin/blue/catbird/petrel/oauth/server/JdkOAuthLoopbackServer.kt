package blue.catbird.petrel.oauth.server

import blue.catbird.petrel.auth.service.StrictJson
import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpServer
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.InetSocketAddress
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.Serializable

/**
 * Lightweight zero-dependency loopback HTTP server adapter wrapping JDK [HttpServer] around
 * [OAuthAuthorizationServer] and [OAuthResourceServerVerifier].
 *
 * Exposes:
 * - Every standard ATProto OAuth 2.1 endpoint (`/.well-known/oauth-*`, `/oauth/...`)
 * - `GET /health` (`200 OK`)
 * - `GET /xrpc/com.atproto.server.getSession` protected by [OAuthResourceServerVerifier]
 * - Custom pluggable routes via [registerRoute]
 */
class JdkOAuthLoopbackServer private constructor(
    private val httpServer: HttpServer,
    private val executor: java.util.concurrent.ExecutorService,
    val origin: String,
    val port: Int,
    val oauthServer: OAuthAuthorizationServer,
    val resourceVerifier: OAuthResourceServerVerifier,
) : AutoCloseable {

    fun interface RouteHandler {
        suspend fun handle(request: OAuthHttpRequest, verifier: OAuthResourceServerVerifier): OAuthHttpResponse
    }

    private val customRoutes = ConcurrentHashMap<Pair<String, String>, RouteHandler>()

    @Serializable
    private data class GetSessionResponse(
        val did: String,
        val handle: String? = null,
        val scope: String,
        val canPost: Boolean,
    )

    init {
        httpServer.createContext("/") { exchange ->
            handleExchange(exchange)
        }
        httpServer.start()
    }

    fun registerRoute(method: String, path: String, handler: RouteHandler) {
        customRoutes[method.uppercase() to path] = handler
    }

    private fun handleExchange(exchange: HttpExchange) {
        try {
            val method = exchange.requestMethod.uppercase()
            val rawUri = exchange.requestURI
            val path = rawUri.rawPath?.takeIf { it.isNotEmpty() } ?: "/"
            val query = rawUri.rawQuery

            if (method == "GET" && path == "/health") {
                val ok = "OK".encodeToByteArray()
                exchange.responseHeaders.set("Content-Type", "text/plain; charset=utf-8")
                exchange.sendResponseHeaders(200, ok.size.toLong())
                exchange.responseBody.use { it.write(ok) }
                return
            }

            val reqHeaders = OAuthHttpHeaders()
            for ((name, values) in exchange.requestHeaders) {
                for (v in values) {
                    reqHeaders.add(name, v)
                }
            }
            val bodyBytes = readBoundedRequestBody(exchange, maxBytes = 64 * 1024)
            if (bodyBytes == null) {
                val err = """{"error":"invalid_request","error_description":"request body too large"}""".encodeToByteArray()
                exchange.responseHeaders.set("Content-Type", "application/json")
                exchange.sendResponseHeaders(413, err.size.toLong())
                exchange.responseBody.use { it.write(err) }
                return
            }

            val request = OAuthHttpRequest(
                method = method,
                path = path,
                query = query,
                headers = reqHeaders,
                body = bodyBytes,
                remoteAddress = exchange.remoteAddress?.address?.hostAddress,
            )

            val response = runBlocking {
                val custom = customRoutes[method to path]
                when {
                    custom != null -> custom.handle(request, resourceVerifier)
                    method == "GET" && path == "/xrpc/com.atproto.server.getSession" ->
                        handleGetSession(request)
                    else -> oauthServer.handle(request)
                }
            }

            for ((k, v) in response.headers.all()) {
                exchange.responseHeaders.add(k, v)
            }
            if (response.body.isEmpty()) {
                exchange.sendResponseHeaders(response.status, -1L)
                exchange.responseBody.close()
            } else {
                exchange.sendResponseHeaders(response.status, response.body.size.toLong())
                exchange.responseBody.use { it.write(response.body) }
            }
        } catch (e: Exception) {
            runCatching {
                val fallback = """{"error":"server_error"}""".encodeToByteArray()
                exchange.responseHeaders.set("Content-Type", "application/json")
                exchange.sendResponseHeaders(500, fallback.size.toLong())
                exchange.responseBody.use { it.write(fallback) }
            }
        } finally {
            exchange.close()
        }
    }

    private suspend fun handleGetSession(request: OAuthHttpRequest): OAuthHttpResponse {
        val targetUrl = "$origin${request.path}"
        val grant = try {
            resourceVerifier.authenticate(
                method = request.method,
                targetUrl = targetUrl,
                headers = request.headers,
            )
        } catch (failure: OAuthResourceAuthFailure) {
            return resourceVerifier.challengeResponse(failure)
        }

        val body = StrictJson.STRICT_JSON.encodeToString(
            GetSessionResponse.serializer(),
            GetSessionResponse(
                did = grant.subject,
                handle = grant.handle,
                scope = grant.rawScope,
                canPost = grant.scopeSet.allowsRepo("app.bsky.feed.post", "create"),
            ),
        ).encodeToByteArray()

        val headers = OAuthHttpHeaders(
            listOf(
                "Content-Type" to "application/json",
                "Cache-Control" to "no-store",
                "DPoP-Nonce" to resourceVerifier.currentNonce(),
                "Access-Control-Expose-Headers" to "DPoP-Nonce, WWW-Authenticate",
            ),
        )
        return OAuthHttpResponse(status = 200, headers = headers, body = body)
    }

    private fun readBoundedRequestBody(exchange: HttpExchange, maxBytes: Int): ByteArray? {
        val out = ByteArrayOutputStream()
        val buf = ByteArray(4096)
        var total = 0
        exchange.requestBody.use { input ->
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                total += n
                if (total > maxBytes) return null
                out.write(buf, 0, n)
            }
        }
        return out.toByteArray()
    }

    override fun close() {
        httpServer.stop(0)
        executor.shutdownNow()
    }

    companion object {
        const val DEMO_DID = "did:plc:petrelexampledemoaccount"
        const val DEMO_HANDLE = "demo.test"
        const val DEMO_PASSWORD = "petrel-demo"

        private val threadCounter = AtomicInteger(1)

        /**
         * Starts a loopback HTTP OAuth 2.1 + Protected Resource server on `127.0.0.1:[port]` (`0` = ephemeral port).
         */
        fun start(
            port: Int = 0,
            accounts: OAuthAccountAuthenticator = demoAccountAuthenticator(),
            registeredClients: List<OAuthResolvedClient> = emptyList(),
            remoteFetcher: OAuthRemoteDocumentFetcher = SsrfSafeKtorDocumentFetcher(),
            accessTokenFormat: OAuthAccessTokenFormat = OAuthAccessTokenFormat.Opaque,
            clock: OAuthServerClock = SystemOAuthServerClock,
            configureConfig: (OAuthServerConfig) -> OAuthServerConfig = { it },
        ): JdkOAuthLoopbackServer {
            val httpServer = HttpServer.create(InetSocketAddress("127.0.0.1", port), 0)
            val boundPort = httpServer.address.port
            val executor = Executors.newCachedThreadPool { r ->
                Thread(r, "petrel-oauth-loopback-${threadCounter.getAndIncrement()}").apply { isDaemon = true }
            }
            httpServer.executor = executor

            val origin = "http://127.0.0.1:$boundPort"
            val baseConfig = OAuthServerConfig(
                issuer = origin,
                allowLoopbackHttp = true,
                secureCookies = false,
                accessTokenFormat = accessTokenFormat,
            )
            val config = configureConfig(baseConfig)
            val clientResolver = CompositeOAuthClientResolver(
                registeredClients = registeredClients,
                remoteFetcher = remoteFetcher,
                allowLoopbackClients = true,
                enableHttpsDiscovery = true,
            )
            val oauthServer = OAuthAuthorizationServer(
                config = config,
                accounts = accounts,
                clients = clientResolver,
                clock = clock,
            )
            return JdkOAuthLoopbackServer(
                httpServer = httpServer,
                executor = executor,
                origin = origin,
                port = boundPort,
                oauthServer = oauthServer,
                resourceVerifier = oauthServer.resourceVerifier(),
            )
        }

        fun demoAccountAuthenticator(): OAuthAccountAuthenticator = object : OAuthAccountAuthenticator {
            private val demo = OAuthServerAccount(did = DEMO_DID, handle = DEMO_HANDLE)

            override suspend fun authenticate(
                identifier: String,
                password: String,
                clientId: String,
                remoteAddress: String?,
            ): OAuthServerAccount? =
                if ((identifier == DEMO_HANDLE || identifier == DEMO_DID) && password == DEMO_PASSWORD) demo else null

            override suspend fun getAccount(did: String): OAuthServerAccount? =
                if (did == DEMO_DID) demo else null

            override suspend fun resolveLoginHint(hint: String): String? =
                if (hint == DEMO_HANDLE || hint == DEMO_DID) DEMO_DID else null
        }

        /**
         * Standalone CLI entrypoint matching `petrel-oauth-server-example` (`--port <p> --register-client <path>`).
         */
        @JvmStatic
        fun main(args: Array<String>) {
            var port = 18787
            val registered = ArrayList<OAuthResolvedClient>()
            var i = 0
            while (i < args.size) {
                when (args[i]) {
                    "--port" -> port = args[++i].toInt()
                    "--register-client" -> {
                        val json = File(args[++i]).readText()
                        registered.add(CompositeOAuthClientResolver.loadRegisteredClientFromJson(json))
                    }
                }
                i++
            }
            val server = start(port = port, registeredClients = registered)
            println("Petrel Kotlin OAuth Server listening on ${server.origin}")
            Runtime.getRuntime().addShutdownHook(Thread { server.close() })
            Thread.currentThread().join()
        }
    }
}
