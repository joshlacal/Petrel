//! Space delegation, credential, and client-attestation JWT minting & verification.

use std::collections::HashMap;

use petrel_core::{Did, SpaceRef};
use petrel_crypto::{
    ATProtoCrypto, ATProtoJWTVerificationKey, ATProtoSignatureVerificationOptions, Hex,
    JWTBase64URL, K256Keypair, P256DIDKey, P256Keypair, PublicKey, StrictJSON,
    curve::ATProtoKeyCurve,
    rt::{BoxFuture, MaybeSend, MaybeSync},
};
use serde::{Deserialize, Serialize};
use url::{Host, Url};

use crate::error::{Result, SpaceError, parse_space_ref};

/// JWT `typ` for space delegation tokens (`com.atproto.space.getDelegationToken`).
pub const DELEGATION_JWT_TYP: &str = "atproto-space-delegation+jwt";
/// JWT `typ` for space credentials issued by `authorizeSpaceSync`.
pub const CREDENTIAL_JWT_TYP: &str = "atproto-space-credential+jwt";
/// JWT `typ` for client attestation tokens.
pub const CLIENT_ATTESTATION_JWT_TYP: &str = "atproto-client-attestation+jwt";

/// Maximum lifetime of a delegation JWT in seconds (per ATProto Spaces spec).
pub const MAX_DELEGATION_LIFETIME_SECS: i64 = 60;
/// Maximum lifetime of a space credential JWT in seconds (60 minutes per Proposal 0016 / TS).
pub const MAX_CREDENTIAL_LIFETIME_SECS: i64 = 3600;
/// Default lifetime of a client attestation JWT in seconds (60 seconds per Proposal 0016 / TS / Go).
pub const DEFAULT_CLIENT_ATTESTATION_LIFETIME_SECS: i64 = 60;
/// Maximum lifetime of a client attestation JWT in seconds (5 minutes).
pub const MAX_CLIENT_ATTESTATION_LIFETIME_SECS: i64 = 300;
/// Default clock skew leeway in seconds.
pub const CLOCK_SKEW_SECS: i64 = 60;

/// Format the canonical Proposal 0016 space host audience (`"${spaceDid}#atproto_pds"`).
pub fn space_host_audience(space_did: &Did) -> String {
    format!("{space_did}#atproto_pds")
}

/// Validate an ATProto OAuth discoverable `client_id` HTTPS URL used by `atproto-client-attestation+jwt`.
///
/// Rejects DIDs, non-HTTPS schemes, IP/localhost hosts, userinfo, fragments, explicit
/// non-default ports, query strings (including an empty `?`), and an empty or root (`/`) path,
/// matching the atproto OAuth discoverable `client_id` rules.
pub fn validate_client_id_url(raw: &str) -> Result<Url> {
    let url = Url::parse(raw)
        .map_err(|e| SpaceError::InvalidUri(format!("invalid client_id URL '{raw}': {e}")))?;
    if url.scheme() != "https" {
        return Err(SpaceError::InvalidUri(format!(
            "client_id must be an https:// URL, got '{raw}'"
        )));
    }
    if !url.username().is_empty() || url.password().is_some() {
        return Err(SpaceError::InvalidUri(format!(
            "client_id URL must not contain userinfo: '{raw}'"
        )));
    }
    if url.fragment().is_some() {
        return Err(SpaceError::InvalidUri(format!(
            "client_id URL must not contain a fragment: '{raw}'"
        )));
    }
    // `Url::port()` is `None` for the scheme default (`:443` normalizes away).
    if url.port().is_some() {
        return Err(SpaceError::InvalidUri(format!(
            "client_id URL must not specify a non-default port: '{raw}'"
        )));
    }
    if url.query().is_some() {
        return Err(SpaceError::InvalidUri(format!(
            "client_id URL must not contain a query string: '{raw}'"
        )));
    }
    if url.path().is_empty() || url.path() == "/" {
        return Err(SpaceError::InvalidUri(format!(
            "client_id URL must have a non-root path: '{raw}'"
        )));
    }
    match url.host() {
        Some(Host::Domain(domain))
            if !domain.is_empty()
                && !domain.eq_ignore_ascii_case("localhost")
                && !domain.to_ascii_lowercase().ends_with(".localhost") => {}
        _ => {
            return Err(SpaceError::InvalidUri(format!(
                "client_id URL must have a non-localhost domain host: '{raw}'"
            )));
        }
    }
    Ok(url)
}

/// Signing algorithm supported for Spaces JWTs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum JwtAlgorithm {
    /// ECDSA P-256 with SHA-256 (`ES256`).
    ES256,
    /// ECDSA secp256k1 with SHA-256 (`ES256K`).
    ES256K,
}

impl JwtAlgorithm {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::ES256 => "ES256",
            Self::ES256K => "ES256K",
        }
    }

    pub fn parse(raw: &str) -> Result<Self> {
        match raw {
            "ES256" => Ok(Self::ES256),
            "ES256K" => Ok(Self::ES256K),
            other => Err(SpaceError::UnsupportedAlgorithm(other.to_owned())),
        }
    }
}

/// A local ECDSA signing keypair (P-256 or secp256k1) producing canonical low-S 64-byte signatures.
#[derive(Clone)]
pub enum SigningKeyPair {
    P256(P256Keypair),
    K256(K256Keypair),
}

impl core::fmt::Debug for SigningKeyPair {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self {
            Self::P256(kp) => f
                .debug_tuple("SigningKeyPair::P256")
                .field(&kp.did_key())
                .finish(),
            Self::K256(kp) => f
                .debug_tuple("SigningKeyPair::K256")
                .field(&kp.did_key())
                .finish(),
        }
    }
}

impl SigningKeyPair {
    /// Generate a fresh P-256 signing keypair.
    pub fn generate_p256() -> Result<Self> {
        P256Keypair::generate()
            .map(Self::P256)
            .map_err(|e| SpaceError::KemError(e.to_string()))
    }

    /// Generate a fresh secp256k1 signing keypair.
    pub fn generate_k256() -> Result<Self> {
        K256Keypair::generate()
            .map(Self::K256)
            .map_err(|e| SpaceError::KemError(e.to_string()))
    }

    /// Construct a P-256 signing keypair from a 32-byte big-endian private scalar.
    pub fn from_p256_bytes(secret: &[u8]) -> Result<Self> {
        P256Keypair::from_raw(secret)
            .map(Self::P256)
            .map_err(|e| SpaceError::InvalidKeyMaterial(e.to_string()))
    }

