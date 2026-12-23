"""Exercise a fresh TLS connection per identity using only mounted test Secrets."""
import hashlib
import socket
import ssl
import threading
from pathlib import Path


def context_for(identity):
    context = ssl.create_default_context(cafile="/tls/ca/ca.crt")
    if identity:
        context.load_cert_chain(f"/tls/{identity}/tls.crt", f"/tls/{identity}/tls.key")
    return context


def serve(listener):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain("/tls/server/tls.crt", "/tls/server/tls.key")
    context.load_verify_locations("/tls/ca/ca.crt")
    context.verify_mode = ssl.CERT_REQUIRED
    for _ in range(3):
        conn, _ = listener.accept()
        with conn:
            conn.settimeout(10)
            try:
                with context.wrap_socket(conn, server_side=True) as peer:
                    peer.sendall(hashlib.sha256(peer.getpeercert(binary_form=True)).digest())
            except ssl.SSLError:
                # The first connection deliberately omits a client certificate.
                continue


def request(identity):
    with socket.create_connection(listener.getsockname(), timeout=10) as conn:
        with context_for(identity).wrap_socket(conn, server_hostname="localhost") as tls:
            return tls.makefile("rb").read(32)


with socket.socket() as listener:
    listener.bind(("127.0.0.1", 0))
    listener.listen()
    listener.settimeout(15)
    server = threading.Thread(target=serve, args=(listener,), daemon=True)
    server.start()
    try:
        request(None)
    except ssl.SSLError:
        pass
    else:
        raise RuntimeError("anonymous handshake succeeded")

    for name in ("g1", "g2"):
        pem = Path(f"/tls/{name}/tls.crt").read_text()
        leaf = pem.split("-----END CERTIFICATE-----", 1)[0] + "-----END CERTIFICATE-----"
        expected = hashlib.sha256(ssl.PEM_cert_to_DER_cert(leaf)).digest()
        if request(name) != expected:
            raise RuntimeError(f"unexpected peer identity for {name}")
    server.join(15)
    print("Rejected anonymous client and verified both client identities")
