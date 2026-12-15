//! Minimal, allocation-free DER walker for the two X.509 facts pairing needs:
//! the certificate's `signatureValue` bytes and its RSA public key, plus PEM decoding.

use base64::Engine as _;
use std::fmt::Write as _;

use crate::error::{Error, Result};

/// Upper bound on any certificate we accept (PEM or DER).
pub const MAX_CERT_LEN: usize = 16 * 1024;

const TAG_SEQUENCE: u8 = 0x30;
const TAG_BIT_STRING: u8 = 0x03;
const TAG_OID: u8 = 0x06;
const TAG_CONTEXT_0: u8 = 0xa0;

/// rsaEncryption OID 1.2.840.113549.1.1.1.
const OID_RSA_ENCRYPTION: &[u8] = &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01];

/// One DER element: tag, content, and everything after it.
fn read_tlv(input: &[u8]) -> Result<(u8, &[u8], &[u8])> {
    let (&tag, rest) = input.split_first().ok_or_else(|| Error::malformed("DER: empty"))?;
    let (&first, mut rest) = rest.split_first().ok_or_else(|| Error::malformed("DER: no length"))?;
    let len = if first < 0x80 {
        usize::from(first)
    } else {
        let n = usize::from(first & 0x7f);
        if n == 0 || n > 4 {
            return Err(Error::malformed("DER: unsupported length form"));
        }
        let (len_bytes, r) = rest.split_at_checked(n).ok_or_else(|| Error::malformed("DER: truncated length"))?;
        rest = r;
        len_bytes.iter().fold(0usize, |acc, &b| (acc << 8) | usize::from(b))
    };
    let (content, after) = rest.split_at_checked(len).ok_or_else(|| Error::malformed("DER: truncated content"))?;
    Ok((tag, content, after))
}

fn expect(input: &[u8], want: u8) -> Result<(&[u8], &[u8])> {
    let (tag, content, rest) = read_tlv(input)?;
    if tag != want {
        return Err(Error::malformed("DER: unexpected tag"));
    }
    Ok((content, rest))
}

fn bit_string_bytes(content: &[u8]) -> Result<&[u8]> {
    match content.split_first() {
        Some((0, bits)) => Ok(bits),
        _ => Err(Error::malformed("DER: bit string with unused bits")),
    }
}

/// Facts extracted from a DER certificate.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CertInfo<'a> {
    /// Raw bytes of the `signatureValue` BIT STRING (without the unused-bits octet).
    pub signature: &'a [u8],
    /// `subjectPublicKey` bits. For RSA this is the PKCS#1 `RSAPublicKey` DER.
    pub public_key: &'a [u8],
    /// Whether the key algorithm is rsaEncryption.
    pub is_rsa: bool,
}

/// Parses the outer structure of an X.509 certificate.
pub fn parse_cert(der: &[u8]) -> Result<CertInfo<'_>> {
    if der.len() > MAX_CERT_LEN {
        return Err(Error::too_large("certificate too large"));
    }
    let (cert, _) = expect(der, TAG_SEQUENCE)?;
    let (tbs, rest) = expect(cert, TAG_SEQUENCE)?;
    let (_sig_alg, rest) = expect(rest, TAG_SEQUENCE)?;
    let (sig, _) = expect(rest, TAG_BIT_STRING)?;
    let signature = bit_string_bytes(sig)?;

    // tbsCertificate: [0] version?, serial, signature, issuer, validity, subject, spki, ...
    let mut cur = tbs;
    let (tag, _, rest) = read_tlv(cur)?;
    if tag == TAG_CONTEXT_0 {
        cur = rest;
    }
    for _ in 0..5 {
        let (_, _, rest) = read_tlv(cur)?; // serial, signature, issuer, validity, subject
        cur = rest;
    }
    let (spki, _) = expect(cur, TAG_SEQUENCE)?;
    let (alg, rest) = expect(spki, TAG_SEQUENCE)?;
    let (oid, _) = expect(alg, TAG_OID)?;
    let (key, _) = expect(rest, TAG_BIT_STRING)?;
    Ok(CertInfo { signature, public_key: bit_string_bytes(key)?, is_rsa: oid == OID_RSA_ENCRYPTION })
}

/// Decodes the first PEM block with the given label (e.g. `CERTIFICATE`).
pub fn pem_decode(pem: &[u8], label: &str) -> Result<Vec<u8>> {
    if pem.len() > MAX_CERT_LEN * 2 {
        return Err(Error::too_large("PEM too large"));
    }
    let text = std::str::from_utf8(pem).map_err(|_| Error::malformed("PEM is not UTF-8"))?;
    let begin = format!("-----BEGIN {label}-----");
    let end = format!("-----END {label}-----");
    let start = text.find(&begin).ok_or_else(|| Error::malformed("PEM: no BEGIN line"))? + begin.len();
    let body = text.get(start..).unwrap_or_default();
    let stop = body.find(&end).ok_or_else(|| Error::malformed("PEM: no END line"))?;
    let b64: String = body.get(..stop).unwrap_or_default().chars().filter(|c| !c.is_ascii_whitespace()).collect();
    base64::engine::general_purpose::STANDARD.decode(b64.as_bytes()).map_err(|_| Error::malformed("PEM: bad base64"))
}

/// Encodes DER as PEM with 64-column lines.
pub fn pem_encode(der: &[u8], label: &str) -> String {
    let b64 = base64::engine::general_purpose::STANDARD.encode(der);
    let mut out = format!("-----BEGIN {label}-----\n");
    for chunk in b64.as_bytes().chunks(64) {
        out.push_str(std::str::from_utf8(chunk).unwrap_or_default());
        out.push('\n');
    }
    let _ = writeln!(out, "-----END {label}-----");
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_garbage() {
        assert!(parse_cert(&[]).is_err());
        assert!(parse_cert(&[0x30, 0x82, 0xff]).is_err());
        assert!(parse_cert(&[0x30, 0x03, 0x30, 0x01, 0x00]).is_err());
        assert!(pem_decode(b"nothing", "CERTIFICATE").is_err());
    }

    #[test]
    fn pem_roundtrip() {
        let der = vec![1u8, 2, 3, 4, 5, 200];
        let pem = pem_encode(&der, "CERTIFICATE");
        assert_eq!(pem_decode(pem.as_bytes(), "CERTIFICATE").unwrap(), der);
    }
}
