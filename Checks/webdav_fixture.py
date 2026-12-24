"""Loopback-only WebDAV server for the application connection check."""
import base64
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

BOOK = b"comic fixture\n"
AUTH = "Basic " + base64.b64encode(b"reader:local-test").decode("ascii")
LISTING = f"""<?xml version="1.0" encoding="utf-8"?>
<d:multistatus xmlns:d="DAV:">
  <d:response>
    <d:href>/dav/book.pdf</d:href>
    <d:propstat>
      <d:prop><d:resourcetype/><d:getcontentlength>{len(BOOK)}</d:getcontentlength></d:prop>
      <d:status>HTTP/1.1 200 OK</d:status>
    </d:propstat>
  </d:response>
</d:multistatus>""".encode("utf-8")


class Handler(BaseHTTPRequestHandler):
    def do_PROPFIND(self):
        if self.path != "/dav/" or self.headers.get("Depth") != "1":
            self.send_error(404)
            return
        self.respond(207, LISTING, "application/xml")

    def do_GET(self):
        if self.path != "/dav/book.pdf":
            self.send_error(404)
            return
        self.respond(200, BOOK, "application/pdf")

    def respond(self, status, payload, content_type):
        if self.headers.get("Authorization") != AUTH:
            self.send_error(401)
            return
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


with HTTPServer(("127.0.0.1", 0), Handler) as server:
    Path(sys.argv[1]).write_text(str(server.server_port))
    server.serve_forever()
