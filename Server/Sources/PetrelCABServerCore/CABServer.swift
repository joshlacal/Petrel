import Foundation
import HTTPTypes
import Hummingbird
import Logging

private enum ProxyHeader {
  static let xForwardedFor = HTTPField.Name("X-Forwarded-For")!
}

private actor OnceFlag {
  private var triggered = false

  func triggerIfNeeded() -> Bool {
    guard !triggered else { return false }
    triggered = true
    return true
  }
}

/// Request context that captures the peer socket IP address from the underlying
/// NIO channel so coarse per-IP rate limiting never relies on untrusted headers
/// unless `trusted_proxy_hops` is explicitly configured.
public struct CABRequestContext: RequestContext {
  public var coreContext: CoreRequestContextStorage
  public var peerAddress: String?

  public init(source: ApplicationRequestContextSource) {
    coreContext = .init(source: source)
    peerAddress = source.channel.remoteAddress?.ipAddress
  }
}

/// Assembles the configured server. `init` builds all stateful components;
/// `buildRouter()` wires routes; `buildApplication(logger:)` returns a
/// runnable app.
public struct CABServer: Sendable {
  public let config: ServerConfig
  public let keyStore: KeyStore
  let validator: DPoPValidator
  let replayStore: ReplayStore
  let nonceService: NonceService
  let deviceStore: any DeviceStore
  let minter: AssertionMinter
  let ipRateLimiter: RateLimiter?
  let globalRateLimiter: RateLimiter?
  let rateLimiter: RateLimiter?
  private let xForwardedForWarningFlag = OnceFlag()

  public init(config: ServerConfig) throws {
    self.config = config
    let loadedKeyStore = try KeyStore(config: config)
    keyStore = loadedKeyStore
    validator = DPoPValidator(
      endpointURL: Self.assertionEndpoint(publicUrl: config.publicUrl),
      iatWindow: TimeInterval(config.iatWindowSeconds)
    )
    // When `require_nonce` is enabled (the secure default), server-issued
    // nonces bound proof lifetime to `nonceValidity` (capped at 60s), allowing
    // a much shorter 2×nonceValidity replay retention window (120s instead of
    // 600s) with zero replay gap. When `require_nonce` is disabled, replay
    // memory must outlast the full symmetric ±iatWindow span.
    let nonceValidity = TimeInterval(min(config.iatWindowSeconds, 60))
    let replayTTL = config.requireNonce
      ? nonceValidity * 2
      : TimeInterval(config.iatWindowSeconds * 2)
    let replayEphemeralCap = config.replayCapacity >= 16
      ? max(1, config.replayCapacity / 4)
      : config.replayCapacity
    let replayPerJktCap = config.replayCapacity >= 16
      ? min(256, config.replayCapacity)
      : config.replayCapacity
    replayStore = ReplayStore(
      ttl: replayTTL,
      capacity: config.replayCapacity,
      perJktCapacity: replayPerJktCap,
      ephemeralCapacity: replayEphemeralCap
    )
    nonceService = NonceService(secretBase64: config.nonceSecretBase64, validity: nonceValidity)
    deviceStore = InMemoryDeviceStore(
      deniedJKTs: config.deniedJkts,
      capacity: config.deviceCapacity
    )
    minter = AssertionMinter(
      clientId: config.clientId,
      signingKey: loadedKeyStore.activeKey,
      ttl: TimeInterval(config.assertionTtlSeconds)
    )
    ipRateLimiter = config.rateLimit.map {
      RateLimiter(requestsPerMinute: $0.ipRequestsPerMinute, maxKeys: config.rateLimitCapacity)
    }
    globalRateLimiter = config.rateLimit.map {
      RateLimiter(requestsPerMinute: $0.globalRequestsPerMinute, maxKeys: 1)
    }
    rateLimiter = config.rateLimit.map {
      RateLimiter(requestsPerMinute: $0.requestsPerMinute, maxKeys: config.rateLimitCapacity)
    }
  }

  static func assertionEndpoint(publicUrl: String) -> String {
    let base = publicUrl.hasSuffix("/") ? String(publicUrl.dropLast()) : publicUrl
    return base + "/oauth/client-assertion"
  }