    /// Construct a secp256k1 signing keypair from a 32-byte big-endian private scalar.
    pub fn from_k256_bytes(secret: &[u8]) -> Result<Self> {
        K256Keypair::from_raw(secret)
            .map(Self::K256)
            .map_err(|e| SpaceError::InvalidKeyMaterial(e.to_string()))
    }

    /// Return the JWT `alg` name (`"ES256"` or `"ES256K"`).
    pub fn algorithm(&self) -> JwtAlgorithm {
        match self {
            Self::P256(_) => JwtAlgorithm::ES256,
            Self::K256(_) => JwtAlgorithm::ES256K,
        }
    }

    /// Return the corresponding public key.
    pub fn public_key(&self) -> PublicKey {
        match self {
            Self::P256(kp) => kp.public_key().clone(),
            Self::K256(kp) => kp.public_key().clone(),
        }
    }

    /// Return the `did:key:` representation of the public key.
    pub fn did_key(&self) -> Result<String> {
        Ok(match self {
            Self::P256(kp) => kp.did_key(),
            Self::K256(kp) => kp.did_key(),
        })
    }

    /// Export raw 32-byte private key scalar.
    pub fn raw_secret_bytes(&self) -> Result<zeroize::Zeroizing<[u8; 32]>> {
        Ok(match self {
            Self::P256(kp) => kp.export_raw_representation(),
            Self::K256(kp) => kp.export_raw_representation(),
        })
    }

    /// Sign `message` with ECDSA-SHA256, returning 64-byte compact low-S `r || s`.
    pub fn sign(&self, message: &[u8]) -> Result<Vec<u8>> {
        match self {
            Self::P256(kp) => kp
                .sign_sync(message)
                .map(|sig| sig.to_vec())
                .map_err(|e| SpaceError::InvalidKeyMaterial(e.to_string())),
            Self::K256(kp) => kp
                .sign_sync(message)
                .map(|sig| sig.to_vec())
                .map_err(|e| SpaceError::InvalidKeyMaterial(e.to_string())),
        }
    }
}

/// Resolver used during JWT verification to obtain a DID's signing verification key.
pub trait SigningKeyResolver: MaybeSend + MaybeSync {
    /// Resolve the signing verification key for `did` and optional `kid` (default `#atproto`).
    ///
    /// When `force_refresh` is `true`, implementations should bypass any cached DID document.
    fn resolve_signing_key<'a>(
        &'a self,
        did: &'a Did,
        kid: &'a str,
        force_refresh: bool,
    ) -> BoxFuture<'a, Result<ATProtoJWTVerificationKey>>;
}

/// Resolver for OAuth client metadata JWKS verification keys used by `atproto-client-attestation+jwt`.
///
/// Implementations resolve `client_id` (an `https://` OAuth client metadata URL) to its
/// published JWKS (`jwks` inline or `jwks_uri`) and return the public verification key matching
/// `kid` (or the sole key if `kid` is omitted).
pub trait ClientJwksResolver: MaybeSend + MaybeSync {
    /// Resolve the public signing key from the client's published JWKS.
    ///
    /// When `force_refresh` is `true`, implementations should bypass cached metadata/JWKS.
    ///
    /// `client_id` and `kid` come from a token that has not been verified yet, so this is
    /// called on behalf of unauthenticated callers. A network-backed implementation must
    /// treat the URL as hostile: refuse redirects, cap the response size, send no
    /// credentials, block private and loopback addresses after DNS resolution, keep a
    /// negative cache per `client_id`, and rate-limit forced refreshes per `client_id`
    /// so an unknown `kid` cannot be used to drive repeated fetches.
    fn resolve_client_jwks_key<'a>(
        &'a self,
        client_id: &'a Url,
        kid: Option<&'a str>,
        force_refresh: bool,
    ) -> BoxFuture<'a, Result<ATProtoJWTVerificationKey>>;
}

/// A parsed public EC signing key entry from an OAuth client's JWKS.
#[derive(Debug, Clone)]
pub struct ClientJwkEntry {
    pub kid: Option<String>,
    pub alg: Option<String>,
    pub key: ATProtoJWTVerificationKey,
}

/// Public JWKS key set (`{"keys": [...]}`) used to verify `atproto-client-attestation+jwt` tokens.
#[derive(Debug, Clone, Default)]
pub struct ClientJwks {
    keys: Vec<ClientJwkEntry>,
}

#[derive(Deserialize)]
struct RawJwksDocument {
    keys: Vec<serde_json::Value>,
}

const PRIVATE_JWK_PARAMS: &[&str] = &["d", "p", "q", "dp", "dq", "qi", "oth", "k"];

#[derive(Deserialize)]
struct RawEcJwk {
    x: String,
    y: String,
    #[serde(default)]
    kid: Option<String>,
    #[serde(default)]
    alg: Option<String>,
}

impl ClientJwks {
    /// Create an empty JWKS key set.
    pub fn new() -> Self {
        Self::default()
    }

