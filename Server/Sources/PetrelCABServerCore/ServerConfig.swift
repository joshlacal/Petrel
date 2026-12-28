import Foundation

public enum ConfigError: Error, Equatable, CustomStringConvertible {
  case fileNotReadable(String)
  case missingField(String)
  case unknownActiveKid(String)
  case invalidKeyMaterial(kid: String)
  case invalidURL(field: String, value: String)
  case invalidValue(field: String, value: String)

  public var description: String {
    switch self {
    case let .fileNotReadable(path): "config file not readable: \(path)"
    case let .missingField(name): "missing required config field: \(name)"
    case let .unknownActiveKid(kid): "active_kid \"\(kid)\" is not in keys"
    case let .invalidKeyMaterial(kid): "key \"\(kid)\" has no loadable PEM (need pem_path or pem_base64 containing a P-256 private key)"
    case let .invalidURL(field, value): "\(field) must be an https URL (or http on 127.0.0.1/localhost for development): \(value)"
    case let .invalidValue(field, value): "\(field) has invalid value: \(value)"
    }
  }
}

public struct KeyConfig: Codable, Sendable, Equatable {
  public var kid: String
  public var pemPath: String?
  public var pemBase64: String?

  enum CodingKeys: String, CodingKey {
    case kid
    case pemPath = "pem_path"
    case pemBase64 = "pem_base64"
  }

  public init(kid: String, pemPath: String? = nil, pemBase64: String? = nil) {
    self.kid = kid
    self.pemPath = pemPath
    self.pemBase64 = pemBase64
  }
}

public struct RateLimitConfig: Codable, Sendable, Equatable {
  public static let defaultRequestsPerMinute = 60
  public static let defaultIPRequestsPerMinute = 300
  public static let defaultGlobalRequestsPerMinute = 6_000

  public var requestsPerMinute: Int
  public var ipRequestsPerMinute: Int
  public var globalRequestsPerMinute: Int

  enum CodingKeys: String, CodingKey {
    case requestsPerMinute = "requests_per_minute"
    case ipRequestsPerMinute = "ip_requests_per_minute"
    case globalRequestsPerMinute = "global_requests_per_minute"
  }

  public init(
    requestsPerMinute: Int = Self.defaultRequestsPerMinute,
    ipRequestsPerMinute: Int = Self.defaultIPRequestsPerMinute,
    globalRequestsPerMinute: Int = Self.defaultGlobalRequestsPerMinute
  ) {
    self.requestsPerMinute = requestsPerMinute
    self.ipRequestsPerMinute = ipRequestsPerMinute
    self.globalRequestsPerMinute = globalRequestsPerMinute
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    requestsPerMinute = try container.decodeIfPresent(Int.self, forKey: .requestsPerMinute)
      ?? Self.defaultRequestsPerMinute
    ipRequestsPerMinute = try container.decodeIfPresent(Int.self, forKey: .ipRequestsPerMinute)
      ?? Self.defaultIPRequestsPerMinute
    globalRequestsPerMinute = try container.decodeIfPresent(Int.self, forKey: .globalRequestsPerMinute)
      ?? Self.defaultGlobalRequestsPerMinute
  }
}

public struct ServerConfig: Codable, Sendable, Equatable {
  public var clientId: String
  public var publicUrl: String
  public var host: String
  public var port: Int
  public var keys: [KeyConfig]
  public var activeKid: String
  public var allowedOrigins: [String]
  public var requireOrigin: Bool
  public var audAllowlist: [String]?
  public var allowAnyHttpsAud: Bool
  public var allowLoopbackAud: Bool
  public var assertionTtlSeconds: Int
  public var iatWindowSeconds: Int
  public var requireNonce: Bool
  public var nonceSecretBase64: String?
  public var deniedJkts: [String]
  public var clientMetadata: JSONValue?
  public var rateLimit: RateLimitConfig?
  public var replayCapacity: Int
  public var deviceCapacity: Int
  public var rateLimitCapacity: Int
  public var trustedProxyHops: Int