  /// Resolves the client IP for coarse rate limiting.
  /// Never trusts `X-Forwarded-For` unless `trustedProxyHops > 0`.
  static func extractClientIP(
    request: Request,
    peerAddress: String?,
    trustedProxyHops: Int
  ) -> String {
    guard trustedProxyHops > 0 else {
      return peerAddress ?? "unknown"
    }
    let hops = request.headers[values: ProxyHeader.xForwardedFor]
      .flatMap { $0.split(separator: ",") }
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    if hops.count >= trustedProxyHops {
      return hops[hops.count - trustedProxyHops]
    }
    return peerAddress ?? hops.first ?? "unknown"
  }

  public func buildRouter() -> Router<CABRequestContext> {
    let router = Router(context: CABRequestContext.self)

    router.get("/health") { _, _ in "OK" }

    // JWKS must be precomputable — fail at startup, not per request.
    let jwksBody = (try? keyStore.jwksDocument()) ?? Data()
    router.get("/.well-known/jwks.json") { _, _ -> Response in
      Response(
        status: .ok,
        headers: [.contentType: "application/json", .cacheControl: "public, max-age=300"],
        body: .init(byteBuffer: ByteBuffer(data: jwksBody))
      )
    }

    if let metadata = config.clientMetadata {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      let metadataBody = (try? encoder.encode(metadata)) ?? Data()
      router.get("/oauth-client-metadata.json") { _, _ -> Response in
        Response(
          status: .ok,
          headers: [.contentType: "application/json", .cacheControl: "public, max-age=300"],
          body: .init(byteBuffer: ByteBuffer(data: metadataBody))
        )
      }
    }

    let config = self.config
    let validator = self.validator
    let replayStore = self.replayStore
    let nonceService = self.nonceService
    let deviceStore = self.deviceStore
    let minter = self.minter
    let ipRateLimiter = self.ipRateLimiter
    let globalRateLimiter = self.globalRateLimiter
    let rateLimiter = self.rateLimiter
    let xForwardedForWarningFlag = self.xForwardedForWarningFlag

    // Origin policy is scoped to the assertion endpoint only. /health,
    // JWKS, and client-metadata must stay reachable without an Origin
    // header — the AS fetches them server-to-server and load balancers
    // probe /health — so this middleware lives on a route group instead of
    // `router.middlewares`, which would gate every route above.
    let assertionRoutes = router.group("/oauth/client-assertion")
      .add(
        middleware: OriginPolicyMiddleware(
          allowedOrigins: Set(config.allowedOrigins),
          requireOrigin: config.requireOrigin
        )
      )

    // Registered explicitly (rather than relying on the router's 404
    // fallback) so a CORS preflight still reaches OriginPolicyMiddleware,
    // which short-circuits OPTIONS+Origin requests before this ever runs.
    assertionRoutes.on("", method: .options) { _, _ in Response(status: .noContent) }

    assertionRoutes.post { request, context -> Response in
      do {
        if config.trustedProxyHops == 0,
           request.headers[ProxyHeader.xForwardedFor] != nil,
           await xForwardedForWarningFlag.triggerIfNeeded()
        {
          context.logger.warning(
            "X-Forwarded-For header received while trusted_proxy_hops is 0; ignoring header and rate-limiting by peer socket address. Set trusted_proxy_hops if running behind a reverse proxy."
          )
        }

        // Layer 1: Coarse per-client-IP rate limit before DPoP crypto or store writes.
        if let ipRateLimiter {
          let clientIP = CABServer.extractClientIP(
            request: request,
            peerAddress: context.peerAddress,
            trustedProxyHops: config.trustedProxyHops
          )
          if await ipRateLimiter.allow(key: "ip:\(clientIP)") == false {
            throw CABRequestError.rateLimited()
          }
        }

        guard let proof = request.headers[.dpop] else {
          throw CABRequestError.invalidDPoPProof("missing DPoP header")
        }
        let (validated, claims) = try validator.validate(proof: proof)

        if config.requireNonce {
          guard let nonce = claims.nonce, nonceService.isValid(nonce) else {
            throw CABRequestError.useDPoPNonce()
          }
        }

        struct AssertionForm: Decodable {
          let aud: String?
        }
        let form = try? await URLEncodedFormDecoder().decode(
          AssertionForm.self, from: request, context: context
        )
        guard let aud = form?.aud, !aud.isEmpty else {
          throw CABRequestError.invalidRequest("missing aud")
        }
        guard aud.count <= 2048 else {
          throw CABRequestError.invalidRequest("aud exceeds maximum length")
        }
        try CABServer.checkAud(
          aud,
          allowlist: config.audAllowlist,
          allowLoopback: config.permitsLoopbackAud
        )

        if await deviceStore.isDenied(jkt: validated.jkt) {
          context.logger.warning(
            "device refused", metadata: ["jkt": .string(validated.jkt)]
          )
          throw CABRequestError.accessDenied("device refused by policy")
        }

        // Layer 2: Global minting budget before per-jkt, ReplayStore, or DeviceStore writes.
        if let globalRateLimiter, await globalRateLimiter.allow(key: "global") == false {
          throw CABRequestError.rateLimited()
        }

        // Layer 3: Per-jkt device limit before ReplayStore or DeviceStore writes.
        if let rateLimiter, await rateLimiter.allow(key: "jkt:\(validated.jkt)") == false {
          throw CABRequestError.rateLimited()
        }

        let isEstablished = await deviceStore.isEstablished(jkt: validated.jkt)
        switch await replayStore.checkAndInsert(
          jkt: validated.jkt,
          jti: validated.jti,
          isEstablished: isEstablished
        ) {
        case .fresh:
          break
        case .replayed:
          throw CABRequestError.invalidDPoPProof("jti replayed")
        case .saturated:
          throw CABRequestError.temporarilyUnavailable("replay store saturated")
        }
        await deviceStore.record(jkt: validated.jkt, now: Date())

        let assertion = try minter.mint(aud: aud, jkt: validated.jkt)
        context.logger.info(
          "assertion minted",
          metadata: ["jkt": .string(validated.jkt), "aud": .string(aud)]
        )

        struct ClientAssertionResponseBody: ResponseEncodable {
          let clientId: String
          let clientAssertion: String
          enum CodingKeys: String, CodingKey {
            case clientId = "client_id"
            case clientAssertion = "client_assertion"
          }
        }
        let body = ClientAssertionResponseBody(
          clientId: config.clientId, clientAssertion: assertion
        )
        var response = try context.responseEncoder.encode(
          body, from: request, context: context
        )
        response.headers[.cacheControl] = "no-store"
        if config.requireNonce {
          response.headers[.dpopNonce] = nonceService.issue()
        }
        return response
      } catch let error as CABRequestError {
        if error.error != "use_dpop_nonce" {
          context.logger.notice(
            "assertion refused",
            metadata: ["error": .string(error.error), "detail": .string(error.description)]
          )
        }
        return CABServer.errorResponse(error, nonceService: nonceService)
      }
    }

    return router
  }

