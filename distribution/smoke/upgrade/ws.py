"""A WebSocket echo server and a client loop, standard library only, for upgrade-under-traffic.sh.

  ws.py server PORT                              echo every text frame back
  ws.py client HOST PORT VHOST SECONDS INTERVAL  every INTERVAL seconds for SECONDS: a new connection to HOST:PORT
                                                 with Host VHOST, the upgrade (101), one text frame echoed, a close;
                                                 prints {"attempts", "failures", "errors"} as JSON at the end
"""
import base64
import hashlib
import json
import os
import socket
import socketserver
import struct
import sys
import time

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("connection closed")
        buf += chunk
    return buf


def read_frame(sock):
    b0, b1 = recv_exact(sock, 2)
    n = b1 & 0x7F
    if n == 126:
        n = struct.unpack("!H", recv_exact(sock, 2))[0]
    elif n == 127:
        n = struct.unpack("!Q", recv_exact(sock, 8))[0]
    mask = recv_exact(sock, 4) if b1 & 0x80 else None
    data = recv_exact(sock, n)
    if mask:
        data = bytes(c ^ mask[i % 4] for i, c in enumerate(data))
    return b0 & 0x0F, data


def frame(opcode, data, masked):
    head = bytes([0x80 | opcode])
    n = len(data)
    mbit = 0x80 if masked else 0
    head += bytes([mbit | n]) if n < 126 else bytes([mbit | 126]) + struct.pack("!H", n)
    if not masked:
        return head + data
    mask = os.urandom(4)
    return head + mask + bytes(c ^ mask[i % 4] for i, c in enumerate(data))


def read_headers(sock):
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            if not buf:
                return None
            raise ConnectionError("connection closed in the headers")
        buf += chunk
    return buf.split(b"\r\n\r\n", 1)[0].decode("latin-1")


class Echo(socketserver.BaseRequestHandler):
    def handle(self):
        s = self.request
        head = read_headers(s)
        if head is None:  # closed before a byte: the kubelet's TCP readiness probe
            return
        key = next((l.split(":", 1)[1].strip() for l in head.split("\r\n") if l.lower().startswith("sec-websocket-key:")), None)
        if key is None:
            s.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\nok\n")
            return
        accept = base64.b64encode(hashlib.sha1((key + GUID).encode()).digest()).decode()
        s.sendall(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                   f"Sec-WebSocket-Accept: {accept}\r\n\r\n").encode())
        while True:
            try:
                op, data = read_frame(s)
            except ConnectionError:
                return
            if op == 8:
                s.sendall(frame(8, b"", False))
                return
            if op == 1:
                s.sendall(frame(1, data, False))


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


def client(host, port, vhost, seconds, interval):
    attempts, errors = 0, []
    end = time.time() + seconds
    while time.time() < end:
        attempts += 1
        msg = f"ping {attempts}".encode()
        try:
            with socket.create_connection((host, port), timeout=10) as s:
                key = base64.b64encode(os.urandom(16)).decode()
                s.sendall((f"GET /ws HTTP/1.1\r\nHost: {vhost}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                           f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
                head = read_headers(s)
                if head is None:
                    raise ConnectionError("connection closed before a response")
                status = head.split("\r\n", 1)[0]
                if " 101 " not in status + " ":
                    raise ConnectionError(f"no upgrade: {status}")
                s.sendall(frame(1, msg, True))
                op, data = read_frame(s)
                if op != 1 or data != msg:
                    raise ConnectionError(f"echo {op} {data!r}, sent {msg!r}")
                s.sendall(frame(8, b"", True))
        except (OSError, ConnectionError) as e:
            errors.append(f"{time.strftime('%H:%M:%S')} attempt {attempts}: {e}")
        time.sleep(interval)
    print(json.dumps({"attempts": attempts, "failures": len(errors), "errors": errors[:20]}))


if __name__ == "__main__":
    if sys.argv[1:2] == ["server"]:
        Server(("0.0.0.0", int(sys.argv[2])), Echo).serve_forever()
    elif sys.argv[1:2] == ["client"] and len(sys.argv) == 7:
        client(sys.argv[2], int(sys.argv[3]), sys.argv[4], float(sys.argv[5]), float(sys.argv[6]))
    else:
        sys.exit(__doc__)
