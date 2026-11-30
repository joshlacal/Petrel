use std::collections::{HashMap, HashSet};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::sync::Arc;
use std::time::Duration;

use async_lock::Mutex;
use petrel::rt::{BoxFuture, MaybeSend, MaybeSync};
use petrel_oauth_scopes::ScopeSet;
use serde::{Deserialize, Serialize};
use url::Url;

use crate::error::OAuthServerError;
use crate::http::{OAuthForm, OAuthHttpHeaders};
use crate::jose::{
    OAuthCompactJwt, OAuthJsonWebKeySet, OAuthJwsAlgorithm, OAuthJwtSignatureEncoding,
    OAuthJwtVerificationConstraints,
};
use crate::store::{
    OAuthCachedClientMetadata, OAuthClientMetadataCache, OAuthReplayNamespace, OAuthReplayStore,
};
use crate::support::{
    ConstantTime, DigestPurpose, OAuthClock, OAuthKeyedDigest, StrictJson, SystemOAuthClock,
    raw_url_has_userinfo,
};

/// Classification of an AT Protocol OAuth client.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OAuthClientKind {
    /// Unauthenticated `http://localhost` public client with query-encoded or default metadata.
    Loopback,
    /// Discoverable HTTPS client whose `client_id` points to its hosted metadata JSON document.
    Discoverable,
    /// Explicitly configured first-party / trusted client registered with the server.
    Trusted,
}

/// Application type declared in client metadata.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum OAuthApplicationType {
    #[default]
    Web,
    Native,
}

/// Client authentication method at the token / PAR / revocation endpoints.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum OAuthTokenEndpointAuthMethod {
    #[default]
    #[serde(rename = "none")]
    None,
    #[serde(rename = "private_key_jwt")]
    PrivateKeyJwt,
}

/// Validated AT Protocol OAuth client metadata document.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OAuthClientMetadata {
    pub client_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_uri: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub logo_uri: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tos_uri: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub policy_uri: Option<String>,
    #[serde(default)]
    pub application_type: OAuthApplicationType,
    #[serde(default)]
    pub grant_types: Vec<String>,
    #[serde(default)]
    pub response_types: Vec<String>,
    #[serde(default)]
    pub redirect_uris: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scope: Option<String>,
    #[serde(default)]
    pub token_endpoint_auth_method: OAuthTokenEndpointAuthMethod,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token_endpoint_auth_signing_alg: Option<String>,
    #[serde(default)]
    pub dpop_bound_access_tokens: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub jwks_uri: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub jwks: Option<OAuthJsonWebKeySet>,
}

impl OAuthClientMetadata {
    /// Strictly decodes and validates remote client metadata JSON.
    pub fn decode_validated(
        expected_client_id: &str,
        data: &[u8],
    ) -> Result<Self, OAuthServerError> {
        StrictJson::validate(data)?;
        let metadata: Self = serde_json::from_slice(data).map_err(|err| {
            OAuthServerError::Malformed(format!("client metadata is invalid: {err}"))
        })?;
        metadata.validate_for_client(expected_client_id)?;
        Ok(metadata)
    }

    /// Parses declared `scope` string into a [`ScopeSet`].
    pub fn declared_scopes(&self) -> Result<ScopeSet, OAuthServerError> {
        match self.scope.as_deref() {
            Some(s) if !s.trim().is_empty() => ScopeSet::parse_strict(s).map_err(|err| {
                OAuthServerError::Malformed(format!(
                    "client metadata declares invalid scope: {err}"
                ))
            }),
            _ => Err(OAuthServerError::Malformed(
                "client metadata must declare non-empty scope".into(),
            )),
        }
    }

    /// Checks whether a PAR/authorize `redirect_uri` matches this client's registered redirects.
    ///
    /// Loopback `http://localhost` development clients use port-insensitive loopback matching per
    /// RFC 8252 / AT Protocol OAuth profile (matching Swift `OAuthClientMetadata.matchesRedirectURI`).
    /// All other clients require an exact URI match.
    pub fn matches_redirect_uri(&self, requested_redirect_uri: &str) -> bool {
        if raw_url_has_userinfo(requested_redirect_uri) {
            return false;
        }
        if !raw_url_has_userinfo(&self.client_id)
            && Url::parse(&self.client_id).is_ok_and(|url| is_loopback_client_url(&url))
        {
            let Ok(requested) = Url::parse(requested_redirect_uri) else {
                return false;
            };
            return self.redirect_uris.iter().any(|registered| {
                matches_loopback_redirect(registered, requested_redirect_uri, &requested)
            });
        }
        self.redirect_uris
            .iter()
            .any(|registered| registered == requested_redirect_uri)
    }

    /// True if this client authenticates confidentially via `private_key_jwt`.
    pub const fn is_confidential(&self) -> bool {
        matches!(
            self.token_endpoint_auth_method,
            OAuthTokenEndpointAuthMethod::PrivateKeyJwt
        )
    }

    /// Validates client metadata against AT Protocol OAuth profile rules.
    pub fn validate_for_client(&self, expected_client_id: &str) -> Result<(), OAuthServerError> {
        if self.client_id != expected_client_id {
            return Err(OAuthServerError::Malformed(
                "client_id in metadata document does not match requested URL".into(),
            ));
        }
        if !self.dpop_bound_access_tokens {
            return Err(OAuthServerError::Malformed(
                "dpop_bound_access_tokens must be true".into(),
            ));
        }
        if !self.grant_types.iter().any(|g| g == "authorization_code") {
            return Err(OAuthServerError::Malformed(
                "client metadata must include authorization_code grant_type".into(),
            ));
        }
        if !self.response_types.iter().any(|r| r == "code") {
            return Err(OAuthServerError::Malformed(
                "client metadata must include code response_type".into(),
            ));
        }
        if self.redirect_uris.is_empty() {
            return Err(OAuthServerError::Malformed(
                "client metadata must declare at least one redirect_uri".into(),
            ));
        }
        let client_url = Url::parse(&self.client_id).map_err(|_| {
            OAuthServerError::InvalidIdentifier("client_id must be a valid URL".into())
        })?;
        let is_loopback_client =
            !raw_url_has_userinfo(&self.client_id) && is_loopback_client_url(&client_url);

        if is_loopback_client {
            if self.client_uri.is_some() {
                return Err(OAuthServerError::Malformed(
                    "loopback client must not declare client_uri".into(),
                ));
            }
        } else {
            validate_discoverable_client_id(&self.client_id)?;
            if let Some(ref raw_client_uri) = self.client_uri {
                validate_client_uri(raw_client_uri, &client_url)?;
            }
        }

        for uri in &self.redirect_uris {
            if raw_url_has_userinfo(uri) {
                return Err(OAuthServerError::Malformed(
                    "redirect_uri must not contain userinfo".into(),
                ));
            }
            let parsed = Url::parse(uri)
                .map_err(|_| OAuthServerError::Malformed("invalid redirect_uri".into()))?;
            if parsed.fragment().is_some() || uri.contains('#') {
                return Err(OAuthServerError::Malformed(
                    "redirect_uri must not contain a fragment".into(),
                ));
            }
            if is_loopback_client {
                if !is_loopback_redirect(uri, &parsed) {
                    return Err(OAuthServerError::Malformed(
                        "loopback client redirect_uri must use 127.0.0.1 or [::1]".into(),
                    ));
                }
            } else {
                validate_redirect_for_application_type(
                    uri,
                    &parsed,
                    &client_url,
                    self.application_type,
                )?;
            }
        }

        self.validate_token_endpoint_auth()?;
        let _ = self.declared_scopes()?;
        Ok(())
    }

