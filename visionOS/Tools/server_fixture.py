"""Loopback Jellyfin API stub for ServerIntegrationTests. Run with a disposable
SwiftfinFixture-* simulator UDID, then stop with Ctrl-C after the test.
"""

import json
import re
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.parse import parse_qs, urlsplit
from uuid import UUID, uuid4


MOVIE = {"Id": "movie", "Name": "Fixture Movie", "Type": "Movie", "MediaType": "Video"}


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass  # Stream URLs contain the ephemeral fixture token.

    def reply(self, body, content_type="application/json", status=200, headers=None):
        if not isinstance(body, bytes):
            body = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def authorized(self):
        token = self.server.token
        return token and f"Token={token}" in self.headers.get("Authorization", "")

    def do_POST(self):
        path = urlsplit(self.path).path
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        if path == "/Users/AuthenticateByName" and body == {"Username": "fixture", "Pw": ""}:
            self.server.token = uuid4().hex
            self.reply({"User": {"Id": "user", "Name": "fixture"}, "AccessToken": self.server.token})
        elif not self.authorized():
            self.send_error(401)
        elif path == "/Items/movie/PlaybackInfo" and body.get("EnableDirectPlay"):
            self.reply({"PlaySessionId": "play", "MediaSources": [
                {"Id": "movie", "Container": "mp4", "SupportsDirectPlay": True}
            ]})
        elif path == "/Sessions/Logout":
            self.server.token = None
            self.reply(b"", status=204)
        else:
            self.send_error(404)

    def do_GET(self):
        url = urlsplit(self.path)
        query = parse_qs(url.query)
        if url.path == "/swiftfin-fixture":
            self.reply(self.server.marker, "text/plain")
        elif url.path == "/Videos/movie/stream":
            if self.server.token and query.get("ApiKey") == [self.server.token]:
                self.stream()
            else:
                self.send_error(401)
        elif not self.authorized():
            self.send_error(401)
        elif url.path == "/Items" and query.get("searchTerm") == ["Fixture"]:
            self.reply({"Items": [MOVIE], "TotalRecordCount": 1})
        elif url.path == "/Items/movie":
            self.reply(MOVIE)
        else:
            self.send_error(404)

    do_HEAD = do_GET

    def stream(self):
        video = self.server.video
        headers = {"Accept-Ranges": "bytes"}
        request = self.headers.get("Range")
        if not request:
            return self.reply(video, "video/mp4", headers=headers)
        match = re.fullmatch(r"bytes=(\d+)-(\d*)", request)
        if not match:
            return self.send_error(416)
        start = int(match[1])
        end = min(int(match[2] or len(video)), len(video) - 1)
        if start > end:
            return self.send_error(416)
        headers["Content-Range"] = f"bytes {start}-{end}/{len(video)}"
        self.reply(video[start:end + 1], "video/mp4", 206, headers)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: python3 server_fixture.py <disposable simulator UDID>")
    udid = str(UUID(sys.argv[1])).upper()
    with ThreadingHTTPServer(("127.0.0.1", 18796), Fixture) as server:
        server.marker = f"SwiftfinFixture:{udid}".encode()
        server.token = None
        with TemporaryDirectory() as directory:
            movie = Path(directory) / "fixture.mp4"
            subprocess.run([
                "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24",
                "-f", "lavfi", "-i", "sine=frequency=440", "-t", "6", "-c:v", "libx264",
                "-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "+faststart", str(movie)
            ], check=True)
            server.video = movie.read_bytes()
        print(f"Fixture ready for {udid} on 127.0.0.1:18796", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
