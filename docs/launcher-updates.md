# Publishing Ocean Drive updates

Ocean Drive 0.1.3 adds a Play-first dashboard and a portable updater. Graphics
and system settings, file locations, and updates have separate pages; keyboard
and mouse controls, recommendations, credits, and SpaYco's X link remain available.
Existing game settings and runtime defaults are preserved.

## How the updater works

The launcher checks a small HTTPS JSON feed in the background when it opens.
This can be switched off on the Updates page, and does not block Play. Downloads
only start when the player chooses Download & install. They can be canceled.
The game must be closed before installation. A successful installation restarts
the launcher, without automatically starting the game.

The updater checks the download size and SHA-256, rejects unsafe ZIP paths and
symbolic links, then verifies the package's file checksum list and launcher
version. A helper waits for the old launcher to exit, backs up files before
replacing them, and restores them if file installation fails. Settings, saves,
cache, and the selected game directory are outside the update operation.
The install folder must be writable and cannot contain linked update paths.
An interrupted installation due to power loss may require extracting the ZIP again.

The default feed is:

https://oceanport.site/updates/stable.json

The default feed is hosted on the Ocean Drive VPS starting with version 0.1.4.
The canonical feed is now https://oceanport.site/updates/stable.json . The
previous default VPS address redirects there, so installed launchers keep working.
Publish a new feed only after its ZIP is available.
Until then, the launcher explains that the feed is not published. Changing the
feed URL on the Updates page supports GitHub, Bunny, R2, or another HTTPS host.
Starting with 0.1.5, the launcher also requires the publisher's RSA signature.
The private signing key stays on the build PC. A replacement domain must serve
the same signed release paths; changing a URL cannot substitute another package.
Connection failures open a dialog where the player can replace just the domain
and retry, or keep playing. Invalid signatures are rejected.

Download staging and previous-version backups are stored under
`%LOCALAPPDATA%\OceanDrive\updates`. A failure before installation leaves the
installed package unchanged. A failed or canceled download is removed. Successful
updates keep their previous-version backup for manual recovery. Old successful
update folders can be removed when no updater is running and the new build works.

## Publish a release

1. Build a complete portable release with `scripts/package-ocean-drive.ps1`.
   Keep `source/`, Streamline, D3D12, licenses, and `SHA256SUMS.txt` in the ZIP.
2. Upload the final ZIP to the chosen public HTTPS host. Never upload game files
   or the development checkout's `.git`, logs, shader caches, or credentials.
3. Run `scripts/new-update-feed.ps1` with `-ZipPath`, `-PackageUrl`, `-OutputPath`,
   `-SigningKeyPath` (the local DPAPI-protected RSA key), and optionally `-Notes`.
   It reads the version from the launcher inside the ZIP
   and calculates the exact archive hash and byte length.
4. Publish the resulting `stable.json` at the feed address **after** the ZIP is
   available. The JSON can live on Codeberg while the ZIP is hosted elsewhere.
   Use versioned ZIP URLs; replace only the small feed on each release. Give
   the feed a short cache lifetime so users see a new release promptly.
5. In a disposable extracted release, check for the newer version and install it.

The feed schema is `version`, `url`, `sha256`, `size` (bytes), `notes` and `signature`.
The generator never requires an API key. Uploading remains the publisher's step;
the launcher and source contain no hosting credentials.

## Automatic releases and support

The installed local builder polls `main` over HTTPS once a minute. Only commits
signed by a locally pinned key may run build scripts. It builds a complete ZIP,
creates a draft Git release, uploads the ZIP and signed feed, then publishes it.
The gateway automatically switches `/download` and the update feed to the latest
completed signed release. Publication uses restricted outbound SSH. No incoming
port or remote runner is needed on the PC. Public web login, Git pushes and API
writes are disabled. See [builder setup](../deployment/builder/README.md).

The Upload logs button sends a selected, bounded and redacted diagnostic report
only after the player clicks Send logs. The destination follows the update
domain. Reports are private, and storage has a hard 10 GB capacity. When full,
new reports are refused; existing reports are not silently deleted. See
[support service](../deployment/support/README.md).

## Hosting options checked on 1 December 2026

| Host | Cost and limits | Setup |
| --- | --- | --- |
| GitHub Releases | No release bandwidth quota; each asset under 2 GiB. Use a repository for the project and its source. | Create a release, upload the ZIP and feed. No domain or paid cloud account required. |
| Bunny Storage + CDN | CDN has a $1 monthly minimum; delivery starts at $0.01/GB on the standard network in Europe/North America, with region-dependent rates. Storage is billed separately. | One Bunny account, storage zone, and connected pull zone. An included CDN hostname avoids buying a domain. |
| Cloudflare R2 | Standard storage has a 10 GB-month free allowance, free Internet egress, and request allowances; usage beyond allowances is billed. | Account and R2 billing setup, bucket, and a custom domain for production public delivery. The included r2.dev address is rate-limited and intended for development. |
| Codeberg releases | Existing account and repository can host project releases, subject to Codeberg's shared storage quotas. | Least additional setup if continuing on Codeberg. Check account quota before retaining many release ZIPs. |

For minimal setup, use the project's release hosting. For a separate inexpensive
CDN, Bunny is straightforward; R2 becomes attractive when download traffic grows.
At roughly 46 MB per ZIP, 1,000 downloads transfer approximately 46 GB, or about
$0.46 of Bunny standard EU/NA delivery before storage and the monthly minimum.

Sources:
- https://docs.github.com/en/repositories/releasing-projects-on-github/about-releases
- https://bunny.net/pricing/
- https://bunny.net/storage/
- https://developers.cloudflare.com/r2/pricing/
- https://developers.cloudflare.com/r2/buckets/public-buckets/
- https://docs.codeberg.org/getting-started/faq/
- https://blog.codeberg.org/new-storage-limits-on-codeberg-what-you-need-to-know.html