    fn validate_token_endpoint_auth(&self) -> Result<(), OAuthServerError> {
        match self.token_endpoint_auth_method {
            OAuthTokenEndpointAuthMethod::None => {
                if self.jwks.is_some() || self.jwks_uri.is_some() {
                    return Err(OAuthServerError::Malformed(
                        "public client must not declare jwks or jwks_uri".into(),
                    ));
                }
            }
            OAuthTokenEndpointAuthMethod::PrivateKeyJwt => {
                let alg = self
                    .token_endpoint_auth_signing_alg
                    .as_deref()
                    .ok_or_else(|| {
                        OAuthServerError::Malformed(
                            "confidential client must declare token_endpoint_auth_signing_alg"
                                .into(),
                        )
                    })?;
                OAuthJwsAlgorithm::parse(alg).map_err(|_| {
                    OAuthServerError::Malformed(
                        "unsupported token_endpoint_auth_signing_alg".into(),
                    )
                })?;
                match (&self.jwks, &self.jwks_uri) {
                    (Some(_), Some(_)) => {
                        return Err(OAuthServerError::Malformed(
                            "client metadata must not set both jwks and jwks_uri".into(),
                        ));
                    }
                    (None, None) => {
                        return Err(OAuthServerError::Malformed(
                            "confidential client must declare either jwks or jwks_uri".into(),
                        ));
                    }
                    (Some(_), None) => {}
                    (None, Some(uri)) => {
                        if raw_url_has_userinfo(uri) {
                            return Err(OAuthServerError::Malformed(
                                "jwks_uri must not contain userinfo".into(),
                            ));
                        }
                        let parsed = Url::parse(uri).map_err(|_| {
                            OAuthServerError::Malformed("jwks_uri is not a valid URL".into())
                        })?;
                        if parsed.scheme() != "https" || parsed.host_str().is_none() {
                            return Err(OAuthServerError::Malformed(
                                "jwks_uri must use https".into(),
                            ));
                        }
                        if !parsed.username().is_empty()
                            || parsed.password().is_some()
                            || parsed.fragment().is_some()
                            || uri.contains('#')
                        {
                            return Err(OAuthServerError::Malformed(
                                "jwks_uri must not contain userinfo or fragment".into(),
                            ));
                        }
                        OAuthPublicAddressPolicy::default().validate_url(&parsed)?;
                    }
                }
            }
        }
        Ok(())
    }
}

fn is_loopback_client_url(url: &Url) -> bool {
    url.scheme() == "http"
        && matches!(url.host_str(), Some("localhost"))
        && url.port().is_none()
        && url.username().is_empty()
        && url.password().is_none()
        && url.fragment().is_none()
        && matches!(url.path(), "/" | "")
}

fn is_localhost_hostname(host: &str) -> bool {
    let trimmed = host.trim_end_matches('.').to_ascii_lowercase();
    trimmed == "localhost" || trimmed.ends_with(".localhost")
}

fn is_private_or_local_hostname(host: &str) -> bool {
    if host.is_empty() || host.ends_with('.') || host.starts_with('.') {
        return true;
    }
    let lower = host.to_ascii_lowercase();
    let tld = lower.rsplit('.').next().unwrap_or("");
    is_localhost_hostname(&lower)
        || !lower.contains('.')
        || lower.split('.').any(str::is_empty)
        || lower.ends_with(".home.arpa")
        || matches!(
            tld,
            "local" | "internal" | "localdomain" | "corp" | "home" | "lan" | "intranet"
        )
}

/// Validates a discoverable AT Protocol OAuth `client_id` URL per the OAuth profile / TS reference.
pub(crate) fn validate_discoverable_client_id(raw: &str) -> Result<Url, OAuthServerError> {
    if raw_url_has_userinfo(raw) {
        return Err(OAuthServerError::InvalidIdentifier(
            "discoverable client_id must not contain userinfo".into(),
        ));
    }
    let url = Url::parse(raw)
        .map_err(|_| OAuthServerError::InvalidIdentifier("client_id must be a valid URL".into()))?;
    if url.scheme() != "https" {
        return Err(OAuthServerError::InvalidIdentifier(
            "discoverable client_id must use https".into(),
        ));
    }
    if !url.username().is_empty() || url.password().is_some() {
        return Err(OAuthServerError::InvalidIdentifier(
            "discoverable client_id must not contain userinfo".into(),
        ));
    }
    if url.query().is_some() || url.fragment().is_some() || raw.contains('?') || raw.contains('#') {
        return Err(OAuthServerError::InvalidIdentifier(
            "discoverable client_id must not contain query or fragment".into(),
        ));
    }
    if url.port().is_some() {
        return Err(OAuthServerError::InvalidIdentifier(
            "discoverable client_id must not specify a port".into(),
        ));
    }
    let rest = raw.strip_prefix("https://").ok_or_else(|| {
        OAuthServerError::InvalidIdentifier("discoverable client_id must use https".into())
    })?;
    let slash_idx = rest.find('/').ok_or_else(|| {
        OAuthServerError::InvalidIdentifier("discoverable client_id must include a path".into())
    })?;
    let raw_authority = &rest[..slash_idx];
    let raw_path = &rest[slash_idx..];
    if raw_authority.contains(':') {
        return Err(OAuthServerError::InvalidIdentifier(
            "discoverable client_id must not specify a port or IPv6 literal".into(),
        ));
    }
    let host = url.host_str().ok_or_else(|| {
        OAuthServerError::InvalidIdentifier("discoverable client_id missing host".into())
    })?;
    if host.trim_matches(['[', ']']).parse::<IpAddr>().is_ok() {
        return Err(OAuthServerError::InvalidIdentifier(
            "discoverable client_id must not use an IP literal".into(),
        ));
    }
    if is_private_or_local_hostname(host) {
        return Err(OAuthServerError::InvalidIdentifier(
            "discoverable client_id must use a public domain name".into(),
        ));
    }
    if url.path().is_empty() || url.path() == "/" || url.path().ends_with('/') {
        return Err(OAuthServerError::InvalidIdentifier(
            "discoverable client_id must have a non-root file path".into(),
        ));
    }
    if raw_path != url.path() {
        return Err(OAuthServerError::InvalidIdentifier(
            "discoverable client_id path must be canonical".into(),
        ));
    }
    Ok(url)
}

fn is_parent_path(parent: &str, child: &str) -> bool {
    if parent == "/" {
        return child.starts_with('/');
    }
    if child == parent {
        return true;
    }
    if parent.ends_with('/') {
        child.starts_with(parent)
    } else {
        child.starts_with(parent) && child.as_bytes().get(parent.len()) == Some(&b'/')
    }
}

fn validate_client_uri(raw: &str, client_url: &Url) -> Result<(), OAuthServerError> {
    if raw_url_has_userinfo(raw) {
        return Err(OAuthServerError::Malformed(
            "client_uri must not contain userinfo".into(),
        ));
    }
    let uri = Url::parse(raw)
        .map_err(|_| OAuthServerError::Malformed("client_uri must be a valid URL".into()))?;
    if uri.scheme() != "https" {
        return Err(OAuthServerError::Malformed(
            "client_uri must use https".into(),
        ));
    }
    if !uri.username().is_empty()
        || uri.password().is_some()
        || uri.fragment().is_some()
        || raw.contains('#')
    {
        return Err(OAuthServerError::Malformed(
            "client_uri must not contain userinfo or fragment".into(),
        ));
    }
    let same_origin = uri.scheme() == client_url.scheme()
        && uri
            .host_str()
            .zip(client_url.host_str())
            .is_some_and(|(a, b)| a.eq_ignore_ascii_case(b))
        && uri.port_or_known_default() == client_url.port_or_known_default();
    if !same_origin {
        return Err(OAuthServerError::Malformed(
            "client_uri origin must match client_id origin".into(),
        ));
    }
    if !is_parent_path(uri.path(), client_url.path()) {
        return Err(OAuthServerError::Malformed(
            "client_uri path must be a parent path of client_id".into(),
        ));
    }
    Ok(())
}

