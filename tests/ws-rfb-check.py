"""Connect to websockify as a WebSocket client and expect the VNC server's RFB greeting."""
import base64
import os
import socket
import sys

port, token = int(sys.argv[1]), sys.argv[2]
s = socket.create_connection(("127.0.0.1", port), 5)
key = base64.b64encode(os.urandom(16)).decode()
s.sendall((f"GET /websockify?token={token} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
           "Upgrade: websocket\r\nConnection: Upgrade\r\n"
           f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n"
           "Sec-WebSocket-Protocol: binary\r\n\r\n").encode())
buf = b""
while b"\r\n\r\n" not in buf:
    chunk = s.recv(4096)
    if not chunk:
        sys.exit("closed during handshake")
    buf += chunk
head, rest = buf.split(b"\r\n\r\n", 1)
if b" 101 " not in head.split(b"\r\n")[0]:
    sys.exit(f"no upgrade: {head[:200]!r}")
while len(rest) < 2:
    rest += s.recv(4096)
n, off = rest[1] & 0x7F, 2
if n == 126:
    while len(rest) < 4:
        rest += s.recv(4096)
    n, off = int.from_bytes(rest[2:4], "big"), 4
while len(rest) < off + n:
    rest += s.recv(4096)
payload = rest[off:off + n]
if not payload.startswith(b"RFB "):
    sys.exit(f"unexpected first frame {payload[:32]!r}")
print("websocket -> VNC ok:", payload.decode().strip())