    /// Parse a public JWKS JSON document (`{"keys": [...]}`) using `StrictJSON`.
    ///
    /// Rejects any JWK carrying private/symmetric key material (`"d"`, `"p"`, `"q"`, `"dp"`,
    /// `"dq"`, `"qi"`, `"oth"`, `"k"`), skips non-signing (`use != "sig"`) and unsupported
    /// `kty`/`crv` entries (such as RSA, OKP, or P-384 keys published alongside ATProto signing
    /// keys), rejects malformed EC `P-256`/`secp256k1` entries, and retains valid EC signing keys.
    pub fn from_json_bytes(bytes: &[u8]) -> Result<Self> {
        StrictJSON::validate(bytes)
            .map_err(|e| SpaceError::InvalidKeyMaterial(format!("invalid JWKS JSON: {e}")))?;
        let doc: RawJwksDocument = serde_json::from_slice(bytes)
            .map_err(|e| SpaceError::InvalidKeyMaterial(format!("invalid JWKS document: {e}")))?;
        let mut keys = Vec::new();
        for raw in doc.keys {
            let Some(obj) = raw.as_object() else {
                return Err(SpaceError::InvalidKeyMaterial(
                    "client JWKS entry must be a JSON object".into(),
                ));
            };
            for param in PRIVATE_JWK_PARAMS {
                if obj.contains_key(*param) {
                    return Err(SpaceError::InvalidKeyMaterial(format!(
                        "public client JWKS must not contain private key parameter '{param}'"
                    )));
                }
            }
            if let Some(use_val) = obj.get("use") {
                let key_use = use_val.as_str().ok_or_else(|| {
                    SpaceError::InvalidKeyMaterial("client JWK 'use' must be a string".into())
                })?;
                if key_use != "sig" {
                    continue;
                }
            }
            let kty = obj
                .get("kty")
                .and_then(serde_json::Value::as_str)
                .ok_or_else(|| {
                    SpaceError::InvalidKeyMaterial("client JWK missing string 'kty'".into())
                })?;
            if kty != "EC" {
                continue;
            }
            let crv = obj
                .get("crv")
                .and_then(serde_json::Value::as_str)
                .ok_or_else(|| {
                    SpaceError::InvalidKeyMaterial("EC client JWK missing string 'crv'".into())
                })?;
            let (curve, crv_name, expected_alg) = match crv {
                "P-256" => (ATProtoKeyCurve::P256, "P-256", "ES256"),
                "secp256k1" => (ATProtoKeyCurve::Secp256k1, "secp256k1", "ES256K"),
                _ => continue,
            };
            let parsed: RawEcJwk = serde_json::from_value(raw).map_err(|e| {
                SpaceError::InvalidKeyMaterial(format!("invalid EC JWK in client JWKS: {e}"))
            })?;
            if let Some(ref alg) = parsed.alg
                && alg != expected_alg
            {
                return Err(SpaceError::InvalidKeyMaterial(format!(
                    "client JWK alg '{alg}' does not match curve '{crv_name}'"
                )));
            }
            let x = JWTBase64URL::decode(&parsed.x, 64)
                .map_err(|e| SpaceError::InvalidKeyMaterial(format!("invalid JWK x: {e}")))?;
            let y = JWTBase64URL::decode(&parsed.y, 64)
                .map_err(|e| SpaceError::InvalidKeyMaterial(format!("invalid JWK y: {e}")))?;
            if x.len() != 32 || y.len() != 32 {
                return Err(SpaceError::InvalidKeyMaterial(
                    "EC JWK x and y coordinates must be 32 bytes each".into(),
                ));
            }
            let mut uncompressed = [0_u8; 65];
            uncompressed[0] = 0x04;
            uncompressed[1..33].copy_from_slice(&x);
            uncompressed[33..65].copy_from_slice(&y);
            let pk = PublicKey::from_sec1(curve, &uncompressed).map_err(|e| {
                SpaceError::InvalidKeyMaterial(format!("invalid EC JWK point: {e}"))
            })?;
            keys.push(ClientJwkEntry {
                kid: parsed.kid,
                alg: parsed.alg,
                key: ATProtoJWTVerificationKey::from_public_key(&pk),
            });
        }
        Ok(Self { keys })
    }

    /// Build a single-key JWKS from a local `SigningKeyPair` and `kid`.
    pub fn from_keypair(kid: impl Into<String>, keypair: &SigningKeyPair) -> Self {
        let mut set = Self::new();
        set.insert_keypair(kid, keypair);
        set
    }

    /// Add a public key entry to this JWKS.
    pub fn insert_key(
        &mut self,
        kid: Option<String>,
        alg: Option<String>,
        key: ATProtoJWTVerificationKey,
    ) {
        self.keys.push(ClientJwkEntry { kid, alg, key });
    }

    /// Add the public half of `keypair` under `kid`.
    pub fn insert_keypair(&mut self, kid: impl Into<String>, keypair: &SigningKeyPair) {
        self.keys.push(ClientJwkEntry {
            kid: Some(kid.into()),
            alg: Some(keypair.algorithm().as_str().to_owned()),
            key: ATProtoJWTVerificationKey::from_public_key(&keypair.public_key()),
        });
    }

    /// Export a public EC JWK JSON object for `keypair` with the given `kid`.
    pub fn public_jwk_json(kid: &str, keypair: &SigningKeyPair) -> serde_json::Value {
        let pk = keypair.public_key();
        let uncomp = pk.uncompressed_representation();
        let crv = match pk.curve() {
            ATProtoKeyCurve::P256 => "P-256",
            ATProtoKeyCurve::Secp256k1 => "secp256k1",
        };
        serde_json::json!({
            "kty": "EC",
            "crv": crv,
            "x": JWTBase64URL::encode(&uncomp[1..33]),
            "y": JWTBase64URL::encode(&uncomp[33..65]),
            "kid": kid,
            "use": "sig",
            "alg": keypair.algorithm().as_str(),
        })
    }

    /// Look up the verification key matching `kid` (or the sole key if `kid` is `None`).
    pub fn resolve_key(&self, kid: Option<&str>) -> Result<ATProtoJWTVerificationKey> {
        if let Some(target_kid) = kid {
            let mut matches = self
                .keys
                .iter()
                .filter(|entry| entry.kid.as_deref() == Some(target_kid));
            let first = matches.next().ok_or_else(|| {
                SpaceError::SigningKeyNotFound(format!(
                    "client JWKS missing key for kid '{target_kid}'"
                ))
            })?;
            if matches.next().is_some() {
                return Err(SpaceError::InvalidKeyMaterial(format!(
                    "client JWKS contains duplicate keys for kid '{target_kid}'"
                )));
            }
            return Ok(first.key.clone());
        }
        if self.keys.len() == 1 {
            return Ok(self.keys[0].key.clone());
        }
        Err(SpaceError::SigningKeyNotFound(
            "client attestation omitted kid and JWKS does not contain a unique key".into(),
        ))
    }
}

/// Static in-memory [`ClientJwksResolver`] keyed by canonical OAuth `client_id` HTTPS URL.
#[derive(Debug, Default, Clone)]
pub struct StaticClientJwksResolver {
    clients: HashMap<String, ClientJwks>,
}

impl StaticClientJwksResolver {
    /// Create an empty static client JWKS resolver.
    pub fn new() -> Self {
        Self::default()
    }

    /// Register a parsed [`ClientJwks`] for `client_id` (validated HTTPS URL).
    pub fn insert_jwks(&mut self, client_id: &str, jwks: ClientJwks) -> Result<()> {
        let url = validate_client_id_url(client_id)?;
        self.clients.insert(url.as_str().to_owned(), jwks);
        Ok(())
    }