fn validate_https_redirect_uri(raw: &str, redirect: &Url) -> Result<(), OAuthServerError> {
    if redirect.scheme() != "https" {
        return Err(OAuthServerError::Malformed(
            "redirect_uri must use https".into(),
        ));
    }
    if raw_url_has_userinfo(raw) || !redirect.username().is_empty() || redirect.password().is_some()
    {
        return Err(OAuthServerError::Malformed(
            "https redirect_uri must not contain userinfo".into(),
        ));
    }
    if redirect.fragment().is_some() || raw.contains('#') {
        return Err(OAuthServerError::Malformed(
            "redirect_uri must not contain a fragment".into(),
        ));
    }
    if redirect.port() == Some(0) {
        return Err(OAuthServerError::Malformed(
            "https redirect_uri port must be non-zero".into(),
        ));
    }
    let host = redirect
        .host_str()
        .ok_or_else(|| OAuthServerError::Malformed("https redirect_uri missing host".into()))?;
    if host.trim_matches(['[', ']']).parse::<IpAddr>().is_ok() {
        return Err(OAuthServerError::Malformed(
            "https redirect_uri must not use an IP literal".into(),
        ));
    }
    if is_private_or_local_hostname(host) {
        return Err(OAuthServerError::Malformed(
            "https redirect_uri must not target localhost or private/local hostnames".into(),
        ));
    }
    Ok(())
}

fn loopback_host(host: Option<&str>) -> Option<&str> {
    match host {
        Some("127.0.0.1") => Some("127.0.0.1"),
        Some("[::1]" | "::1") => Some("::1"),
        _ => None,
    }
}

fn is_loopback_redirect(raw: &str, url: &Url) -> bool {
    !raw_url_has_userinfo(raw)
        && !raw.contains('#')
        && url.scheme() == "http"
        && url.username().is_empty()
        && url.password().is_none()
        && url.fragment().is_none()
        && !url.path().is_empty()
        && loopback_host(url.host_str()).is_some()
}

fn matches_loopback_redirect(registered_uri: &str, requested_uri: &str, requested: &Url) -> bool {
    let Ok(registered) = Url::parse(registered_uri) else {
        return false;
    };
    if !is_loopback_redirect(registered_uri, &registered)
        || !is_loopback_redirect(requested_uri, requested)
    {
        return false;
    }
    registered.scheme() == requested.scheme()
        && loopback_host(registered.host_str()) == loopback_host(requested.host_str())
        && registered.path() == requested.path()
        && registered.query() == requested.query()
}

fn validate_redirect_for_application_type(
    raw_uri: &str,
    redirect: &Url,
    client_url: &Url,
    app_type: OAuthApplicationType,
) -> Result<(), OAuthServerError> {
    match app_type {
        OAuthApplicationType::Web => {
            // Multi-origin `https://` redirect URIs are allowed for registered web clients
            // (matching upstream ATProto TypeScript OAuth provider); exact registered URI
            // matching is enforced in `matches_redirect_uri`.
            validate_https_redirect_uri(raw_uri, redirect)?;
        }
        OAuthApplicationType::Native => {
            if is_loopback_redirect(raw_uri, redirect) {
                return Ok(());
            }
            if redirect.scheme() == "https" {
                validate_https_redirect_uri(raw_uri, redirect)?;
                return Ok(());
            }
            if redirect.scheme() == "http" {
                return Err(OAuthServerError::Malformed(
                    "native http redirect_uri must use loopback 127.0.0.1 or [::1]".into(),
                ));
            }
            // Custom reverse-DNS scheme: must match reversed host of client_id and carry
            // a single-slash path without any authority component (`scheme:/path`).
            let Some(host) = client_url.host_str() else {
                return Err(OAuthServerError::Malformed("client_id missing host".into()));
            };
            let reversed: String = host.rsplit('.').collect::<Vec<_>>().join(".");
            if redirect.scheme() != reversed {
                return Err(OAuthServerError::Malformed(
                    "native custom-scheme redirect_uri must match reversed client_id host".into(),
                ));
            }
            let after_scheme = raw_uri.split_once(':').map_or("", |(_, rest)| rest);
            if redirect.host_str().is_some()
                || redirect.port().is_some()
                || !redirect.username().is_empty()
                || redirect.password().is_some()
                || !after_scheme.starts_with('/')
                || after_scheme.starts_with("//")
            {
                return Err(OAuthServerError::Malformed(
                    "native custom-scheme redirect_uri must use single-slash path without authority"
                        .into(),
                ));
            }
        }
    }
    Ok(())
}

/// Fully resolved client metadata along with classification and verification keys.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OAuthResolvedClientMetadata {
    pub kind: OAuthClientKind,
    pub metadata: OAuthClientMetadata,
    pub key_set: Option<OAuthJsonWebKeySet>,
}

/// Async client metadata resolver used by PAR, Authorize, Token, and Revocation endpoints.
pub trait OAuthClientResolving: MaybeSend + MaybeSync {
    fn resolve(
        &self,
        client_id: &str,
    ) -> BoxFuture<'_, Result<OAuthResolvedClientMetadata, OAuthServerError>>;
}

/// In-memory deterministic client resolver (for unit/integration tests and trusted registrations).
#[derive(Debug, Default)]
pub struct StaticOAuthClientResolver {
    clients: Mutex<HashMap<String, OAuthResolvedClientMetadata>>,
}

impl StaticOAuthClientResolver {
    /// Creates an empty resolver.
    pub fn new() -> Self {
        Self::default()
    }

    /// Registers a resolved client directly.
    pub async fn register(&self, resolved: OAuthResolvedClientMetadata) {
        self.clients
            .lock()
            .await
            .insert(resolved.metadata.client_id.clone(), resolved);
    }

    /// Blocking/sync builder variant for test setup.
    #[must_use]
    pub fn with_client(self, resolved: OAuthResolvedClientMetadata) -> Self {
        if let Some(mut map) = self.clients.try_lock() {
            map.insert(resolved.metadata.client_id.clone(), resolved);
        }
        self
    }
}

impl OAuthClientResolving for StaticOAuthClientResolver {
    fn resolve(
        &self,
        client_id: &str,
    ) -> BoxFuture<'_, Result<OAuthResolvedClientMetadata, OAuthServerError>> {
        let id = client_id.to_owned();
        Box::pin(async move {
            if let Some(found) = self.clients.lock().await.get(&id).cloned() {
                return Ok(found);
            }
            if let Some(loopback) = synthesize_loopback_client(&id)? {
                return Ok(loopback);
            }
            Err(OAuthServerError::Unauthorized(format!(
                "unknown OAuth client_id: {id}"
            )))
        })
    }
}

