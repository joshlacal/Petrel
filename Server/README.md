# Petrel CAB Server

The Petrel client assertion backend (CAB) signs short-lived OAuth client assertions for mobile and browser apps. The app keeps its proof-of-possession (DPoP) key and session tokens. The backend holds the confidential client signing key and verifies the app’s DPoP proof before issuing an assertion. [CAB request and response contract](../docs/cab-backend-contract.md)

## Quickstart

Use Swift 6.4 or later to resolve the root Petrel package. From the repository root, generate a signing key:

```bash
cd Server
swift run petrel-cab-server generate-key --kid cab-key-1
```

Copy the PEM output to `keys/cab-key-1.pem` (`Server/keys/` and `*.pem` are gitignored — never commit this file). Then copy and edit the config:

```bash
cp config.example.json config.json
# Edit config.json to set client_id and public_url to your URLs
```

Start the server:

```bash
swift run petrel-cab-server serve --config config.json
```

Verify it works:

```bash
curl -s http://127.0.0.1:8080/health                        # → OK
curl -s http://127.0.0.1:8080/.well-known/jwks.json | jq .  # → JWKS document
```

## Using it from Petrel

In your Petrel client, configure OAuth with the CAB backend:

```swift
let client = try await ATProtoClient(
  oauthConfig: myOAuthConfig,
  namespace: "my-app",
  authMode: .cab(backendURL: URL(string: "https://cab.example.com")!)
)
```

The `client_id` in your `OAuthConfig` must match the backend's `client_id` field (both must be the full https metadata URL).

## Configuration reference

Set these fields in `config.json`. The last column lists the supported environment overrides.

| Field | Default | Meaning | Env Override |
|-------|---------|---------|--------------|
| `client_id` | required | Full https URL to your client metadata document (no trailing slash) | `CAB_CLIENT_ID` |
| `public_url` | required | External https URL the AS will use to fetch your metadata and JWKS | `CAB_PUBLIC_URL` |
| `host` | `127.0.0.1` | Bind address for the server | `CAB_HOST` |
| `port` | `8080` | Bind port | `CAB_PORT` |
| `keys` | required | Array of signing keys; each has `kid` and `pem_path` | `CAB_KEY_PEM_BASE64` (for inline key) and `CAB_KEY_KID` |
| `active_kid` | required | Which `kid` to use for new assertions | `CAB_ACTIVE_KID` |
| `allowed_origins` | `[]` | CORS whitelist; browser clients must have their Origin listed here; empty list rejects all requests with an Origin header, but requests without Origin (native apps, curl) pass unless `require_origin` is true | `CAB_ALLOWED_ORIGINS` (comma-separated) |
| `require_origin` | `false` | If true, reject requests without Origin header | `CAB_REQUIRE_ORIGIN` |
| `aud_allowlist` | required unless `allow_any_https_aud` is `true` | Only mint assertions for these ATProto authorization server issuer URLs | `CAB_AUD_ALLOWLIST` (comma-separated) |
| `allow_any_https_aud` | `false` | Explicitly opt in to multi-PDS minting for any `https://` audience URL when `aud_allowlist` is not set | `CAB_ALLOW_ANY_HTTPS_AUD` |
| `allow_loopback_aud` | `false` | Allow `http://127.0.0.1`, `http://localhost`, and `http://[::1]` audience URLs even when `public_url` is `https://` (automatically allowed when `public_url` is loopback) | `CAB_ALLOW_LOOPBACK_AUD` |
| `assertion_ttl_seconds` | `60` | How long assertions remain valid (AS enforces 60s max) | (none) |
| `iat_window_seconds` | `300` | Clock window for the incoming DPoP proof’s issued-at time | (none) |
| `require_nonce` | `true` | Require and validate server-issued DPoP nonces (also tightens replay retention to 120s) | `CAB_REQUIRE_NONCE` |
| `nonce_secret_base64` | `null` | Base64-encoded shared secret for nonce validation; if not set with `require_nonce: true`, each process generates a random secret (nonces will fail across restarts or load-balanced instances) | `CAB_NONCE_SECRET_BASE64` |
| `denied_jkts` | `[]` | Device public key thumbprints to reject | `CAB_DENIED_JKTS` (comma-separated) |
| `trusted_proxy_hops` | `0` | Number of trusted reverse proxies in front of the server; `X-Forwarded-For` is ignored unless this is `> 0` | `CAB_TRUSTED_PROXY_HOPS` |
| `rate_limit.requests_per_minute` | `60` | Per-device-key (`jkt`) limit | `CAB_RATE_LIMIT_RPM` |
| `rate_limit.ip_requests_per_minute` | `300` | Coarse per-client-IP limit applied before DPoP verification and store writes | `CAB_IP_RATE_LIMIT_RPM` |
| `rate_limit.global_requests_per_minute` | `6000` | Global assertion-minting budget across all callers | `CAB_GLOBAL_RATE_LIMIT_RPM` |
| `replay_capacity` | `50000` | Maximum `(jkt, jti)` entries in the partitioned DPoP replay store | `CAB_REPLAY_CAPACITY` |
| `device_capacity` | `10000` | Maximum tracked device keys (established devices are protected from one-shot key eviction) | `CAB_DEVICE_CAPACITY` |
| `rate_limit_capacity` | `10000` | Maximum keys tracked by the IP and per-`jkt` rate limiters | `CAB_RATE_LIMIT_CAPACITY` |
| `client_metadata.*` | absent | OAuth client metadata served at `client_id` URL; see OAuth metadata spec | (none) |

