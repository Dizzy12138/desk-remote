//! PIN pairing state machine ([01 §3]). Sans-I/O: the caller performs each request and feeds the
//! response body back.
//!
//! ```text
//! getservercert (HTTP, long-poll) -> clientchallenge -> serverchallengeresp
//!   -> clientpairingsecret -> pairchallenge (HTTPS, pinned to the received certificate)
//! ```

use aes::cipher::{generic_array::GenericArray, BlockDecrypt, BlockEncrypt, KeyInit};
use aes::Aes128;
use ring::rand::SecureRandom;
use ring::signature::{UnparsedPublicKey, RSA_PKCS1_2048_8192_SHA256};

use crate::error::{Error, ErrorCode, Result};
use crate::identity::{sha256, ClientIdentity};
use crate::nvhttp::parse_root;
use crate::util::{build_query, hex_decode, hex_encode};
use crate::x509;

/// Validates a PIN: exactly four ASCII digits.
pub fn validate_pin(pin: &str) -> Result<()> {
    if pin.len() == 4 && pin.bytes().all(|b| b.is_ascii_digit()) {
        Ok(())
    } else {
        Err(Error::invalid_argument("PIN must be exactly 4 decimal digits"))
    }
}

/// `K = SHA-256(salt ‖ PIN)[..16]`.
pub fn derive_key(salt: &[u8; 16], pin: &str) -> [u8; 16] {
    let mut buf = Vec::with_capacity(20);
    buf.extend_from_slice(salt);
    buf.extend_from_slice(pin.as_bytes());
    let h = sha256(&buf);
    let mut k = [0u8; 16];
    k.copy_from_slice(&h[..16]);
    k
}

/// AES-128-ECB without padding. `data.len()` must be a multiple of 16.
pub fn aes_ecb(key: &[u8; 16], data: &[u8], encrypt: bool) -> Result<Vec<u8>> {
    if data.len() % 16 != 0 {
        return Err(Error::malformed("AES-ECB input is not a multiple of 16 bytes"));
    }
    let cipher = Aes128::new(GenericArray::from_slice(key));
    let mut out = data.to_vec();
    for block in out.chunks_exact_mut(16) {
        let b = GenericArray::from_mut_slice(block);
        if encrypt {
            cipher.encrypt_block(b);
        } else {
            cipher.decrypt_block(b);
        }
    }
    Ok(out)
}

/// Which listener a pairing request must go to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Transport {
    /// Plain HTTP on `P`.
    Http,
    /// HTTPS on `P-5`, pinned to the certificate received in phase 1.
    Https,
}

/// One request the caller must perform.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PairRequest {
    /// Path and query.
    pub path_and_query: String,
    /// Listener.
    pub transport: Transport,
    /// `true` for the `getservercert` long-poll (needs a ≥ 5 minute read timeout).
    pub long_poll: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Phase {
    GetServerCert,
    ClientChallenge,
    ServerChallengeResp,
    ClientPairingSecret,
    PairChallenge,
    Done,
    Failed,
}

/// Random material for one pairing attempt. Injected so tests are deterministic.
#[derive(Debug, Clone)]
pub struct PairingRandom {
    /// Salt `S`.
    pub salt: [u8; 16],
    /// Client challenge `CC`.
    pub client_challenge: [u8; 16],
    /// Client secret `CS`.
    pub client_secret: [u8; 16],
}

impl PairingRandom {
    /// Draws fresh values.
    pub fn generate(rng: &dyn SecureRandom) -> Result<Self> {
        let mut r = Self { salt: [0; 16], client_challenge: [0; 16], client_secret: [0; 16] };
        for b in [&mut r.salt, &mut r.client_challenge, &mut r.client_secret] {
            rng.fill(b).map_err(|_| Error::crypto("system RNG failed"))?;
        }
        Ok(r)
    }
}

/// The pairing state machine.
#[derive(Debug)]
pub struct Pairing {
    identity: ClientIdentity,
    unique_id: String,
    device_name: String,
    key: [u8; 16],
    random: PairingRandom,
    phase: Phase,
    server_cert_der: Option<Vec<u8>>,
    server_challenge: [u8; 16],
    server_hash: [u8; 32],
}

