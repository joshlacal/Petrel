//! RFC 9449 proofs and in-memory nonce binding.

use std::{collections::HashMap, sync::Mutex};

use http::{HeaderMap, Method, StatusCode, header::WWW_AUTHENTICATE};
use serde::{Deserialize, Serialize};
use url::Url;

use super::metadata::origin;
use crate::crypto::{
    CryptoError, DpopSigner, Jwk, base64url, finish_es256_jws, jws_signing_input, random_bytes,
    sha256,
};

#[derive(Clone, Debug, Eq, PartialEq, thiserror::Error)]
pub enum DpopError {
    #[error("invalid HTTP target for DPoP")]
    Target,
    #[error("invalid DPoP nonce")]
    Nonce,
    #[error("timestamp exceeds the range usable for a DPoP proof")]
    Timestamp,
    #[error(transparent)]
    Crypto(#[from] CryptoError),
}

/// Canonical origin and path for DPoP's htu claim.
pub fn dpop_target(url: &Url) -> Result<String, DpopError> {
    let origin = origin(url, true).ok_or(DpopError::Target)?;
    Ok(format!(
        "{origin}{}",
        if url.path().is_empty() {
            "/"
        } else {
            url.path()
        }
    ))
}

/// Signs one proof. Supply an access token only for a protected resource request.
pub async fn dpop_proof(
    signer: &dyn DpopSigner,
    method: &Method,
    target: &Url,
    now: u64,
    access_token: Option<&str>,
    nonce: Option<&str>,
) -> Result<String, DpopError> {
    #[derive(Serialize)]
    struct Header<'a> {
        typ: &'static str,
        alg: &'static str,
        jwk: &'a Jwk,
    }

    #[derive(Serialize)]
    struct Claims<'a> {
        jti: String,
        htm: &'a str,
        htu: String,
        iat: u64,
        exp: u64,
        #[serde(skip_serializing_if = "Option::is_none")]
        ath: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        nonce: Option<&'a str>,
    }

    if nonce.is_some_and(|value| !valid_nonce(value)) {
        return Err(DpopError::Nonce);
    }
    let input = jws_signing_input(
        &Header {
            typ: "dpop+jwt",
            alg: "ES256",
            jwk: &Jwk::try_from(&signer.public_jwk())?,
        },
        &Claims {
            jti: base64url(&random_bytes::<24>()?),
            htm: method.as_str(),
            htu: dpop_target(target)?,
            iat: now,
            exp: now.checked_add(120).ok_or(DpopError::Timestamp)?,
            ath: access_token.map(|token| base64url(&sha256(token.as_bytes()))),
            nonce,
        },
    )?;
    let raw_signature = signer.sign(input.as_bytes()).await?;
    Ok(finish_es256_jws(input, &raw_signature)?)
}

fn valid_nonce(nonce: &str) -> bool {
    !nonce.is_empty()
        && nonce.len() <= 8 * 1024
        && nonce
            .bytes()
            .all(|byte| matches!(byte, 0x21 | 0x23..=0x5B | 0x5D..=0x7E))
}

/// A map scoped to both the sender key and the server origin.
#[derive(Default)]
pub struct DpopNonces {
    by_key: Mutex<HashMap<String, HashMap<String, String>>>,
}

impl std::fmt::Debug for DpopNonces {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("DpopNonces").finish_non_exhaustive()
    }
}

impl DpopNonces {
    pub fn get(&self, jkt: &str, url: &Url) -> Option<String> {
        let origin = origin(url, false)?;
        self.by_key
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get(jkt)?
            .get(&origin)
            .cloned()
    }

    pub fn put(&self, jkt: &str, url: &Url, nonce: &str) -> Result<(), DpopError> {
        let origin = origin(url, false).ok_or(DpopError::Target)?;
        if !valid_nonce(nonce) {
            return Err(DpopError::Nonce);
        }
        self.by_key
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .entry(jkt.to_owned())
            .or_default()
            .insert(origin, nonce.to_owned());
        Ok(())
    }