    /// Parse and register a raw JWKS JSON document (`{"keys": [...]}`) for `client_id`.
    pub fn insert_jwks_json(&mut self, client_id: &str, jwks_json: &[u8]) -> Result<()> {
        let jwks = ClientJwks::from_json_bytes(jwks_json)?;
        self.insert_jwks(client_id, jwks)
    }

    /// Register a local `SigningKeyPair`'s public half under `(client_id, kid)`.
    pub fn insert_keypair(
        &mut self,
        client_id: &str,
        kid: &str,
        keypair: &SigningKeyPair,
    ) -> Result<()> {
        let url = validate_client_id_url(client_id)?;
        self.clients
            .entry(url.as_str().to_owned())
            .or_default()
            .insert_keypair(kid, keypair);
        Ok(())
    }
}

impl ClientJwksResolver for StaticClientJwksResolver {
    fn resolve_client_jwks_key<'a>(
        &'a self,
        client_id: &'a Url,
        kid: Option<&'a str>,
        _force_refresh: bool,
    ) -> BoxFuture<'a, Result<ATProtoJWTVerificationKey>> {
        Box::pin(async move {
            let jwks = self.clients.get(client_id.as_str()).ok_or_else(|| {
                SpaceError::SigningKeyNotFound(format!(
                    "no client JWKS registered for '{client_id}'"
                ))
            })?;
            jwks.resolve_key(kid)
        })
    }
}

/// Decoded JWT header for ATProto Space tokens.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct JwtHeader {
    pub alg: String,
    pub typ: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub kid: Option<String>,
}

/// `cnf` proof-of-possession key claim (`{"kid": "did:key:..."}`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CnfClaim {
    pub kid: String,
}

/// Claims for a space delegation JWT (`atproto-space-delegation+jwt`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DelegationClaims {
    pub iss: String,
    pub aud: String,
    pub sub: String,
    pub iat: i64,
    pub exp: i64,
    pub jti: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cnf: Option<CnfClaim>,
}

impl DelegationClaims {
    /// Parse `iss` as a validated `Did`.
    pub fn issuer_did(&self) -> Result<Did> {
        Did::parse(&self.iss).map_err(|e| SpaceError::InvalidDid(e.to_string()))
    }

    /// Parse the DID portion of `aud` (stripping any `#fragment` such as `#atproto_pds`).
    pub fn audience_did(&self) -> Result<Did> {
        parse_did_or_did_url(&self.aud)
    }

    /// Parse `sub` strictly as a Nov 24 alpha `SpaceRef` (`at:space/...`).
    pub fn space_ref(&self) -> Result<SpaceRef> {
        parse_space_ref(&self.sub)
    }
}

/// Claims for a space credential JWT (`atproto-space-credential+jwt`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CredentialClaims {
    pub iss: String,
    pub sub: String,
    pub iat: i64,
    pub exp: i64,
    pub jti: String,
    pub cnf: CnfClaim,
}

impl CredentialClaims {
    /// Parse `iss` as a validated `Did`.
    pub fn issuer_did(&self) -> Result<Did> {
        Did::parse(&self.iss).map_err(|e| SpaceError::InvalidDid(e.to_string()))
    }

    /// Parse `sub` strictly as a Nov 24 alpha `SpaceRef` (`at:space/...`).
    pub fn space_ref(&self) -> Result<SpaceRef> {
        parse_space_ref(&self.sub)
    }
}

/// Claims for a client attestation JWT (`atproto-client-attestation+jwt`).
///
/// Matches Proposal 0016 / Bluesky TS & Go OAuth confidential-client assertion shape:
/// `iss == sub == <client_id HTTPS URL>`, `aud == "${spaceDid}#atproto_pds"`, no `cnf`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientAttestationClaims {
    pub iss: String,
    pub sub: String,
    pub aud: String,
    pub iat: i64,
    pub exp: i64,
    pub jti: String,
}

impl ClientAttestationClaims {
    /// Validate and return the client's `client_id` HTTPS URL (`iss == sub`).
    pub fn client_id_url(&self) -> Result<Url> {
        let iss_url = validate_client_id_url(&self.iss)?;
        if self.iss != self.sub {
            return Err(SpaceError::InvalidSubject(format!(
                "client attestation iss '{}' and sub '{}' must match",
                self.iss, self.sub
            )));
        }
        Ok(iss_url)
    }

    /// Parse the space authority DID from `aud` (`"${spaceDid}#atproto_pds"`).
    pub fn audience_did(&self) -> Result<Did> {
        parse_space_host_audience(&self.aud)
    }
}

/// Generate a random 128-bit hex `jti` token identifier.
pub fn generate_jti() -> Result<String> {
    let bytes: [u8; 16] = ATProtoCrypto::random_array()
        .map_err(|e| SpaceError::KemError(format!("RNG failure generating jti: {e}")))?;
    Ok(Hex::encode(&bytes))
}

/// Mint and sign a space delegation JWT (`typ = "atproto-space-delegation+jwt"`).
#[allow(clippy::too_many_arguments)]
pub fn mint_delegation_token(
    signing_key: &SigningKeyPair,
    iss: &Did,
    aud: &Did,
    sub: &SpaceRef,
    iat: i64,
    exp: i64,
    jti: Option<&str>,
    kid: Option<&str>,
) -> Result<String> {
    mint_delegation_token_with_cnf(signing_key, iss, aud, sub, None, iat, exp, jti, kid)
}

/// Mint and sign a space delegation JWT optionally bound to a holder `cnf.kid` P-256 `did:key:`.
#[allow(clippy::too_many_arguments)]
pub fn mint_delegation_token_with_cnf(
    signing_key: &SigningKeyPair,
    iss: &Did,
    aud: &Did,
    sub: &SpaceRef,
    cnf_kid: Option<&str>,
    iat: i64,
    exp: i64,
    jti: Option<&str>,
    kid: Option<&str>,
) -> Result<String> {
    validate_lifetime(iat, exp, MAX_DELEGATION_LIFETIME_SECS)?;
    if let Some(cnf) = cnf_kid {
        validate_did_key(cnf)?;
    }
    let jti_owned = match jti {
        Some(s) => s.to_owned(),
        None => generate_jti()?,
    };
    let header = JwtHeader {
        alg: signing_key.algorithm().as_str().to_owned(),
        typ: DELEGATION_JWT_TYP.to_owned(),
        kid: Some(kid.unwrap_or("#atproto").to_owned()),
    };
    let claims = DelegationClaims {
        iss: iss.as_str().to_owned(),
        aud: space_host_audience(aud),
        sub: sub.as_str().to_owned(),
        iat,
        exp,
        jti: jti_owned,
        cnf: cnf_kid.map(|k| CnfClaim { kid: k.to_owned() }),
    };
    encode_jwt(&header, &claims, signing_key)
}

