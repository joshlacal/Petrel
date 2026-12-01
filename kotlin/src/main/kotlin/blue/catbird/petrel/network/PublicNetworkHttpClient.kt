package blue.catbird.petrel.network

import io.ktor.client.HttpClient
import io.ktor.client.engine.okhttp.OkHttp
import okhttp3.Dns
import java.io.IOException
import java.net.InetAddress
import java.net.Proxy
import java.net.UnknownHostException
import java.util.concurrent.TimeUnit

/** Direct transport for requests to origins discovered from untrusted protocol metadata. */
internal object PublicNetworkHttpClient {
    fun create(allowDevelopmentLoopback: Boolean = false): HttpClient = HttpClient(OkHttp) {
        followRedirects = false
        expectSuccess = false
        engine {
            config {
                callTimeout(10, TimeUnit.SECONDS)
                proxy(Proxy.NO_PROXY)
                followRedirects(false)
                followSslRedirects(false)
                dns(PublicNetworkDns(allowDevelopmentLoopback))
                addInterceptor { chain ->
                    // OkHttp may connect to literal IPs without consulting Dns.
                    val url = chain.request().url
                    val allowLoopback = allowDevelopmentLoopback && SsrfHostPolicy.isLoopbackHost(url.host)
                    if ((!url.isHttps && !allowLoopback) ||
                        url.username.isNotEmpty() || url.password.isNotEmpty() ||
                        SsrfHostPolicy.isBlockedTargetHost(url.host, allowLoopback)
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
internal class PublicNetworkDns(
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
