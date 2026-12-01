package blue.catbird.petrel.network

import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext

/**
 * An `Authorization` header value for every request made in this coroutine
 * context, in place of the one [NetworkService] holds.
 *
 * [NetworkService] is authorised as one account at a time. A host that keeps
 * several accounts signed in sometimes has to send a request as an account
 * other than that one, for example to unregister the push token of an
 * account that is being signed out while another is selected. Installing
 * this element with `withContext` does that for the requests inside the
 * block and for nothing else: the shared header is not changed, so
 * concurrent requests elsewhere are unaffected.
 *
 * Generated XRPC calls take no header parameter, which is why this travels
 * in the coroutine context. A caller that passes its own `Authorization`
 * header to [NetworkService.performRequest] still wins.
 *
 * The header is attached under the same rule as the shared one: only to the
 * origin [NetworkService] is authorised for, and only over a secure or
 * loopback connection.
 */
class RequestAuthorization(val header: String) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<RequestAuthorization>

    /** Never prints the credential. */
    override fun toString(): String = "RequestAuthorization(***)"
}