/// Synthesizes ATProto `http://localhost[?...]` loopback client metadata if `client_id` is a loopback URL.
pub fn synthesize_loopback_client(
    client_id: &str,
) -> Result<Option<OAuthResolvedClientMetadata>, OAuthServerError> {
    let Ok(url) = Url::parse(client_id) else {
        return Ok(None);
    };
    if url.scheme() != "http" || url.host_str() != Some("localhost") {
        return Ok(None);
    }
    if raw_url_has_userinfo(client_id)
        || url.port().is_some()
        || !url.username().is_empty()
        || url.password().is_some()
        || !matches!(url.path(), "/" | "")
        || url.fragment().is_some()
        || client_id.contains('#')
    {
        return Err(OAuthServerError::InvalidIdentifier(
            "loopback client_id must be http://localhost without port, path, or fragment".into(),
        ));
    }

    let mut redirect_uris = Vec::new();
    let mut scope: Option<String> = None;
    if let Some(q) = url.query() {
        for (k, v) in form_urlencoded::parse(q.as_bytes()) {
            match k.as_ref() {
                "redirect_uri" => redirect_uris.push(v.into_owned()),
                "scope" => {
                    if scope.is_some() {
                        return Err(OAuthServerError::Malformed(
                            "duplicate scope in loopback client_id".into(),
                        ));
                    }
                    scope = Some(v.into_owned());
                }
                _ => {
                    return Err(OAuthServerError::Malformed(format!(
                        "unsupported loopback client_id query parameter: {k}"
                    )));
                }
            }
        }
    }
    if redirect_uris.is_empty() {
        redirect_uris.push("http://127.0.0.1/".to_owned());
        redirect_uris.push("http://[::1]/".to_owned());
    }
    let metadata = OAuthClientMetadata {
        client_id: client_id.to_owned(),
        client_name: Some("Loopback Client".to_owned()),
        client_uri: None,
        logo_uri: None,
        tos_uri: None,
        policy_uri: None,
        application_type: OAuthApplicationType::Native,
        grant_types: vec!["authorization_code".to_owned(), "refresh_token".to_owned()],
        response_types: vec!["code".to_owned()],
        redirect_uris,
        scope: Some(scope.unwrap_or_else(|| "atproto transition:generic".to_owned())),
        token_endpoint_auth_method: OAuthTokenEndpointAuthMethod::None,
        token_endpoint_auth_signing_alg: None,
        dpop_bound_access_tokens: true,
        jwks_uri: None,
        jwks: None,
    };
    metadata.validate_for_client(client_id)?;
    Ok(Some(OAuthResolvedClientMetadata {
        kind: OAuthClientKind::Loopback,
        metadata,
        key_set: None,
    }))
}

/// SSRF policy validating that remote client metadata / JWKS URLs only reach public Internet addresses.
#[derive(Debug, Clone, Copy, Default)]
pub struct OAuthPublicAddressPolicy {
    /// Test-only escape hatch permitting loopback HTTP/HTTPS destinations.
    #[cfg(any(test, feature = "test-support"))]
    pub allow_loopback_for_testing: bool,
}

impl OAuthPublicAddressPolicy {
    #[inline]
    pub(crate) const fn allows_loopback(self) -> bool {
        #[cfg(any(test, feature = "test-support"))]
        {
            self.allow_loopback_for_testing
        }
        #[cfg(not(any(test, feature = "test-support")))]
        {
            false
        }
    }

    /// Checks whether a parsed IP address is globally routable on the public Internet.
    pub fn is_public_ip(self, addr: IpAddr) -> bool {
        let allow_loopback = self.allows_loopback();
        if allow_loopback && addr.is_loopback() {
            return true;
        }
        match addr {
            IpAddr::V4(v4) => is_public_ipv4(v4),
            IpAddr::V6(v6) => is_public_ipv6(v6, allow_loopback),
        }
    }

    /// Validates that a URL is suitable for public SSRF-safe remote fetch (scheme + host + IP policy).
    pub fn validate_url(self, url: &Url) -> Result<(), OAuthServerError> {
        if !url.username().is_empty() || url.password().is_some() {
            return Err(OAuthServerError::InvalidIdentifier(
                "remote URL must not contain userinfo".into(),
            ));
        }
        let host = url
            .host_str()
            .ok_or_else(|| OAuthServerError::InvalidIdentifier("remote URL missing host".into()))?;
        let parsed_ip = host.trim_matches(['[', ']']).parse::<IpAddr>().ok();
        let is_loopback_target =
            is_localhost_hostname(host) || parsed_ip.is_some_and(|ip| ip.is_loopback());
        let allowed_scheme = url.scheme() == "https"
            || (self.allows_loopback() && url.scheme() == "http" && is_loopback_target);
        if !allowed_scheme {
            return Err(OAuthServerError::InvalidIdentifier(
                "remote metadata URL must use https".into(),
            ));
        }
        if let Some(ip) = parsed_ip {
            if !self.is_public_ip(ip) {
                return Err(OAuthServerError::Unauthorized(
                    "remote URL targets non-public IP address".into(),
                ));
            }
        } else if is_localhost_hostname(host) {
            if !self.allows_loopback() {
                return Err(OAuthServerError::Unauthorized(
                    "remote URL targets localhost".into(),
                ));
            }
        } else if is_private_or_local_hostname(host) {
            return Err(OAuthServerError::Unauthorized(
                "remote URL targets non-public hostname".into(),
            ));
        }
        Ok(())
    }
}

fn is_public_ipv4(ip: Ipv4Addr) -> bool {
    let [a, b, c, _] = ip.octets();
    // 0.0.0.0/8 ("this network")
    if a == 0 {
        return false;
    }
    if ip.is_unspecified()
        || ip.is_loopback()
        || ip.is_private()
        || ip.is_link_local()
        || ip.is_broadcast()
        || ip.is_multicast()
        || ip.is_documentation()
    {
        return false;
    }
    // 100.64.0.0/10 CGNAT
    if a == 100 && (64..=127).contains(&b) {
        return false;
    }
    // 192.0.0.0/24 IETF protocol assignments
    if a == 192 && b == 0 && c == 0 {
        return false;
    }
    // 192.88.99.0/24 deprecated 6to4 relay anycast
    if a == 192 && b == 88 && c == 99 {
        return false;
    }
    // 198.18.0.0/15 benchmarking
    if a == 198 && (b == 18 || b == 19) {
        return false;
    }
    // 240.0.0.0/4 reserved
    if a >= 240 {
        return false;
    }
    true
}

fn is_public_ipv6(ip: Ipv6Addr, allow_loopback: bool) -> bool {
    if let Some(mapped) = ip.to_ipv4_mapped() {
        return (allow_loopback && mapped.is_loopback()) || is_public_ipv4(mapped);
    }
    if ip.is_loopback() {
        return allow_loopback;
    }
    if ip.is_unspecified() || ip.is_multicast() {
        return false;
    }
    let segs = ip.segments();
    // ::/96 deprecated IPv4-compatible addresses (including :: and ::127.0.0.1)
    if segs[..6] == [0, 0, 0, 0, 0, 0] {
        return false;
    }
    // ::ffff:0:0:0/96 IPv4-translated (SIIT)
    if segs[..6] == [0, 0, 0, 0, 0xffff, 0] {
        return false;
    }
    // NAT64 well-known prefix 64:ff9b::/96 and local 64:ff9b:1::/48
    if segs[0] == 0x0064 && segs[1] == 0xff9b {
        return false;
    }
    // Discard 100::/64
    if segs[0] == 0x0100 && segs[1] == 0 && segs[2] == 0 && segs[3] == 0 {
        return false;
    }
    // Teredo 2001::/32
    if segs[0] == 0x2001 && segs[1] == 0x0000 {
        return false;
    }
    // BMWG benchmarking 2001:2::/48
    if segs[0] == 0x2001 && segs[1] == 0x0002 && segs[2] == 0x0000 {
        return false;
    }
    // ORCHID 2001:10::/28 and ORCHIDv2 2001:20::/28
    if segs[0] == 0x2001 && ((segs[1] & 0xfff0) == 0x0010 || (segs[1] & 0xfff0) == 0x0020) {
        return false;
    }
    // Documentation 2001:db8::/32
    if segs[0] == 0x2001 && segs[1] == 0x0db8 {
        return false;
    }
    // 6to4 2002::/16
    if segs[0] == 0x2002 {
        return false;
    }
    // Documentation 3fff::/20 (RFC 9637)
    if segs[0] == 0x3fff && segs[1] < 0x1000 {
        return false;
    }
    // SRv6 5f00::/16 (RFC 9602)
    if segs[0] == 0x5f00 {
        return false;
    }
    // Unique local fc00::/7, reserved fe00::/9, link-local fe80::/10,
    // deprecated site-local fec0::/10, multicast ff00::/8
    if segs[0] >= 0xfc00 {
        return false;
    }
    true
}

