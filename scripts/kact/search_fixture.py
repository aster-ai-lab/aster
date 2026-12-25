"""Single-destination live wiki test fixture. Never inspects TLS payloads."""
import contextlib
import select
import socket
import socketserver
import threading
import time

ORIGIN = "en.wikipedia.org"
PORT = 443


class Handler(socketserver.BaseRequestHandler):
    def take(self, size):
        result = bytearray()
        while len(result) < size:
            more = self.request.recv(size - len(result))
            if not more:
                raise EOFError
            result.extend(more)
        return bytes(result)

    def handshake(self):
        if self.server.scheme == "http":
            packet = bytearray()
            while not packet.endswith(b"\r\n\r\n") and len(packet) < 4096:
                packet += self.take(1)
            lines = packet.split(b"\r\n")
            if (lines[0] != b"CONNECT en.wikipedia.org:443 HTTP/1.1" or not packet.endswith(b"\r\n\r\n")
                    or any(h.lower().startswith((b"proxy-authorization:", b"authorization:", b"cookie:"))
                           for h in lines[1:])):
                return None
            return b"HTTP/1.1 200 Connection Established\r\n\r\n"
        version, count = self.take(2)
        if version != 5 or not 1 <= count <= 4 or 0 not in self.take(count):
            return None
        self.request.sendall(b"\x05\x00")
        version, operation, flag, kind = self.take(4)
        if version != 5 or operation != 1 or flag != 0:
            return None
        if kind == 3:
            address = self.take(self.take(1)[0])
            if address != ORIGIN.encode():
                return None
        elif kind in (1, 4):
            # Some clients resolve the name first. The actual connection
            # always uses the fixed host, independent of the supplied IP.
            family = socket.AF_INET if kind == 1 else socket.AF_INET6
            address = socket.inet_ntop(family, self.take(4 if kind == 1 else 16))
            if address not in {row[4][0] for row in socket.getaddrinfo(ORIGIN, PORT, family)}:
                return None
        else:
            return None
        if int.from_bytes(self.take(2), "big") != PORT:
            return None
        return b"\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00"

    def handle(self):
        stats = self.server.stats
        self.request.settimeout(5)
        try:
            response = self.handshake()
            if response is None:
                stats["refused"] += 1
                return
            with socket.create_connection((ORIGIN, PORT), timeout=10) as upstream:
                self.request.sendall(response)
                stats["connected"] += 1
                sockets = (self.request, upstream)
                deadline = time.monotonic() + 45
                while time.monotonic() < deadline and not self.server.stopping.is_set():
                    for side in select.select(sockets, [], [], .1)[0]:
                        data = side.recv(16384)
                        if not data:
                            return
                        if side is upstream:
                            stats["received"] += len(data)
                            if self.server.cancel:
                                # Hold the first encrypted response while the actual
                                # ACP client asks the agent to stop this prompt.
                                start = time.monotonic()
                                self.server.cancel()
                                while time.monotonic() - start < 5:
                                    try:
                                        if self.request.recv(8192):
                                            continue
                                    except ConnectionResetError:
                                        pass
                                    stats["disconnect_ms"] = round(1000*(time.monotonic() - start), 3)
                                    break
                                return
                            self.request.sendall(data)
                        else:
                            stats["sent"] += len(data)
                            upstream.sendall(data)
                        if stats["sent"] > 1048576 or stats["received"] > 8388608:
                            return
        except (OSError, EOFError):
            return


@contextlib.contextmanager
def serve(scheme, cancel=None):
    if scheme not in ("http", "socks5"):
        raise ValueError("invalid_test_protocol")
    with socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler) as listener:
        listener.scheme = scheme
        listener.cancel = cancel
        listener.stats = dict(connected=0, sent=0, received=0, refused=0, transport=scheme)
        listener.stopping = threading.Event()
        thread = threading.Thread(target=listener.serve_forever, args=(.05,))
        thread.start()
        try:
            yield f"{scheme}://127.0.0.1:{listener.server_address[1]}", listener.stats
        finally:
            listener.stopping.set()
            listener.shutdown()
            thread.join()
