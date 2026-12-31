//! Experimental P-384 (`0x1201` / `ES384`) and ML-DSA-65 (provisional `0x1211` /
//! `ML-DSA-65`) multikey and `did:key` readiness behind `feature = "experimental-pqc"`.
//!
//! Kept strictly separate from [`crate::ATProtoKeyCurve`] so default builds remain
//! 2-curve (`P-256`, `secp256k1`) and all existing exhaustive matches compile unchanged.

use ml_dsa::{
    B32, EncodedSignature, EncodedVerifyingKey, MlDsa65, Signature as MlDsaSig,
    SigningKey as MlDsaSk, VerifyingKey as MlDsaVk,
};
use p384::ecdsa::{
    Signature as P384Sig, SigningKey as P384Sk, VerifyingKey as P384Vk,
    signature::{Signer as _, Verifier as _},
};

use crate::PetrelCryptoError;

/// Standard multicodec varint prefix for compressed P-384 (`0x1201`).
pub const P384_MULTICODEC_PREFIX: [u8; 2] = [0x81, 0x24];
/// Provisional multicodec varint prefix for ML-DSA-65 (`0x1211`).
pub const ML_DSA_65_MULTICODEC_PREFIX: [u8; 2] = [0x91, 0x24];

/// Compressed P-384 SEC1 public key length.
pub const P384_COMPRESSED_PUBKEY_LEN: usize = 49;
/// Compact ES384 signature length (`r || s`).
pub const ES384_SIG_LEN: usize = 96;
/// FIPS 204 ML-DSA-65 public key length.
pub const ML_DSA_65_PUBKEY_LEN: usize = 1952;
/// FIPS 204 ML-DSA-65 signature length.
pub const ML_DSA_65_SIG_LEN: usize = 3309;

/// Bounded multikey decode cap (larger than `base58.rs`'s 256B limit to fit ML-DSA-65's 1,954B key).
const MAX_EXPERIMENTAL_MULTIKEY_BYTES: usize = 4096;
const MAX_EXPERIMENTAL_MULTIKEY_CHARS: usize = 6000;

/// Experimental post-quantum / CNSA-tier signature algorithm.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ExperimentalKeyAlgorithm {
    P384,
    MlDsa65,
}

impl ExperimentalKeyAlgorithm {
    pub const fn jwt_algorithm(self) -> &'static str {
        match self {
            Self::P384 => "ES384",
            Self::MlDsa65 => "ML-DSA-65",
        }
    }

    pub const fn multicodec_prefix(self) -> [u8; 2] {
        match self {
            Self::P384 => P384_MULTICODEC_PREFIX,
            Self::MlDsa65 => ML_DSA_65_MULTICODEC_PREFIX,
        }
    }
}

/// Experimental P-384 or ML-DSA-65 public key.
#[derive(Debug, Clone)]
pub enum ExperimentalPublicKey {
    P384(P384Vk),
    MlDsa65(Box<MlDsaVk<MlDsa65>>),
}

impl ExperimentalPublicKey {
    pub const fn algorithm(&self) -> ExperimentalKeyAlgorithm {
        match self {
            Self::P384(_) => ExperimentalKeyAlgorithm::P384,
            Self::MlDsa65(_) => ExperimentalKeyAlgorithm::MlDsa65,
        }
    }

    /// Encode as multicodec-prefixed raw bytes.
    pub fn multikey_bytes(&self) -> Vec<u8> {
        let mut out = Vec::from(self.algorithm().multicodec_prefix());
        match self {
            Self::P384(vk) => out.extend_from_slice(vk.to_sec1_point(true).as_bytes()),
            Self::MlDsa65(vk) => out.extend_from_slice(vk.encode().as_slice()),
        }
        out
    }

    /// Encode as base58btc multibase string (`z...`).
    pub fn to_multikey(&self) -> String {
        format!("z{}", bs58::encode(self.multikey_bytes()).into_string())
    }

    /// Encode as `did:key:z...`.
    pub fn to_did_key(&self) -> String {
        format!("did:key:{}", self.to_multikey())
    }

