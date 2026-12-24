"""Authenticated, loopback-only Range server. Only the local-import test paths accept whole-file GETs."""
import base64
import zipfile
import json
import sys
import io
import math
import struct
import wave
from urllib.parse import quote
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

BOOK = Path(sys.argv[1]).read_bytes()
VARIANTS = {name: path.read_bytes() for name in ('owner.pdf', 'locked.pdf', 'large.pdf', 'real.pdf')
            if (path := Path(sys.argv[1]).parent / name).exists()}
VARIANT_STATS = {name: {'plain_gets': 0, 'bytes_sent': 0, 'file_size': len(data)} for name, data in VARIANTS.items()}
LARGE_STATS = VARIANT_STATS.get('large.pdf', {'plain_gets': 0, 'bytes_sent': 0, 'file_size': 0})
AUTH = 'Basic ' + base64.b64encode(b'reader:local-test').decode()
STATS = {'plain_gets': 0, 'bytes_sent': 0, 'file_size': len(BOOK)}

AUDIO_PATH = '/audio/' + quote('02 归港.wav')

def sample_wave():
    output = io.BytesIO()
    with wave.open(output, 'wb') as audio:
        audio.setparams((1, 2, 8000, 0, 'NONE', 'none'))
        second = b''.join(struct.pack('<h', int(128 * math.sin(2 * math.pi * 550 * i / 8000))) for i in range(8000))
        audio.writeframes(second * 60)
    return output.getvalue()

AUDIO = sample_wave()
comments = io.BytesIO()
with zipfile.ZipFile(comments, "w", zipfile.ZIP_DEFLATED) as package:
    package.writestr("index.json", json.dumps({"默认卷轴检查": "1", "本目录图片": "1"}))
    package.writestr("chapters/1.json", json.dumps({"1": ["第一页的弹幕", "阅读测试", "滑动继续阅读"]}))
COMMENTS = comments.getvalue()
JSON_COMMENTS = json.dumps({"format": "manga-danmaku", "version": 1, "comic": "默认卷轴检查",
                            "chapters": {"默认卷轴检查": {"1": [
                                "第一页的弹幕", "阅读测试", "滑动继续阅读", "这页的线条很清楚",
                                "小字也要清晰", "长短句并排", "第七行弹幕", "后面的弹幕接着进场"
                            ]}}}).encode()

class Handler(BaseHTTPRequestHandler):
    def do_PROPFIND(self):
        if self.headers.get('Authorization') != AUTH:
            self.send_error(401); return
        if self.path.rstrip('/') == '/comments':
            xml = ('<d:multistatus xmlns:d="DAV:"><d:response><d:href>/comments/sample.zip</d:href>'
                   f'<d:propstat><d:prop><d:resourcetype/><d:getcontentlength>{len(COMMENTS)}</d:getcontentlength>'
                   '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>')
            extra = ('<d:response><d:href>/comments/sample.json</d:href><d:propstat><d:prop><d:resourcetype/>'
                     f'<d:getcontentlength>{len(JSON_COMMENTS)}</d:getcontentlength>'
                     '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>')
            self.reply(207, xml.replace('</d:multistatus>', extra + '</d:multistatus>').encode())
            return
        if self.path.rstrip('/') == '/audio':
            xml = (f'<d:multistatus xmlns:d="DAV:"><d:response><d:href>{AUDIO_PATH}</d:href>'
                   f'<d:propstat><d:prop><d:resourcetype/><d:getcontentlength>{len(AUDIO)}</d:getcontentlength>'
                   '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>')
            self.reply(207, xml.encode())
            return
        xml = ('<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/book.pdf</d:href>'
               '<d:propstat><d:prop><d:resourcetype/><d:getcontentlength>' + str(len(BOOK)) +
               '</d:getcontentlength></d:prop><d:status>HTTP/1.1 200 OK</d:status>'
               '</d:propstat></d:response></d:multistatus>').encode()
        if self.path.rstrip('/') == '/downloads':
            xml = xml.replace(b'/dav/book.pdf', b'/downloads/book.pdf')
            failed = (b'<d:response><d:href>/downloads/unavailable.pdf</d:href><d:propstat>'
                      b'<d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status>'
                      b'</d:propstat></d:response>')
            xml = xml.replace(b'</d:multistatus>', failed + b'</d:multistatus>')
        self.reply(207, xml)

    def do_GET(self):
        if self.path == '/dav/has-real':
            self.reply(200, b'yes' if 'real.pdf' in VARIANTS else b'no'); return
        if self.path == '/dav/stats-large':
            self.reply(200, json.dumps(LARGE_STATS).encode()); return
        if self.path == '/dav/stats':
            self.reply(200, json.dumps(STATS).encode()); return
        if self.headers.get('Authorization') != AUTH or self.path == '/dav/unauthorized.pdf':
            self.send_error(401); return
        if self.path == '/comments/sample.json':
            self.reply(200, JSON_COMMENTS); return
        if self.path == '/comments/sample.zip':
            self.reply(200, COMMENTS); return
        if self.path == '/downloads/unavailable.pdf':
            self.send_error(404); return
        if self.path == '/downloads/book.pdf':
            self.reply(200, BOOK); return
        if self.path == '/downloads/real.pdf' and 'real.pdf' in VARIANTS:
            self.reply(200, VARIANTS['real.pdf']); return
        if self.path == '/audio/stream.wav':
            value = self.headers.get('Range', '')
            if not value.startswith('bytes='):
                self.send_error(400, 'Range required'); return
            start, end = map(int, value[6:].split('-'))
            if not (0 <= start <= end < len(AUDIO)) or end - start >= 262144:
                self.send_error(416); return
            if start + end > 0 and self.headers.get('If-Match') != '"online-check-1"':
                self.send_error(412); return
            self.reply(206, AUDIO[start:end + 1], f'bytes {start}-{end}/{len(AUDIO)}')
            return
        if self.path == AUDIO_PATH:
            self.reply(200, AUDIO)
            return
        if self.path == '/dav/no-range.pdf':
            self.reply(200, b'%PDF-ignored-range'); return
        if self.path == '/dav/changed.pdf' and self.headers.get('If-Match'):
            self.send_error(412); return
        book = VARIANTS.get(self.path.rsplit('/', 1)[-1], BOOK)
        stats = VARIANT_STATS.get(self.path.rsplit('/', 1)[-1], STATS)
        value = self.headers.get('Range', '')
        if not value.startswith('bytes='):
            stats['plain_gets'] += 1
            self.send_error(400, 'Range required'); return
        start, end = map(int, value[6:].split('-'))
        if not (0 <= start <= end < len(book)):
            self.send_error(416); return
        data = book[start:end + 1]
        if self.path == '/dav/truncated.pdf': data = data[:-1]
        stats['bytes_sent'] += len(data)
        self.reply(206, data, f'bytes {start}-{end}/{len(book)}')

    def reply(self, status, data, content_range=None):
        self.send_response(status)
        self.send_header('Content-Type', 'application/xml' if status == 207 else ('audio/wav' if self.path in (AUDIO_PATH, '/audio/stream.wav') else 'application/pdf'))
        self.send_header('Content-Length', str(len(data)))
        self.send_header('ETag', '"online-check-1"')
        if content_range: self.send_header('Content-Range', content_range)
        self.end_headers()
        try: self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError): pass

with ThreadingHTTPServer(('127.0.0.1', int(sys.argv[3]) if len(sys.argv) > 3 else 0), Handler) as server:
    Path(sys.argv[2]).write_text(str(server.server_port))
    server.serve_forever()