  static func checkAud(
    _ aud: String,
    allowlist: [String]?,
    allowLoopback: Bool = false
  ) throws {
    guard let url = URL(string: aud), let scheme = url.scheme?.lowercased(), let host = url.host else {
      throw CABRequestError.invalidRequest("aud must be a valid URL")
    }
    let isLoopback = ServerConfig.isLoopbackHost(host)
    guard scheme == "https" || (scheme == "http" && isLoopback && allowLoopback) else {
      throw CABRequestError.invalidRequest("aud must be an https URL")
    }
    if let allowlist, !allowlist.contains(aud) {
      throw CABRequestError.invalidRequest("aud not allowed by this backend")
    }
  }

  static func errorResponse(_ error: CABRequestError, nonceService: NonceService) -> Response {
    struct ErrorBody: Encodable {
      let error: String
      let errorDescription: String
      enum CodingKeys: String, CodingKey {
        case error
        case errorDescription = "error_description"
      }
    }
    let data =
      (try? JSONEncoder().encode(
        ErrorBody(error: error.error, errorDescription: error.description)
      )) ?? Data()
    var headers: HTTPFields = [.contentType: "application/json", .cacheControl: "no-store"]
    if error.error == "use_dpop_nonce" {
      headers[.dpopNonce] = nonceService.issue()
    }
    return Response(
      status: .init(code: error.status, reasonPhrase: ""),
      headers: headers,
      body: .init(byteBuffer: ByteBuffer(data: data))
    )
  }

  public func buildApplication(logger: Logger) -> some ApplicationProtocol {
    Application(
      router: buildRouter(),
      configuration: .init(
        address: .hostname(config.host, port: config.port),
        serverName: "petrel-cab-server"
      ),
      logger: logger
    )
  }
}
