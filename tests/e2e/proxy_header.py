"""PROXY protocol headers v1 and v2 as HAProxy sends them in front of a TCP
connection, and HTTP and HTTPS connections that open with such a header.
The HTTPS suite copies this module from here.
"""
import http.client
import ipaddress
import socket
import ssl
import struct

V2_SIGNATURE = b"\r\n\r\n\x00\r\nQUIT\n"
# the address and the ports of the connection HAProxy accepted from the client
SERVER_V4 = "192.0.2.1"
SERVER_V6 = "2001:db8::1"
CLIENT_PORT = 40000
SERVER_PORT = 443


def v1(client: str) -> bytes:
    """The text header of version 1 for the client address `client`."""
    if ipaddress.ip_address(client).version == 4:
        family, server = "TCP4", SERVER_V4
    else:
        family, server = "TCP6", SERVER_V6
    return f"PROXY {family} {client} {server} {CLIENT_PORT} {SERVER_PORT}\r\n".encode()


def v2(client: str) -> bytes:
    """The binary header of version 2, command PROXY over TCP, for `client`."""
    address = ipaddress.ip_address(client)
    if address.version == 4:
        family, server = 0x11, ipaddress.ip_address(SERVER_V4)
    else:
        family, server = 0x21, ipaddress.ip_address(SERVER_V6)
    payload = address.packed + server.packed + struct.pack("!HH", CLIENT_PORT, SERVER_PORT)
    return V2_SIGNATURE + bytes([0x21, family]) + struct.pack("!H", len(payload)) + payload


class ProxyHTTPConnection(http.client.HTTPConnection):
    """An HTTP connection whose first bytes are `prefix`."""

    def __init__(self, host: str, port: int, prefix: bytes):
        super().__init__(host, port, timeout=10)
        self.prefix = prefix

    def connect(self):
        super().connect()
        self.sock.sendall(self.prefix)


class ProxyHTTPSConnection(http.client.HTTPSConnection):
    """An HTTPS connection that sends `prefix` before the TLS handshake. The
    certificate is not verified; the HTTPS suite checks it on its own."""

    def __init__(self, host: str, port: int, prefix: bytes):
        super().__init__(host, port, timeout=10, context=ssl._create_unverified_context())
        self.prefix = prefix

    def connect(self):
        sock = socket.create_connection((self.host, self.port), self.timeout)
        sock.sendall(self.prefix)
        self.sock = self._context.wrap_socket(sock, server_hostname=self.host)


def request(connection: http.client.HTTPConnection, host_header: str, path: str = "/",
            headers: dict | None = None):
    """GET `path` with the Host header `host_header` and the further `headers`.
    Returns the response with its body read, and the address the connection
    left this container from."""
    connection.connect()
    local = connection.sock.getsockname()[0]
    try:
        connection.request("GET", path, headers={"Host": host_header, **(headers or {})})
        response = connection.getresponse()
        response.body = response.read()
    finally:
        connection.close()
    return response, local


def raw_exchange(host: str, port: int, data: bytes) -> bytes:
    """Send `data` and return everything the server answers until it closes."""
    received = b""
    with socket.create_connection((host, port), timeout=10) as sock:
        sock.sendall(data)
        try:
            while chunk := sock.recv(65536):
                received += chunk
        except ConnectionResetError:
            pass
    return received