    /// Decode from multicodec-prefixed raw bytes.
    pub fn from_multikey_bytes(raw: &[u8]) -> Result<Self, PetrelCryptoError> {
        if let Some(body) = raw.strip_prefix(&P384_MULTICODEC_PREFIX) {
            if body.len() != P384_COMPRESSED_PUBKEY_LEN {
                return Err(PetrelCryptoError::Malformed(format!(
                    "expected {P384_COMPRESSED_PUBKEY_LEN} P-384 key bytes, got {}",
                    body.len()
                )));
            }
            let vk = P384Vk::from_sec1_bytes(body)
                .map_err(|e| PetrelCryptoError::Malformed(format!("P-384 SEC1: {e}")))?;
            return Ok(Self::P384(vk));
        }
        if let Some(body) = raw.strip_prefix(&ML_DSA_65_MULTICODEC_PREFIX) {
            if body.len() != ML_DSA_65_PUBKEY_LEN {
                return Err(PetrelCryptoError::Malformed(format!(
                    "expected {ML_DSA_65_PUBKEY_LEN} ML-DSA-65 key bytes, got {}",
                    body.len()
                )));
            }
            let enc: EncodedVerifyingKey<MlDsa65> = body.try_into().map_err(|_| {
                PetrelCryptoError::Malformed("ML-DSA-65 key length mismatch".into())
            })?;
            return Ok(Self::MlDsa65(Box::new(MlDsaVk::decode(&enc))));
        }
        Err(PetrelCryptoError::UnsupportedAlgorithm(
            "unsupported experimental multicodec prefix".into(),
        ))
    }

    /// Decode from base58btc multibase string (`z...`).
    pub fn from_multikey(multikey: &str) -> Result<Self, PetrelCryptoError> {
        if multikey.is_empty() || multikey.len() > MAX_EXPERIMENTAL_MULTIKEY_CHARS {
            return Err(PetrelCryptoError::InvalidIdentifier(
                "multikey length out of bounds".into(),
            ));
        }
        let body = multikey.strip_prefix('z').ok_or_else(|| {
            PetrelCryptoError::InvalidIdentifier("expected base58btc 'z' prefix".into())
        })?;
        let raw = bs58::decode(body).into_vec().map_err(|e| {
            PetrelCryptoError::InvalidIdentifier(format!("base58btc decode failed: {e}"))
        })?;
        if raw.len() > MAX_EXPERIMENTAL_MULTIKEY_BYTES {
            return Err(PetrelCryptoError::InvalidIdentifier(
                "decoded multikey exceeds bound".into(),
            ));
        }
        Self::from_multikey_bytes(&raw)
    }

    /// Decode from `did:key:z...`.
    pub fn from_did_key(did_key: &str) -> Result<Self, PetrelCryptoError> {
        let mk = did_key.strip_prefix("did:key:").ok_or_else(|| {
            PetrelCryptoError::InvalidIdentifier("expected did:key: prefix".into())
        })?;
        Self::from_multikey(mk)
    }

    /// Strict verify: P-384 enforces compact low-S (96B, SHA-384); ML-DSA-65 verifies with empty context `&[]` (3,309B).
    pub fn verify_strict(&self, message: &[u8], signature: &[u8]) -> Result<(), PetrelCryptoError> {
        match self {
            Self::P384(vk) => {
                if signature.len() != ES384_SIG_LEN {
                    return Err(PetrelCryptoError::Malformed(
                        "ES384 signature must be 96 bytes".into(),
                    ));
                }
                let sig = P384Sig::from_slice(signature)
                    .map_err(|e| PetrelCryptoError::Malformed(format!("invalid ES384 sig: {e}")))?;
                if sig.normalize_s() != sig {
                    return Err(PetrelCryptoError::Malformed(
                        "ES384 signature is not low-S normalized".into(),
                    ));
                }
                vk.verify(message, &sig).map_err(|_| {
                    PetrelCryptoError::Unauthorized("ES384 verification failed".into())
                })
            }
            Self::MlDsa65(vk) => {
                if signature.len() != ML_DSA_65_SIG_LEN {
                    return Err(PetrelCryptoError::Malformed(
                        "ML-DSA-65 signature must be 3309 bytes".into(),
                    ));
                }
                let enc: EncodedSignature<MlDsa65> = signature.try_into().map_err(|_| {
                    PetrelCryptoError::Malformed("ML-DSA-65 sig length mismatch".into())
                })?;
                let sig = MlDsaSig::decode(&enc).ok_or_else(|| {
                    PetrelCryptoError::Malformed("invalid ML-DSA-65 signature encoding".into())
                })?;
                if vk.verify_with_context(message, &[], &sig) {
                    Ok(())
                } else {
                    Err(PetrelCryptoError::Unauthorized(
                        "ML-DSA-65 verification failed".into(),
                    ))
                }
            }
        }
    }
}

