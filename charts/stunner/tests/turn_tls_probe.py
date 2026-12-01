#!/usr/bin/env python3
"""STUN/TURN-over-TLS probe for charts/stunner/tests/k3d-turn-tls-test.sh (stdlib only).

Opens ONE TLS stream (SNI --sni, trust only --cafile) and walks the browser TURN path through the Istio ingress:
  a. the handshake presents the wildcard certificate (DER equal to --expect-cert, SAN *.<domain>)
  b. a STUN Binding request gets a Binding success response with XOR-MAPPED-ADDRESS
  c. a TURN Allocate without credentials gets 401 with REALM --realm and a NONCE
  d. an Allocate with TURN-REST ephemeral credentials (username "<expiry>:test", password
     base64(HMAC-SHA1(secret, username)), long-term MESSAGE-INTEGRITY) succeeds with XOR-RELAYED-ADDRESS
  e. CreatePermission for --peer-ip (the allowed relay) succeeds
  f. CreatePermission for --deny-ip (not in the route) is refused (STUN error response, normally 403)
It prints "ok   <what>" / "FAIL <what>" lines and exits 0 only when every step passed.

The TURN shared secret is read from the first line of stdin: never from argv, never printed.
"""
import argparse
import base64
import hashlib
import hmac
import os
import socket
import ssl
import struct
import sys
import time

MAGIC = 0x2112A442
BINDING, ALLOCATE, REFRESH, CREATE_PERMISSION = 0x0001, 0x0003, 0x0004, 0x0008
SUCCESS, ERROR = 0x0100, 0x0110
A_MAPPED_XOR, A_RELAYED_XOR, A_PEER_XOR = 0x0020, 0x0016, 0x0012
A_USERNAME, A_REALM, A_NONCE, A_INTEGRITY, A_ERROR = 0x0006, 0x0014, 0x0015, 0x0008, 0x0009
A_TRANSPORT, A_LIFETIME = 0x0019, 0x000D

failures = 0


def result(ok, what):
    global failures
    if not ok:
        failures += 1
    print(("ok   " if ok else "FAIL ") + what, flush=True)
    return ok


def attr(t, v):
    return struct.pack("!HH", t, len(v)) + v + b"\0" * ((4 - len(v) % 4) % 4)


def build(mtype, attrs=b"", key=None):
    txid = os.urandom(12)
    if key is not None:
        # MESSAGE-INTEGRITY covers the message up to itself, with the header length already counting it (+24)
        hdr = struct.pack("!HHI", mtype, len(attrs) + 24, MAGIC) + txid
        attrs += attr(A_INTEGRITY, hmac.new(key, hdr + attrs, hashlib.sha1).digest())
    return struct.pack("!HHI", mtype, len(attrs), MAGIC) + txid + attrs, txid


def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("stream closed after %d of %d bytes" % (len(buf), n))
        buf += chunk
    return buf


def read_msg(sock):
    """One STUN message from the stream: (type, txid, [(attr type, value)])."""
    head = recv_exact(sock, 20)
    mtype, length, magic = struct.unpack("!HHI", head[:8])
    if magic != MAGIC:
        raise ValueError("not a STUN message (magic %#x)" % magic)
    body = recv_exact(sock, length)
    attrs, i = [], 0
    while i + 4 <= len(body):
        t, ln = struct.unpack("!HH", body[i:i + 4])
        attrs.append((t, body[i + 4:i + 4 + ln]))
        i += 4 + ln + (4 - ln % 4) % 4
    return mtype, head[8:20], attrs


def get(attrs, t):
    for at, v in attrs:
        if at == t:
            return v
    return None


def xor_addr(v):
    port = struct.unpack("!H", v[2:4])[0] ^ (MAGIC >> 16)
    ip = bytes(a ^ b for a, b in zip(v[4:8], struct.pack("!I", MAGIC)))
    return socket.inet_ntoa(ip), port


def peer_attr(ip, port):
    x = bytes(a ^ b for a, b in zip(socket.inet_aton(ip), struct.pack("!I", MAGIC)))
    return attr(A_PEER_XOR, struct.pack("!BBH", 0, 1, port ^ (MAGIC >> 16)) + x)


def error_code(attrs):
    v = get(attrs, A_ERROR)
    return None if v is None else (v[2] & 7) * 100 + v[3]