To use `CAB_KEY_PEM_BASE64`: base64-encode your PEM file and pass the string; the server will decode and load it in memory rather than from disk. In env-only deployments (such as Docker), set either `CAB_AUD_ALLOWLIST` or `CAB_ALLOW_ANY_HTTPS_AUD=true` alongside `CAB_CLIENT_ID`, `CAB_PUBLIC_URL`, and `CAB_KEY_PEM_BASE64`.

## Upgrading

If you are upgrading an existing configuration, review these default changes before deploying:

- **`aud_allowlist` is now required at startup.** Existing configs that omit `aud_allowlist` will fail to start. Set `aud_allowlist` (or `CAB_AUD_ALLOWLIST`) to the authorization server issuer URLs you want to mint assertions for. To keep the old behavior of minting for any `https://` audience URL, set `"allow_any_https_aud": true` (or `CAB_ALLOW_ANY_HTTPS_AUD=true`).
- **`require_nonce` now defaults to `true`.** Clients will receive a `use_dpop_nonce` challenge and retry with a server-issued nonce. To keep the old behavior without nonce challenges, set `"require_nonce": false` (or `CAB_REQUIRE_NONCE=false`). When running multiple CAB server instances with `require_nonce: true`, configure the same `nonce_secret_base64` (or `CAB_NONCE_SECRET_BASE64`) on every instance so a nonce issued by one instance can be verified by another.
- **Reverse proxies and `trusted_proxy_hops`.** Layered rate limiting is now enabled by default (including `rate_limit.ip_requests_per_minute: 300`; set `"rate_limit": null` to keep the old behavior with rate limiting disabled). With `trusted_proxy_hops` at its default of `0`, `X-Forwarded-For` is ignored and rate limiting keys on the peer socket address, so every client behind a reverse proxy shares one address and one 300-requests-per-minute budget. Set `trusted_proxy_hops` (or `CAB_TRUSTED_PROXY_HOPS`) to the number of trusted proxies in front of the server (for example `1` for a single reverse proxy). The server also logs a warning once if it receives an `X-Forwarded-For` header while `trusted_proxy_hops` is `0`.

## Signing keys and authorization servers

`active_kid` selects the key the CAB uses for new assertions. The CAB publishes the public keys from its key store at `/.well-known/jwks.json`. When rotating keys, account for assertions already issued and for the authorization server’s key cache. A provider that pins the signing key to a session may require the user to sign in again on the next refresh.

The supplied metadata uses a web client, an HTTPS callback, ES256 and `private_key_jwt`. Configure the callback, issuer audience and metadata URLs for the authorization server you intend to use. Serve the CAB behind TLS and keep the clocks of the client, CAB and authorization server synchronized. [Example configuration](config.example.json)

## Request checks