/// Experimental P-384 or ML-DSA-65 private key for readiness testing.
pub enum ExperimentalPrivateKey {
    P384(P384Sk),
    MlDsa65(Box<MlDsaSk<MlDsa65>>),
}

impl std::fmt::Debug for ExperimentalPrivateKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::P384(_) => f.write_str("ExperimentalPrivateKey::P384(<redacted>)"),
            Self::MlDsa65(_) => f.write_str("ExperimentalPrivateKey::MlDsa65(<redacted>)"),
        }
    }
}

impl ExperimentalPrivateKey {
    pub fn p384_from_bytes(bytes: &[u8; 48]) -> Result<Self, PetrelCryptoError> {
        let sk = P384Sk::from_bytes(bytes.into())
            .map_err(|e| PetrelCryptoError::Malformed(format!("P-384 key: {e}")))?;
        Ok(Self::P384(sk))
    }

    pub fn ml_dsa_65_from_seed(seed: &[u8; 32]) -> Self {
        let s: B32 = (*seed).into();
        Self::MlDsa65(Box::new(MlDsaSk::from_seed(&s)))
    }

    pub fn public_key(&self) -> ExperimentalPublicKey {
        use ml_dsa::Keypair as _;
        match self {
            Self::P384(sk) => ExperimentalPublicKey::P384(*sk.verifying_key()),
            Self::MlDsa65(sk) => ExperimentalPublicKey::MlDsa65(Box::new(sk.verifying_key())),
        }
    }

    pub fn sign_low_s(&self, message: &[u8]) -> Result<Vec<u8>, PetrelCryptoError> {
        match self {
            Self::P384(sk) => {
                let sig: P384Sig = sk.sign(message);
                Ok(sig.normalize_s().to_bytes().to_vec())
            }
            Self::MlDsa65(sk) => {
                use ml_dsa::signature::Signer as _;
                Ok(sk.sign(message).encode().to_vec())
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn p384_did_key_and_strict_verify_roundtrip() {
        let sk = ExperimentalPrivateKey::p384_from_bytes(&[0x33u8; 48]).unwrap();
        let pk = sk.public_key();
        assert_eq!(pk.algorithm(), ExperimentalKeyAlgorithm::P384);
        assert_eq!(pk.multikey_bytes().len(), 2 + P384_COMPRESSED_PUBKEY_LEN);
        let did = pk.to_did_key();
        assert!(did.starts_with("did:key:z"));
        let decoded = ExperimentalPublicKey::from_did_key(&did).unwrap();
        let sig = sk.sign_low_s(b"p384-test").unwrap();
        assert_eq!(sig.len(), ES384_SIG_LEN);
        decoded.verify_strict(b"p384-test", &sig).unwrap();
        assert!(decoded.verify_strict(b"wrong", &sig).is_err());
    }

    #[test]
    fn ml_dsa_65_did_key_and_strict_verify_roundtrip() {
        let sk = ExperimentalPrivateKey::ml_dsa_65_from_seed(&[0x55u8; 32]);
        let pk = sk.public_key();
        assert_eq!(pk.algorithm(), ExperimentalKeyAlgorithm::MlDsa65);
        assert_eq!(pk.multikey_bytes().len(), 2 + ML_DSA_65_PUBKEY_LEN);
        let did = pk.to_did_key();
        assert!(did.starts_with("did:key:z"));
        let decoded = ExperimentalPublicKey::from_did_key(&did).unwrap();
        let sig = sk.sign_low_s(b"mldsa-test").unwrap();
        assert_eq!(sig.len(), ML_DSA_65_SIG_LEN);
        decoded.verify_strict(b"mldsa-test", &sig).unwrap();
        assert!(decoded.verify_strict(b"wrong", &sig).is_err());
    }
}