    pub fn clear_key(&self, jkt: &str) {
        self.by_key
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(jkt);
    }
}

pub(super) fn nonce_header(headers: &HeaderMap) -> Result<Option<&str>, DpopError> {
    let mut values = headers.get_all("dpop-nonce").iter();
    let Some(value) = values.next() else {
        return Ok(None);
    };
    let nonce = value.to_str().map_err(|_| DpopError::Nonce)?;
    if values.next().is_some() || !valid_nonce(nonce) {
        return Err(DpopError::Nonce);
    }
    Ok(Some(nonce))
}

/// Extracts and validates a single `DPoP-Nonce` header value from an HTTP response.
pub fn dpop_nonce_header(headers: &HeaderMap) -> Result<Option<&str>, DpopError> {
    nonce_header(headers)
}

/// Parse only the OAuth code used for protocol decisions. Never surface descriptions.
pub(super) fn oauth_error_code(body: &[u8]) -> Option<&str> {
    #[derive(Deserialize)]
    struct ErrorBody<'a> {
        error: &'a str,
    }
    serde_json::from_slice::<ErrorBody<'_>>(body)
        .ok()
        .map(|body| body.error)
}

pub(super) fn use_dpop_nonce<B: AsRef<[u8]>>(response: &http::Response<B>) -> bool {
    if !matches!(
        response.status(),
        StatusCode::BAD_REQUEST | StatusCode::UNAUTHORIZED
    ) {
        return false;
    }
    oauth_error_code(response.body().as_ref()) == Some("use_dpop_nonce")
        || www_authenticate_has_error(response.headers(), "use_dpop_nonce")
}

/// Returns whether `response` is a `400`/`401` `use_dpop_nonce` challenge
/// (either in the JSON `error` field or a `DPoP`/`Bearer` `WWW-Authenticate` header).
pub fn is_dpop_nonce_challenge<B: AsRef<[u8]>>(response: &http::Response<B>) -> bool {
    use_dpop_nonce(response)
}

/// Returns whether a PDS resource response represents an expired or invalid
/// access token that should trigger a single-flight OAuth refresh.
///
/// Only `invalid_token` / `ExpiredToken` / `InvalidToken` (from JSON `error`
/// or `WWW-Authenticate` `error="invalid_token"` on `401`, or `ExpiredToken`
/// on `400`) qualify. `insufficient_scope`, `invalid_dpop_proof`,
/// `use_dpop_nonce`, account takedown errors, and generic 401s never burn or
/// rotate the refresh token.
pub(crate) fn is_refreshable_token_rejection<B: AsRef<[u8]>>(
    response: &http::Response<B>,
    code: Option<&str>,
) -> bool {
    match response.status() {
        StatusCode::BAD_REQUEST => code == Some("ExpiredToken"),
        StatusCode::UNAUTHORIZED => {
            if www_authenticate_has_error(response.headers(), "insufficient_scope")
                || www_authenticate_has_error(response.headers(), "invalid_dpop_proof")
                || www_authenticate_has_error(response.headers(), "use_dpop_nonce")
            {
                return false;
            }
            match code {
                Some("invalid_token" | "ExpiredToken" | "InvalidToken") => true,
                Some(_) => false,
                None => www_authenticate_has_error(response.headers(), "invalid_token"),
            }
        }
        _ => false,
    }
}

fn www_authenticate_has_error(headers: &HeaderMap, expected: &str) -> bool {
    headers
        .get_all(WWW_AUTHENTICATE)
        .iter()
        .filter_map(|header| header.to_str().ok())
        .any(|header| www_authenticate_error_matches(header, expected))
}