The CAB verifies DPoP proofs, checks for replay, and includes the requester’s public key thumbprint in the signed assertion’s `cnf.jkt` claim. The authorization server decides whether to accept the assertion. Check its binding policy when relying on that claim.

Use `denied_jkts` to refuse future assertion requests from a known device key and `rate_limit` to limit requests per key. Both controls apply to the assertion endpoint. Token issuance and revocation belong to the authorization server. If multiple CAB instances validate nonces, configure the same `nonce_secret_base64` on each so a challenge from one can be verified by another.

## Deployment

### Docker

The checked-in Dockerfile uses Swift 6.1 in both stages. Its build stage cannot resolve the root Petrel manifest, which requires Swift 6.4. To run this revision, build the server with Swift 6.4 or later using the quickstart above. [Dockerfile](Dockerfile) · [Root package manifest](../Package.swift)

### systemd

On Linux, create the `cab` service user and group if needed. From the repository root, build the release executable and install the configuration and key files you prepared under `Server/`.

```bash
swift build --package-path Server -c release --product petrel-cab-server
sudo mkdir -p /opt/petrel-cab-server/keys
sudo cp Server/.build/release/petrel-cab-server /opt/petrel-cab-server/
sudo cp Server/config.json /opt/petrel-cab-server/
sudo cp Server/keys/*.pem /opt/petrel-cab-server/keys/
sudo chown -R cab:cab /opt/petrel-cab-server
sudo chmod 600 /opt/petrel-cab-server/keys/*.pem
```

Install the systemd unit:

```bash
sudo cp Server/deploy/petrel-cab-server.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable petrel-cab-server
sudo systemctl start petrel-cab-server
```

Check status:

```bash
sudo systemctl status petrel-cab-server
sudo journalctl -u petrel-cab-server -f
```

## OAuth authorization server adapter and example

`PetrelOAuthServer`, the framework-agnostic AT Protocol OAuth authorization server, and `PetrelOAuthServerHummingbird`, its Hummingbird adapter and pinned SwiftNIO transport, are products of the root Petrel package. The adapter needs the `OAuthServerHummingbird` package trait, which brings in Hummingbird and SwiftNIO:

```swift
.package(url: "https://github.com/joshlacal/Petrel.git", from: "4.0.0", traits: ["OAuthServerHummingbird"])
```

Enable the trait in the consuming manifest to build the adapter and its transport dependencies.

- `OAuthServerHummingbird.addRoutes(to:server:)` registers every authorization-server endpoint on a Hummingbird router. `OAuthServerHummingbird.authenticate(_:verifier:publicOrigin:)` adapts a Hummingbird request for the resource-server verifier.
- `PinnedNIOOAuthRemoteTransport` is the pinning transport that `OAuthRemoteDocumentFetcher` requires for client metadata, JWKS and lexicon fetches.

This package holds what uses them:
- `petrel-oauth-server-example` is a complete, runnable server: in-memory stores, one demo account, loopback development clients accepted, and one DPoP-protected XRPC route.

```
swift run petrel-oauth-server-example --port 8787
```

The account is `demo.test` with password `petrel-demo`. Any `http://localhost` development client can sign in; discoverable clients are fetched from their `client_id` URL.

`Tests/PetrelOAuthServerHummingbirdTests` drives the example through the whole flow (discovery, pushed authorization request, sign-in, consent, code exchange, a DPoP-protected resource request, refresh, revocation), once through the router and once over a real loopback TCP connection.

The Swift client can also sign in to the Kotlin loopback example and fetch the authenticated account with its generated `getSession` endpoint. Start the Kotlin fixture from the repository root:

```sh
(cd kotlin && ./gradlew runOAuthLoopbackServer --args='--port 18787')
```

In another terminal, run the public-client check against that port:

```sh
PETREL_E2E_EXTERNAL_ISSUER_PORT=18787 swift test --package-path Server --filter externalIssuer
```

The check uses the demo account and a local DID resolver. The OAuth discovery documents, browser forms, token exchange and protected resource request go over HTTP to the running issuer.

The tests in `PetrelCABIntegrationTests` that call deployed services run only when `PETREL_LIVE_NETWORK_TESTS=1`.
