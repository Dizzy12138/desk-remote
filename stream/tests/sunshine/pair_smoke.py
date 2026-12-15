#!/usr/bin/env python3
# Clean-room note: written by the specification side from Sunshine server behaviour. It is a test
# harness only and is not part of the shipped client. Implementers follow docs/stream/protocol/.
"""Pairing smoke test for the headless Sunshine started by run-headless.sh.

Plays a minimal pairing client against Sunshine's plain-HTTP /pair endpoint
and approves the PIN through `run-headless.sh approve-pin`, i.e. the local
web API (POST /api/pin). Exits 0 once Sunshine reports the pairing as complete
and HTTPS /serverinfo accepts the newly paired certificate.

This is only a check on the test harness. The real client lives in the Rust
crate. The exchange here follows Sunshine's own server code (src/nvhttp.cpp,
src/crypto.cpp at the pinned commit).

Needs python3-cryptography. Usage: pair_smoke.py [PIN]
"""

import datetime
import os
import ssl
import subprocess
import sys
import threading
import urllib.parse
import urllib.request
import uuid
import xml.etree.ElementTree as ET

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.x509.oid import NameOID

HERE = os.path.dirname(os.path.abspath(__file__))
PORT = int(os.environ.get("SUNSHINE_PORT", "47989"))
HTTPS_PORT = PORT - 5
BASE = f"http://127.0.0.1:{PORT}"


def make_cert(workdir):
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "desk-remote-pair-smoke")])
    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (
        x509.CertificateBuilder()
        .subject_name(name)
        .issuer_name(name)
        .public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(days=1))
        .not_valid_after(now + datetime.timedelta(days=3650))
        .sign(key, hashes.SHA256())
    )
    cert_pem = cert.public_bytes(serialization.Encoding.PEM)
    key_pem = key.private_bytes(
        serialization.Encoding.PEM,
        serialization.PrivateFormat.TraditionalOpenSSL,
        serialization.NoEncryption(),
    )
    os.makedirs(workdir, exist_ok=True)
    cert_path = os.path.join(workdir, "paired-cert.pem")
    key_path = os.path.join(workdir, "paired-key.pem")
    with open(cert_path, "wb") as f:
        f.write(cert_pem)
    with open(key_path, "wb") as f:
        f.write(key_pem)
    return key, cert, cert_pem, cert_path, key_path


def get(path, params, timeout=90):
    url = f"{BASE}{path}?{urllib.parse.urlencode(params)}"
    with urllib.request.urlopen(url, timeout=timeout) as r:
        root = ET.fromstring(r.read())
    if root.get("status_code") != "200":
        raise RuntimeError(f"{path} {params.get('phrase', '')}: {ET.tostring(root).decode()}")
    return root


def aes_ecb(key, data, encrypt):
    c = Cipher(algorithms.AES(key), modes.ECB())
    op = c.encryptor() if encrypt else c.decryptor()
    return op.update(data) + op.finalize()


def main():
    pin = sys.argv[1] if len(sys.argv) > 1 else "4321"
    state = os.environ.get("SUNSHINE_STATE_DIR", os.path.join(os.environ.get("TMPDIR", "/tmp"), "desk-remote-sunshine"))
    key, cert, cert_pem, cert_path, key_path = make_cert(os.path.join(state, "config", "pair-smoke"))
    uid = uuid.uuid4().hex[:16]
    salt = os.urandom(16)
    common = {"uniqueid": uid, "uuid": uuid.uuid4().hex}

    # Phase 1 blocks until the PIN is approved, so approve from a second process.
    approve = {}

    def run_approve():
        p = subprocess.run(
            [os.path.join(HERE, "run-headless.sh"), "approve-pin", pin, "pair-smoke"],
            capture_output=True, text=True,
        )
        approve["rc"], approve["out"], approve["err"] = p.returncode, p.stdout, p.stderr

    t = threading.Thread(target=run_approve)
    t.start()

    r = get("/pair", {**common, "devicename": "pair-smoke", "updateState": "1", "phrase": "getservercert",
                      "salt": salt.hex(), "clientcert": cert_pem.hex()})
    server_cert = x509.load_pem_x509_certificate(bytes.fromhex(r.findtext("plaincert")))
    print("phase 1: got server certificate", server_cert.subject.rfc4514_string())

    aes_key = hashes.Hash(hashes.SHA256())
    aes_key.update(salt + pin.encode())
    aes_key = aes_key.finalize()[:16]

    client_challenge = os.urandom(16)
    r = get("/pair", {**common, "devicename": "pair-smoke", "updateState": "1",
                      "clientchallenge": aes_ecb(aes_key, client_challenge, True).hex()})
    dec = aes_ecb(aes_key, bytes.fromhex(r.findtext("challengeresponse")), False)
    server_hash, server_challenge = dec[:32], dec[32:48]
    print("phase 2: got server challenge")

    client_secret = os.urandom(16)
    h = hashes.Hash(hashes.SHA256())
    h.update(server_challenge + cert.signature + client_secret)
    r = get("/pair", {**common, "devicename": "pair-smoke", "updateState": "1",
                      "serverchallengeresp": aes_ecb(aes_key, h.finalize(), True).hex()})
    ps = bytes.fromhex(r.findtext("pairingsecret"))
    server_secret, server_sig = ps[:16], ps[16:]
    server_cert.public_key().verify(server_sig, server_secret, padding.PKCS1v15(), hashes.SHA256())
    h = hashes.Hash(hashes.SHA256())
    h.update(client_challenge + server_cert.signature + server_secret)
    if h.finalize() != server_hash:
        raise RuntimeError("server hash mismatch (wrong PIN?)")
    print("phase 3: server secret verified")

    sig = key.sign(client_secret, padding.PKCS1v15(), hashes.SHA256())
    r = get("/pair", {**common, "devicename": "pair-smoke", "updateState": "1",
                      "clientpairingsecret": (client_secret + sig).hex()})
    if r.findtext("paired") != "1":
        raise RuntimeError(f"clientpairingsecret not accepted: {ET.tostring(r).decode()}")
    print("phase 4: paired=1")

    t.join(timeout=60)
    print("approve-pin:", approve.get("rc"), (approve.get("out") or "").strip(), (approve.get("err") or "").strip())
    if approve.get("rc") != 0:
        raise RuntimeError("approve-pin did not report success")

    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    ctx.load_cert_chain(cert_path, key_path)
    with urllib.request.urlopen(f"https://127.0.0.1:{HTTPS_PORT}/pair?{urllib.parse.urlencode({**common, 'devicename': 'pair-smoke', 'updateState': '1', 'phrase': 'pairchallenge'})}", context=ctx, timeout=10) as resp:
        print("phase 5 (pairchallenge over HTTPS):", resp.read().decode().strip())
    with urllib.request.urlopen(f"https://127.0.0.1:{HTTPS_PORT}/serverinfo?{urllib.parse.urlencode(common)}", context=ctx, timeout=10) as resp:
        body = resp.read().decode()
    root = ET.fromstring(body)
    print("HTTPS serverinfo with paired cert:", body.strip())
    if root.get("status_code") != "200" or root.findtext("PairStatus") != "1":
        raise RuntimeError("paired certificate not accepted on HTTPS serverinfo")
    print("OK: pairing approved via /api/pin and HTTPS serverinfo reports PairStatus=1")


if __name__ == "__main__":
    try:
        main()
    except Exception as e:  # noqa: BLE001
        print(f"pair_smoke: FAILED: {e}", file=sys.stderr)
        sys.exit(1)
