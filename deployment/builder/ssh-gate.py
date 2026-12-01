#!/usr/bin/python3
"""Root-owned forced SSH command. No shell, arbitrary paths, or external API writes."""
import base64
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import uuid
import xml.etree.ElementTree as ET

from cryptography.hazmat.primitives.asymmetric import rsa, padding
from cryptography.hazmat.primitives import hashes

ROOT = Path("/var/lib/ocean-drive-publisher")
REPO = "/api/v1/repos/SpaYco/OceanDrive"


def valid(value, pattern):
    if not re.fullmatch(pattern, value):
        raise ValueError("Invalid publication argument")
    return value


def token():
    return Path("/etc/ocean-drive/publisher-token").read_text().strip()


def api(method, path, value=None):
    body = json.dumps(value).encode() if value is not None else None
    request = urllib.request.Request("http://127.0.0.1:3000" + REPO + path, data=body, method=method,
                                     headers={"Authorization": "token " + token(), "Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=60) as response:
        data = response.read(1048576)
        return json.loads(data) if data else None


def attach(release, path, name):
    boundary = "OceanDrive" + uuid.uuid4().hex
    prefix = ('--' + boundary + '\r\nContent-Disposition: form-data; name="attachment"; filename="' + name +
              '"\r\nContent-Type: application/octet-stream\r\n\r\n').encode()
    suffix = ("\r\n--" + boundary + "--\r\n").encode()
    connection = http.client.HTTPConnection("127.0.0.1", 3000, timeout=300)
    try:
        connection.putrequest("POST", REPO + "/releases/" + str(release) + "/assets?name=" + urllib.parse.quote(name))
        connection.putheader("Authorization", "token " + token())
        connection.putheader("Content-Type", "multipart/form-data; boundary=" + boundary)
        connection.putheader("Content-Length", str(len(prefix) + path.stat().st_size + len(suffix)))
        connection.endheaders()
        connection.send(prefix)
        with path.open("rb") as stream:
            while data := stream.read(1024 * 1024):
                connection.send(data)
        connection.send(suffix)
        response = connection.getresponse()
        body = response.read(65536)
        if response.status != 201:
            raise RuntimeError("Local release attachment failed: HTTP " + str(response.status))
        return json.loads(body)
    finally:
        connection.close()


def git(*args):
    result = subprocess.run(["git", "-c", "core.hooksPath=", *args], capture_output=True, text=True, check=True)
    return result.stdout.strip()


def batch(value):
    return ROOT / valid(value, r"[a-f0-9]{32}")


def upload(args):
    identity, name, size, digest = args
    directory = batch(identity)
    if name not in ("source.bundle", "package.zip", "stable.json"):
        raise ValueError("Only publication artifacts are accepted")
    size = int(size)
    maximum = {"source.bundle": 64 * 1024 * 1024, "package.zip": 512 * 1024 * 1024, "stable.json": 65536}[name]
    if not 0 < size <= maximum:
        raise ValueError("Artifact size is outside publication limits")
    valid(digest, r"[a-f0-9]{64}")
    directory.mkdir(mode=0o700, exist_ok=True)
    temporary = directory / (name + ".part")
    h = hashlib.sha256()
    try:
        with temporary.open("xb") as stream:
            os.chmod(temporary, 0o600)
            remaining = size
            while remaining:
                data = sys.stdin.buffer.read(min(1024 * 1024, remaining))
                if not data:
                    raise ValueError("Truncated SSH upload")
                stream.write(data)
                h.update(data)
                remaining -= len(data)
            if sys.stdin.buffer.read(1) or h.hexdigest() != digest:
                raise ValueError("SSH upload hash or size mismatch")
            stream.flush()
            os.fsync(stream.fileno())
        temporary.rename(directory / name)
    finally:
        temporary.unlink(missing_ok=True)
    print("Artifact received")


def publish_source(identity, commit):
    directory = batch(identity)
    valid(commit, r"[a-f0-9]{40}")
    bundle = directory / "source.bundle"
    with tempfile.TemporaryDirectory(prefix="source-", dir=ROOT) as temporary:
        git("init", "--bare", temporary)
        git("-C", temporary, "fetch", str(bundle), "HEAD")
        if git("-C", temporary, "rev-parse", "FETCH_HEAD") != commit:
            raise ValueError("Source bundle revision mismatch")
        git("-C", temporary, "-c", "gpg.format=ssh", "-c",
            "gpg.ssh.allowedSignersFile=/etc/ocean-drive/allowed-signers", "verify-commit", commit)
        env = dict(os.environ)
        credential = base64.b64encode(("OceanDriveBuilder:" + token()).encode()).decode()
        env.update(GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="http.extraHeader",
                   GIT_CONFIG_VALUE_0="Authorization: Basic " + credential, GIT_TERMINAL_PROMPT="0")
        subprocess.run(["git", "-C", temporary, "-c", "core.hooksPath=", "push",
                        "http://127.0.0.1:3000/SpaYco/OceanDrive.git", commit + ":refs/heads/main"],
                       env=env, capture_output=True, check=True)
    bundle.unlink()
    directory.rmdir()
    print("Published signed source " + commit)


def publish_release(identity, commit):
    directory = batch(identity)
    valid(commit, r"[a-f0-9]{40}")
    feed = json.loads((directory / "stable.json").read_text())
    version = valid(feed["version"], r"[0-9]+\.[0-9]+\.[0-9]+")
    name = "OceanDrive-" + version + "-by-SpaYco-windows-x64.zip"
    path = "/SpaYco/OceanDrive/releases/download/v" + version + "/" + name
    if urllib.parse.urlsplit(feed["url"]).path != path:
        raise ValueError("Unexpected release path")
    key = ET.parse("/opt/ocean-drive-support/update-public-key.txt").getroot()
    public = rsa.RSAPublicNumbers(int.from_bytes(base64.b64decode(key.findtext("Exponent")), "big"),
                                 int.from_bytes(base64.b64decode(key.findtext("Modulus")), "big")).public_key()
    payload = "\n".join(["OceanDrive release v1", version, feed["sha256"].lower(), str(feed["size"]),
                         path, (feed.get("notes") or "").replace("\r\n", "\n")]).encode()
    public.verify(base64.b64decode(feed["signature"], validate=True), payload, padding.PKCS1v15(), hashes.SHA256())
    package = directory / "package.zip"
    h = hashlib.sha256()
    with package.open("rb") as stream:
        while data := stream.read(1024 * 1024):
            h.update(data)
    if package.stat().st_size != feed["size"] or h.hexdigest() != feed["sha256"].lower():
        raise ValueError("Signed package size or hash mismatch")
    api("GET", "/git/commits/" + commit)
    try:
        release = api("GET", "/releases/tags/v" + version)
    except urllib.error.HTTPError as error:
        if error.code != 404:
            raise
        release = api("POST", "/releases", {"tag_name": "v" + version, "target_commitish": commit,
                      "name": "Ocean Drive " + version, "draft": True, "prerelease": False,
                      "body": "Built from signed source " + commit + ". Published through SSH. Includes source and runtimes; no game files."})
    if release["target_commitish"] != commit:
        raise ValueError("Existing release belongs to another source revision")
    if release["draft"]:
        for file, filename in [(package, name), (directory / "stable.json", "stable.json")]:
            existing = next((a for a in release.get("assets", []) if a["name"] == filename), None)
            if existing:
                # A failed transfer may leave a draft asset; replace only unpublished assets.
                api("DELETE", "/releases/" + str(release["id"]) + "/assets/" + str(existing["id"]))
            attach(release["id"], file, filename)
        release = api("PATCH", "/releases/" + str(release["id"]), {"draft": False})
    else:
        existing = next((a for a in release.get("assets", []) if a["name"] == "stable.json"), None)
        if not existing:
            raise ValueError("Published release has no signed manifest")
        with urllib.request.urlopen("http://127.0.0.1:3000" + urllib.parse.urlsplit(existing["browser_download_url"]).path, timeout=30) as response:
            if json.load(response) != feed:
                raise ValueError("Published release is immutable and differs from this build")
    package.unlink()
    (directory / "stable.json").unlink()
    directory.rmdir()
    print("Published " + release["html_url"])


def main():
    args = shlex.split(os.environ.get("SSH_ORIGINAL_COMMAND", ""))
    if args == ["check"]:
        print("Ocean Drive SSH publisher ready; shell and forwarding disabled")
    elif len(args) == 5 and args[0] == "upload":
        upload(args[1:])
    elif len(args) == 3 and args[0] == "source":
        publish_source(*args[1:])
    elif len(args) == 3 and args[0] == "release":
        publish_release(*args[1:])
    elif len(args) == 3 and args[0] == "status":
        valid(args[1], r"[a-f0-9]{40}")
        valid(args[2], r"pending|success|failure")
        value = json.loads(sys.stdin.buffer.read(4097))
        link = str(value.get("target_url", ""))
        if not link.startswith("https://oceanport.site/SpaYco/OceanDrive/"):
            raise ValueError("Invalid status link")
        api("POST", "/statuses/" + args[1], {"state": args[2], "context": "Ocean Drive / Windows release",
            "description": str(value.get("description", ""))[:140], "target_url": link})
        print("Build status updated through SSH")
    else:
        raise ValueError("Only source, release, status and bounded artifact uploads are permitted")


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        # Never expose credentials, environment or subprocess arguments in errors.
        print("Publication failed: " + type(error).__name__, file=sys.stderr)
        sys.exit(1)
