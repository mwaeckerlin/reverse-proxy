"""Backend of the OIDC e2e stack: answers every GET and POST with the method,
path, request headers and request body as JSON, the values of a repeated header
joined by ", ", and a WebSocket upgrade with one text message that carries the
X-Auth-Request-User of the upgrade request and the first message it receives.
Standard library only, text frames up to 125 bytes, which is all the tests send.
"""
import base64
import hashlib
import http.server
import json

WEBSOCKET_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def frame(text: str) -> bytes:
    data = text.encode()
    return bytes([0x81, len(data)]) + data


def read_frame(stream) -> str:
    first, second = stream.read(2)
    length = second & 0x7F
    mask = stream.read(4) if second & 0x80 else b"\0\0\0\0"
    payload = stream.read(length)
    if first & 0x0F != 0x1:
        raise ValueError("only text frames are expected")
    return bytes(b ^ mask[i % 4] for i, b in enumerate(payload)).decode()


class Echo(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        if self.headers.get("Upgrade", "").lower() == "websocket":
            self.websocket()
            return
        self.answer("")

    def do_POST(self):
        self.answer(self.rfile.read(int(self.headers.get("Content-Length", "0"))).decode())

    def answer(self, received: str):
        headers = {k.lower(): ", ".join(self.headers.get_all(k)) for k in self.headers.keys()}
        body = json.dumps({"method": self.command, "path": self.path, "headers": headers,
                           "body": received}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def websocket(self):
        accept = base64.b64encode(hashlib.sha1((self.headers["Sec-WebSocket-Key"] + WEBSOCKET_GUID).encode()).digest()).decode()
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", accept)
        self.end_headers()
        self.wfile.flush()
        message = read_frame(self.rfile)
        self.wfile.write(frame(json.dumps({"user": self.headers.get("X-Auth-Request-User", ""), "echo": message})))
        self.wfile.flush()
        self.close_connection = True

    def log_message(self, *args):
        pass


http.server.ThreadingHTTPServer(("", 8080), Echo).serve_forever()
