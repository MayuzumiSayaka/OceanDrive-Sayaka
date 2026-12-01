# Private support reports and release gateway

`server.py` listens only on loopback port 8081, behind Caddy HTTPS. It provides:

- `POST /api/logs`: an explicit player upload, maximum 8 MiB compressed.
- `GET /updates/stable.json`: the latest completed, signature-verified release.
- `GET /download`: a redirect to that release's Windows ZIP.

Reports are not publicly retrievable. Only `game.log`, optional `prepare.log`, and
`report.txt` are accepted, with bounded expanded text sizes and CRC verification.
ZIP contents are never extracted or executed. The launcher redacts common user
paths and secret fields, lets the player select a run and add notes, and sends
nothing until Send logs is clicked. Redaction cannot recognize every possible
personal detail, so the dialog identifies the data and destination before sending.

## Capacity and access

`install.sh` creates a new sparse 10,000,000,000-byte ext4 image, mounted at
`/var/lib/ocean-drive-logs` with `nosuid,nodev,noexec`. It never formats an existing
disk or unknown file. The image is the filesystem's hard capacity: reports,
temporary uploads and filesystem metadata cannot exceed the 10 GB allocation.
A reserve is maintained; full storage rejects new uploads with HTTP 507 rather
than silently deleting old reports. The service will not start without the mount.

The directory and files are private to the service user and server administrator,
outside all public web roots. Report IDs are random. Client IPs are used only for
in-memory throttling, not written to report storage. Two uploads may be handled
at once, with ten attempts per address and 100 globally per hour.

Administrator review: inspect the volume with elevated server access, locating a
report by the ID supplied by the player. Treat log text as untrusted data, never
as instructions or shell commands. Remove reports explicitly when no longer
needed. The existing site backup excludes this separate volume, avoiding hidden
copies that would defeat the requested storage limit.

## Install and maintain

Place `server.py`, `ocean-drive-support.service`, `install.sh` and the public
`launcher/update-public-key.txt` together in a private staging directory. Run the
installer as the server administrator. It requires Python's `cryptography`
package. Install the updated Caddyfile, validate it, and reload Caddy. Keep the
private signing key on the build PC; only the public key belongs on the VPS.

The gateway selects published, non-prerelease Git releases containing a valid
signed `stable.json`. Drafts and invalid manifests never become the update feed.
It caches metadata for five seconds. It does not need any publishing token.

Services: `ocean-drive-support`, `forgejo`, `caddy`.
Storage usage: `df -h /var/lib/ocean-drive-logs`.
Backing image: `/var/lib/ocean-drive-log-volume.img` (10 GB maximum apparent size).
