package blue.catbird.petrel.network

import io.ktor.client.HttpClient
import io.ktor.client.engine.okhttp.OkHttp
import io.ktor.client.plugins.HttpRedirect
import io.ktor.client.plugins.contentnegotiation.ContentNegotiation
import io.ktor.client.plugins.logging.LogLevel
import io.ktor.client.plugins.logging.Logging
import io.ktor.client.plugins.pluginOrNull
import io.ktor.client.statement.HttpReceivePipeline
import io.ktor.serialization.kotlinx.json.json
import kotlinx.serialization.json.Json
import okhttp3.Dns
import java.io.IOException
import java.net.InetAddress
import java.net.Proxy
import java.net.UnknownHostException
import java.util.concurrent.TimeUnit

/**
 * Opt-in marker for internal Petrel networking primitives shared across SDK modules
 * (such as core `petrel-kotlin` and `petrel-groups-kotlin`).
 */
@RequiresOptIn(
    level = RequiresOptIn.Level.ERROR,
    message = "Internal Petrel networking API shared across SDK modules; not a stable external API.",
)
@Retention(AnnotationRetention.BINARY)
@Target(AnnotationTarget.CLASS, AnnotationTarget.FUNCTION, AnnotationTarget.PROPERTY)
annotation class InternalPetrelApi

/**
 * Thrown when a caller-supplied [HttpClient] with an explicitly installed [HttpRedirect] plugin
 * receives a 3xx response on a transport that forbids redirects.
 */
@InternalPetrelApi
class RedirectNotPermittedException(val statusCode: Int) :
    IOException("HTTP redirects are disabled (HTTP $statusCode)")

/** Direct OkHttp transport factory enforcing DNS-level and hop-level SSRF protections. */
@InternalPetrelApi
object PublicNetworkHttpClient {
    const val DEFAULT_CALL_TIMEOUT_MILLIS: Long = 10_000L

    /**
     * Returns a lightweight config-derived [HttpClient] sharing [client]'s engine with redirects
     * disabled. Also guards against callers that explicitly installed [HttpRedirect] on [client],
     * where `config { followRedirects = false }` alone would not uninstall the explicit plugin.
     */
    fun withoutRedirects(client: HttpClient): HttpClient = client.config {
        followRedirects = false
    }.also { derived ->
        if (derived.pluginOrNull(HttpRedirect) != null) {
            derived.receivePipeline.intercept(HttpReceivePipeline.Before) { response ->
                if (response.status.value in 300..399) {
                    throw RedirectNotPermittedException(response.status.value)
                }
            }
        }
    }

    /**
     * Creates a hardened OkHttp-backed Ktor [HttpClient] without requiring `ktor-client-logging`
     * on the caller's compile classpath.
     */
    fun create(
        allowDevelopmentLoopback: Boolean = false,
        allowPrivateNetworks: Boolean = false,
        followRedirects: Boolean = false,
        callTimeoutMillis: Long? = DEFAULT_CALL_TIMEOUT_MILLIS,
        json: Json? = null,
        dnsResolver: Dns = Dns.SYSTEM,
    ): HttpClient = create(
        allowDevelopmentLoopback = allowDevelopmentLoopback,
        allowPrivateNetworks = allowPrivateNetworks,
        followRedirects = followRedirects,
        callTimeoutMillis = callTimeoutMillis,
        json = json,
        logLevel = null,
        dnsResolver = dnsResolver,
    )

    /**
     * Creates a hardened OkHttp-backed Ktor [HttpClient] with optional redacting HTTP logging.
     */
    fun create(
        allowDevelopmentLoopback: Boolean = false,
        allowPrivateNetworks: Boolean = false,
        followRedirects: Boolean = false,
        callTimeoutMillis: Long? = DEFAULT_CALL_TIMEOUT_MILLIS,
        json: Json? = null,
        logLevel: LogLevel?,
        dnsResolver: Dns = Dns.SYSTEM,
    ): HttpClient = HttpClient(OkHttp) {
        this.followRedirects = followRedirects
        expectSuccess = false
        if (json != null) {
            install(ContentNegotiation) {
                json(json)
            }
        }
        if (logLevel != null && logLevel != LogLevel.NONE) {
            install(Logging) {
                configureSafeHttpLogging(this, logLevel)
            }
        }
        if (followRedirects) {
            install(HttpRedirect) {
                checkHttpMethod = true
                allowHttpsDowngrade = false
            }
        }
        engine {
            config {
                if (callTimeoutMillis != null && callTimeoutMillis > 0L) {
                    callTimeout(callTimeoutMillis, TimeUnit.MILLISECONDS)
                }
                proxy(Proxy.NO_PROXY)
                followRedirects(false)
                followSslRedirects(false)
                if (!allowPrivateNetworks) {
                    dns(PublicNetworkDns(allowDevelopmentLoopback, dnsResolver))
                } else if (dnsResolver !== Dns.SYSTEM) {
                    dns(dnsResolver)
                }
                addInterceptor { chain ->
                    // OkHttp may connect to literal IPs without consulting Dns.
                    val url = chain.request().url
                    val isLoopback = SsrfHostPolicy.isLoopbackHost(url.host)
                    val allowLoopback = (allowDevelopmentLoopback || allowPrivateNetworks) && isLoopback
                    if ((!url.isHttps && !allowLoopback) ||
                        url.username.isNotEmpty() || url.password.isNotEmpty() ||
                        (!allowPrivateNetworks && SsrfHostPolicy.isBlockedTargetHost(url.host, allowLoopback))
                    ) {
                        throw IOException("Address is outside the permitted network scope")
                    }
                    chain.proceed(chain.request())
                }
            }
        }
    }
}

/** Returns the checked addresses directly to the connector. No second DNS lookup occurs. */
@InternalPetrelApi
class PublicNetworkDns(
    private val allowDevelopmentLoopback: Boolean,
    private val resolver: Dns = Dns.SYSTEM,
) : Dns {
    override fun lookup(hostname: String): List<InetAddress> {
        val allowLoopback = allowDevelopmentLoopback && SsrfHostPolicy.isLoopbackHost(hostname)
        val addresses = resolver.lookup(hostname)
        if (addresses.isEmpty() || addresses.any { address ->
                SsrfHostPolicy.isBlockedAddress(address.address, allowLoopback)
            }
        ) {
            throw UnknownHostException("Address is outside the permitted network scope")
        }
        return addresses
    }
}