def rpc(sock, mtype, attrs=b"", key=None):
    wire, txid = build(mtype, attrs, key)
    sock.sendall(wire)
    rtype, rtx, rattrs = read_msg(sock)
    if rtx != txid:
        raise ValueError("response transaction id does not match")
    return rtype, rattrs


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--sni", required=True)
    ap.add_argument("--cafile", required=True)
    ap.add_argument("--expect-cert", required=True, help="PEM of the certificate the ingress must present")
    ap.add_argument("--san", required=True, help="DNS SAN the presented certificate must carry, e.g. *.example.test")
    ap.add_argument("--realm", required=True)
    ap.add_argument("--peer-ip", required=True, help="allowed relay endpoint")
    ap.add_argument("--peer-port", type=int, default=8189)
    ap.add_argument("--deny-ip", default="10.255.255.1")
    ap.add_argument("--timeout", type=float, default=10)
    a = ap.parse_args()

    secret = sys.stdin.readline().strip()
    if not secret:
        print("no TURN secret on stdin", file=sys.stderr)
        return 2

    ctx = ssl.create_default_context(cafile=a.cafile)
    raw = socket.create_connection((a.host, a.port), timeout=a.timeout)
    try:
        s = ctx.wrap_socket(raw, server_hostname=a.sni)
    except (ssl.SSLError, OSError) as e:
        result(False, "TLS handshake for SNI %s: %s" % (a.sni, e))
        return 1
    s.settimeout(a.timeout)

    # a. the certificate
    der = s.getpeercert(binary_form=True)
    with open(a.expect_cert) as f:
        want = ssl.PEM_cert_to_DER_cert(f.read())
    sans = [v for k, v in s.getpeercert().get("subjectAltName", ()) if k == "DNS"]
    result(der == want and a.san in sans,
           "TLS handshake for %s presents the wildcard certificate (%s, SAN %s, %s)" % (a.sni, hashlib.sha256(der).hexdigest()[:12], ",".join(sans), s.version()))

    try:
        # b. STUN Binding over the TLS stream
        rtype, attrs = rpc(s, BINDING)
        mapped = get(attrs, A_MAPPED_XOR)
        result(rtype == BINDING | SUCCESS and mapped is not None,
               "STUN Binding over TLS: success response (%#06x) with XOR-MAPPED-ADDRESS %s" % (rtype, "%s:%d" % xor_addr(mapped) if mapped else "missing"))

        # c. Allocate without credentials: 401 + REALM + NONCE
        transport = attr(A_TRANSPORT, bytes([17, 0, 0, 0]))
        rtype, attrs = rpc(s, ALLOCATE, transport)
        realm, nonce = get(attrs, A_REALM), get(attrs, A_NONCE)
        result(rtype == ALLOCATE | ERROR and error_code(attrs) == 401 and realm == a.realm.encode() and bool(nonce),
               "TURN Allocate without credentials: %s, REALM %s, NONCE %s" % (error_code(attrs), realm.decode() if realm else None, "present" if nonce else "missing"))
        if not (realm and nonce):
            return 1

        # d. Allocate with TURN-REST ephemeral credentials
        user = ("%d:test" % (int(time.time()) + 600)).encode()
        password = base64.b64encode(hmac.new(secret.encode(), user, hashlib.sha1).digest())
        key = hashlib.md5(user + b":" + realm + b":" + password).digest()
        auth = attr(A_USERNAME, user) + attr(A_REALM, realm) + attr(A_NONCE, nonce)
        rtype, attrs = rpc(s, ALLOCATE, transport + auth, key)
        relayed = get(attrs, A_RELAYED_XOR)
        result(rtype == ALLOCATE | SUCCESS and relayed is not None,
               "TURN Allocate with TURN-REST credentials: %s, XOR-RELAYED-ADDRESS %s" % (
                   "success" if rtype == ALLOCATE | SUCCESS else "error %s" % error_code(attrs), "%s:%d" % xor_addr(relayed) if relayed else "missing"))
        if relayed is None:
            return 1

        # e. CreatePermission for the allowed relay endpoint
        rtype, attrs = rpc(s, CREATE_PERMISSION, peer_attr(a.peer_ip, a.peer_port) + auth, key)
        result(rtype == CREATE_PERMISSION | SUCCESS,
               "TURN CreatePermission for the relay %s: %s" % (a.peer_ip, "success" if rtype == CREATE_PERMISSION | SUCCESS else "error %s" % error_code(attrs)))

        # f. CreatePermission for an address that is not behind the route
        rtype, attrs = rpc(s, CREATE_PERMISSION, peer_attr(a.deny_ip, a.peer_port) + auth, key)
        result(rtype == CREATE_PERMISSION | ERROR,
               "TURN CreatePermission for %s (not in the UDPRoute) is refused (response %#06x, error code %s)" % (a.deny_ip, rtype, error_code(attrs)))

        # leave the allocation: Refresh with LIFETIME 0 (best effort)
        try:
            rpc(s, REFRESH, attr(A_LIFETIME, struct.pack("!I", 0)) + auth, key)
        except Exception:
            pass
    except (OSError, ValueError, ConnectionError) as e:
        result(False, "TURN exchange over the TLS stream: %s: %s" % (type(e).__name__, e))
    finally:
        s.close()
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