/// DNS hostname resolution abstraction for SSRF address pinning.
pub trait OAuthHostnameResolver: MaybeSend + MaybeSync {
    fn resolve_ips(
        &self,
        host: &str,
        port: u16,
    ) -> BoxFuture<'_, Result<Vec<IpAddr>, OAuthServerError>>;
}

/// Limits applied to outbound fetches of client metadata and JWKS documents.
#[derive(Debug, Clone)]
pub struct OAuthRemoteFetchPolicy {
    pub timeout: Duration,
    pub max_bytes: usize,
    pub max_redirects: usize,
    pub address_policy: OAuthPublicAddressPolicy,
}

impl Default for OAuthRemoteFetchPolicy {
    fn default() -> Self {
        Self {
            timeout: Duration::from_secs(5),
            max_bytes: 64 * 1024,
            max_redirects: 0,
            address_policy: OAuthPublicAddressPolicy::default(),
        }
    }
}

/// HTTP response returned by [`OAuthRemoteTransport`].
#[derive(Debug, Clone)]
pub struct OAuthRemoteFetchResponse {
    pub status: u16,
    pub headers: OAuthHttpHeaders,
    pub body: Vec<u8>,
}

/// Transport trait for fetching client metadata, JWKS documents, and Lexicon records.
pub trait OAuthRemoteTransport: MaybeSend + MaybeSync {
    /// Whether this transport enforces SSRF-safe address pinning on outbound connections.
    ///
    /// Security-sensitive callers such as `AuthenticatedOAuthLexiconResolver` refuse transports
    /// that return `false` before issuing any network request.
    fn pins_connections(&self) -> bool {
        false
    }

    fn fetch<'a>(
        &'a self,
        url: &'a Url,
        etag: Option<&'a str>,
        policy: &'a OAuthRemoteFetchPolicy,
    ) -> BoxFuture<'a, Result<OAuthRemoteFetchResponse, OAuthServerError>>;
}

/// Native SSRF-pinned transport powered by [`petrel::net::ReqwestTransport`].
#[cfg(all(not(target_arch = "wasm32"), feature = "native"))]
pub struct PetrelOAuthRemoteTransport {
    client: petrel::net::ReqwestTransport,
    address_policy: OAuthPublicAddressPolicy,
}

#[cfg(all(not(target_arch = "wasm32"), feature = "native"))]
impl std::fmt::Debug for PetrelOAuthRemoteTransport {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PetrelOAuthRemoteTransport")
            .field("address_policy", &self.address_policy)
            .finish_non_exhaustive()
    }
}

#[cfg(all(not(target_arch = "wasm32"), feature = "native"))]
struct PolicyDnsBridge {
    policy: OAuthPublicAddressPolicy,
}

#[cfg(all(not(target_arch = "wasm32"), feature = "native"))]
impl petrel::identity::DnsResolver for PolicyDnsBridge {
    fn txt(
        &self,
        _name: &str,
    ) -> impl std::future::Future<Output = Result<Vec<String>, petrel::identity::DnsError>>
    + petrel::rt::MaybeSend {
        std::future::ready(Ok(Vec::new()))
    }

    async fn lookup_ip(&self, host: &str) -> Result<Vec<IpAddr>, petrel::identity::DnsError> {
        if is_localhost_hostname(host) && !self.policy.allows_loopback() {
            return Err(petrel::identity::DnsError::Lookup(format!(
                "resolved addresses for {host} blocked by SSRF policy"
            )));
        }
        let addrs: Vec<IpAddr> = tokio::net::lookup_host((host, 443))
            .await
            .map_err(|err| petrel::identity::DnsError::Lookup(err.to_string()))?
            .map(|sa| sa.ip())
            .collect();
        // Reject the entire answer if any resolved address is non-public (prevents split-horizon
        // / mixed-record SSRF tricks).
        if addrs.is_empty() || addrs.iter().any(|ip| !self.policy.is_public_ip(*ip)) {
            return Err(petrel::identity::DnsError::Lookup(format!(
                "resolved addresses for {host} blocked by SSRF policy"
            )));
        }
        Ok(addrs)
    }
}

#[cfg(all(not(target_arch = "wasm32"), feature = "native"))]
impl PetrelOAuthRemoteTransport {
    /// Creates an SSRF-pinned `ReqwestTransport`-backed remote fetcher.
    pub fn new(address_policy: OAuthPublicAddressPolicy) -> Result<Self, OAuthServerError> {
        let client = petrel::net::ReqwestTransport::with_dns(PolicyDnsBridge {
            policy: address_policy,
        })
        .map_err(|err| OAuthServerError::Unavailable(err.to_string()))?;
        Ok(Self {
            client,
            address_policy,
        })
    }
}

#[cfg(all(not(target_arch = "wasm32"), feature = "native"))]
fn sanitize_if_none_match(etag: &str) -> Option<&str> {
    let trimmed = etag.trim();
    if trimmed.is_empty() || trimmed.len() > 256 {
        return None;
    }
    if trimmed.bytes().all(|b| (0x20..=0x7E).contains(&b)) {
        Some(trimmed)
    } else {
        None
    }
}

#[cfg(all(not(target_arch = "wasm32"), feature = "native"))]
impl OAuthRemoteTransport for PetrelOAuthRemoteTransport {
    fn pins_connections(&self) -> bool {
        true
    }

    fn fetch<'a>(
        &'a self,
        url: &'a Url,
        etag: Option<&'a str>,
        policy: &'a OAuthRemoteFetchPolicy,
    ) -> BoxFuture<'a, Result<OAuthRemoteFetchResponse, OAuthServerError>> {
        use petrel::net::HttpTransport as _;
        Box::pin(async move {
            policy.address_policy.validate_url(url)?;
            let safe_etag = etag.and_then(sanitize_if_none_match);
            let mut req_builder = ::http::Request::builder()
                .method(::http::Method::GET)
                .uri(url.as_str())
                .header(::http::header::ACCEPT, "application/json");
            if let Some(etag) = safe_etag {
                req_builder = req_builder.header(::http::header::IF_NONE_MATCH, etag);
            }
            let req = req_builder
                .body(bytes::Bytes::new())
                .map_err(|err| OAuthServerError::Malformed(err.to_string()))?;
            let mut opts = petrel::net::SendOptions::default();
            opts.timeout = Some(policy.timeout);
            opts.max_response_bytes = Some(policy.max_bytes as u64);
            opts.allow_loopback = policy.address_policy.allows_loopback();
            // Request is constructed from scratch with only `Accept` and optional validated
            // `If-None-Match` (no cookies/credentials); disable `anonymous` header stripping only
            // when `If-None-Match` is attached so conditional GET revalidation reaches the server.
            opts.anonymous = safe_etag.is_none();
            let resp = self
                .client
                .send(req, &opts)
                .await
                .map_err(|err| OAuthServerError::Unavailable(err.to_string()))?;
            let mut headers = OAuthHttpHeaders::default();
            for (k, v) in resp.headers() {
                if let Ok(val) = v.to_str() {
                    headers.add(k.as_str(), val);
                }
            }
            Ok(OAuthRemoteFetchResponse {
                status: resp.status().as_u16(),
                headers,
                body: resp.into_body().to_vec(),
            })
        })
    }
}

#[derive(Clone)]
struct CachedJwksEntry {
    key_set: OAuthJsonWebKeySet,
    expires_at_secs: i64,
    stale_until_secs: i64,
    etag: Option<String>,
}

/// Caching, singleflight-deduplicated loader for AT Protocol OAuth client metadata and JWKS documents.
pub struct OAuthClientMetadataLoader {
    transport: Arc<dyn OAuthRemoteTransport>,
    cache: Arc<dyn OAuthClientMetadataCache>,
    clock: Arc<dyn OAuthClock>,
    policy: OAuthRemoteFetchPolicy,
    trusted_clients: HashMap<String, OAuthResolvedClientMetadata>,
    default_ttl_secs: i64,
    stale_ttl_secs: i64,
    negative_ttl_secs: i64,
    max_cache_entries: usize,
    jwks_cache: Mutex<HashMap<String, CachedJwksEntry>>,
    negative_cache: Mutex<HashMap<String, i64>>,
}