  enum CodingKeys: String, CodingKey {
    case clientId = "client_id"
    case publicUrl = "public_url"
    case host
    case port
    case keys
    case activeKid = "active_kid"
    case allowedOrigins = "allowed_origins"
    case requireOrigin = "require_origin"
    case audAllowlist = "aud_allowlist"
    case allowAnyHttpsAud = "allow_any_https_aud"
    case allowLoopbackAud = "allow_loopback_aud"
    case assertionTtlSeconds = "assertion_ttl_seconds"
    case iatWindowSeconds = "iat_window_seconds"
    case requireNonce = "require_nonce"
    case nonceSecretBase64 = "nonce_secret_base64"
    case deniedJkts = "denied_jkts"
    case clientMetadata = "client_metadata"
    case rateLimit = "rate_limit"
    case replayCapacity = "replay_capacity"
    case deviceCapacity = "device_capacity"
    case rateLimitCapacity = "rate_limit_capacity"
    case trustedProxyHops = "trusted_proxy_hops"
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    clientId = try container.decodeIfPresent(String.self, forKey: .clientId) ?? ""
    publicUrl = try container.decodeIfPresent(String.self, forKey: .publicUrl) ?? ""
    host = try container.decodeIfPresent(String.self, forKey: .host) ?? "127.0.0.1"
    port = try container.decodeIfPresent(Int.self, forKey: .port) ?? 8080
    keys = try container.decodeIfPresent([KeyConfig].self, forKey: .keys) ?? []
    activeKid = try container.decodeIfPresent(String.self, forKey: .activeKid) ?? ""
    allowedOrigins = try container.decodeIfPresent([String].self, forKey: .allowedOrigins) ?? []
    requireOrigin = try container.decodeIfPresent(Bool.self, forKey: .requireOrigin) ?? false
    audAllowlist = try container.decodeIfPresent([String].self, forKey: .audAllowlist)
    allowAnyHttpsAud = try container.decodeIfPresent(Bool.self, forKey: .allowAnyHttpsAud) ?? false
    allowLoopbackAud = try container.decodeIfPresent(Bool.self, forKey: .allowLoopbackAud) ?? false
    assertionTtlSeconds = try container.decodeIfPresent(Int.self, forKey: .assertionTtlSeconds) ?? 60
    iatWindowSeconds = try container.decodeIfPresent(Int.self, forKey: .iatWindowSeconds) ?? 300
    requireNonce = try container.decodeIfPresent(Bool.self, forKey: .requireNonce) ?? true
    nonceSecretBase64 = try container.decodeIfPresent(String.self, forKey: .nonceSecretBase64)
    deniedJkts = try container.decodeIfPresent([String].self, forKey: .deniedJkts) ?? []
    clientMetadata = try container.decodeIfPresent(JSONValue.self, forKey: .clientMetadata)
    if container.contains(.rateLimit) {
      rateLimit = try container.decodeIfPresent(RateLimitConfig.self, forKey: .rateLimit)
    } else {
      rateLimit = RateLimitConfig()
    }
    replayCapacity = try container.decodeIfPresent(Int.self, forKey: .replayCapacity) ?? 50_000
    deviceCapacity = try container.decodeIfPresent(Int.self, forKey: .deviceCapacity) ?? 10_000
    rateLimitCapacity = try container.decodeIfPresent(Int.self, forKey: .rateLimitCapacity) ?? 10_000
    trustedProxyHops = try container.decodeIfPresent(Int.self, forKey: .trustedProxyHops) ?? 0
  }

  /// Whether loopback `http://` audience URLs are permitted (either because
  /// `public_url` itself is loopback or `allow_loopback_aud` was opted into).
  public var permitsLoopbackAud: Bool {
    allowLoopbackAud || Self.isLoopbackURL(publicUrl)
  }