impl Pairing {
    /// Starts a pairing attempt.
    pub fn new(
        identity: ClientIdentity,
        unique_id: &str,
        device_name: &str,
        pin: &str,
        random: PairingRandom,
    ) -> Result<Self> {
        validate_pin(pin)?;
        if unique_id.is_empty() || unique_id.len() > 64 {
            return Err(Error::invalid_argument("unique id must be 1..64 bytes"));
        }
        if device_name.is_empty() || device_name.len() > 128 {
            return Err(Error::invalid_argument("device name must be 1..128 bytes"));
        }
        Ok(Self {
            key: derive_key(&random.salt, pin),
            identity,
            unique_id: unique_id.to_owned(),
            device_name: device_name.to_owned(),
            random,
            phase: Phase::GetServerCert,
            server_cert_der: None,
            server_challenge: [0; 16],
            server_hash: [0; 32],
        })
    }

    /// The server certificate DER received in phase 1 (pin this for HTTPS).
    pub fn server_cert_der(&self) -> Option<&[u8]> {
        self.server_cert_der.as_deref()
    }

    /// SHA-256 of the server certificate DER.
    pub fn server_cert_fingerprint(&self) -> Option<[u8; 32]> {
        self.server_cert_der.as_deref().map(sha256)
    }

    /// Whether the handshake completed successfully.
    pub fn is_done(&self) -> bool {
        self.phase == Phase::Done
    }

    /// The next request to perform, or `None` when finished (or failed).
    pub fn next_request(&self) -> Option<PairRequest> {
        let id = self.unique_id.as_str();
        let (q, transport, long_poll) = match self.phase {
            Phase::GetServerCert => {
                let salt = hex_encode(&self.random.salt);
                let cert = hex_encode(self.identity.cert_pem().as_bytes());
                (
                    build_query(
                        "/pair",
                        &[
                            ("uniqueid", id),
                            ("devicename", &self.device_name),
                            ("updateState", "1"),
                            ("phrase", "getservercert"),
                            ("salt", &salt),
                            ("clientcert", &cert),
                        ],
                    ),
                    Transport::Http,
                    true,
                )
            }
            Phase::ClientChallenge => {
                let enc = aes_ecb(&self.key, &self.random.client_challenge, true).ok()?;
                (
                    build_query(
                        "/pair",
                        &[
                            ("uniqueid", id),
                            ("devicename", &self.device_name),
                            ("updateState", "1"),
                            ("clientchallenge", &hex_encode(&enc)),
                        ],
                    ),
                    Transport::Http,
                    false,
                )
            }
            Phase::ServerChallengeResp => {
                let mut buf = Vec::with_capacity(16 + 512 + 16);
                buf.extend_from_slice(&self.server_challenge);
                buf.extend_from_slice(self.identity.cert_signature());
                buf.extend_from_slice(&self.random.client_secret);
                let h_c = sha256(&buf);
                let enc = aes_ecb(&self.key, &h_c, true).ok()?;
                (
                    build_query(
                        "/pair",
                        &[
                            ("uniqueid", id),
                            ("devicename", &self.device_name),
                            ("updateState", "1"),
                            ("serverchallengeresp", &hex_encode(&enc)),
                        ],
                    ),
                    Transport::Http,
                    false,
                )
            }
            Phase::ClientPairingSecret => {
                // The signature is computed in `client_pairing_secret_payload`; see `next_request_signed`.
                return None;
            }
            Phase::PairChallenge => (
                build_query(
                    "/pair",
                    &[
                        ("uniqueid", id),
                        ("devicename", &self.device_name),
                        ("updateState", "1"),
                        ("phrase", "pairchallenge"),
                    ],
                ),
                Transport::Https,
                false,
            ),
            Phase::Done | Phase::Failed => return None,
        };
        Some(PairRequest { path_and_query: q, transport, long_poll })
    }

    /// Like [`Self::next_request`], but can produce the phase-4 request, which needs an RSA
    /// signature (and therefore randomness for blinding).
    pub fn next_request_signed(&self, rng: &dyn SecureRandom) -> Result<Option<PairRequest>> {
        if self.phase != Phase::ClientPairingSecret {
            return Ok(self.next_request());
        }
        let sig = self.identity.sign_sha256(rng, &self.random.client_secret)?;
        let mut payload = self.random.client_secret.to_vec();
        payload.extend_from_slice(&sig);
        Ok(Some(PairRequest {
            path_and_query: build_query(
                "/pair",
                &[
                    ("uniqueid", &self.unique_id),
                    ("devicename", &self.device_name),
                    ("updateState", "1"),
                    ("clientpairingsecret", &hex_encode(&payload)),
                ],
            ),
            transport: Transport::Http,
            long_poll: false,
        }))
    }

    fn fail(&mut self, e: Error) -> Error {
        self.phase = Phase::Failed;
        e
    }

    /// Feeds the XML body of the response to the last request.
    pub fn handle_response(&mut self, body: &[u8]) -> Result<()> {
        let r = self.handle_inner(body);
        r.map_err(|e| self.fail(e))
    }

