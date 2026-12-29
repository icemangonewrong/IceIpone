"""Serves the test video like Ice's own local server: ranges, one request per connection. /stall.mkv stops sending
at a quarter of the file until /go is asked for."""
import http.server, os, re, socketserver, sys, threading
D = sys.argv[1]; go = threading.Event()
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        n = self.path.strip("/")
        if n in ("go", "hold"): (go.set if n == "go" else go.clear)(); self.send_response(200); self.send_header("Content-Length", "0"); self.end_headers(); return
        p = os.path.join(D, "a.mkv" if n == "stall.mkv" else n)
        if not os.path.exists(p): self.send_error(404); return
        size = os.path.getsize(p); a, b = 0, size - 1
        m = re.match(r"bytes=(\d+)-(\d*)", self.headers.get("Range", ""))
        if m: a = int(m[1]); b = int(m[2]) if m[2] else b
        self.send_response(206 if m else 200); self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(b - a + 1))
        if m: self.send_header("Content-Range", f"bytes {a}-{b}/{size}")
        self.end_headers()
        with open(p, "rb") as f:
            f.seek(a); left = b - a + 1; pos = a
            while left:
                if n == "stall.mkv" and size // 10 < pos < size * 9 // 10: go.wait()
                d = f.read(min(32768, left))
                try: self.wfile.write(d)
                except OSError: return
                left -= len(d); pos += len(d)
class S(socketserver.ThreadingMixIn, http.server.HTTPServer): daemon_threads = True
S(("127.0.0.1", 8099), H).serve_forever()
