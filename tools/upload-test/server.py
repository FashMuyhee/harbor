#!/usr/bin/env python3
"""Fake store upload endpoints for tools/upload-test (localhost only).

/part/<name>?mode=ok|drop-once|crawl-once   App Store-style part PUTs
/start  /session                             Google's resumable protocol;
                                             the second chunk drops once.
GET /parts/<name>, GET /session-data         what arrived, for checking.
"""
import http.server, socketserver, sys, time, re, urllib.parse

parts, attempts = {}, {}
session = bytearray()
session_drops = 0

class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass

    def reply(self, code, body=b"", headers=None):
        self.send_response(code)
        for k, v in (headers or {}).items(): self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def read_body(self, crawl=False):
        n = int(self.headers.get("Content-Length", 0))
        if not crawl: return self.rfile.read(n)
        data = b""
        while len(data) < n:          # ~4 KB/s: the watchdog should give up
            chunk = self.rfile.read(min(1024, n - len(data)))
            if not chunk: break
            data += chunk; time.sleep(0.25)
        return data

    def drop(self):
        self.rfile.read(64 << 10)      # take a little, then hang up
        self.connection.shutdown(2); self.connection.close()
        self.close_connection = True

    def do_GET(self):
        if self.path.startswith("/parts/"):
            self.reply(200, bytes(parts.get(self.path[7:], b"")))
        elif self.path == "/session-data":
            self.reply(200, bytes(session))
        else:
            self.reply(404)

    def do_POST(self):
        global session
        if self.path == "/start":
            session = bytearray()
            self.reply(200, headers={"Location": f"http://127.0.0.1:{PORT}/session"})
        else:
            self.reply(404)

    def do_PUT(self):
        global session_drops
        u = urllib.parse.urlparse(self.path)
        if u.path.startswith("/part/"):
            name = u.path[6:]
            mode = urllib.parse.parse_qs(u.query).get("mode", ["ok"])[0]
            attempts[name] = attempts.get(name, 0) + 1
            first = attempts[name] == 1
            if mode == "drop-once" and first: return self.drop()
            if mode == "crawl-once" and first:
                self.read_body(crawl=True); return
            parts[name] = self.read_body(); self.reply(200)
        elif u.path == "/session":
            cr = self.headers.get("Content-Range", "")
            m = re.match(r"bytes (\d+)-(\d+)/(\d+)", cr)
            total = int(cr.rsplit("/", 1)[1])
            if m:
                start = int(m.group(1))
                if start > 0 and session_drops == 0:      # second chunk: hang up once
                    session_drops += 1
                    return self.drop()
                body = self.read_body()
                if start != len(session):
                    return self.reply(400, b'{"error":{"message":"bad offset"}}')
                session.extend(body)
            else:
                self.read_body()                           # status query
            if len(session) >= total:
                return self.reply(200, b'{"versionCode": 99}', {"Content-Type": "application/json"})
            hdr = {"Range": f"bytes=0-{len(session) - 1}"} if session else {}
            self.reply(308, headers=hdr)
        else:
            self.reply(404)

class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

PORT = int(sys.argv[1])
S(("127.0.0.1", PORT), H).serve_forever()
