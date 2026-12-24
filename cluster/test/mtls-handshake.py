"""Check the same fingerprint endpoint used by the live Worker."""
import hashlib
import http.client
import os
import ssl
from pathlib import Path

root = Path(os.environ.get("TLS_DIR", "/tls"))
host = os.environ.get("ORIGIN_HOST", "mtls-origin")
port = int(os.environ.get("ORIGIN_PORT", "443"))


def request(identity, method="GET", path="/peer-sha256?nonce=test"):
    context = ssl.create_default_context(cafile=root / "ca/ca.crt")
    if identity:
        context.load_cert_chain(root / identity / "tls.crt", root / identity / "tls.key")
    client = http.client.HTTPSConnection(host, port, context=context, timeout=10)
    try:
        client.request(method, path, headers={"X-Client-Cert": "ignored"})
        response = client.getresponse()
        return response.status, response.read(), response.getheader("Cache-Control")
    finally:
        client.close()


try:
    request(None)
except ssl.SSLCertVerificationError:
    raise
except ssl.SSLError:
    pass
else:
    raise RuntimeError("anonymous handshake succeeded")

for name in ("g1", "g2"):
    pem = (root / name / "tls.crt").read_text()
    leaf = pem.split("-----END CERTIFICATE-----", 1)[0] + "-----END CERTIFICATE-----"
    expected = hashlib.sha256(ssl.PEM_cert_to_DER_cert(leaf)).hexdigest().encode()
    if request(name) != (200, expected, "no-store"):
        raise RuntimeError(f"unexpected peer identity for {name}")

if request("g1", method="POST")[0] != 404 or request("g2", path="/")[0] != 404:
    raise RuntimeError("origin accepted an unexpected method or path")
print("Rejected anonymous client and verified both client identities")