fn www_authenticate_error_matches(input: &str, expected: &str) -> bool {
    let mut start = 0;
    let mut quoted = false;
    let mut escaped = false;
    let mut active_scheme_matches = false;
    // Split auth challenges/parameters on commas outside quoted values while
    // tracking which authentication scheme owns subsequent parameters.
    for (index, byte) in input.bytes().enumerate() {
        if escaped {
            escaped = false;
        } else if quoted && byte == b'\\' {
            escaped = true;
        } else if byte == b'"' {
            quoted = !quoted;
        } else if !quoted && byte == b',' {
            if check_challenge_segment(&input[start..index], expected, &mut active_scheme_matches) {
                return true;
            }
            start = index + 1;
        }
    }
    !quoted && check_challenge_segment(&input[start..], expected, &mut active_scheme_matches)
}

fn is_dpop_or_bearer_scheme(scheme: &str) -> bool {
    scheme.eq_ignore_ascii_case("DPoP") || scheme.eq_ignore_ascii_case("Bearer")
}

fn check_challenge_segment(
    segment: &str,
    expected: &str,
    active_scheme_matches: &mut bool,
) -> bool {
    let segment = segment.trim();
    if segment.is_empty() {
        return false;
    }
    let Some((lhs, rhs)) = segment.split_once('=') else {
        // Bare challenge scheme without parameters (e.g. `DPoP` or `Basic`).
        let scheme = segment
            .split_once([' ', '\t'])
            .map_or(segment, |(scheme, _)| scheme);
        *active_scheme_matches = is_dpop_or_bearer_scheme(scheme);
        return false;
    };
    let lhs = lhs.trim_end();
    let param_name = if let Some((scheme, rest)) = lhs.split_once([' ', '\t']) {
        *active_scheme_matches = is_dpop_or_bearer_scheme(scheme);
        rest.trim_start()
    } else {
        lhs
    };
    if !*active_scheme_matches || !param_name.eq_ignore_ascii_case("error") {
        return false;
    }
    let value = rhs.trim();
    let unquoted = if let Some(inner) = value.strip_prefix('"') {
        let Some(inner) = inner.strip_suffix('"') else {
            return false;
        };
        inner
    } else if value.ends_with('"') {
        return false;
    } else {
        value
    };
    unquoted == expected
}

#[cfg(test)]
mod tests {
    use serde_json::Value;

