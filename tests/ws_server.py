import base64
import hashlib
import socket
import struct
import sys
import threading

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def recv_exact(conn, n):
    data = b""
    while len(data) < n:
        chunk = conn.recv(n - len(data))
        if not chunk:
            raise ConnectionError("connection closed")
        data += chunk
    return data


def send_frame(conn, opcode, payload=b"", fin=True):
    first = (0x80 if fin else 0) | opcode
    n = len(payload)
    if n < 126:
        header = struct.pack("!BB", first, n)
    elif n < 65536:
        header = struct.pack("!BBH", first, 126, n)
    else:
        header = struct.pack("!BBQ", first, 127, n)
    conn.sendall(header + payload)


def read_frame(conn):
    b0, b1 = recv_exact(conn, 2)
    fin = bool(b0 & 0x80)
    opcode = b0 & 0x0F
    masked = bool(b1 & 0x80)
    n = b1 & 0x7F
    if n == 126:
        n = struct.unpack("!H", recv_exact(conn, 2))[0]
    elif n == 127:
        n = struct.unpack("!Q", recv_exact(conn, 8))[0]
    mask = recv_exact(conn, 4) if masked else None
    payload = bytearray(recv_exact(conn, n)) if n else bytearray()
    if mask:
        for i in range(len(payload)):
            payload[i] ^= mask[i % 4]
    return fin, opcode, bytes(payload)


def handle_client(conn):
    try:
        raw = b""
        while b"\r\n\r\n" not in raw:
            chunk = conn.recv(1024)
            if not chunk:
                return
            raw += chunk
        head = raw.decode("latin1").split("\r\n")
        path = head[0].split(" ")[1]
        headers = {}
        for line in head[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                headers[k.strip().lower()] = v.strip()

        if path == "/reject":
            conn.sendall(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
            return

        key = headers.get("sec-websocket-key", "")
        accept = base64.b64encode(
            hashlib.sha1((key + GUID).encode("ascii")).digest()
        ).decode("ascii")
        resp = [
            "HTTP/1.1 101 Switching Protocols",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Accept: " + accept,
        ]
        negotiated = ""
        if "sec-websocket-protocol" in headers:
            offered = [p.strip() for p in headers["sec-websocket-protocol"].split(",")]
            if "puppy-proto" in offered:
                negotiated = "puppy-proto"
                resp.append("Sec-WebSocket-Protocol: " + negotiated)
        conn.sendall(("\r\n".join(resp) + "\r\n\r\n").encode("ascii"))

        if path == "/badutf8":
            send_frame(conn, 0x1, b"\xff\xfe")
            try:
                while True:
                    _, opcode, _ = read_frame(conn)
                    if opcode == 0x8:
                        return
            except Exception:
                return
            return

        if path == "/silent":
            try:
                while True:
                    data = recv_exact(conn, 1)
                    if not data:
                        return
            except Exception:
                return
            return

        if path == "/close":
            send_frame(conn, 0x8, struct.pack("!H", 1000) + b"server bye")
            try:
                _, opcode, _ = read_frame(conn)
                if opcode == 0x8:
                    pass
            except Exception:
                pass
            return

        frags = []
        frag_op = None
        while True:
            fin, opcode, payload = read_frame(conn)
            if opcode == 0x8:
                code = 1000
                if len(payload) >= 2:
                    code = struct.unpack("!H", payload[:2])[0]
                    if code in (1005, 1006):
                        code = 1000
                send_frame(conn, 0x8, struct.pack("!H", code) + payload[2:])
                return
            if opcode == 0x9:
                send_frame(conn, 0xA, payload)
                continue
            if opcode == 0xA:
                continue

            if opcode in (0x1, 0x2) and not fin:
                frag_op = opcode
                frags = [payload]
                continue
            if opcode == 0x0:
                frags.append(payload)
                if not fin:
                    continue
                opcode = frag_op
                payload = b"".join(frags)
                frags = []
                frag_op = None

            if path == "/interleave" and payload == b"go":
                send_frame(conn, 0x9, b"heartbeat")
                send_frame(conn, 0x1, b"first", fin=False)
                send_frame(conn, 0x9, b"ping-between")
                send_frame(conn, 0x0, b"second", fin=True)
                continue

            if path == "/fragment" and payload == b"go":
                send_frame(conn, 0x1, b"hello-", fin=False)
                send_frame(conn, 0x0, b"world", fin=True)
                continue

            send_frame(conn, opcode, payload)
    except Exception:
        pass
    finally:
        try:
            conn.close()
        except Exception:
            pass


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", port))
    srv.listen(16)
    actual_port = srv.getsockname()[1]
    print("READY " + str(actual_port), flush=True)
    while True:
        try:
            conn, _ = srv.accept()
            t = threading.Thread(target=handle_client, args=(conn,), daemon=True)
            t.start()
        except KeyboardInterrupt:
            break


if __name__ == "__main__":
    main()
