#!/usr/bin/env python3
"""Private diagnostic uploads. Stores verified text-only ZIPs; never extracts them."""
import collections
import base64
import datetime
import io
import json
import os
from pathlib import Path
import re
import shutil
import threading
import time
import uuid
import urllib.error
import urllib.request
import urllib.parse
import xml.etree.ElementTree as ET
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from cryptography.hazmat.primitives.asymmetric import rsa, padding
from cryptography.hazmat.primitives import hashes

ROOT = Path(os.environ.get("OCEANDRIVE_LOG_ROOT", "/var/lib/ocean-drive-logs"))
MAX_UPLOAD = 8 * 1024 * 1024
MAX_EXPANDED = 35 * 1024 * 1024
RESERVE = 32 * 1024 * 1024
STORE_LOCK = threading.Lock()
SLOTS = threading.BoundedSemaphore(2)
RATE_LOCK = threading.Lock()
RECENT = collections.OrderedDict()
GLOBAL_RECENT = collections.deque()
RELEASE_LOCK = threading.Lock()
RELEASE_CACHE = {}
DEFAULT_STABLE_VERSION = "0.9.22"


def fetch_json(path, limit=1048576):
    with urllib.request.urlopen("http://127.0.0.1:3000" + path, timeout=15) as response:
        body = response.read(limit + 1)
    if len(body) > limit:
        raise ValueError("Release metadata is too large")
    return json.loads(body)


def stable_tag_commit():
    try:
        tag = fetch_json("/api/v1/repos/SpaYco/OceanDrive/tags/stable", 65536)
        commit = tag.get("commit") or {}
        sha = commit.get("sha")
        return sha if isinstance(sha, str) and re.fullmatch(r"[0-9a-f]{40}", sha) else None
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return None
        raise
    except Exception:
        return None


def latest_release(channel="stable"):
    with RELEASE_LOCK:
        cached = RELEASE_CACHE.get(channel)
        if cached and time.monotonic() - cached[0] < 5 and cached[1]:
            return cached[1]
        key_xml = ET.parse("/opt/ocean-drive-support/update-public-key.txt").getroot()
        public = rsa.RSAPublicNumbers(int.from_bytes(base64.b64decode(key_xml.findtext("Exponent")), "big"),
                                     int.from_bytes(base64.b64decode(key_xml.findtext("Modulus")), "big")).public_key()
        releases = fetch_json("/api/v1/repos/SpaYco/OceanDrive/releases?limit=50")
        candidates = []
        for release in releases:
            if release.get("draft"):
                continue
            if channel == "stable" and release.get("prerelease"):
                continue
            asset = next((a for a in release.get("assets", []) if a.get("name") == "stable.json"), None)
            if not asset:
                continue
            try:
                path = urllib.parse.urlsplit(asset["browser_download_url"]).path
                feed = fetch_json(path, 65536)
                version = tuple(map(int, feed["version"].split(".")))
                if len(version) != 3 or release["tag_name"] != "v" + feed["version"]:
                    continue
                package_path = urllib.parse.urlsplit(feed["url"]).path
                if not package_path.startswith(("/downloads/", "/SpaYco/OceanDrive/releases/download/")):
                    continue
                payload = "\n".join(["OceanDrive release v1", feed["version"], feed["sha256"].lower(), str(feed["size"]),
                                     package_path, (feed.get("notes") or "").replace("\r\n", "\n")]).encode()
                public.verify(base64.b64decode(feed["signature"], validate=True), payload, padding.PKCS1v15(), hashes.SHA256())
                candidates.append((version, feed, package_path, release.get("target_commitish") or ""))
            except Exception:
                continue
        if not candidates:
            raise ValueError("No completed signed release is available")
        chosen = None
        if channel == "stable":
            pinned_commit = stable_tag_commit()
            if pinned_commit:
                tagged = [item for item in candidates if item[3] == pinned_commit]
                if tagged:
                    chosen = max(tagged, key=lambda item: item[0])
            if chosen is None:
                default_matches = [item for item in candidates if item[1]["version"] == DEFAULT_STABLE_VERSION]
                if default_matches:
                    chosen = default_matches[0]
        if chosen is None:
            chosen = max(candidates, key=lambda item: item[0])
        _, feed, path, _ = chosen
        RELEASE_CACHE[channel] = (time.monotonic(), (feed, path))
        return feed, path