/// Mint and sign a space credential JWT (`typ = "atproto-space-credential+jwt"`).
#[allow(clippy::too_many_arguments)]
pub fn mint_credential_token(
    signing_key: &SigningKeyPair,
    iss: &Did,
    sub: &SpaceRef,
    cnf_kid: &str,
    iat: i64,
    exp: i64,
    jti: Option<&str>,
    kid: Option<&str>,
) -> Result<String> {
    validate_lifetime(iat, exp, MAX_CREDENTIAL_LIFETIME_SECS)?;
    let jti_owned = match jti {
        Some(s) => s.to_owned(),
        None => generate_jti()?,
    };
    if jti_owned.is_empty() {
        return Err(SpaceError::MalformedPayload("empty jti claim".into()));
    }
    validate_did_key(cnf_kid)?;
    let header = JwtHeader {
        alg: signing_key.algorithm().as_str().to_owned(),
        typ: CREDENTIAL_JWT_TYP.to_owned(),
        kid: Some(kid.unwrap_or("#atproto").to_owned()),
    };
    let claims = CredentialClaims {
        iss: iss.as_str().to_owned(),
        sub: sub.as_str().to_owned(),
        iat,
        exp,
        jti: jti_owned,
        cnf: CnfClaim {
            kid: cnf_kid.to_owned(),
        },
    };
    encode_jwt(&header, &claims, signing_key)
}

/// Mint and sign a client attestation JWT (`typ = "atproto-client-attestation+jwt"`),
/// matching Proposal 0016 / TS / Go (`iss == sub == client_id` HTTPS URL,
/// `aud == "${space_did}#atproto_pds"`, JWKS `kid`, default 60s lifetime, no `cnf`).
#[allow(clippy::too_many_arguments)]
pub fn mint_client_attestation_token(
    signing_key: &SigningKeyPair,
    client_id: &str,
    space_did: &Did,
    kid: &str,
    iat: i64,
    exp: Option<i64>,
    jti: Option<&str>,
) -> Result<String> {
    let _ = validate_client_id_url(client_id)?;
    validate_client_attestation_kid(kid)?;
    let exp_secs =
        exp.unwrap_or_else(|| iat.saturating_add(DEFAULT_CLIENT_ATTESTATION_LIFETIME_SECS));
    validate_lifetime(iat, exp_secs, MAX_CLIENT_ATTESTATION_LIFETIME_SECS)?;
    let jti_owned = match jti {
        Some(s) => s.to_owned(),
        None => generate_jti()?,
    };
    if jti_owned.is_empty() {
        return Err(SpaceError::MalformedPayload("empty jti claim".into()));
    }
    let header = JwtHeader {
        alg: signing_key.algorithm().as_str().to_owned(),
        typ: CLIENT_ATTESTATION_JWT_TYP.to_owned(),
        kid: Some(kid.to_owned()),
    };
    let claims = ClientAttestationClaims {
        iss: client_id.to_owned(),
        sub: client_id.to_owned(),
        aud: space_host_audience(space_did),
        iat,
        exp: exp_secs,
        jti: jti_owned,
    };
    encode_jwt(&header, &claims, signing_key)
}

fn validate_atproto_signing_kid<'a>(
    kid: Option<&'a str>,
    issuer_did: &Did,
    token_label: &str,
) -> Result<&'a str> {
    let Some(kid) = kid else {
        return Err(SpaceError::MalformedHeader(format!(
            "{token_label} header missing required kid (#atproto)"
        )));
    };
    let full_kid = format!("{issuer_did}#atproto");
    if kid != "#atproto" && kid != full_kid {
        return Err(SpaceError::Unauthorized(format!(
            "{token_label} kid '{kid}' is not the issuer #atproto signing key ('#atproto' or '{full_kid}')"
        )));
    }
    Ok(kid)
}

/// Inspect the unverified claims and header of a space credential JWT.
pub fn inspect_credential_token_unverified(token: &str) -> Result<(JwtHeader, CredentialClaims)> {
    let (header, claims, _, _) = parse_jwt_parts::<CredentialClaims>(token)?;
    if header.typ != CREDENTIAL_JWT_TYP {
        return Err(SpaceError::UnsupportedTokenType(header.typ));
    }
    let _ = JwtAlgorithm::parse(&header.alg)?;
    let space_ref = parse_space_ref(&claims.sub)?;
    let iss = Did::parse(&claims.iss).map_err(|e| SpaceError::InvalidDid(e.to_string()))?;
    if &iss != space_ref.space_did() {
        return Err(SpaceError::Unauthorized(format!(
            "credential issuer '{iss}' does not match space authority '{}'",
            space_ref.space_did()
        )));
    }
    let _ = validate_atproto_signing_kid(header.kid.as_deref(), &iss, "credential")?;
    validate_did_key(&claims.cnf.kid)?;
    if claims.jti.is_empty() {
        return Err(SpaceError::MalformedPayload("empty jti claim".into()));
    }
    Ok((header, claims))
}

/// Inspect the unverified claims and header of a delegation JWT.
pub fn inspect_delegation_token_unverified(token: &str) -> Result<(JwtHeader, DelegationClaims)> {
    let (header, claims, _, _) = parse_jwt_parts::<DelegationClaims>(token)?;
    if header.typ != DELEGATION_JWT_TYP {
        return Err(SpaceError::UnsupportedTokenType(header.typ));
    }
    let _ = JwtAlgorithm::parse(&header.alg)?;
    let _ = parse_space_ref(&claims.sub)?;
    let iss = Did::parse(&claims.iss).map_err(|e| SpaceError::InvalidDid(e.to_string()))?;
    let _ = parse_did_or_did_url(&claims.aud)?;
    let _ = validate_atproto_signing_kid(header.kid.as_deref(), &iss, "delegation")?;
    if let Some(cnf) = &claims.cnf {
        validate_did_key(&cnf.kid)?;
    }
    if claims.jti.is_empty() {
        return Err(SpaceError::MalformedPayload("empty jti claim".into()));
    }
    Ok((header, claims))
}

