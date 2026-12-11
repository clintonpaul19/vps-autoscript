#!/usr/bin/env python3
"""SSH over WebSocket / HTTP-upgrade proxy for vps-autoscript.

Original code, standard library only. Listens on localhost; nginx
terminates TLS on 443 and proxies /ssh-ws here.

Two client styles are supported:
  * real WebSocket (RFC 6455): request carries Sec-WebSocket-Key, we do
    the proper handshake and frame/unframe binary messages;
  * plain HTTP upgrade payloads used by many tunnel apps: we answer
    101 and then bridge raw TCP.
"""
import base64
import hashlib
import os
import socket
import struct
import threading

LISTEN = (os.environ.get("SSH_WS_LISTEN", "127.0.0.1"),
          int(os.environ.get("SSH_WS_PORT", "10015")))
UPSTREAM = (os.environ.get("SSH_WS_UPSTREAM", "127.0.0.1"),
            int(os.environ.get("SSH_WS_UPSTREAM_PORT", "22")))
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def recv_exact(sock, count, buffer=b""):
    while len(buffer) < count:
        chunk = sock.recv(count - len(buffer))
        if not chunk:
            raise ConnectionError("peer closed")
        buffer += chunk
    return buffer[:count], buffer[count:]


def read_headers(sock):
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = sock.recv(4096)
        if not chunk:
            raise ConnectionError("peer closed during handshake")
        data += chunk
        if len(data) > 65536:
            raise ValueError("handshake too large")
    head, leftover = data.split(b"\r\n\r\n", 1)
    headers = {}
    for line in head.split(b"\r\n")[1:]:
        if b":" in line:
            key, value = line.split(b":", 1)
            headers[key.strip().lower().decode("latin1")] = value.strip().decode("latin1")
    return headers, leftover


def ws_send(sock, payload, opcode=0x2):
    header = bytes([0x80 | opcode])
    length = len(payload)
    if length < 126:
        header += bytes([length])
    elif length <= 0xFFFF:
        header += b"\x7e" + struct.pack("!H", length)
    else:
        header += b"\x7f" + struct.pack("!Q", length)
    sock.sendall(header + payload)


def ws_recv(sock, buffer):
    """Return (opcode, payload, leftover buffer) for one frame."""
    head, buffer = recv_exact(sock, 2, buffer)
    opcode = head[0] & 0x0F
    masked = bool(head[1] & 0x80)
    length = head[1] & 0x7F
    if length == 126:
        raw, buffer = recv_exact(sock, 2, buffer)
        length = struct.unpack("!H", raw)[0]
    elif length == 127:
        raw, buffer = recv_exact(sock, 8, buffer)
        length = struct.unpack("!Q", raw)[0]
    mask = b""
    if masked:
        mask, buffer = recv_exact(sock, 4, buffer)
    payload, buffer = recv_exact(sock, length, buffer) if length else (b"", buffer)
    if masked:
        payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    return opcode, payload, buffer


def close_quietly(sock):
    try:
        sock.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass
    sock.close()


def bridge_raw(client, upstream, first=b""):
    if first:
        upstream.sendall(first)

    def pump(src, dst):
        try:
            while True:
                data = src.recv(65536)
                if not data:
                    break
                dst.sendall(data)
        except OSError:
            pass
        finally:
            close_quietly(dst)

    thread = threading.Thread(target=pump, args=(upstream, client), daemon=True)
    thread.start()
    pump(client, upstream)
    thread.join(timeout=5)


def bridge_websocket(client, upstream, buffer=b""):
    def upstream_to_client():
        try:
            while True:
                data = upstream.recv(65536)
                if not data:
                    break
                ws_send(client, data)
        except OSError:
            pass
        finally:
            close_quietly(client)

    thread = threading.Thread(target=upstream_to_client, daemon=True)
    thread.start()
    try:
        while True:
            opcode, payload, buffer = ws_recv(client, buffer)
            if opcode == 0x8:            # close
                break
            if opcode == 0x9:            # ping -> pong
                ws_send(client, payload, opcode=0xA)
            elif opcode in (0x0, 0x1, 0x2):
                upstream.sendall(payload)
    except (ConnectionError, OSError, ValueError):
        pass
    finally:
        close_quietly(upstream)
    thread.join(timeout=5)


def handle(client):
    upstream = None
    try:
        client.settimeout(30)
        headers, leftover = read_headers(client)
        client.settimeout(None)
        upstream = socket.create_connection(UPSTREAM, timeout=10)
        key = headers.get("sec-websocket-key")
        if key:
            accept = base64.b64encode(
                hashlib.sha1((key + WS_GUID).encode()).digest()).decode()
            client.sendall((
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                f"Sec-WebSocket-Accept: {accept}\r\n\r\n").encode())
            bridge_websocket(client, upstream, leftover)
        else:
            client.sendall(b"HTTP/1.1 101 Switching Protocols\r\n"
                           b"Upgrade: websocket\r\n"
                           b"Connection: Upgrade\r\n\r\n")
            bridge_raw(client, upstream, leftover)
    except (ConnectionError, OSError, ValueError):
        pass
    finally:
        close_quietly(client)
        if upstream is not None:
            close_quietly(upstream)


def main():
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(LISTEN)
    server.listen(128)
    print(f"ssh-ws listening on {LISTEN[0]}:{LISTEN[1]} -> "
          f"{UPSTREAM[0]}:{UPSTREAM[1]}", flush=True)
    while True:
        client, _ = server.accept()
        threading.Thread(target=handle, args=(client,), daemon=True).start()


if __name__ == "__main__":
    main()
