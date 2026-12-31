"""Run the native macOS client against loopback-only HTTPS, SOCKS5 and CONNECT fixtures."""
import base64
import contextlib
import hmac
import json
import os
import secrets
import select
import socket
import socketserver
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from urllib.parse import parse_qs
from pathlib import Path

DOMAIN = "lastfm-origin.invalid"
LOCAL = "127.0.0.1"
CONTROL = "playstatus-" + secrets.token_hex(6) + ".local"


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True

    def handle_error(self, request, address):
        if not isinstance(sys.exc_info()[1], (ConnectionError, ssl.SSLError, TimeoutError)):
            super().handle_error(request, address)


@contextlib.contextmanager
def listen(handler):
    with Server((LOCAL, 0), handler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            yield server
        finally:
            server.shutdown()


def certificate(directory):
    pem, key, der = [Path(directory) / name for name in ("cert.pem", "key.pem", "cert.der")]
    config = Path(directory) / "openssl.cnf"
    config.write_text(
        "[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n"
        f"[dn]\nCN={DOMAIN}\n[ext]\nsubjectAltName=DNS:{DOMAIN},IP:{LOCAL},DNS:{CONTROL}\n"
        "extendedKeyUsage=serverAuth\nbasicConstraints=critical,CA:FALSE\n"
        "keyUsage=critical,digitalSignature,keyEncipherment\n"
    )
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-sha256", "-nodes",
                    "-days", "1", "-config", str(config), "-out", str(pem), "-keyout", str(key)],
                   check=True, capture_output=True)
    subprocess.run(["openssl", "x509", "-in", str(pem), "-outform", "DER", "-out", str(der)], check=True)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(pem, key)
    return der, tls


def headers(stream):
    fields = {}
    while True:
        line = stream.readline(8192)
        if not line or line == b"\r\n":
            return fields
        name, value = line.split(b":", 1)
        fields[name.lower()] = value.strip()


def transfer(left, right):
    while True:
        readable, _, _ = select.select([left, right], [], [], 6)
        if not readable:
            return
        for source in readable:
            data = source.recv(16384)
            if not data:
                return
            (right if source is left else left).sendall(data)


def socksv5(stream, connection, credentials, rejected):
    version, count = stream.read(2)
    methods = stream.read(count)
    method = 2 if credentials else 0
    if version != 5 or method not in methods:
        connection.sendall(b"\x05\xff")
        return None
    connection.sendall(bytes((5, method)))
    if credentials:
        version, size = stream.read(2)
        user = stream.read(size)
        password = stream.read(stream.read(1)[0])
        valid = version == 1 and (user, password) == credentials
        connection.sendall(bytes((1, 0 if valid else 1)))
        if not valid:
            rejected.append(True)
            return None
    version, command, _, addr_type = stream.read(4)
    if (version, command) != (5, 1):
        return None
    if addr_type == 3:
        host = stream.read(stream.read(1)[0]).decode("ascii")
    elif addr_type == 1:
        host = socket.inet_ntoa(stream.read(4))
    else:
        return None
    return host, struct.unpack("!H", stream.read(2))[0]


def connect(stream, connection, credentials, rejected):
    method, target, _ = stream.readline(8192).split()
    if method != b"CONNECT":
        return None
    fields = headers(stream)
    if credentials:
        expected = b"Basic " + base64.b64encode(b":".join(credentials))
        if not hmac.compare_digest(fields.get(b"proxy-authorization", b""), expected):
            if fields.get(b"proxy-authorization"):
                rejected.append(True)
            connection.sendall(b'HTTP/1.1 407 Proxy Authentication Required\r\n'
                               b'Proxy-Authenticate: Basic realm="fixture"\r\n'
                               b'Content-Length: 0\r\nConnection: close\r\n\r\n')
            return None
    host, port = target.decode("ascii").rsplit(":", 1)
    return host, int(port)