/// Verify a delegation JWT (`atproto-space-delegation+jwt`), enforcing Nov 24 `at:space/` subject,
/// audience, time bounds, lifetime limit (`<= 60s`), and ECDSA signature with a single DID-cache
/// refresh retry on key rotation.
pub async fn verify_delegation_token<R: SigningKeyResolver + ?Sized>(
    token: &str,
    expected_audience: &str,
    now_secs: i64,
    resolver: &R,
) -> Result<DelegationClaims> {
    let (header, claims, signing_input, sig) = parse_jwt_parts::<DelegationClaims>(token)?;
    if header.typ != DELEGATION_JWT_TYP {
        return Err(SpaceError::UnsupportedTokenType(header.typ));
    }
    let _ = JwtAlgorithm::parse(&header.alg)?;
    let iss = claims.issuer_did()?;
    let aud_did = claims.audience_did()?;
    if !delegation_audience_matches(&claims.aud, &aud_did, expected_audience) {
        return Err(SpaceError::InvalidAudience {
            expected: if expected_audience.contains('#') {
                expected_audience.to_owned()
            } else {
                format!("{expected_audience}#atproto_pds")
            },
            actual: claims.aud,
        });
    }
    let _ = claims.space_ref().map_err(|e| match e {
        SpaceError::LegacySpaceUriRejected(_) => e,
        other => SpaceError::InvalidSubject(other.to_string()),
    })?;
    if let Some(cnf) = &claims.cnf {
        validate_did_key(&cnf.kid)?;
    }
    if claims.jti.is_empty() {
        return Err(SpaceError::MalformedPayload("empty jti claim".into()));
    }
    validate_time_bounds(
        claims.iat,
        claims.exp,
        now_secs,
        MAX_DELEGATION_LIFETIME_SECS,
    )?;

    let kid = validate_atproto_signing_kid(header.kid.as_deref(), &iss, "delegation")?;
    verify_with_single_refresh(resolver, &iss, kid, &header.alg, &signing_input, &sig).await?;
    Ok(claims)
}

/// Parsed, offline-validated space credential JWT awaiting cryptographic issuer verification.
pub(crate) struct ParsedCredentialToken {
    pub(crate) header: JwtHeader,
    pub(crate) claims: CredentialClaims,
    pub(crate) iss: Did,
    pub(crate) kid: String,
    pub(crate) signing_input: Vec<u8>,
    pub(crate) sig: Vec<u8>,
}

/// Parse and validate all offline structural, authority, `kid`, `cnf.kid`, `jti`, and time-bound
/// checks on a space credential JWT without touching the network or resolving any DID.
pub(crate) fn parse_and_validate_credential_offline(
    token: &str,
    now_secs: i64,
) -> Result<ParsedCredentialToken> {
    let (header, claims, signing_input, sig) = parse_jwt_parts::<CredentialClaims>(token)?;
    if header.typ != CREDENTIAL_JWT_TYP {
        return Err(SpaceError::UnsupportedTokenType(header.typ));
    }
    let _ = JwtAlgorithm::parse(&header.alg)?;
    let iss = claims.issuer_did()?;
    let space_ref = claims.space_ref().map_err(|e| match e {
        SpaceError::LegacySpaceUriRejected(_) => e,
        other => SpaceError::InvalidSubject(other.to_string()),
    })?;
    if &iss != space_ref.space_did() {
        return Err(SpaceError::Unauthorized(format!(
            "credential issuer '{iss}' does not match space authority '{}'",
            space_ref.space_did()
        )));
    }
    if claims.jti.is_empty() {
        return Err(SpaceError::MalformedPayload("empty jti claim".into()));
    }
    validate_did_key(&claims.cnf.kid)?;
    validate_time_bounds(
        claims.iat,
        claims.exp,
        now_secs,
        MAX_CREDENTIAL_LIFETIME_SECS,
    )?;
    let kid = validate_atproto_signing_kid(header.kid.as_deref(), &iss, "credential")?.to_owned();
    Ok(ParsedCredentialToken {
        header,
        claims,
        iss,
        kid,
        signing_input,
        sig,
    })
}

/// Verify an already-parsed credential token's signature directly against a known verification key
/// (zero network DID resolution).
pub(crate) fn verify_parsed_credential_with_key(
    parsed: &ParsedCredentialToken,
    key: &ATProtoJWTVerificationKey,
) -> Result<()> {
    if verify_jwt_signature(key, &parsed.sig, &parsed.signing_input, &parsed.header.alg)? {
        Ok(())
    } else {
        Err(SpaceError::InvalidSignature)
    }
}

/// Verify an already-parsed credential token's signature using a `SigningKeyResolver` with
/// single-refresh key rotation support.
pub(crate) async fn verify_parsed_credential_with_resolver<R: SigningKeyResolver + ?Sized>(
    parsed: &ParsedCredentialToken,
    resolver: &R,
) -> Result<()> {
    verify_with_single_refresh(
        resolver,
        &parsed.iss,
        &parsed.kid,
        &parsed.header.alg,
        &parsed.signing_input,
        &parsed.sig,
    )
    .await
}

/// Verify a space credential JWT (`atproto-space-credential+jwt`), enforcing Nov 24 `at:space/`
/// subject, `cnf.kid`, time bounds, lifetime limit (`<= 3600s`), and issuer ECDSA signature.
pub async fn verify_credential_token<R: SigningKeyResolver + ?Sized>(
    token: &str,
    now_secs: i64,
    resolver: &R,
) -> Result<CredentialClaims> {
    let parsed = parse_and_validate_credential_offline(token, now_secs)?;
    verify_parsed_credential_with_resolver(&parsed, resolver).await?;
    Ok(parsed.claims)
}

/// Inspect the unverified header and claims of a client attestation JWT (`atproto-client-attestation+jwt`),
/// enforcing Proposal 0016 structure (`iss == sub == <client_id HTTPS URL>`, `aud == "${spaceDid}#atproto_pds"`,
/// no `cnf`, and valid JWKS `kid`).
pub fn inspect_client_attestation_unverified(
    token: &str,
) -> Result<(JwtHeader, ClientAttestationClaims)> {
    let (header, claims, _, _) = parse_and_validate_client_attestation_offline(token, None, None)?;
    Ok((header, claims))
}