    fn handle_inner(&mut self, body: &[u8]) -> Result<()> {
        let root = parse_root(body)?;
        if root.status_code != 200 {
            let msg = root.status_message.clone().unwrap_or_default();
            let code = match root.status_code {
                409 | 503 => ErrorCode::Busy,
                408 => ErrorCode::Timeout,
                401 => ErrorCode::NotPaired,
                _ => ErrorCode::PairingRejected,
            };
            return Err(Error::new(code, format!("pairing: host status {} {msg}", root.status_code)));
        }
        let paired = root.field("paired") == Some("1");
        match self.phase {
            Phase::GetServerCert => {
                if !paired {
                    return Err(Error::new(ErrorCode::PairingRejected, "pairing refused by host"));
                }
                let pem = hex_decode(root.field("plaincert").unwrap_or_default(), x509::MAX_CERT_LEN)?;
                let der = x509::pem_decode(&pem, "CERTIFICATE")?;
                let info = x509::parse_cert(&der)?;
                if !info.is_rsa {
                    return Err(Error::new(ErrorCode::Unsupported, "server certificate is not RSA"));
                }
                self.server_cert_der = Some(der);
                self.phase = Phase::ClientChallenge;
            }
            Phase::ClientChallenge => {
                let blob = hex_decode(root.field("challengeresponse").unwrap_or_default(), 64)?;
                if blob.len() != 48 {
                    return Err(Error::malformed("challengeresponse must be 48 bytes"));
                }
                let plain = aes_ecb(&self.key, &blob, false)?;
                self.server_hash.copy_from_slice(plain.get(..32).unwrap_or_default());
                self.server_challenge.copy_from_slice(plain.get(32..48).unwrap_or_default());
                self.phase = Phase::ServerChallengeResp;
            }
            Phase::ServerChallengeResp => {
                let blob = hex_decode(root.field("pairingsecret").unwrap_or_default(), 16 + 1024)?;
                let (secret, sig) =
                    blob.split_at_checked(16).ok_or_else(|| Error::malformed("pairingsecret too short"))?;
                let der =
                    self.server_cert_der.as_deref().ok_or_else(|| Error::new(ErrorCode::Internal, "no server cert"))?;
                let info = x509::parse_cert(der)?;
                UnparsedPublicKey::new(&RSA_PKCS1_2048_8192_SHA256, info.public_key).verify(secret, sig).map_err(
                    |_| {
                        Error::new(
                            ErrorCode::PairingRejected,
                            "server pairing-secret signature is invalid (possible MITM)",
                        )
                    },
                )?;
                let mut buf = Vec::with_capacity(16 + info.signature.len() + 16);
                buf.extend_from_slice(&self.random.client_challenge);
                buf.extend_from_slice(info.signature);
                buf.extend_from_slice(secret);
                if sha256(&buf) != self.server_hash {
                    return Err(Error::new(ErrorCode::PairingRejected, "wrong PIN (server hash mismatch)"));
                }
                self.phase = Phase::ClientPairingSecret;
            }
            Phase::ClientPairingSecret => {
                if !paired {
                    return Err(Error::new(ErrorCode::PairingRejected, "host rejected the pairing secret (wrong PIN)"));
                }
                self.phase = Phase::PairChallenge;
            }
            Phase::PairChallenge => {
                if !paired {
                    return Err(Error::new(ErrorCode::PairingRejected, "pairchallenge over HTTPS failed"));
                }
                self.phase = Phase::Done;
            }
            Phase::Done | Phase::Failed => return Err(Error::new(ErrorCode::Internal, "pairing already finished")),
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pin_rules() {
        assert!(validate_pin("0123").is_ok());
        for bad in ["123", "12345", "12a4", "١٢٣٤"] {
            assert!(validate_pin(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn ecb_roundtrip() {
        let k = derive_key(&[7; 16], "1234");
        let data = [9u8; 48];
        let enc = aes_ecb(&k, &data, true).unwrap();
        assert_ne!(enc, data);
        assert_eq!(aes_ecb(&k, &enc, false).unwrap(), data);
        assert!(aes_ecb(&k, &[0; 15], true).is_err());
    }

    #[test]
    fn known_aes_vector() {
        // FIPS-197 C.1 (AES-128).
        let key: [u8; 16] = core::array::from_fn(|i| i as u8);
        let pt: Vec<u8> = (0..16u8).map(|i| i * 0x11).collect();
        let ct = aes_ecb(&key, &pt, true).unwrap();
        assert_eq!(hex_encode(&ct), "69C4E0D86A7B0430D8CDB78070B4C55A");
    }
}
