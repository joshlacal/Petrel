//! Base58 with the Bitcoin alphabet, used by multikeys and `did:key`.

use crate::error::PetrelCryptoError;

/// Maximum input length accepted by [`Base58BTC::decode`].
const MAX_DECODE_LEN: usize = 256;

/// Base58 with the Bitcoin alphabet (no multibase prefix).
#[derive(Debug, Clone, Copy)]
#[allow(clippy::upper_case_acronyms)]
pub struct Base58BTC;

impl Base58BTC {
    /// Encodes bytes as base58btc (no multibase prefix). Each leading zero
    /// byte becomes one leading `'1'`.
    pub fn encode(data: &[u8]) -> String {
        if data.is_empty() {
            return String::new();
        }
        bs58::encode(data)
            .with_alphabet(bs58::Alphabet::BITCOIN)
            .into_string()
    }

    /// Encodes `data` into a single `String` prefixed with `prefix`.
    pub(crate) fn encode_with_prefix(prefix: &str, data: &[u8]) -> String {
        let mut out = String::with_capacity(prefix.len() + data.len() * 138 / 100 + 2);
        out.push_str(prefix);
        if !data.is_empty() {
            bs58::encode(data)
                .with_alphabet(bs58::Alphabet::BITCOIN)
                .onto(&mut out)
                .expect("base58btc encoding into String is infallible");
        }
        out
    }

    /// Checks that `encoded` is the unique canonical base58btc form of `decoded`
    /// without re-encoding on the heap.
    #[inline]
    pub(crate) fn is_canonical(encoded: &str, decoded: &[u8]) -> bool {
        let leading_ones = encoded.bytes().take_while(|&b| b == b'1').count();
        let leading_zeros = decoded.iter().take_while(|&&b| b == 0).count();
        leading_ones == leading_zeros
    }

    /// Decodes canonical base58btc of exact decoded byte length `N` onto the stack.
    pub(crate) fn decode_canonical_fixed<const N: usize>(
        value: &str,
    ) -> Result<[u8; N], PetrelCryptoError> {
        debug_assert!(N <= MAX_DECODE_LEN);
        if value.is_empty() || value.len() > MAX_DECODE_LEN {
            return Err(PetrelCryptoError::InvalidIdentifier(
                "base58btc value".into(),
            ));
        }
        let mut scratch = [0_u8; MAX_DECODE_LEN];
        let len = bs58::decode(value)
            .with_alphabet(bs58::Alphabet::BITCOIN)
            .onto(&mut scratch)
            .map_err(|_| PetrelCryptoError::InvalidIdentifier("base58btc value".into()))?;
        if len != N || !Self::is_canonical(value, &scratch[..len]) {
            return Err(PetrelCryptoError::InvalidIdentifier(
                "base58btc value".into(),
            ));
        }
        let mut out = [0_u8; N];
        out.copy_from_slice(&scratch[..N]);
        Ok(out)
    }

    /// Decodes base58btc (no multibase prefix). Each leading `'1'` becomes one
    /// leading zero byte.
    ///
    /// Rejects empty strings, strings longer than 256 bytes, and characters
    /// outside the Bitcoin Base58 alphabet.
    pub fn decode(value: &str) -> Result<Vec<u8>, PetrelCryptoError> {
        if value.is_empty() || value.len() > MAX_DECODE_LEN {
            return Err(PetrelCryptoError::InvalidIdentifier(
                "base58btc value".into(),
            ));
        }
        bs58::decode(value)
            .with_alphabet(bs58::Alphabet::BITCOIN)
            .into_vec()
            .map_err(|_| PetrelCryptoError::InvalidIdentifier("base58btc value".into()))
    }
}