/// Verify a client attestation JWT (`atproto-client-attestation+jwt`) against a client metadata
/// JWKS resolver, enforcing Proposal 0016 / TS / Go claims (`iss == sub == <client_id HTTPS URL>`,
/// `aud == "${spaceDid}#atproto_pds"`, no `cnf`), time bounds, and ECDSA signature with a single
/// JWKS cache refresh retry on key rotation.
pub async fn verify_client_attestation_token<R: ClientJwksResolver + ?Sized>(
    token: &str,
    expected_audience: &str,
    now_secs: i64,
    resolver: &R,
) -> Result<ClientAttestationClaims> {
    let (header, claims, signing_input, sig) = parse_and_validate_client_attestation_offline(
        token,
        Some(expected_audience),
        Some(now_secs),
    )?;
    let client_id = claims.client_id_url()?;
    let kid = header.kid.as_deref();
    match resolver
        .resolve_client_jwks_key(&client_id, kid, false)
        .await
    {
        Ok(key)
            if matches!(
                verify_jwt_signature(&key, &sig, &signing_input, &header.alg),
                Ok(true)
            ) =>
        {
            return Ok(claims);
        }
        // A key that was found under an explicit `kid` but does not verify is a bad
        // signature, not a rotation: refetching would give any unauthenticated caller
        // a second outbound fetch per request. Only a missing key, or a mismatch when
        // the token names no `kid` (the sole key may have rotated), justifies a refresh.
        Ok(_) if kid.is_some() => return Err(SpaceError::InvalidSignature),
        Ok(_) | Err(SpaceError::SigningKeyNotFound(_)) => {}
        Err(err) => return Err(err),
    }
    let refreshed = resolver
        .resolve_client_jwks_key(&client_id, kid, true)
        .await?;
    if verify_jwt_signature(&refreshed, &sig, &signing_input, &header.alg)? {
        Ok(claims)
    } else {
        Err(SpaceError::InvalidSignature)
    }
}

/// Verify a client attestation JWT directly against an already-fetched [`ClientJwks`].
pub fn verify_client_attestation_with_jwks(
    token: &str,
    expected_audience: &str,
    now_secs: i64,
    jwks: &ClientJwks,
) -> Result<ClientAttestationClaims> {
    let (header, claims, signing_input, sig) = parse_and_validate_client_attestation_offline(
        token,
        Some(expected_audience),
        Some(now_secs),
    )?;
    let key = jwks.resolve_key(header.kid.as_deref())?;
    if verify_jwt_signature(&key, &sig, &signing_input, &header.alg)? {
        Ok(claims)
    } else {
        Err(SpaceError::InvalidSignature)
    }
}

fn validate_client_attestation_kid(kid: &str) -> Result<()> {
    if kid.is_empty() || kid.len() > 1024 || kid.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return Err(SpaceError::MalformedHeader(
            "invalid client attestation JOSE kid".into(),
        ));
    }
    if kid == "#atproto"
        || kid.ends_with("#atproto")
        || kid == "#atproto_kem"
        || kid.ends_with("#atproto_kem")
    {
        return Err(SpaceError::Unauthorized(format!(
            "client attestation kid '{kid}' must reference client metadata JWKS, not a DID document fragment"
        )));
    }
    Ok(())
}

fn parse_space_host_audience(raw: &str) -> Result<Did> {
    let (did_part, frag) = raw
        .split_once('#')
        .ok_or_else(|| SpaceError::InvalidAudience {
            expected: "<spaceDid>#atproto_pds".to_owned(),
            actual: raw.to_owned(),
        })?;
    if frag != "atproto_pds" {
        return Err(SpaceError::InvalidAudience {
            expected: format!("{did_part}#atproto_pds"),
            actual: raw.to_owned(),
        });
    }
    Did::parse(did_part).map_err(|e| SpaceError::InvalidDid(e.to_string()))
}

fn client_attestation_audience_matches(claims_aud: &str, expected: &str) -> bool {
    if expected.contains('#') {
        claims_aud == expected
    } else {
        claims_aud == format!("{expected}#atproto_pds")
    }
}

fn parse_and_validate_client_attestation_offline(
    token: &str,
    expected_audience: Option<&str>,
    now_secs: Option<i64>,
) -> Result<(JwtHeader, ClientAttestationClaims, Vec<u8>, Vec<u8>)> {
    let (header, raw_claims, signing_input, sig) =
        parse_jwt_parts::<std::collections::BTreeMap<String, serde_json::Value>>(token)?;
    if header.typ != CLIENT_ATTESTATION_JWT_TYP {
        return Err(SpaceError::UnsupportedTokenType(header.typ));
    }
    let _ = JwtAlgorithm::parse(&header.alg)?;
    if raw_claims.contains_key("cnf") {
        return Err(SpaceError::MalformedPayload(
            "client attestation must not contain a 'cnf' claim".into(),
        ));
    }
    let claims: ClientAttestationClaims =
        serde_json::from_value(serde_json::Value::Object(raw_claims.into_iter().collect()))
            .map_err(|e| SpaceError::MalformedPayload(e.to_string()))?;

    let _ = claims.client_id_url()?;
    let _ = parse_space_host_audience(&claims.aud)?;
    if let Some(expected) = expected_audience
        && !client_attestation_audience_matches(&claims.aud, expected)
    {
        return Err(SpaceError::InvalidAudience {
            expected: if expected.contains('#') {
                expected.to_owned()
            } else {
                format!("{expected}#atproto_pds")
            },
            actual: claims.aud,
        });
    }
    if claims.jti.is_empty() {
        return Err(SpaceError::MalformedPayload("empty jti claim".into()));
    }
    if let Some(now) = now_secs {
        validate_time_bounds(
            claims.iat,
            claims.exp,
            now,
            MAX_CLIENT_ATTESTATION_LIFETIME_SECS,
        )?;
    } else {
        validate_lifetime(claims.iat, claims.exp, MAX_CLIENT_ATTESTATION_LIFETIME_SECS)?;
    }
    if let Some(kid) = header.kid.as_deref() {
        validate_client_attestation_kid(kid)?;
    }
    Ok((header, claims, signing_input, sig))
}

async fn verify_with_single_refresh<R: SigningKeyResolver + ?Sized>(
    resolver: &R,
    iss: &Did,
    kid: &str,
    alg: &str,
    signing_input: &[u8],
    sig: &[u8],
) -> Result<()> {
    let key = resolver.resolve_signing_key(iss, kid, false).await?;
    if matches!(
        verify_jwt_signature(&key, sig, signing_input, alg),
        Ok(true)
    ) {
        return Ok(());
    }
    let refreshed = resolver.resolve_signing_key(iss, kid, true).await?;
    if verify_jwt_signature(&refreshed, sig, signing_input, alg)? {
        Ok(())
    } else {
        Err(SpaceError::InvalidSignature)
    }
}

