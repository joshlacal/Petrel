#if canImport(CryptoKit)
  import CryptoKit
#else
  import Crypto
#endif
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import PetrelCrypto
@testable import PetrelCABServerCore
import Testing

@Suite("Rate limiter")
struct RateLimiterTests {
  @Test("Allows up to the per-minute budget, then refuses, then refills")
  func tokenBucket() async {
    let limiter = RateLimiter(requestsPerMinute: 3)
    let start = Date(timeIntervalSince1970: 2_000_000)
    #expect(await limiter.allow(key: "k", now: start) == true)
    #expect(await limiter.allow(key: "k", now: start) == true)
    #expect(await limiter.allow(key: "k", now: start) == true)
    #expect(await limiter.allow(key: "k", now: start) == false)
    // Independent keys have independent budgets.
    #expect(await limiter.allow(key: "other", now: start) == true)
    // One second refills 3/60 = 0.05 tokens — not enough.
    #expect(await limiter.allow(key: "k", now: start.addingTimeInterval(1)) == false)
    // Twenty-one seconds refills > 1 token.
    #expect(await limiter.allow(key: "k", now: start.addingTimeInterval(21)) == true)
  }

  @Test("Idle buckets are evicted so a caller rotating keys can't grow memory without bound")
  func staleBucketsAreEvicted() async {
    let limiter = RateLimiter(requestsPerMinute: 3)
    let start = Date(timeIntervalSince1970: 4_000_000)

    // The prune sweep is amortized to every ~100 calls, so a distinct key
    // per call up to (but under) that interval leaves every bucket in
    // place — no sweep has run yet.
    for i in 0 ..< 99 {
      #expect(await limiter.allow(key: "rotating-\(i)", now: start) == true)
    }
    #expect(await limiter.bucketCountForTesting == 99)

    // The 100th call both trips the amortization counter and lands past
    // the eviction horizon (2× the full-refill window) for every prior
    // bucket, so the sweep it triggers drops them all, keeping only the
    // bucket just touched.
    #expect(await limiter.allow(key: "sweep-trigger", now: start.addingTimeInterval(121)) == true)
    #expect(await limiter.bucketCountForTesting == 1)
  }

  @Test("Between sweeps buckets can grow past a single interval, but the next sweep reclaims them all")
  func transientGrowthIsBoundedByAmortizationInterval() async {
    let limiter = RateLimiter(requestsPerMinute: 3)
    let start = Date(timeIntervalSince1970: 4_500_000)

    // 199 distinct rotating keys at the same instant, crossing one
    // internal sweep boundary (at call 100) along the way. Since none of
    // them are actually stale yet (no time has passed), that sweep evicts
    // nothing — the dict grows past what an eager per-call prune would
    // ever allow it to reach, even for a moment.
    for i in 0 ..< 199 {
      _ = await limiter.allow(key: "rotating-\(i)", now: start)
    }
    #expect(await limiter.bucketCountForTesting == 199)

    // The 200th call both trips the next sweep and lands past the
    // eviction horizon for all of them, collapsing the dict back down to
    // just the bucket just touched: growth between sweeps was real, but
    // still bounded and eventually reclaimed, never unbounded.
    #expect(await limiter.allow(key: "sweep-trigger", now: start.addingTimeInterval(121)) == true)
    #expect(await limiter.bucketCountForTesting == 1)
  }

  @Test("Eviction never discounts a live bucket's accumulated usage")
  func evictionPreservesLiveBucketAccuracy() async {
    let limiter = RateLimiter(requestsPerMinute: 3)
    let start = Date(timeIntervalSince1970: 5_000_000)

    // Exhaust "k"'s budget, then keep it alive with unrelated traffic on
    // other keys spaced so no sweep ever finds "k" stale.
    #expect(await limiter.allow(key: "k", now: start) == true)
    #expect(await limiter.allow(key: "k", now: start) == true)
    #expect(await limiter.allow(key: "k", now: start) == true)
    #expect(await limiter.allow(key: "k", now: start) == false)

    // Ten seconds later "k" is still within its refill window and remains
    // refused — the sweep must not have reset it to a fresh, full bucket.
    #expect(await limiter.allow(key: "k", now: start.addingTimeInterval(10)) == false)
  }