  /// Loads config from an optional JSON file, then applies environment
  /// overrides, then validates. Env-only operation (path == nil) is supported.
  public static func load(
    path: String?,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) throws -> ServerConfig {
    var config: ServerConfig
    if let path {
      guard let data = FileManager.default.contents(atPath: path) else {
        throw ConfigError.fileNotReadable(path)
      }
      config = try JSONDecoder().decode(ServerConfig.self, from: data)
    } else {
      config = try JSONDecoder().decode(ServerConfig.self, from: Data("{}".utf8))
    }

    if let value = environment["CAB_CLIENT_ID"] { config.clientId = value }
    if let value = environment["CAB_PUBLIC_URL"] { config.publicUrl = value }
    if let value = environment["CAB_HOST"] { config.host = value }
    if let value = environment["CAB_PORT"] {
      guard let port = Int(value) else {
        throw ConfigError.invalidValue(field: "port", value: value)
      }
      config.port = port
    }
    if let value = environment["CAB_ACTIVE_KID"] { config.activeKid = value }
    if let value = environment["CAB_KEY_PEM_BASE64"] {
      // The env-provided key takes precedence over any file-configured
      // keys: replace (not append), and force activeKid to match — a
      // stale file activeKid pointing at a now-absent file key would
      // otherwise abort startup (or KeyStore would keep trying the file's
      // pem_path), defeating the env override for containerized deploys.
      let kid = environment["CAB_KEY_KID"] ?? "cab-key-1"
      config.keys = [KeyConfig(kid: kid, pemBase64: value)]
      config.activeKid = kid
    }
    if let value = environment["CAB_ALLOWED_ORIGINS"] {
      config.allowedOrigins = value.split(separator: ",").map {
        $0.trimmingCharacters(in: .whitespaces)
      }.filter { !$0.isEmpty }
    }
    if let value = environment["CAB_REQUIRE_ORIGIN"] {
      config.requireOrigin = try parseBool(value, field: "require_origin")
    }
    if let value = environment["CAB_AUD_ALLOWLIST"] {
      config.audAllowlist = value.split(separator: ",").map {
        $0.trimmingCharacters(in: .whitespaces)
      }.filter { !$0.isEmpty }
    }
    if let value = environment["CAB_ALLOW_ANY_HTTPS_AUD"] {
      config.allowAnyHttpsAud = try parseBool(value, field: "allow_any_https_aud")
    }
    if let value = environment["CAB_ALLOW_LOOPBACK_AUD"] {
      config.allowLoopbackAud = try parseBool(value, field: "allow_loopback_aud")
    }
    if let value = environment["CAB_REQUIRE_NONCE"] {
      config.requireNonce = try parseBool(value, field: "require_nonce")
    }
    if let value = environment["CAB_NONCE_SECRET_BASE64"] { config.nonceSecretBase64 = value }
    if let value = environment["CAB_DENIED_JKTS"] {
      config.deniedJkts = value.split(separator: ",").map {
        $0.trimmingCharacters(in: .whitespaces)
      }.filter { !$0.isEmpty }
    }
    if let value = environment["CAB_RATE_LIMIT_RPM"] {
      guard let rpm = Int(value) else {
        throw ConfigError.invalidValue(field: "requests_per_minute", value: value)
      }
      var rl = config.rateLimit ?? RateLimitConfig()
      rl.requestsPerMinute = rpm
      config.rateLimit = rl
    }
    if let value = environment["CAB_IP_RATE_LIMIT_RPM"] {
      guard let rpm = Int(value) else {
        throw ConfigError.invalidValue(field: "ip_requests_per_minute", value: value)
      }
      var rl = config.rateLimit ?? RateLimitConfig()
      rl.ipRequestsPerMinute = rpm
      config.rateLimit = rl
    }
    if let value = environment["CAB_GLOBAL_RATE_LIMIT_RPM"] {
      guard let rpm = Int(value) else {
        throw ConfigError.invalidValue(field: "global_requests_per_minute", value: value)
      }
      var rl = config.rateLimit ?? RateLimitConfig()
      rl.globalRequestsPerMinute = rpm
      config.rateLimit = rl
    }
    if let value = environment["CAB_REPLAY_CAPACITY"] {
      guard let cap = Int(value) else {
        throw ConfigError.invalidValue(field: "replay_capacity", value: value)
      }
      config.replayCapacity = cap
    }
    if let value = environment["CAB_DEVICE_CAPACITY"] {
      guard let cap = Int(value) else {
        throw ConfigError.invalidValue(field: "device_capacity", value: value)
      }
      config.deviceCapacity = cap
    }
    if let value = environment["CAB_RATE_LIMIT_CAPACITY"] {
      guard let cap = Int(value) else {
        throw ConfigError.invalidValue(field: "rate_limit_capacity", value: value)
      }
      config.rateLimitCapacity = cap
    }
    if let value = environment["CAB_TRUSTED_PROXY_HOPS"] {
      guard let hops = Int(value) else {
        throw ConfigError.invalidValue(field: "trusted_proxy_hops", value: value)
      }
      config.trustedProxyHops = hops
    }

    try config.validate()
    return config
  }