fn verify_jwt_signature(
    key: &ATProtoJWTVerificationKey,
    sig: &[u8],
    signing_input: &[u8],
    alg: &str,
) -> Result<bool> {
    key.verify_with_options(
        sig,
        signing_input,
        alg,
        ATProtoSignatureVerificationOptions::JWT,
    )
    .map_err(|_| SpaceError::InvalidSignature)
}

fn encode_jwt<C: Serialize>(
    header: &JwtHeader,
    claims: &C,
    signing_key: &SigningKeyPair,
) -> Result<String> {
    let header_json =
        serde_json::to_vec(header).map_err(|e| SpaceError::MalformedHeader(e.to_string()))?;
    let claims_json =
        serde_json::to_vec(claims).map_err(|e| SpaceError::MalformedPayload(e.to_string()))?;

    let mut signing_input =
        String::with_capacity(header_json.len() * 2 + claims_json.len() * 2 + 128);
    signing_input.push_str(&JWTBase64URL::encode(&header_json));
    signing_input.push('.');
    signing_input.push_str(&JWTBase64URL::encode(&claims_json));

    let sig = signing_key.sign(signing_input.as_bytes())?;
    let mut jwt = signing_input;
    jwt.push('.');
    jwt.push_str(&JWTBase64URL::encode(&sig));
    Ok(jwt)
}

fn parse_jwt_parts<C: for<'de> Deserialize<'de>>(
    token: &str,
) -> Result<(JwtHeader, C, Vec<u8>, Vec<u8>)> {
    let mut parts = token.split('.');
    let header_b64 = parts.next().ok_or(SpaceError::InvalidTokenFormat)?;
    let claims_b64 = parts.next().ok_or(SpaceError::InvalidTokenFormat)?;
    let sig_b64 = parts.next().ok_or(SpaceError::InvalidTokenFormat)?;
    if parts.next().is_some()
        || header_b64.is_empty()
        || claims_b64.is_empty()
        || sig_b64.is_empty()
    {
        return Err(SpaceError::InvalidTokenFormat);
    }

    let header_bytes = JWTBase64URL::decode(header_b64, JWTBase64URL::DEFAULT_MAX_BYTES)
        .map_err(|e| SpaceError::MalformedHeader(e.to_string()))?;
    let claims_bytes = JWTBase64URL::decode(claims_b64, JWTBase64URL::DEFAULT_MAX_BYTES)
        .map_err(|e| SpaceError::MalformedPayload(e.to_string()))?;
    let sig = JWTBase64URL::decode(sig_b64, 256).map_err(|_| SpaceError::InvalidSignature)?;

    let header_fields: std::collections::BTreeMap<String, serde_json::Value> =
        StrictJSON::decode(&header_bytes)
            .map_err(|e| SpaceError::MalformedHeader(e.to_string()))?;
    for forbidden in ["crit", "jwk", "b64", "x5c", "jku"] {
        if header_fields.contains_key(forbidden) {
            return Err(SpaceError::MalformedHeader(format!(
                "unsupported JOSE header parameter '{forbidden}'"
            )));
        }
    }
    let header: JwtHeader = StrictJSON::decode(&header_bytes)
        .map_err(|e| SpaceError::MalformedHeader(e.to_string()))?;
    let claims: C = StrictJSON::decode(&claims_bytes)
        .map_err(|e| SpaceError::MalformedPayload(e.to_string()))?;

    let mut signing_input = Vec::with_capacity(header_b64.len() + 1 + claims_b64.len());
    signing_input.extend_from_slice(header_b64.as_bytes());
    signing_input.push(b'.');
    signing_input.extend_from_slice(claims_b64.as_bytes());

    Ok((header, claims, signing_input, sig))
}

fn validate_lifetime(iat: i64, exp: i64, max_lifetime_secs: i64) -> Result<()> {
    if exp <= iat {
        return Err(SpaceError::MalformedPayload(
            "token exp must be greater than iat".into(),
        ));
    }
    let lifetime = exp.saturating_sub(iat);
    if lifetime > max_lifetime_secs {
        return Err(SpaceError::TokenLifetimeTooLong {
            lifetime,
            max: max_lifetime_secs,
        });
    }
    Ok(())
}

fn validate_time_bounds(iat: i64, exp: i64, now_secs: i64, max_lifetime_secs: i64) -> Result<()> {
    validate_lifetime(iat, exp, max_lifetime_secs)?;
    if iat > now_secs.saturating_add(CLOCK_SKEW_SECS) {
        return Err(SpaceError::TokenNotYetValid { now: now_secs, iat });
    }
    if exp <= now_secs.saturating_sub(CLOCK_SKEW_SECS) {
        return Err(SpaceError::TokenExpired { now: now_secs, exp });
    }
    Ok(())
}

fn validate_did_key(did_key: &str) -> Result<PublicKey> {
    let _ = P256DIDKey::parse(did_key).map_err(|e| {
        SpaceError::InvalidKeyMaterial(format!("cnf.kid must be a P-256 did:key ({did_key}): {e}"))
    })?;
    let key = PublicKey::from_did_key(did_key)
        .map_err(|e| SpaceError::InvalidKeyMaterial(format!("invalid cnf.kid {did_key}: {e}")))?;
    if key.curve() != ATProtoKeyCurve::P256 {
        return Err(SpaceError::InvalidKeyMaterial(format!(
            "cnf.kid must be a P-256 did:key ({did_key})"
        )));
    }
    Ok(key)
}

fn parse_did_or_did_url(raw: &str) -> Result<Did> {
    if let Some((did_part, frag)) = raw.split_once('#') {
        if frag.is_empty() || frag.contains('#') {
            return Err(SpaceError::InvalidDid(format!(
                "invalid DID fragment in '{raw}'"
            )));
        }
        Did::parse(did_part).map_err(|e| SpaceError::InvalidDid(e.to_string()))
    } else {
        Did::parse(raw).map_err(|e| SpaceError::InvalidDid(e.to_string()))
    }
}

fn delegation_audience_matches(claims_aud: &str, claims_did: &Did, expected: &str) -> bool {
    if expected.contains('#') {
        return claims_aud == expected;
    }
    let Some((did_part, frag)) = claims_aud.split_once('#') else {
        return false;
    };
    did_part == expected && claims_did.as_str() == expected && frag == "atproto_pds"
}