  @Test("Rotating keys stay within hard maxKeys bound via O(1) LRU eviction")
  func hardCapacityBound() async {
    let limiter = RateLimiter(requestsPerMinute: 60, maxKeys: 50)
    let start = Date(timeIntervalSince1970: 6_000_000)

    // Rotate 200 keys within the same instant (inside stale horizon)
    for i in 0 ..< 200 {
      #expect(await limiter.allow(key: "jkt-\(i)", now: start) == true)
    }

    let count = await limiter.bucketCountForTesting
    #expect(count == 50)
  }

  @Test("Concurrent rate limiter requests maintain safety and capacity bounds")
  func concurrentRateLimiting() async {
    let limiter = RateLimiter(requestsPerMinute: 100, maxKeys: 30)
    let start = Date()

    await withTaskGroup(of: Void.self) { group in
      for i in 0 ..< 100 {
        group.addTask {
          _ = await limiter.allow(key: "concurrent-\(i % 50)", now: start)
        }
      }
    }

    let count = await limiter.bucketCountForTesting
    #expect(count == 30)
  }
}

@Suite("Rate-limited endpoint")
struct RateLimitedEndpointTests {
  @Test("Per-jkt budget exhaustion yields 429 rate_limited")
  func endpointRateLimit() async throws {
    let (config, _) = try makeTestConfig {
      $0.rateLimit = RateLimitConfig(requestsPerMinute: 2)
    }
    let server = try CABServer(config: config)
    let app = Application(router: server.buildRouter())
    try await app.test(.router) { client in
      let deviceKey = P256.Signing.PrivateKey()
      for expected in [HTTPResponse.Status.ok, .ok, .tooManyRequests] {
        let proof = try makeDPoPProof(
          key: deviceKey, htu: "https://cab.test/oauth/client-assertion"
        )
        let response = try await client.execute(
          uri: "/oauth/client-assertion", method: .post,
          headers: [
            .contentType: "application/x-www-form-urlencoded",
            .dpop: proof,
          ],
          body: ByteBuffer(string: "aud=https://auth.example")
        )
        #expect(response.status == expected)
      }
    }
  }

  @Test("X-Forwarded-For is ignored when trusted_proxy_hops is 0 and parsed right-to-left when > 0")
  func xForwardedForTrustPolicy() async throws {
    // With trusted_proxy_hops == 0, spoofed X-Forwarded-For headers must NOT
    // bypass the per-IP rate limit.
    let (untrustedConfig, _) = try makeTestConfig {
      $0.trustedProxyHops = 0
      $0.rateLimit = RateLimitConfig(
        requestsPerMinute: 100,
        ipRequestsPerMinute: 2,
        globalRequestsPerMinute: 100
      )
    }
    let untrustedServer = try CABServer(config: untrustedConfig)
    let untrustedApp = Application(router: untrustedServer.buildRouter())
    try await untrustedApp.test(.router) { client in
      for (index, expected) in [HTTPResponse.Status.ok, .ok, .tooManyRequests].enumerated() {
        let proof = try makeDPoPProof(
          key: P256.Signing.PrivateKey(),
          htu: "https://cab.test/oauth/client-assertion"
        )
        var headers: HTTPFields = [
          .contentType: "application/x-www-form-urlencoded",
          .dpop: proof,
        ]
        headers[HTTPField.Name("X-Forwarded-For")!] = "198.51.100.\(index + 1)"
        let response = try await client.execute(
          uri: "/oauth/client-assertion", method: .post,
          headers: headers,
          body: ByteBuffer(string: "aud=https://auth.example")
        )
        #expect(response.status == expected)
      }
      // 3rd request was rejected at IP layer before ReplayStore or DeviceStore writes.
      #expect(await untrustedServer.replayStore.seenCountForTesting == 2)
    }

    // With trusted_proxy_hops == 2, client IP is the 2nd hop from the right
    // (ignoring client-spoofed leftmost entries).
    let (trustedConfig, _) = try makeTestConfig {
      $0.trustedProxyHops = 2
      $0.rateLimit = RateLimitConfig(
        requestsPerMinute: 100,
        ipRequestsPerMinute: 2,
        globalRequestsPerMinute: 100
      )
    }
    let trustedServer = try CABServer(config: trustedConfig)
    let trustedApp = Application(router: trustedServer.buildRouter())
    try await trustedApp.test(.router) { client in
      // Spoofed leftmost IP changes each time, but 2nd-from-right is always 203.0.113.5:
      for (index, expected) in [HTTPResponse.Status.ok, .ok, .tooManyRequests].enumerated() {
        let proof = try makeDPoPProof(
          key: P256.Signing.PrivateKey(),
          htu: "https://cab.test/oauth/client-assertion"
        )
        var headers: HTTPFields = [
          .contentType: "application/x-www-form-urlencoded",
          .dpop: proof,
        ]
        headers[HTTPField.Name("X-Forwarded-For")!] = "1.2.3.\(index), 203.0.113.5, 10.0.0.1"
        let response = try await client.execute(
          uri: "/oauth/client-assertion", method: .post,
          headers: headers,
          body: ByteBuffer(string: "aud=https://auth.example")
        )
        #expect(response.status == expected)
      }

      // A different real client IP (2nd-from-right = 198.51.100.42) is unaffected:
      let legitProof = try makeDPoPProof(
        key: P256.Signing.PrivateKey(),
        htu: "https://cab.test/oauth/client-assertion"
      )
      var legitHeaders: HTTPFields = [
        .contentType: "application/x-www-form-urlencoded",
        .dpop: legitProof,
      ]
      legitHeaders[HTTPField.Name("X-Forwarded-For")!] = "198.51.100.42, 10.0.0.1"
      let legitResponse = try await client.execute(
        uri: "/oauth/client-assertion", method: .post,
        headers: legitHeaders,
        body: ByteBuffer(string: "aud=https://auth.example")
      )
      #expect(legitResponse.status == .ok)
    }
  }