def validate_bundle(data):
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        entries = archive.infolist()
        names = [entry.filename for entry in entries]
        if len(names) != len(set(names)) or not 2 <= len(names) <= 3:
            raise ValueError("Invalid log bundle")
        if not {"game.log", "report.txt"}.issubset(names) or set(names) - {"game.log", "prepare.log", "report.txt"}:
            raise ValueError("Only diagnostic text files are accepted")
        total = 0
        for entry in entries:
            if entry.flag_bits & 1 or (entry.external_attr >> 16) & 0xF000 == 0xA000:
                raise ValueError("Encrypted or linked files are not accepted")
            limit = {"game.log": 32 * 1024 * 1024, "prepare.log": 2 * 1024 * 1024, "report.txt": 16384}[entry.filename]
            if entry.file_size > limit:
                raise ValueError("Expanded log is too large")
            with archive.open(entry) as file:
                text = file.read(limit + 1)
            total += len(text)
            if len(text) > limit or total > MAX_EXPANDED or b"\0" in text:
                raise ValueError("Invalid text log")
            text.decode("utf-8")


def reserve_rate(address):
    now = time.monotonic()
    with RATE_LOCK:
        while GLOBAL_RECENT and GLOBAL_RECENT[0] < now - 3600:
            GLOBAL_RECENT.popleft()
        if len(GLOBAL_RECENT) >= 100:
            return False
        while RECENT and next(iter(RECENT.values()))[-1] < now - 3600:
            RECENT.popitem(last=False)
        recent = RECENT.get(address, collections.deque())
        while recent and recent[0] < now - 3600:
            recent.popleft()
        if len(recent) >= 10:
            return False
        recent.append(now)
        RECENT[address] = recent
        RECENT.move_to_end(address)
        GLOBAL_RECENT.append(now)
        return True


def store_report(data):
    with STORE_LOCK:
        if shutil.disk_usage(ROOT).free < len(data) + RESERVE:
            raise OSError(28, "Log storage is full")
        identity = uuid.uuid4().hex
        temporary = ROOT / (identity + ".part")
        final = ROOT / (identity + ".zip")
        try:
            with temporary.open("xb") as file:
                os.chmod(temporary, 0o600)
                file.write(data)
                file.flush()
                os.fsync(file.fileno())
            temporary.replace(final)
        except Exception:
            temporary.unlink(missing_ok=True)
            raise
        return identity


class Handler(BaseHTTPRequestHandler):
    server_version = "OceanDriveSupport"

    def log_message(self, *args):
        # Do not log player IPs, paths, report text or request headers.
        pass

    def reply(self, status, value):
        body = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path in ("/updates/stable.json", "/updates/beta.json", "/download", "/download/beta"):
            try:
                channel = "beta" if self.path in ("/updates/beta.json", "/download/beta") else "stable"
                feed, path = latest_release(channel)
                host = self.headers.get("Host", "")
                if not re.fullmatch(r"[a-zA-Z0-9.-]+(?::[0-9]+)?", host):
                    return self.reply(400, {"error": "Invalid domain"})
                if self.path in ("/download", "/download/beta"):
                    self.send_response(302)
                    self.send_header("Location", "https://" + host + path)
                    self.send_header("Cache-Control", "no-store")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                else:
                    published = dict(feed)
                    published["url"] = "https://" + host + path
                    self.reply(200, published)
            except Exception:
                self.reply(503, {"error": "No completed signed release is available yet"})
            return
        self.reply(405, {"error": "Reports are private; this endpoint only accepts uploads."})

    def do_POST(self):
        self.connection.settimeout(30)
        if self.path != "/api/logs":
            return self.reply(404, {"error": "Not found"})
        if self.headers.get("Transfer-Encoding") or self.headers.get("Content-Type", "").split(";")[0] != "application/zip":
            return self.reply(415, {"error": "Send a diagnostic ZIP"})
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            return self.reply(400, {"error": "Invalid content length"})
        if not 0 < length <= MAX_UPLOAD:
            return self.reply(413, {"error": "Maximum upload is 8 MiB"})
        address = self.headers.get("X-Forwarded-For", self.client_address[0])
        if not reserve_rate(address):
            return self.reply(429, {"error": "Try again in an hour"})
        if not SLOTS.acquire(blocking=False):
            return self.reply(503, {"error": "Upload service is busy"})
        try:
            data = self.rfile.read(length)
            if len(data) != length:
                return self.reply(400, {"error": "Incomplete upload"})
            validate_bundle(data)
            identity = store_report(data)
            self.reply(201, {"id": identity, "bytes": len(data)})
            print(json.dumps({"event": "report_received", "id": identity, "bytes": len(data),
                              "time": datetime.datetime.now(datetime.timezone.utc).isoformat()}), flush=True)
        except (ValueError, UnicodeError, zipfile.BadZipFile, RuntimeError):
            self.reply(400, {"error": "Invalid diagnostic bundle"})
        except OSError as error:
            self.reply(507 if error.errno == 28 else 500, {"error": "Storage unavailable"})
        finally:
            SLOTS.release()


if __name__ == "__main__":
    ROOT.mkdir(parents=True, exist_ok=True, mode=0o700)
    ThreadingHTTPServer(("127.0.0.1", 8081), Handler).serve_forever()
