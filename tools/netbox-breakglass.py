#!/usr/bin/env python3
"""Run a command with NetBox reached through the Kubernetes API alone.

    tools/netbox-breakglass.py uv run homelab generate --check

Everything names NetBox https://netbox.go.titmuss.zone. This forwards a port to its Service, answers for that name on
loopback with a certificate made for the run, and hands the command a proxy and a trust store that know both.

OpenTofu's NetBox provider takes no proxy, so a command with -chdir=<layer> also gets an override file there for the run.
"""

import http.client
import http.server
import os
import re
import select
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

NAME = "netbox.go.titmuss.zone"
HOP = {"connection", "keep-alive", "proxy-connection", "transfer-encoding", "te", "upgrade", "host"}


def certificate(into: Path) -> None:
    def openssl(*args: str) -> None:
        subprocess.run(["openssl", *args], cwd=into, check=True, capture_output=True)

    new = ["req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-384", "-noenc", "-days", "1"]
    openssl(*new, "-keyout", "ca.key", "-out", "ca.pem", "-subj", "/CN=NetBox break-glass",
            "-addext", "keyUsage=critical,keyCertSign", "-addext", f"nameConstraints=critical,permitted;DNS:{NAME}")
    openssl(*new, "-CA", "ca.pem", "-CAkey", "ca.key", "-keyout", "leaf.key", "-out", "leaf.pem", "-subj", f"/CN={NAME}",
            "-addext", f"subjectAltName=DNS:{NAME}", "-addext", "basicConstraints=critical,CA:FALSE")
    (into / "ca.key").unlink()
    system = Path(ssl.get_default_verify_paths().cafile or "/etc/ssl/certs/ca-certificates.crt")
    (into / "trust.pem").write_bytes(system.read_bytes() + b"\n" + (into / "ca.pem").read_bytes())


def forward() -> tuple[subprocess.Popen, int]:
    process = subprocess.Popen(["kubectl", "-n", "netbox", "port-forward", "--address", "127.0.0.1", "service/netbox", ":80"],
                               stdout=subprocess.PIPE, text=True, start_new_session=True)
    found = re.search(r"127\.0\.0\.1:(\d+)", process.stdout.readline())
    if not found:
        sys.exit("kubectl couldn't forward a port: activate Platform Kubernetes Operators, then `kubectl oidc-login clean`")
    threading.Thread(target=lambda: [None for _ in process.stdout], daemon=True).start()
    return process, int(found[1])


def netbox(port: int) -> type[http.server.BaseHTTPRequestHandler]:
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def handle_any(self) -> None:
            body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
            headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP}
            upstream = http.client.HTTPConnection("127.0.0.1", port, timeout=120)
            # As the Gateway does, or NetBox's links to the next page are http
            upstream.request(self.command, self.path, body or None, headers | {"Host": NAME, "X-Forwarded-Proto": "https"})
            answer = upstream.getresponse()
            data = answer.read()
            self.send_response(answer.status)
            for key, value in answer.getheaders():
                if key.lower() not in HOP | {"content-length", "date", "server"}:
                    self.send_header(key, value)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(data)
            upstream.close()

        do_GET = do_HEAD = do_OPTIONS = do_POST = do_PUT = do_PATCH = do_DELETE = handle_any

        def log_message(self, *_: object) -> None:
            pass

    return Handler


def proxy(tls_port: int) -> type[http.server.BaseHTTPRequestHandler]:
    class Proxy(http.server.BaseHTTPRequestHandler):
        def do_CONNECT(self) -> None:
            host, _, port = self.path.rpartition(":")
            target = ("127.0.0.1", tls_port) if host == NAME else (host.strip("[]"), int(port))
            try:
                there = socket.create_connection(target, timeout=15)
            except OSError as bad:
                self.send_error(502, str(bad))
                return
            self.send_response(200)
            self.end_headers()
            ends = {self.connection: there, there: self.connection}
            while True:
                for end in select.select(list(ends), [], [])[0]:
                    try:
                        data = end.recv(65536)
                        if not data:
                            raise OSError
                        ends[end].sendall(data)
                    except OSError:
                        there.close()
                        self.close_connection = True
                        return

        def log_message(self, *_: object) -> None:
            pass

    return Proxy


def override(layer: Path, port: int) -> Path | None:
    blocks = re.findall(r'^provider "(\w+)" \{\n(.*?)^\}', (layer / "tofu.tf").read_text(), re.M | re.S)
    lines = []
    for kind, body in blocks:
        if setting := re.search(r"^\s+(\w+)\s*=\s*ephemeral\.onepassword_item\.netbox\.hostname", body, re.M):
            alias = re.search(r"^\s+alias\s*=.*$", body, re.M)
            lines += [f'provider "{kind}" {{', *([alias[0]] if alias else []), f'  {setting[1]} = "http://127.0.0.1:{port}"', "}"]
    if not lines:
        return None
    path = layer / "netbox_breakglass_override.tf"
    path.write_text("\n".join(lines) + "\n")
    return path


def serve(handler: type, context: ssl.SSLContext | None = None) -> int:
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    if context:
        server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server.server_address[1]


def main() -> int:
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    with tempfile.TemporaryDirectory() as scratch:
        made = Path(scratch)
        certificate(made)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(made / "leaf.pem", made / "leaf.key")
        forwarding, port = forward()
        written = None
        try:
            for argument in sys.argv[1:]:
                if argument.startswith("-chdir="):
                    written = override(Path(argument.removeprefix("-chdir=")), serve(netbox(port)))
            through = f"http://127.0.0.1:{serve(proxy(serve(netbox(port), context)))}"
            trust = str(made / "trust.pem")
            command = subprocess.Popen(sys.argv[1:], env=os.environ | {
                "HTTPS_PROXY": through, "https_proxy": through, "SSL_CERT_FILE": trust, "REQUESTS_CA_BUNDLE": trust})
            # The terminal sends Ctrl-C to the command too, which may have state to save before it goes
            signal.signal(signal.SIGINT, lambda *_: None)
            signal.signal(signal.SIGTERM, lambda *_: command.terminate())
            return command.wait()
        finally:
            if written:
                written.unlink()
            forwarding.terminate()


if __name__ == "__main__":
    sys.exit(main())
