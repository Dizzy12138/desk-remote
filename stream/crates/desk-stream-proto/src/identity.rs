//! Client identity: a self-signed certificate and its RSA private key ([01 §3.2]).
//!
//! Generation lives in `desk-stream-session` (it needs an RSA key generator); this module only
//! parses and uses the PEM material, so the platform layer can store it anywhere.

use std::fmt;
use std::sync::Arc;

use ring::rand::SecureRandom;
use ring::signature::{self, RsaKeyPair};

use crate::error::{Error, Result};
use crate::x509;

/// A parsed client identity. Cheap to clone.
#[derive(Clone)]
pub struct ClientIdentity {
    inner: Arc<Inner>,
}

struct Inner {
    cert_pem: String,
    key_pem: String,
    cert_der: Vec<u8>,
    key_pkcs8_der: Vec<u8>,
    cert_signature: Vec<u8>,
    key_pair: RsaKeyPair,
}

impl fmt::Debug for ClientIdentity {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ClientIdentity").field("cert_der_len", &self.inner.cert_der.len()).finish_non_exhaustive()
    }
}

impl ClientIdentity {
    /// Parses a PEM certificate and a PEM PKCS#8 RSA private key (`PRIVATE KEY`).
    pub fn from_pem(cert_pem: &str, key_pem: &str) -> Result<Self> {
        let cert_der = x509::pem_decode(cert_pem.as_bytes(), "CERTIFICATE")?;
        let key_pkcs8_der = x509::pem_decode(key_pem.as_bytes(), "PRIVATE KEY")
            .map_err(|e| Error::invalid_argument(format!("private key: {}", e.message())))?;
        let info = x509::parse_cert(&cert_der)
            .map_err(|e| Error::invalid_argument(format!("certificate: {}", e.message())))?;
        if !info.is_rsa {
            return Err(Error::invalid_argument("client certificate must use an RSA key"));
        }
        let cert_signature = info.signature.to_vec();
        let key_pair = RsaKeyPair::from_pkcs8(&key_pkcs8_der)
            .map_err(|e| Error::invalid_argument(format!("RSA private key rejected: {e}")))?;
        // Check that the key belongs to the certificate.
        if key_pair.public().as_ref() != info.public_key {
            return Err(Error::invalid_argument("private key does not match certificate"));
        }
        // Re-encode canonically so stored PEM always round-trips.
        Ok(Self {
            inner: Arc::new(Inner {
                cert_pem: x509::pem_encode(&cert_der, "CERTIFICATE"),
                key_pem: x509::pem_encode(&key_pkcs8_der, "PRIVATE KEY"),
                cert_der,
                key_pkcs8_der,
                cert_signature,
                key_pair,
            }),
        })
    }

    /// Certificate PEM (canonical form).
    pub fn cert_pem(&self) -> &str {
        &self.inner.cert_pem
    }

    /// Private key PEM (PKCS#8).
    pub fn key_pem(&self) -> &str {
        &self.inner.key_pem
    }

    /// Certificate DER.
    pub fn cert_der(&self) -> &[u8] {
        &self.inner.cert_der
    }

    /// Private key PKCS#8 DER.
    pub fn key_pkcs8_der(&self) -> &[u8] {
        &self.inner.key_pkcs8_der
    }

    /// The certificate's `signatureValue` bytes (used in the pairing hashes).
    pub fn cert_signature(&self) -> &[u8] {
        &self.inner.cert_signature
    }

    /// SHA-256 over the certificate DER (a stable identifier for logs).
    pub fn fingerprint(&self) -> [u8; 32] {
        sha256(&self.inner.cert_der)
    }

    /// RSA PKCS#1 v1.5 SHA-256 signature.
    pub fn sign_sha256(&self, rng: &dyn SecureRandom, message: &[u8]) -> Result<Vec<u8>> {
        let mut sig = vec![0u8; self.inner.key_pair.public().modulus_len()];
        self.inner
            .key_pair
            .sign(&signature::RSA_PKCS1_SHA256, rng, message, &mut sig)
            .map_err(|_| Error::crypto("RSA signing failed"))?;
        Ok(sig)
    }
}

/// SHA-256 helper.
pub fn sha256(data: &[u8]) -> [u8; 32] {
    let d = ring::digest::digest(&ring::digest::SHA256, data);
    let mut out = [0u8; 32];
    out.copy_from_slice(d.as_ref());
    out
}