  public func validate() throws {
    guard !clientId.isEmpty else { throw ConfigError.missingField("client_id") }
    guard !publicUrl.isEmpty else { throw ConfigError.missingField("public_url") }
    try Self.requireWebURL(clientId, field: "client_id")
    try Self.requireWebURL(publicUrl, field: "public_url")
    guard !keys.isEmpty else { throw ConfigError.missingField("keys") }
    guard keys.contains(where: { $0.kid == activeKid }) else {
      throw ConfigError.unknownActiveKid(activeKid)
    }
    for key in keys where key.pemPath == nil && key.pemBase64 == nil {
      throw ConfigError.invalidKeyMaterial(kid: key.kid)
    }
    let hasAudAllowlist = !(audAllowlist?.isEmpty ?? true)
    guard hasAudAllowlist || allowAnyHttpsAud else {
      throw ConfigError.missingField("aud_allowlist")
    }
    if let audAllowlist {
      for aud in audAllowlist {
        try Self.requireWebURL(aud, field: "aud_allowlist", allowLoopback: permitsLoopbackAud)
      }
    }
    guard replayCapacity > 0 else { throw ConfigError.invalidValue(field: "replay_capacity", value: "\(replayCapacity)") }
    guard deviceCapacity > 0 else { throw ConfigError.invalidValue(field: "device_capacity", value: "\(deviceCapacity)") }
    guard rateLimitCapacity > 0 else { throw ConfigError.invalidValue(field: "rate_limit_capacity", value: "\(rateLimitCapacity)") }
    guard trustedProxyHops >= 0 else { throw ConfigError.invalidValue(field: "trusted_proxy_hops", value: "\(trustedProxyHops)") }
    guard assertionTtlSeconds > 0 else { throw ConfigError.invalidValue(field: "assertion_ttl_seconds", value: "\(assertionTtlSeconds)") }
    guard iatWindowSeconds > 0 else { throw ConfigError.invalidValue(field: "iat_window_seconds", value: "\(iatWindowSeconds)") }
    guard port >= 0 && port <= 65535 else { throw ConfigError.invalidValue(field: "port", value: "\(port)") }
    if let rl = rateLimit {
      guard rl.requestsPerMinute > 0 else {
        throw ConfigError.invalidValue(field: "requests_per_minute", value: "\(rl.requestsPerMinute)")
      }
      guard rl.ipRequestsPerMinute > 0 else {
        throw ConfigError.invalidValue(field: "ip_requests_per_minute", value: "\(rl.ipRequestsPerMinute)")
      }
      guard rl.globalRequestsPerMinute > 0 else {
        throw ConfigError.invalidValue(field: "global_requests_per_minute", value: "\(rl.globalRequestsPerMinute)")
      }
    }
  }

  static func isLoopbackHost(_ host: String) -> Bool {
    let lowered = host.lowercased()
    return lowered == "127.0.0.1" || lowered == "localhost" || lowered == "::1" || lowered == "[::1]"
  }

  static func isLoopbackURL(_ value: String) -> Bool {
    guard let url = URL(string: value), let host = url.host else {
      return false
    }
    return isLoopbackHost(host)
  }

  private static func parseBool(_ value: String, field: String) throws -> Bool {
    switch value.trimmingCharacters(in: .whitespaces).lowercased() {
    case "true", "1":
      return true
    case "false", "0":
      return false
    default:
      throw ConfigError.invalidValue(field: field, value: value)
    }
  }

  /// https required; plain http allowed only on loopback hosts when `allowLoopback` is true.
  static func requireWebURL(_ value: String, field: String, allowLoopback: Bool = true) throws {
    guard let url = URL(string: value), let scheme = url.scheme?.lowercased(), let host = url.host else {
      throw ConfigError.invalidURL(field: field, value: value)
    }
    if scheme == "https" { return }
    if scheme == "http", allowLoopback, isLoopbackHost(host) { return }
    throw ConfigError.invalidURL(field: field, value: value)
  }
}
