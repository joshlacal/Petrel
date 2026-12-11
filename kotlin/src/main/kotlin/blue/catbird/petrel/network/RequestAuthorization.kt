package blue.catbird.petrel.network

import io.ktor.http.Url
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext

/**
 * An `Authorization` header value for requests made in this coroutine context
 * through [networkService] to [origin], in place of the shared header
 * [NetworkService] holds.
 *
 * [NetworkService] is authorised as one account at a time. A host that keeps
 * several accounts signed in sometimes has to send a request as an account
 * other than that one, for example to unregister the push token of an
 * account that is being signed out while another is selected. Installing
 * this element with `withContext` does that for matching requests inside the
 * block and for nothing else: the shared header is not changed, concurrent
 * requests elsewhere are unaffected, and requests made through any other
 * [NetworkService] or to any other origin ignore this element so credentials
 * cannot leak across clients or origins.
 *
 * Generated XRPC calls take no header parameter, which is why this travels
 * in the coroutine context. A caller that passes its own `Authorization`
 * header to [NetworkService.performRequest] still wins.
 *
 * The header is attached under the same transport rule as the shared one:
 * only when [networkService] is authorised for the target origin, and only
 * over a secure or loopback connection.
 */
class RequestAuthorization(
    val header: String,
    val networkService: NetworkService,
    val origin: NetworkOrigin,
) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<RequestAuthorization>

    internal fun appliesTo(service: NetworkService, targetUrl: Url): Boolean =
        networkService === service && origin.matches(targetUrl)

    /** Never prints the credential. */
    override fun toString(): String = "RequestAuthorization(***)"
}

/** A coroutine scope tied to a single active direct OAuth session. */
internal class DirectAccountBinding(val service: NetworkService, val session: DirectOAuthSession) :
    AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<DirectAccountBinding>
}