impl std::fmt::Debug for OAuthClientMetadataLoader {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("OAuthClientMetadataLoader")
            .field("trusted_client_count", &self.trusted_clients.len())
            .finish_non_exhaustive()
    }
}

impl OAuthClientMetadataLoader {
    /// Creates a loader backed by `transport` and `cache`.
    pub fn new(
        transport: Arc<dyn OAuthRemoteTransport>,
        cache: Arc<dyn OAuthClientMetadataCache>,
    ) -> Self {
        Self {
            transport,
            cache,
            clock: Arc::new(SystemOAuthClock),
            policy: OAuthRemoteFetchPolicy::default(),
            trusted_clients: HashMap::new(),
            default_ttl_secs: 300,
            stale_ttl_secs: 3600,
            negative_ttl_secs: 30,
            max_cache_entries: 4096,
            jwks_cache: Mutex::new(HashMap::new()),
            negative_cache: Mutex::new(HashMap::new()),
        }
    }

    /// Overrides the fetch policy.
    #[must_use]
    pub fn with_policy(mut self, policy: OAuthRemoteFetchPolicy) -> Self {
        self.policy = policy;
        self
    }

    /// Overrides the clock source.
    #[must_use]
    pub fn with_clock(mut self, clock: Arc<dyn OAuthClock>) -> Self {
        self.clock = clock;
        self
    }

    /// Registers a pre-trusted client bypassing remote discovery.
    #[must_use]
    pub fn with_trusted_client(mut self, resolved: OAuthResolvedClientMetadata) -> Self {
        self.trusted_clients
            .insert(resolved.metadata.client_id.clone(), resolved);
        self
    }

    #[allow(clippy::too_many_lines)]
    async fn resolve_remote(
        &self,
        client_id: &str,
    ) -> Result<OAuthResolvedClientMetadata, OAuthServerError> {
        if !self.transport.pins_connections() {
            return Err(OAuthServerError::Unavailable(
                "remote metadata transport must enforce SSRF connection pinning".into(),
            ));
        }
        if raw_url_has_userinfo(client_id) {
            return Err(OAuthServerError::InvalidIdentifier(
                "client_id must not contain userinfo".into(),
            ));
        }
        let url = if self.policy.address_policy.allows_loopback() {
            Url::parse(client_id).map_err(|_| {
                OAuthServerError::InvalidIdentifier("client_id must be a valid URL".into())
            })?
        } else {
            validate_discoverable_client_id(client_id)?
        };
        self.policy.address_policy.validate_url(&url)?;
        let now = self.clock.now_secs();
        let cached = self.cache.get_cached_metadata(client_id).await?;
        if let Some(ref entry) = cached
            && now < entry.expires_at_secs
        {
            return self.resolve_from_cached_entry(client_id, entry).await;
        }
        if cached.is_none() && self.is_negatively_cached(client_id, now).await {
            return Err(OAuthServerError::Unavailable(
                "client metadata fetch negatively cached".into(),
            ));
        }

        let etag = cached.as_ref().and_then(|c| c.etag.as_deref());
        let fetched = self.transport.fetch(&url, etag, &self.policy).await;
        match fetched {
            Ok(resp) if resp.status == 304 => {
                if let Some(mut entry) = cached {
                    let directive = parse_cache_control(&resp.headers, self.default_ttl_secs);
                    if directive.no_store {
                        let invalidated = OAuthCachedClientMetadata {
                            client_id: client_id.to_owned(),
                            raw_json: Vec::new(),
                            fetched_at_secs: now,
                            expires_at_secs: now,
                            stale_until_secs: now,
                            etag: None,
                        };
                        let _ = self.cache.put_cached_metadata(invalidated).await;
                    } else {
                        entry.fetched_at_secs = now;
                        entry.expires_at_secs = now + directive.ttl_secs;
                        entry.stale_until_secs = now + self.stale_ttl_secs;
                        self.cache.put_cached_metadata(entry.clone()).await?;
                    }
                    return self.resolve_from_cached_entry(client_id, &entry).await;
                }
                self.record_negative_cache(client_id, now).await;
                Err(OAuthServerError::Unavailable(
                    "client metadata 304 without cached entry".into(),
                ))
            }
            Ok(resp) if resp.status == 200 => {
                if !is_json_content_type(&resp.headers, false) {
                    self.record_negative_cache(client_id, now).await;
                    return Err(OAuthServerError::Malformed(
                        "client metadata response must have application/json Content-Type".into(),
                    ));
                }
                let metadata = match OAuthClientMetadata::decode_validated(client_id, &resp.body) {
                    Ok(m) => m,
                    Err(err) => {
                        self.record_negative_cache(client_id, now).await;
                        return Err(err);
                    }
                };
                let directive = parse_cache_control(&resp.headers, self.default_ttl_secs);
                if directive.no_store {
                    if cached.is_some() {
                        let invalidated = OAuthCachedClientMetadata {
                            client_id: client_id.to_owned(),
                            raw_json: Vec::new(),
                            fetched_at_secs: now,
                            expires_at_secs: now,
                            stale_until_secs: now,
                            etag: None,
                        };
                        let _ = self.cache.put_cached_metadata(invalidated).await;
                    }
                } else {
                    let entry = OAuthCachedClientMetadata {
                        client_id: client_id.to_owned(),
                        raw_json: resp.body,
                        fetched_at_secs: now,
                        expires_at_secs: now + directive.ttl_secs,
                        stale_until_secs: now + self.stale_ttl_secs,
                        etag: resp.headers.get("etag").map(str::to_owned),
                    };
                    self.cache.put_cached_metadata(entry).await?;
                }
                let key_set = self.load_key_set(&metadata).await?;
                Ok(OAuthResolvedClientMetadata {
                    kind: OAuthClientKind::Discoverable,
                    metadata,
                    key_set,
                })
            }
            Ok(resp) => {
                // Never serve stale metadata when the origin reports 404/410 (or other permanent 4xx).
                let allow_stale = resp.status >= 500 || resp.status == 429;
                if allow_stale
                    && let Some(ref entry) = cached
                    && now < entry.stale_until_secs
                {
                    return self.resolve_from_cached_entry(client_id, entry).await;
                }
                if matches!(resp.status, 404 | 410)
                    && let Some(mut entry) = cached
                {
                    entry.expires_at_secs = now;
                    entry.stale_until_secs = now;
                    let _ = self.cache.put_cached_metadata(entry).await;
                }
                self.record_negative_cache(client_id, now).await;
                Err(OAuthServerError::Unavailable(format!(
                    "client metadata fetch returned HTTP {}",
                    resp.status
                )))
            }
            Err(err) => {
                if let Some(entry) = cached
                    && now < entry.stale_until_secs
                {
                    return self.resolve_from_cached_entry(client_id, &entry).await;
                }
                self.record_negative_cache(client_id, now).await;
                Err(err)
            }
        }
    }

    async fn resolve_from_cached_entry(
        &self,
        client_id: &str,
        entry: &OAuthCachedClientMetadata,
    ) -> Result<OAuthResolvedClientMetadata, OAuthServerError> {
        let metadata = OAuthClientMetadata::decode_validated(client_id, &entry.raw_json)?;
        let key_set = self.load_key_set(&metadata).await?;
        Ok(OAuthResolvedClientMetadata {
            kind: OAuthClientKind::Discoverable,
            metadata,
            key_set,
        })
    }