  @Test("Logs a warning once when X-Forwarded-For arrives while trusted_proxy_hops is 0")
  func xForwardedForWarningLoggedOnceWhenUntrusted() async throws {
    final class RecordingLogHandler: LogHandler, @unchecked Sendable {
      private let lock = NSLock()
      private var recorded: [(Logger.Level, String)] = []

      var metadata: Logger.Metadata = [:]
      var logLevel: Logger.Level = .debug

      subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
      }

      func log(event: LogEvent) {
        lock.lock()
        recorded.append((event.level, event.message.description))
        lock.unlock()
      }

      func log(
        level: Logger.Level,
        message: Logger.Message,
        metadata _: Logger.Metadata?,
        source _: String,
        file _: String,
        function _: String,
        line _: UInt
      ) {
        lock.lock()
        recorded.append((level, message.description))
        lock.unlock()
      }

      func warnings(containing substring: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
          .filter { $0.0 == .warning && $0.1.contains(substring) }
          .map(\.1)
      }
    }

    let untrustedHandler = RecordingLogHandler()
    let (untrustedConfig, _) = try makeTestConfig {
      $0.trustedProxyHops = 0
      $0.rateLimit = RateLimitConfig(
        requestsPerMinute: 100,
        ipRequestsPerMinute: 100,
        globalRequestsPerMinute: 100
      )
    }
    let untrustedServer = try CABServer(config: untrustedConfig)
    let untrustedApp = Application(
      router: untrustedServer.buildRouter(),
      logger: Logger(label: "xff-untrusted-test") { _ in untrustedHandler }
    )
    try await untrustedApp.test(.router) { client in
      for index in 0 ..< 3 {
        let proof = try makeDPoPProof(
          key: P256.Signing.PrivateKey(),
          htu: "https://cab.test/oauth/client-assertion"
        )
        var headers: HTTPFields = [
          .contentType: "application/x-www-form-urlencoded",
          .dpop: proof,
        ]
        headers[HTTPField.Name("X-Forwarded-For")!] = "198.51.100.\(index + 1)"
        let response = try await client.execute(
          uri: "/oauth/client-assertion", method: .post,
          headers: headers,
          body: ByteBuffer(string: "aud=https://auth.example")
        )
        #expect(response.status == .ok)
      }
    }
    #expect(untrustedHandler.warnings(containing: "trusted_proxy_hops").count == 1)

