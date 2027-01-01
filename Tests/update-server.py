# The answers of GitHub's release pages, good and bad. Serves FOLDER/NAME/... on a free port
# of this Mac, or of the address given at the end.
import http.server, os, sys, time
folder, address = sys.argv[1:3]
host = sys.argv[3] if len(sys.argv) > 3 else "127.0.0.1"
class Pages(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass
    def answer(self, status, headers=(), body=b""):
        self.send_response(status)
        for name, value in headers: self.send_header(name, value)
        if not any(name == "Content-Length" for name, _ in headers): self.send_header("Content-Length", str(len(body)))
        self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        home, name = f"http://{self.headers['Host']}", self.path.split("/")[1]
        if self.path.endswith("/releases/latest"):
            places = {"good": f"{home}/good/releases/tag/v1.1.0", "elsewhere": "https://example.com/releases/tag/v9.9.9", "none": f"{home}/none/releases"}
            latest = os.path.join(folder, name, "latest")
            if os.path.isfile(latest): places[name] = f"{home}/{name}/releases/tag/v" + open(latest).read().strip()
            # Only for a request which carries nothing else than what every one carries.
            expected = {"host", "accept", "user-agent", "accept-language", "accept-encoding", "connection", "priority"}
            if name == "private" and {key.lower() for key in self.headers} <= expected and self.headers["User-Agent"] == "DeskLink" \
                    and self.headers["Accept-Language"] == "en": places[name] = f"{home}/private/releases/tag/v1.1.0"
            if name in places: self.answer(302, [("Location", places[name])])
            else: self.answer(200 if name == "page" else 404, body=b"v9.9.9")
        elif self.path == "/good/releases/download/v1.1.0/DeskLink-1.1.0.zip": self.answer(302, [("Location", f"{home}/storage")])
        elif self.path == "/storage": self.answer(200, body=b"x" * 300_000)
        elif name == "huge": self.answer(200, [("Content-Length", str(10 ** 12))], b"x" * 200_000); time.sleep(3)
        elif name == "cut": self.answer(200, [("Content-Length", "300000")], b"x" * 1000)
        else:
            file = os.path.join(folder, os.path.normpath(self.path).lstrip("/"))
            if os.path.isfile(file): self.answer(200, body=open(file, "rb").read())
            else: self.answer(404, body=b"Not Found")
server = http.server.ThreadingHTTPServer((host, 0), Pages)
with open(address + ".new", "w") as file: file.write(f"http://{host}:{server.server_port}")
os.rename(address + ".new", address)
server.serve_forever()