    use super::*;
    use crate::crypto::{SoftwareDpopSigner, split_compact_jws};

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
    async fn proofs_bind_target_method_hash_nonce_and_fresh_id() {
        let signer = SoftwareDpopSigner::generate().unwrap();
        let method = Method::POST;
        let target =
            Url::parse("https://EXAMPLE.test:443/oauth/token?secret=ignored#ignored").unwrap();
        let token = Some("fixture-token");
        let old = dpop_proof(&signer, &method, &target, 10, token, Some("nonce1"))
            .await
            .unwrap();
        let new = dpop_proof(&signer, &method, &target, 11, token, Some("nonce2"))
            .await
            .unwrap();
        let old = split_compact_jws(&old).unwrap();
        let new = split_compact_jws(&new).unwrap();
        let header: Value = serde_json::from_slice(&old.header).unwrap();
        let old: Value = serde_json::from_slice(&old.claims).unwrap();
        let new: Value = serde_json::from_slice(&new.claims).unwrap();
        assert_eq!(header["typ"], "dpop+jwt");
        assert_eq!(header["alg"], "ES256");
        assert_eq!(header["jwk"].as_object().unwrap().len(), 4);
        assert_ne!(old["jti"], new["jti"]);
        assert_eq!(old["htm"], "POST");
        assert_eq!(old["htu"], "https://example.test/oauth/token");
        assert_eq!(old["ath"], base64url(&sha256(b"fixture-token")));
        assert_eq!(old["iat"], 10);
        assert_eq!(old["exp"], 130);
        assert_eq!(new["nonce"], "nonce2");
    }

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[cfg_attr(not(target_arch = "wasm32"), test)]
    fn nonce_bound_to_both_thumbprint_and_origin() {
        let nonces = DpopNonces::default();
        let first = Url::parse("https://issuer.example/path1").unwrap();
        let same_origin = Url::parse("https://issuer.example:443/path2").unwrap();
        let another_port = Url::parse("https://issuer.example:8000/path1").unwrap();
        nonces.put("key-a", &first, "nonce-a").unwrap();
        nonces.put("key-b", &first, "nonce-b").unwrap();
        assert_eq!(
            nonces.get("key-a", &same_origin).as_deref(),
            Some("nonce-a")
        );
        assert_eq!(nonces.get("key-a", &another_port), None);
        nonces.clear_key("key-a");
        assert_eq!(nonces.get("key-a", &first), None);
        assert_eq!(nonces.get("key-b", &first).as_deref(), Some("nonce-b"));
    }

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[cfg_attr(not(target_arch = "wasm32"), test)]
    fn nonce_challenge_requires_status_and_exact_code() {
        let challenge = http::Response::builder()
            .status(401)
            .header(
                WWW_AUTHENTICATE,
                "DPoP error=\"use_dpop_nonce\", error_description=\"try again, now\"",
            )
            .header("DPoP-Nonce", "fresh")
            .body(b"".as_slice())
            .unwrap();
        assert!(use_dpop_nonce(&challenge));
        assert_eq!(nonce_header(challenge.headers()).unwrap(), Some("fresh"));
        assert!(!www_authenticate_error_matches(
            "DPoP error_description=\"error=\\\"use_dpop_nonce\\\"\"",
            "use_dpop_nonce",
        ));
        assert!(!www_authenticate_error_matches(
            "DPoP error=\"use_dpop_nonce_extra\"",
            "use_dpop_nonce",
        ));
        // The unquoted token form of the same parameter.
        assert!(www_authenticate_error_matches(
            "DPoP error=use_dpop_nonce",
            "use_dpop_nonce",
        ));
        assert!(!www_authenticate_error_matches(
            "DPoP error=use_dpop_nonce_extra",
            "use_dpop_nonce",
        ));
        assert!(!use_dpop_nonce(&http::Response::new(
            br#"{"error":"use_dpop_nonce"}"#.as_slice()
        )));
    }

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[cfg_attr(not(target_arch = "wasm32"), test)]
    fn www_authenticate_tracks_scheme_across_commas() {
        assert!(!www_authenticate_error_matches(
            "Basic realm=\"x\", error=\"invalid_token\"",
            "invalid_token",
        ));
        assert!(!www_authenticate_error_matches(
            "DPoP, Basic realm=\"x\", error=\"invalid_token\"",
            "invalid_token",
        ));
        assert!(!www_authenticate_error_matches(
            "error=\"invalid_token\"",
            "invalid_token",
        ));
        assert!(www_authenticate_error_matches(
            "Basic realm=\"x\", DPoP error=\"invalid_token\"",
            "invalid_token",
        ));
        assert!(www_authenticate_error_matches(
            "DPoP algs=\"ES256\", error=\"invalid_token\"",
            "invalid_token",
        ));
        assert!(www_authenticate_error_matches(
            "Bearer realm=\"pds\", error = \"invalid_token\"",
            "invalid_token",
        ));
        assert!(!www_authenticate_error_matches(
            "DPoP realm=\"x\", Basic error=\"invalid_token\"",
            "invalid_token",
        ));
    }

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[cfg_attr(not(target_arch = "wasm32"), test)]
    fn repo_deactivated_and_takendown_never_trigger_token_refresh() {
        for status in [StatusCode::BAD_REQUEST, StatusCode::UNAUTHORIZED] {
            for code in ["RepoDeactivated", "RepoTakendown"] {
                let response = http::Response::builder()
                    .status(status)
                    .body(format!(r#"{{"error":"{code}"}}"#))
                    .unwrap();
                assert!(
                    !is_refreshable_token_rejection(&response, Some(code)),
                    "{status} {code} must not trigger refresh"
                );
            }
        }
    }
}
