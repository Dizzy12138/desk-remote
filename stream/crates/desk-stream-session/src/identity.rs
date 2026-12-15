//! Client identity generation: RSA-2048 key and a long-lived self-signed certificate ([01 §3.2]).

use desk_stream_proto::identity::ClientIdentity;
use desk_stream_proto::{Error, ErrorCode, Result};
use rsa::pkcs8::{EncodePrivateKey, LineEnding};

/// Generates a fresh RSA-2048 identity.
///
/// The `rsa` crate is used only for key *generation*; every signature is made by `ring`
/// (constant-time), see `deny.toml` for the advisory note.
pub fn generate(common_name: &str) -> Result<ClientIdentity> {
    let mut rng = rand_core::OsRng;
    let key = rsa::RsaPrivateKey::new(&mut rng, 2048)
        .map_err(|e| Error::new(ErrorCode::Crypto, format!("RSA keygen failed: {e}")))?;
    let key_pem = key
        .to_pkcs8_pem(LineEnding::LF)
        .map_err(|e| Error::new(ErrorCode::Crypto, format!("PKCS#8 encoding failed: {e}")))?;
    let key_pair = rcgen::KeyPair::from_pkcs8_pem_and_sign_algo(&key_pem, &rcgen::PKCS_RSA_SHA256)
        .map_err(|e| Error::new(ErrorCode::Crypto, format!("rcgen key import failed: {e}")))?;
    let mut params = rcgen::CertificateParams::new(Vec::<String>::new())
        .map_err(|e| Error::new(ErrorCode::Internal, format!("certificate params: {e}")))?;
    let mut dn = rcgen::DistinguishedName::new();
    dn.push(rcgen::DnType::CommonName, common_name);
    params.distinguished_name = dn;
    // Expiry is not enforced by the host; make it effectively permanent.
    params.not_before = rcgen::date_time_ymd(2024, 1, 1);
    params.not_after = rcgen::date_time_ymd(2124, 1, 1);
    let cert = params
        .self_signed(&key_pair)
        .map_err(|e| Error::new(ErrorCode::Crypto, format!("self-signing failed: {e}")))?;
    ClientIdentity::from_pem(&cert.pem(), &key_pem)
}
