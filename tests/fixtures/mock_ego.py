#!/usr/bin/env python3
"""Minimal stand-in for extensions.gnome.org, for tests (127.0.0.1 only).

    mock_ego.py PORT CATALOG.json

CATALOG maps uuid -> {"version": N, "shell": ["46"], "kind": KIND}, re-read on every
request so a test can change it between runs. KIND builds the served zip:
  good        valid extension (metadata.json + extension.js + a GSettings schema)
  traversal   contains ../escape.txt
  symlink     contains a symlink entry
  wronguuid   metadata.json names a different uuid
  notzip      garbage bytes
Unknown uuid -> 404, like the real site.
"""
import io
import json
import sys
import urllib.parse
import zipfile
from http.server import BaseHTTPRequestHandler, HTTPServer

PORT, CATALOG = int(sys.argv[1]), sys.argv[2]
SCHEMA = """<?xml version="1.0" encoding="UTF-8"?>
<schemalist><schema id="org.example.mock" path="/org/example/mock/">
<key name="enabled" type="b"><default>true</default></key></schema></schemalist>
"""


def build_zip(uuid, entry):
    kind = entry.get("kind", "good")
    if kind == "notzip":
        return b"this is not a zip"
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        meta = {"uuid": "someone-else@example" if kind == "wronguuid" else uuid,
                "name": uuid, "version": entry["version"], "shell-version": entry.get("shell", ["46"])}
        z.writestr("metadata.json", json.dumps(meta))
        z.writestr("extension.js", f"// mock {uuid} v{entry['version']}\n")
        z.writestr("schemas/org.example.mock.gschema.xml", SCHEMA)
        if kind == "traversal":
            z.writestr("../escape.txt", "escaped")
        if kind == "symlink":
            info = zipfile.ZipInfo("link")
            info.external_attr = (0o120777 << 16)
            z.writestr(info, "/etc/passwd")
    return buf.getvalue()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, code, body, ctype):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        q = urllib.parse.parse_qs(url.query)
        catalog = json.load(open(CATALOG))
        if url.path == "/extension-info/":
            uuid, shell = q.get("uuid", [""])[0], q.get("shell_version", [""])[0]
            e = catalog.get(uuid)
            if not e or shell not in e.get("shell", ["46"]):
                return self.send(404, b'{"detail": "Not found"}', "application/json")
            body = {"uuid": uuid, "version": e["version"],
                    "download_url": f"/download-extension/{uuid}.shell-extension.zip?version_tag={e['version']}"}
            return self.send(200, json.dumps(body).encode(), "application/json")
        if url.path.startswith("/download-extension/"):
            uuid = url.path[len("/download-extension/"):].removesuffix(".shell-extension.zip")
            e = catalog.get(uuid)
            if not e:
                return self.send(404, b"", "text/plain")
            return self.send(200, build_zip(uuid, e), "application/zip")
        self.send(404, b"", "text/plain")


HTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