    // When trusted_proxy_hops > 0, no warning should be emitted.
    let trustedHandler = RecordingLogHandler()
    let (trustedConfig, _) = try makeTestConfig {
      $0.trustedProxyHops = 1
      $0.rateLimit = RateLimitConfig(
        requestsPerMinute: 100,
        ipRequestsPerMinute: 100,
        globalRequestsPerMinute: 100
      )
    }
    let trustedServer = try CABServer(config: trustedConfig)
    let trustedApp = Application(
      router: trustedServer.buildRouter(),
      logger: Logger(label: "xff-trusted-test") { _ in trustedHandler }
    )
    try await trustedApp.test(.router) { client in
      let proof = try makeDPoPProof(
        key: P256.Signing.PrivateKey(),
        htu: "https://cab.test/oauth/client-assertion"
      )
      var headers: HTTPFields = [
        .contentType: "application/x-www-form-urlencoded",
        .dpop: proof,
      ]
      headers[HTTPField.Name("X-Forwarded-For")!] = "198.51.100.1"
      let response = try await client.execute(
        uri: "/oauth/client-assertion", method: .post,
        headers: headers,
        body: ByteBuffer(string: "aud=https://auth.example")
      )
      #expect(response.status == .ok)
    }
    #expect(trustedHandler.warnings(containing: "trusted_proxy_hops").isEmpty)
  }

  @Test("Global minting budget throttles distributed multi-IP bursts before store writes")
  func globalBudgetEnforcedAcrossIPs() async throws {
    let (config, _) = try makeTestConfig {
      $0.trustedProxyHops = 1
      $0.rateLimit = RateLimitConfig(
        requestsPerMinute: 100,
        ipRequestsPerMinute: 100,
        globalRequestsPerMinute: 3
      )
    }
    let server = try CABServer(config: config)
    let app = Application(router: server.buildRouter())
    try await app.test(.router) { client in
      for (index, expected) in [HTTPResponse.Status.ok, .ok, .ok, .tooManyRequests].enumerated() {
        let proof = try makeDPoPProof(
          key: P256.Signing.PrivateKey(),
          htu: "https://cab.test/oauth/client-assertion"
        )
        var headers: HTTPFields = [
          .contentType: "application/x-www-form-urlencoded",
          .dpop: proof,
        ]
        headers[HTTPField.Name("X-Forwarded-For")!] = "198.51.100.\(index + 1)"
        let response = try await client.execute(
          uri: "/oauth/client-assertion", method: .post,
          headers: headers,
          body: ByteBuffer(string: "aud=https://auth.example")
        )
        #expect(response.status == expected)
      }
      // 4th request was blocked at the global limiter before ReplayStore or DeviceStore mutation.
      #expect(await server.replayStore.seenCountForTesting == 3)
      #expect(await server.deviceStore.snapshot().count == 3)
    }
  }

  @Test("60,000-request ephemeral-key flood triggers 429 without causing 503 or evicting established devices")
  func ephemeralKeyFlood60kProtectsEstablishedDevice() async throws {
    let (config, _) = try makeTestConfig {
      $0.trustedProxyHops = 1
      $0.rateLimit = RateLimitConfig(
        requestsPerMinute: 60,
        ipRequestsPerMinute: 300,
        globalRequestsPerMinute: 6_000
      )
    }
    let server = try CABServer(config: config)
    var logger = Logger(label: "flood-test")
    logger.logLevel = .error
    let app = Application(router: server.buildRouter(), logger: logger)
    let legitKey = P256.Signing.PrivateKey()
    let legitJKT = try JWK(publicKey: legitKey.publicKey).thumbprint()
    // Pre-build 2 establishment proofs + 3 post-flood proofs for the legitimate device
    // (swift-crypto key types are not Sendable on Linux).
    let legitSetupProofs = try (0 ..< 2).map { i in
      try makeDPoPProof(
        key: legitKey, htu: "https://cab.test/oauth/client-assertion", jti: "legit-setup-\(i)"
      )
    }
    let legitAfterProofs = try (0 ..< 3).map { i in
      try makeDPoPProof(
        key: legitKey, htu: "https://cab.test/oauth/client-assertion", jti: "legit-after-\(i)"
      )
    }

    try await app.test(.router) { client in
      // 1. Establish the legitimate device (2 requests -> promoted to established).
      for proof in legitSetupProofs {
        var headers: HTTPFields = [
          .contentType: "application/x-www-form-urlencoded",
          .dpop: proof,
        ]
        headers[HTTPField.Name("X-Forwarded-For")!] = "198.51.100.10"
        let res = try await client.execute(
          uri: "/oauth/client-assertion", method: .post,
          headers: headers,
          body: ByteBuffer(string: "aud=https://auth.example")
        )
        #expect(res.status == .ok)
      }
      #expect(await server.deviceStore.isEstablished(jkt: legitJKT) == true)

      // 2. Flood 60,000 requests with distinct self-signed P-256 keys from an attacker IP.
      var okCount = 0
      var rateLimitedCount = 0
      var serviceUnavailableCount = 0
      var attackerHeaders: HTTPFields = [
        .contentType: "application/x-www-form-urlencoded",
      ]
      attackerHeaders[HTTPField.Name("X-Forwarded-For")!] = "203.0.113.99"
      let body = ByteBuffer(string: "aud=https://auth.example")

      for i in 0 ..< 60_000 {
        let ephemeralKey = P256.Signing.PrivateKey()
        let proof = try makeDPoPProof(
          key: ephemeralKey,
          htu: "https://cab.test/oauth/client-assertion",
          jti: "flood-\(i)"
        )
        attackerHeaders[.dpop] = proof
        let res = try await client.execute(
          uri: "/oauth/client-assertion", method: .post,
          headers: attackerHeaders,
          body: body
        )
        switch res.status {
        case .ok:
          okCount += 1
        case .tooManyRequests:
          rateLimitedCount += 1
        case .serviceUnavailable:
          serviceUnavailableCount += 1
        default:
          Issue.record("Unexpected status \(res.status) on flood request \(i)")
        }
      }

      #expect(okCount >= 300)
      #expect(rateLimitedCount > 55_000)
      #expect(okCount + rateLimitedCount == 60_000)
      #expect(serviceUnavailableCount == 0)
      #expect(await server.replayStore.seenCountForTesting < 5_000)

      // 3. Legitimate established device continues minting with HTTP 200 (zero 503s)
      //    and remains present in InMemoryDeviceStore.
      for proof in legitAfterProofs {
        var headers: HTTPFields = [
          .contentType: "application/x-www-form-urlencoded",
          .dpop: proof,
        ]
        headers[HTTPField.Name("X-Forwarded-For")!] = "198.51.100.10"
        let res = try await client.execute(
          uri: "/oauth/client-assertion", method: .post,
          headers: headers,
          body: body
        )
        #expect(res.status == .ok)
      }

      let snapshot = await server.deviceStore.snapshot()
      #expect(snapshot[legitJKT] != nil)
      #expect(snapshot[legitJKT]?.requestCount == 5)
      #expect(await server.deviceStore.isEstablished(jkt: legitJKT) == true)
    }
  }
}