def run(probe, directory):
    der, tls = certificate(directory)
    requests = []
    scrobbles = []
    connections = []
    creds = tuple(secrets.token_hex(12).encode("ascii") for _ in range(2))

    class Origin(socketserver.BaseRequestHandler):
        def handle(self):
            connections.append(True)
            with tls.wrap_socket(self.request, server_side=True) as channel, channel.makefile("rb") as stream:
                first = stream.readline(8192)
                fields = headers(stream)
                requests.append((first, b"proxy-authorization" in fields or b"authorization" in fields))
                if first.startswith(b"POST /redirect "):
                    stream.read(int(fields[b"content-length"]))
                    location = f"https://{LOCAL}:{self.server.server_address[1]}/direct"
                    channel.sendall(f"HTTP/1.1 307 Temporary Redirect\r\nLocation: {location}\r\nContent-Length: 0\r\n\r\n".encode())
                    return
                body = b"fixture"
                if first.startswith(b"POST /2.0/ "):
                    form = parse_qs(stream.read(int(fields[b"content-length"])).decode())
                    scrobbles.append((form["method"], form["timestamp[0]"]))
                    body = b'{"scrobbles":{"@attr":{"accepted":1,"ignored":0}}}'
                channel.sendall(f"HTTP/1.1 200 OK\r\nContent-Length: {len(body)}\r\nConnection: close\r\n\r\n".encode() + body)

    with listen(Origin) as origin:
        origin_port = origin.server_address[1]

        def attempt(mode, proxy_port, host, credentials=None, system_proxy=None, default_trust=False, path="/probe"):
            env = {k: v for k, v in os.environ.items() if k not in ("FIXTURE_USER", "FIXTURE_PASSWORD", "FIXTURE_SYSTEM_PROXY", "FIXTURE_DEFAULT_TRUST")}
            if credentials:
                env["FIXTURE_USER"], env["FIXTURE_PASSWORD"] = [v.decode() for v in credentials]
            if default_trust:
                env["FIXTURE_DEFAULT_TRUST"] = "1"
            if system_proxy:
                env["FIXTURE_SYSTEM_PROXY"] = str(system_proxy)
            result = subprocess.run([probe, mode, str(proxy_port), f"https://{host}:{origin_port}{path}", str(der)],
                                    timeout=12, capture_output=True, env=env)
            return result.returncode

        def verify(label, condition):
            if not condition:
                raise AssertionError(label)
            print("PASS", label, flush=True)

        verify("direct HTTPS control", attempt("system", 0, CONTROL) == 0 and len(requests) == 1)
        verify("default TLS trust rejects the fixture certificate", attempt("system", 0, CONTROL, default_trust=True) == 1
               and len(requests) == 1)
        for mode in ("socks5", "httpCONNECT"):
            for case in ("open", "authenticated", "wrong credentials", "timeout"):
                observed = []
                attempts = []
                rejected = []
                required = creds if case in ("authenticated", "wrong credentials") else None
                provided = (creds[0], secrets.token_hex(12).encode()) if case == "wrong credentials" else required

                class Proxy(socketserver.StreamRequestHandler):
                    def handle(self):
                        attempts.append(True)
                        self.request.settimeout(8)
                        if case == "timeout":
                            self.rfile.read(16384)
                            return
                        handshake = socksv5 if mode == "socks5" else connect
                        target = handshake(self.rfile, self.request, required, rejected)
                        if not target or target[0] not in (DOMAIN, LOCAL, CONTROL) or target[1] != origin_port:
                            return
                        observed.append(target)
                        with socket.create_connection((LOCAL, origin_port)) as upstream:
                            reply = (b"\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00" if mode == "socks5"
                                     else b"HTTP/1.1 200 Connection Established\r\n\r\n")
                            self.request.sendall(reply)
                            transfer(self.request, upstream)

                with listen(Proxy) as proxy:
                    before = len(connections)
                    before_requests = len(requests)
                    success = case in ("open", "authenticated")
                    host = DOMAIN if success else CONTROL
                    code = attempt(mode, proxy.server_address[1], host, provided)
                    if success:
                        verify(f"{mode} {case}, target hostname on wire",
                               code == 0 and observed == [(DOMAIN, origin_port)] and
                               len(requests) == before_requests + 1 and requests[-1] == (b"GET /probe HTTP/1.1\r\n", False))
                        if case == "open":
                            before_redirect = len(requests)
                            code = attempt(mode, proxy.server_address[1], DOMAIN, path="/redirect")
                            verify(f"{mode} 307 does not replay POST to loopback",
                                   code == 0 and len(requests) == before_redirect + 1)
                        if mode == "socks5" and case == "authenticated":
                            suite = "PlayStatus.ProxyFixture." + str(uuid.uuid4())
                            stamp = 1700000000
                            play = dict(id=str(uuid.uuid4()), timestamp=stamp, artist="Fixture", track="Fixture",
                                        album="", albumArtist="", durationSeconds=60)
                            (Path(directory) / "play.json").write_text(json.dumps(play))
                            args = [suite, directory, f"https://{DOMAIN}:{origin_port}/2.0/", str(proxy.server_address[1])]
                            env = dict(os.environ, FIXTURE_USER=creds[0].decode(), FIXTURE_PASSWORD=creds[1].decode())
                            try:
                                subprocess.run([probe, "seed", *args], env=env, timeout=12, check=True, capture_output=True)
                                subprocess.run([probe, "restore", *args], timeout=35, check=True, capture_output=True)
                                verify("fresh process restores Keychain, IDs and first queued POST through SOCKS5",
                                       observed == [(DOMAIN, origin_port)] * 2 and
                                       scrobbles == [(["track.scrobble"], [str(stamp)])] and not requests[-1][1])
                            finally:
                                subprocess.run([probe, "cleanup", suite], timeout=10, check=True, capture_output=True)
                    else:
                        verify(f"{mode} {case}, reachable origin untouched",
                               code == 1 and attempts and not observed and len(connections) == before and
                               (case != "wrong credentials" or rejected))
            system_hits = []

            class SystemProxy(socketserver.StreamRequestHandler):
                def handle(self):
                    target = connect(self.rfile, self.request, None, [])
                    if target not in ((DOMAIN, origin_port), (CONTROL, origin_port)):
                        return
                    system_hits.append(target)
                    with socket.create_connection((LOCAL, origin_port)) as upstream:
                        self.request.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                        transfer(self.request, upstream)

            with listen(SystemProxy) as fallback, socket.socket() as refused:
                refused.bind((LOCAL, 0))
                fallback_port = fallback.server_address[1]
                verify("session-level system proxy control", attempt("system", 0, CONTROL, system_proxy=fallback_port) == 0
                       and len(system_hits) == 1)
                before = len(connections)
                code = attempt(mode, refused.getsockname()[1], CONTROL, system_proxy=fallback_port)
                verify(f"{mode} refused, reachable origin and alternate proxy untouched",
                       code == 1 and len(connections) == before and len(system_hits) == 1)


if __name__ == "__main__":
    # The system resolver can reach this hostname directly; URLSession exempts literal loopback.
    with subprocess.Popen(["/usr/bin/dns-sd", "-lo", "-P", CONTROL, "_https._tcp", "local.", "1",
                           CONTROL + ".", LOCAL], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as dns:
        try:
            for _ in range(30):
                try:
                    if socket.gethostbyname(CONTROL) == LOCAL:
                        break
                except OSError:
                    pass
                time.sleep(0.1)
            with tempfile.TemporaryDirectory() as directory:
                root = Path(__file__).resolve().parents[2]
                probe = str(Path(directory) / "ProxyProbe")
                sources = ["Core/BuildSecrets", "Core/PlaybackTypes", "System/KeychainStore",
                           "System/Playback/PlaybackSessionTracker", "System/Scrobbling/LastFMClient",
                           "System/Scrobbling/LastFMProxySettings", "System/Scrobbling/ScrobbleQueue"]
                subprocess.run(["xcrun", "swiftc", "-parse-as-library",
                                *[str(root / "PlayStatus" / (name + ".swift")) for name in sources],
                                str(Path(__file__).with_name("ProxyProbe.swift")), "-o", probe], check=True)
                run(probe, directory)
        finally:
            dns.terminate()
