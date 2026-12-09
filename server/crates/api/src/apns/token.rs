//! The signed token (JWT) that proves to Apple that pushes come from our developer account.
//!
//! Apple rejects a token older than 60 minutes and also rejects a server that makes new
//! tokens too often, so one token is reused for 45 minutes and then replaced.

use std::fmt;
use std::sync::Arc;

use base64::Engine as _;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use p256::ecdsa::signature::Signer as _;
use p256::ecdsa::{Signature, SigningKey};
use p256::pkcs8::DecodePrivateKey as _;
use parking_lot::Mutex;
use serde::Serialize;

/// How long one token is reused, in seconds.
const REUSE_SECS: i64 = 45 * 60;

/// Makes and caches ES256 tokens for the `authorization: bearer` header.
pub(crate) struct TokenSigner {
    key: SigningKey,
    key_id: String,
    team_id: String,
    cached: Mutex<Option<Cached>>,
}

struct Cached {
    token: Arc<str>,
    issued_at: i64,
}

#[derive(Serialize)]
struct Header<'a> {
    alg: &'static str,
    kid: &'a str,
}

#[derive(Serialize)]
struct Claims<'a> {
    iss: &'a str,
    iat: i64,
}

impl TokenSigner {
    /// Reads the private key from the text of an Apple `.p8` file (a PKCS#8 PEM).
    ///
    /// # Errors
    ///
    /// Returns an error if the text is not a P-256 private key.
    pub(crate) fn from_pem(
        pem: &str,
        key_id: String,
        team_id: String,
    ) -> Result<Self, p256::pkcs8::Error> {
        Ok(Self {
            key: SigningKey::from_pkcs8_pem(pem)?,
            key_id,
            team_id,
            cached: Mutex::new(None),
        })
    }

    /// Returns the token to send at `now` (Unix seconds).
    ///
    /// The same token comes back until it is 45 minutes old. A clock that moved backwards
    /// also gets a new token, because Apple rejects an `iat` in the future.
    pub(crate) fn token_at(&self, now: i64) -> Arc<str> {
        let mut cached = self.cached.lock();
        if let Some(cached) = cached.as_ref() {
            let age = now - cached.issued_at;
            if (0..REUSE_SECS).contains(&age) {
                return Arc::clone(&cached.token);
            }
        }

        let token: Arc<str> = self.sign(now).into();
        *cached = Some(Cached {
            token: Arc::clone(&token),
            issued_at: now,
        });
        token
    }

    /// Builds `base64url(header).base64url(claims).base64url(signature)`.
    fn sign(&self, now: i64) -> String {
        let header = Header {
            alg: "ES256",
            kid: &self.key_id,
        };
        let claims = Claims {
            iss: &self.team_id,
            iat: now,
        };

        let mut token = encode_json(&header);
        token.push('.');
        token.push_str(&encode_json(&claims));

        // JWS wants the raw 64-byte `r || s` form, which is what `to_bytes` returns.
        let signature: Signature = self.key.sign(token.as_bytes());
        token.push('.');
        URL_SAFE_NO_PAD.encode_string(signature.to_bytes(), &mut token);
        token
    }
}

fn encode_json(value: &impl Serialize) -> String {
    let json = serde_json::to_vec(value)
        .expect("token header and claims hold only strings and integers, which always serialize");
    URL_SAFE_NO_PAD.encode(json)
}

// The key and token are secrets, so they never appear in logs.
impl fmt::Debug for TokenSigner {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TokenSigner")
            .field("key_id", &self.key_id)
            .field("team_id", &self.team_id)
            .finish_non_exhaustive()
    }
}

/// Test-only key material. Never use these keys outside tests.
#[cfg(test)]
pub(crate) mod test_key {
    use p256::ecdsa::SigningKey;
    use p256::pkcs8::{EncodePrivateKey as _, LineEnding};

    /// A fixed test key, so tests need no random number source.
    pub(crate) fn signing_key() -> SigningKey {
        SigningKey::from_slice(&[7; 32]).expect("7 repeated is a valid P-256 scalar")
    }

    /// The test key as `.p8` file text.
    pub(crate) fn pem() -> String {
        signing_key()
            .to_pkcs8_pem(LineEnding::LF)
            .expect("the test key encodes as PKCS#8")
            .to_string()
    }
}

#[cfg(test)]
mod tests {
    use base64::Engine as _;
    use base64::engine::general_purpose::URL_SAFE_NO_PAD;
    use p256::ecdsa::signature::Verifier as _;
    use p256::ecdsa::{Signature, VerifyingKey};
    use serde_json::{Value, json};

    use super::{REUSE_SECS, TokenSigner, test_key};

    const NOW: i64 = 1_796_850_000;

    fn signer() -> TokenSigner {
        TokenSigner::from_pem(&test_key::pem(), "KEY1234567".into(), "TEAM123456".into())
            .expect("test key parses")
    }

    fn decode_part(part: &str) -> Value {
        let bytes = URL_SAFE_NO_PAD.decode(part).expect("part is base64url");
        serde_json::from_slice(&bytes).expect("part is JSON")
    }

    #[test]
    fn token_is_a_valid_es256_jwt() {
        let token = signer().token_at(NOW);

        let parts: Vec<&str> = token.split('.').collect();
        assert_eq!(parts.len(), 3, "{token}");
        assert_eq!(
            decode_part(parts[0]),
            json!({ "alg": "ES256", "kid": "KEY1234567" })
        );
        assert_eq!(
            decode_part(parts[1]),
            json!({ "iss": "TEAM123456", "iat": NOW })
        );

        let signature = URL_SAFE_NO_PAD
            .decode(parts[2])
            .expect("signature is base64url");
        let signature = Signature::from_slice(&signature).expect("signature is r || s");
        let signed = format!("{}.{}", parts[0], parts[1]);
        VerifyingKey::from(&test_key::signing_key())
            .verify(signed.as_bytes(), &signature)
            .expect("signature matches the key");
    }

    #[test]
    fn token_is_reused_for_45_minutes() {
        let signer = signer();
        let first = signer.token_at(NOW);

        assert_eq!(signer.token_at(NOW + REUSE_SECS - 1), first);

        let second = signer.token_at(NOW + REUSE_SECS);
        assert_ne!(second, first);
        assert_eq!(
            decode_part(second.split('.').nth(1).expect("claims part"))["iat"],
            NOW + REUSE_SECS
        );

        // The new token is now the one that is reused.
        assert_eq!(signer.token_at(NOW + REUSE_SECS + 60), second);
    }

    #[test]
    fn clock_moving_backwards_makes_a_new_token() {
        let signer = signer();
        let first = signer.token_at(NOW);

        assert_ne!(signer.token_at(NOW - 1), first);
    }

    #[test]
    fn debug_output_hides_the_key_and_token() {
        let signer = signer();
        let token = signer.token_at(NOW);

        let output = format!("{signer:?}");
        assert!(!output.contains(&*token), "{output}");
    }
}