@Suite("Client metadata endpoint")
struct ClientMetadataEndpointTests {
  @Test("Serves the configured document verbatim; absent config yields 404")
  func metadataToggle() async throws {
    let (bare, _) = try makeTestConfig()
    let bareServer = try CABServer(config: bare)
    let bareApp = Application(router: bareServer.buildRouter())
    try await bareApp.test(.router) { client in
      try await client.execute(uri: "/oauth-client-metadata.json", method: .get) { response in
        #expect(response.status == .notFound)
      }
    }

    let (config, _) = try makeTestConfig {
      $0.clientMetadata = .object([
        "client_id": .string("https://cab.test/oauth-client-metadata.json"),
        "token_endpoint_auth_method": .string("private_key_jwt"),
        "jwks_uri": .string("https://cab.test/.well-known/jwks.json"),
        "dpop_bound_access_tokens": .bool(true),
      ])
    }
    let server = try CABServer(config: config)
    let app = Application(router: server.buildRouter())
    try await app.test(.router) { client in
      try await client.execute(uri: "/oauth-client-metadata.json", method: .get) { response in
        #expect(response.status == .ok)
        #expect(response.headers[.contentType] == "application/json")
        let parsed = try JSONSerialization.jsonObject(
          with: Data(buffer: response.body)
        ) as? [String: Any]
        #expect(parsed?["token_endpoint_auth_method"] as? String == "private_key_jwt")
        #expect(parsed?["dpop_bound_access_tokens"] as? Bool == true)
      }
    }
  }
}
