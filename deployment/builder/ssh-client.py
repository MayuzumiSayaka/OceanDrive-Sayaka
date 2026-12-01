"""Outbound SSH-only publication. Credentials and host pins are local operator files."""
import argparse
import hashlib
import json
from pathlib import Path
import shlex
import sys
import uuid

import paramiko


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", required=True)
    parser.add_argument("operation", choices=("source", "release", "status", "check"))
    parser.add_argument("arguments", nargs="*")
    args = parser.parse_args()
    config = json.loads(Path(args.config).read_text(encoding="utf-8-sig"))
    client = paramiko.SSHClient()
    client.load_host_keys(config["known_hosts"])
    client.set_missing_host_key_policy(paramiko.RejectPolicy())
    client.connect(config["host"], port=config.get("port", 22), username=config["username"],
                   key_filename=config["identity"], allow_agent=False, look_for_keys=False,
                   timeout=20, auth_timeout=20,
                   disabled_algorithms={"ciphers": ["aes128-ctr", "aes192-ctr", "aes256-ctr",
                                                   "aes128-cbc", "aes192-cbc", "aes256-cbc", "3des-cbc"]})
    client.get_transport().set_keepalive(15)

    def command(parts, file=None, body=None):
        incoming, output, error = client.exec_command(shlex.join(parts), timeout=600)
        if file:
            with file.open("rb") as stream:
                while data := stream.read(1024 * 1024):
                    incoming.write(data)
        elif body:
            incoming.write(body)
        incoming.flush()
        incoming.channel.shutdown_write()
        result = output.read(65536).decode("utf-8", errors="replace")
        problem = error.read(65536).decode("utf-8", errors="replace")
        code = output.channel.recv_exit_status()
        if code:
            raise RuntimeError(problem.strip() or result.strip() or "SSH publication failed")
        return result.strip()

    def upload(batch, name, value):
        file = Path(value).resolve(strict=True)
        digest = hashlib.sha256()
        with file.open("rb") as stream:
            while data := stream.read(1024 * 1024):
                digest.update(data)
        command(["upload", batch, name, str(file.stat().st_size), digest.hexdigest()], file=file)

    try:
        if args.operation == "check" and not args.arguments:
            print(command(["check"]))
        elif args.operation == "source" and len(args.arguments) == 2:
            bundle, commit = args.arguments
            batch = uuid.uuid4().hex
            upload(batch, "source.bundle", bundle)
            print(command(["source", batch, commit]))
        elif args.operation == "release" and len(args.arguments) == 3:
            package, feed, commit = args.arguments
            batch = uuid.uuid4().hex
            upload(batch, "package.zip", package)
            upload(batch, "stable.json", feed)
            print(command(["release", batch, commit]))
        elif args.operation == "status" and len(args.arguments) == 4:
            commit, state, description, link = args.arguments
            print(command(["status", commit, state], body=json.dumps({"description": description, "target_url": link}).encode()))
        else:
            parser.error("Incorrect arguments for the publication operation")
    finally:
        client.close()


if __name__ == "__main__":
    main()