    #[allow(clippy::too_many_lines)]
    async fn load_key_set(
        &self,
        metadata: &OAuthClientMetadata,
    ) -> Result<Option<OAuthJsonWebKeySet>, OAuthServerError> {
        if let Some(ref jwks) = metadata.jwks {
            return Ok(Some(jwks.clone()));
        }
        let Some(ref uri) = metadata.jwks_uri else {
            return Ok(None);
        };
        if !self.transport.pins_connections() {
            return Err(OAuthServerError::Unavailable(
                "remote metadata transport must enforce SSRF connection pinning".into(),
            ));
        }
        if raw_url_has_userinfo(uri) {
            return Err(OAuthServerError::Malformed(
                "jwks_uri must not contain userinfo".into(),
            ));
        }
        let url = Url::parse(uri)
            .map_err(|_| OAuthServerError::Malformed("jwks_uri is not a valid URL".into()))?;
        self.policy.address_policy.validate_url(&url)?;
        let now = self.clock.now_secs();
        let cached = self.jwks_cache.lock().await.get(uri).cloned();
        if let Some(ref entry) = cached
            && now < entry.expires_at_secs
        {
            return Ok(Some(entry.key_set.clone()));
        }
        let neg_key = format!("jwks:{uri}");
        if cached.is_none() && self.is_negatively_cached(&neg_key, now).await {
            return Err(OAuthServerError::Unavailable(
                "jwks_uri fetch negatively cached".into(),
            ));
        }
        let etag = cached.as_ref().and_then(|c| c.etag.as_deref());
        let fetched = self.transport.fetch(&url, etag, &self.policy).await;
        match fetched {
            Ok(resp) if resp.status == 304 => {
                if let Some(mut entry) = cached {
                    let directive = parse_cache_control(&resp.headers, self.default_ttl_secs);
                    if directive.no_store {
                        self.jwks_cache.lock().await.remove(uri);
                    } else {
                        entry.expires_at_secs = now + directive.ttl_secs;
                        entry.stale_until_secs = now + self.stale_ttl_secs;
                        self.put_cached_jwks(uri, entry.clone()).await;
                    }
                    return Ok(Some(entry.key_set));
                }
                self.record_negative_cache(&neg_key, now).await;
                Err(OAuthServerError::Unavailable(
                    "jwks_uri 304 without cached entry".into(),
                ))
            }
            Ok(resp) if resp.status == 200 => {
                if !is_json_content_type(&resp.headers, true) {
                    self.record_negative_cache(&neg_key, now).await;
                    return Err(OAuthServerError::Malformed(
                        "jwks_uri response must have application/json or application/jwk-set+json Content-Type"
                            .into(),
                    ));
                }
                let key_set = match OAuthJsonWebKeySet::decode_validated(&resp.body) {
                    Ok(ks) => ks,
                    Err(err) => {
                        self.record_negative_cache(&neg_key, now).await;
                        return Err(err);
                    }
                };
                let directive = parse_cache_control(&resp.headers, self.default_ttl_secs);
                if directive.no_store {
                    self.jwks_cache.lock().await.remove(uri);
                } else {
                    let entry = CachedJwksEntry {
                        key_set: key_set.clone(),
                        expires_at_secs: now + directive.ttl_secs,
                        stale_until_secs: now + self.stale_ttl_secs,
                        etag: resp.headers.get("etag").map(str::to_owned),
                    };
                    self.put_cached_jwks(uri, entry).await;
                }
                Ok(Some(key_set))
            }
            Ok(resp) => {
                // Never serve stale JWKS when the origin responds with 404/410 (key revocation/removal)
                // or any other permanent 4xx status; evict cached keys immediately.
                let allow_stale = resp.status >= 500 || resp.status == 429;
                if allow_stale
                    && let Some(entry) = cached
                    && now < entry.stale_until_secs
                {
                    return Ok(Some(entry.key_set));
                }
                if matches!(resp.status, 404 | 410) {
                    self.jwks_cache.lock().await.remove(uri);
                }
                self.record_negative_cache(&neg_key, now).await;
                Err(OAuthServerError::Unavailable(format!(
                    "jwks_uri fetch returned HTTP {}",
                    resp.status
                )))
            }
            Err(err) => {
                if let Some(entry) = cached
                    && now < entry.stale_until_secs
                {
                    return Ok(Some(entry.key_set));
                }
                self.record_negative_cache(&neg_key, now).await;
                Err(err)
            }
        }
    }

    async fn is_negatively_cached(&self, key: &str, now: i64) -> bool {
        let mut guard = self.negative_cache.lock().await;
        if let Some(&until) = guard.get(key) {
            if now < until {
                return true;
            }
            guard.remove(key);
        }
        false
    }

    async fn record_negative_cache(&self, key: &str, now: i64) {
        let mut guard = self.negative_cache.lock().await;
        if !guard.contains_key(key) && guard.len() >= self.max_cache_entries {
            guard.retain(|_, &mut exp| now < exp);
            if guard.len() >= self.max_cache_entries {
                guard.clear();
            }
        }
        guard.insert(key.to_owned(), now + self.negative_ttl_secs);
    }

    async fn put_cached_jwks(&self, uri: &str, entry: CachedJwksEntry) {
        let mut guard = self.jwks_cache.lock().await;
        let now = self.clock.now_secs();
        if !guard.contains_key(uri) && guard.len() >= self.max_cache_entries {
            guard.retain(|_, v| now < v.stale_until_secs.max(v.expires_at_secs));
            if guard.len() >= self.max_cache_entries {
                guard.clear();
            }
        }
        guard.insert(uri.to_owned(), entry);
    }
}

struct CacheDirective {
    ttl_secs: i64,
    no_store: bool,
}

fn parse_cache_control(headers: &OAuthHttpHeaders, default_ttl_secs: i64) -> CacheDirective {
    let mut ttl_secs = default_ttl_secs;
    let mut no_store = false;
    let mut saw_no_cache = false;
    for raw in headers.values("cache-control") {
        for part in raw.split(',') {
            let trimmed = part.trim().to_ascii_lowercase();
            if trimmed == "no-store" {
                no_store = true;
            } else if trimmed == "no-cache" {
                saw_no_cache = true;
            } else if let Some(secs_str) = trimmed.strip_prefix("max-age=")
                && let Ok(secs) = secs_str.trim().parse::<i64>()
            {
                ttl_secs = secs.clamp(5, default_ttl_secs.max(5));
            }
        }
    }
    if no_store || saw_no_cache {
        ttl_secs = 0;
    }
    CacheDirective { ttl_secs, no_store }
}

fn is_json_content_type(headers: &OAuthHttpHeaders, allow_jwk_set_json: bool) -> bool {
    if headers.validate().is_err() {
        return false;
    }
    let Some(value) = headers.single("content-type") else {
        return false;
    };
    let media_type = value
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    media_type == "application/json"
        || (allow_jwk_set_json && media_type == "application/jwk-set+json")
}

impl OAuthClientResolving for OAuthClientMetadataLoader {
    fn resolve(
        &self,
        client_id: &str,
    ) -> BoxFuture<'_, Result<OAuthResolvedClientMetadata, OAuthServerError>> {
        let id = client_id.to_owned();
        Box::pin(async move {
            if let Some(trusted) = self.trusted_clients.get(&id).cloned() {
                return Ok(trusted);
            }
            if let Some(loopback) = synthesize_loopback_client(&id)? {
                return Ok(loopback);
            }
            self.resolve_remote(&id).await
        })
    }
}

/// Validates RFC 7523 `private_key_jwt` client assertions against resolved client JWKS keys.
pub struct OAuthClientAssertionValidator {
    issuer: String,
    keyed_digest: OAuthKeyedDigest,
    replay_store: Arc<dyn OAuthReplayStore>,
    clock: Arc<dyn OAuthClock>,
    max_lifetime_secs: i64,
    clock_skew_secs: i64,
}

impl std::fmt::Debug for OAuthClientAssertionValidator {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("OAuthClientAssertionValidator")
            .field("issuer", &self.issuer)
            .finish_non_exhaustive()
    }
}

#[derive(Deserialize)]
struct ClientAssertionCnf {
    #[serde(default)]
    jkt: Option<String>,
}

#[derive(Deserialize)]
struct ClientAssertionClaims {
    #[serde(default)]
    jti: Option<String>,
    #[serde(default)]
    cnf: Option<ClientAssertionCnf>,
}

/// Client authentication credential presented in form fields (`client_id`, optional `client_assertion`).
#[derive(Clone)]
pub struct ClientAuthCredentials<'a> {
    pub client_id: &'a str,
    pub client_assertion_type: Option<&'a str>,
    pub client_assertion: Option<&'a str>,
}

impl std::fmt::Debug for ClientAuthCredentials<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ClientAuthCredentials")
            .field("client_id", &self.client_id)
            .field("client_assertion_type", &self.client_assertion_type)
            .field(
                "client_assertion",
                &self.client_assertion.map(|_| "<redacted>"),
            )
            .finish()
    }
}

impl<'a> ClientAuthCredentials<'a> {
    /// Extracts client credentials from parsed form parameters.
    pub fn from_form(form: &'a HashMap<String, String>) -> Result<Self, OAuthServerError> {
        let assertion = form.get("client_assertion").map(String::as_str);
        let assertion_type = form.get("client_assertion_type").map(String::as_str);
        if let Some(explicit_client_id) = form.get("client_id").filter(|s| !s.is_empty()) {
            return Ok(Self {
                client_id: explicit_client_id.as_str(),
                client_assertion_type: assertion_type,
                client_assertion: assertion,
            });
        }
        // RFC 7523 allows omitting `client_id` form field if `iss` in the assertion names it,
        // wait: we inspect unverified payload `iss` ONLY as lookup key before verifying signature against its keys.
        let _ = OAuthForm::is_form_content_type;
        Err(OAuthServerError::Malformed("client_id is required".into()))
    }
}

impl OAuthClientAssertionValidator {
    /// Standard JWT bearer assertion type URN (RFC 7523).
    pub const CLIENT_ASSERTION_TYPE_JWT_BEARER: &'static str =
        "urn:ietf:params:oauth:client-assertion-type:jwt-bearer";

    /// Creates a validator for tokens targeting `issuer`.
    pub fn new(
        issuer: impl Into<String>,
        keyed_digest: OAuthKeyedDigest,
        replay_store: Arc<dyn OAuthReplayStore>,
        clock: Arc<dyn OAuthClock>,
    ) -> Self {
        Self {
            issuer: issuer.into(),
            keyed_digest,
            replay_store,
            clock,
            max_lifetime_secs: 60,
            clock_skew_secs: 5,
        }
    }

    /// Validates client authentication according to the client's registered `token_endpoint_auth_method`.
    pub async fn authenticate(
        &self,
        resolved: &OAuthResolvedClientMetadata,
        creds: &ClientAuthCredentials<'_>,
    ) -> Result<(), OAuthServerError> {
        self.authenticate_with_dpop(resolved, creds, None).await
    }

    /// Validates client authentication, enforcing `cnf.jkt` binding against `expected_dpop_jkt` when present.
    pub async fn authenticate_with_dpop(
        &self,
        resolved: &OAuthResolvedClientMetadata,
        creds: &ClientAuthCredentials<'_>,
        expected_dpop_jkt: Option<&str>,
    ) -> Result<(), OAuthServerError> {
        match resolved.metadata.token_endpoint_auth_method {
            OAuthTokenEndpointAuthMethod::None => {
                if creds.client_assertion.is_some() || creds.client_assertion_type.is_some() {
                    return Err(OAuthServerError::Unauthorized(
                        "public client must not send client_assertion".into(),
                    ));
                }
                Ok(())
            }
            OAuthTokenEndpointAuthMethod::PrivateKeyJwt => {
                self.authenticate_private_key_jwt(resolved, creds, expected_dpop_jkt)
                    .await
            }
        }
    }

    async fn authenticate_private_key_jwt(
        &self,
        resolved: &OAuthResolvedClientMetadata,
        creds: &ClientAuthCredentials<'_>,
        expected_dpop_jkt: Option<&str>,
    ) -> Result<(), OAuthServerError> {
        if creds.client_assertion_type != Some(Self::CLIENT_ASSERTION_TYPE_JWT_BEARER) {
            return Err(OAuthServerError::Unauthorized(
                "confidential client requires private_key_jwt client_assertion_type".into(),
            ));
        }
        let assertion = creds
            .client_assertion
            .ok_or_else(|| OAuthServerError::Unauthorized("missing client_assertion".into()))?;
        let jwks = resolved.key_set.as_ref().ok_or_else(|| {
            OAuthServerError::Unauthorized("confidential client has no JWKS".into())
        })?;
        let alg_str = resolved
            .metadata
            .token_endpoint_auth_signing_alg
            .as_deref()
            .unwrap_or("ES256");
        let required_alg = OAuthJwsAlgorithm::parse(alg_str)?;
        let now = self.clock.now_secs();
        let mut constraints = OAuthJwtVerificationConstraints::new(now);
        constraints.allowed_algorithms = vec![required_alg];
        constraints.expected_issuer = Some(resolved.metadata.client_id.clone());
        constraints.expected_audience = Some(self.issuer.clone());
        constraints.require_issued_at = true;
        constraints.require_expiration = true;
        constraints.max_lifetime_secs = Some(self.max_lifetime_secs);
        constraints.clock_skew_secs = self.clock_skew_secs;
        constraints.signature_encoding = OAuthJwtSignatureEncoding::JoseInteroperable;

        let verified = OAuthCompactJwt::verify_with_jwks::<ClientAssertionClaims>(
            assertion,
            jwks,
            &constraints,
        )?;
        if verified.registered.sub.as_deref() != Some(resolved.metadata.client_id.as_str()) {
            return Err(OAuthServerError::Unauthorized(
                "client_assertion sub must equal client_id".into(),
            ));
        }
        if let Some(cnf) = verified.claims.cnf {
            let bound_jkt = cnf
                .jkt
                .as_deref()
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    OAuthServerError::Unauthorized(
                        "client_assertion cnf.jkt must be non-empty".into(),
                    )
                })?;
            match expected_dpop_jkt {
                Some(req_jkt) if ConstantTime::equal(bound_jkt, req_jkt) => {}
                Some(_) => {
                    return Err(OAuthServerError::Unauthorized(
                        "client_assertion cnf.jkt does not match DPoP proof key".into(),
                    ));
                }
                None => {
                    return Err(OAuthServerError::Unauthorized(
                        "DPoP proof is required for cnf-bound client_assertion".into(),
                    ));
                }
            }
        }
        let jti = verified
            .claims
            .jti
            .filter(|s| !s.is_empty() && s.len() <= 256)
            .ok_or_else(|| {
                OAuthServerError::Unauthorized("client_assertion must include bounded jti".into())
            })?;
        let replay_key = format!("{}\0{jti}", resolved.metadata.client_id);
        let digest = self
            .keyed_digest
            .digest_str(&replay_key, DigestPurpose::ClientAssertion);
        let expires_at = verified
            .registered
            .exp
            .unwrap_or(now + self.max_lifetime_secs)
            .saturating_add(self.clock_skew_secs)
            .saturating_add(1);
        let fresh = self
            .replay_store
            .record_if_fresh(
                OAuthReplayNamespace::ClientAssertion,
                digest,
                expires_at,
                now,
            )
            .await?;
        if !fresh {
            return Err(OAuthServerError::Unauthorized(
                "client_assertion jti was replayed".into(),
            ));
        }
        Ok(())
    }
}

/// Normalizes an ATProto client's `redirect_uris` uniqueness check helper.
#[allow(dead_code)]
fn _unique_strings(items: &[String]) -> bool {
    let set: HashSet<&str> = items.iter().map(String::as_str).collect();
    set.len() == items.len()
}
