# Ocean Port domain and Git download banner

The public Git website is https://oceanport.site/ . Its root opens
`/SpaYco/OceanDrive`, with a compact Ocean Drive by SpaYco banner and a direct
Windows download button. `www.oceanport.site` redirects to the primary domain.
The previous VPS hostname redirects while preserving the path, so existing
launcher update URLs and source links continue to work.

The repository, source viewer, diffs and releases share the Ocean Drive dark/pink
palette. The global Explore/Help/Sign in bar is replaced by the branded header.
Visitors can clone the HTTPS repository or use the Source ZIP link; public Git
uploads remain disabled. Keep Forgejo's `[ui]` `DEFAULT_THEME` and `THEMES` set to
`forgejo-dark`; the custom stylesheet supplies the Ocean Drive palette.

## Files on the VPS

- `Caddyfile` goes to `/etc/caddy/Caddyfile`.
- `templates/custom/*.tmpl` go to `/var/lib/forgejo/custom/templates/custom/`.
- `assets/*` go to `/srv/ocean-drive/assets/ocean-drive/`.
- Forgejo's private `/etc/forgejo/app.ini` sets `DOMAIN` and `SSH_DOMAIN` to
  `oceanport.site`, `ROOT_URL` to `https://oceanport.site/`, and `LANDING_PAGE`
  to `/SpaYco/OceanDrive`.

No private configuration, database, passwords or certificates belong in this
source directory. They remain on the VPS and in private operator backups.

After changing templates, restart Forgejo. Validate the Caddy configuration
before reloading it. Template slots come from the installed Forgejo LTS binary;
the Git interface and its own scripts remain intact. The scoped banner uses no
third-party scripts, fonts or image services.

## Publishing the next download

Publish signed source to `main` through the restricted SSH publisher. The local Windows builder builds and
publishes the next release with its ZIP and signed `stable.json`. The support
gateway selects the newest completed signed release automatically. No manual
symlink replacement is needed. Releases are uploaded over SSH. See
[builder setup](../builder/README.md) and [gateway setup](../support/README.md).

The feed and latest-download aliases use `Cache-Control: no-store`. Versioned
ZIPs can be cached. `/download` supplies an attachment filename so clicking the
banner redirects to the Git release asset, without going through release pages.
The package includes port source and required runtime components, never game
files. Release notes stay accessible beside the primary download button.

Daily server backups already include the custom templates, assets, update feed,
downloads and private service configuration. Operator credentials and backup
archives are intentionally excluded from Git and public release packages.

## Public read-only mode

Caddy allows anonymous repository/source/API reads and Smart-HTTP fetches only.
The Git `upload-pack` POST is a download operation; `receive-pack` and all web/API
writes are blocked. Login, registration, admin and account endpoints return 403.
Authorization and Cookie headers are stripped before forwarding, and session
cookies are not returned. The public UI omits sign-in links. Diagnostic log
uploads have their own separately bounded support endpoint.

Forgejo also disables internal/password/OpenID/OAuth/reverse-proxy sign-in,
registration, query-string token authentication, Forgejo Git SSH, Actions and
package uploads. Its HTTP listener is loopback-only. Existing public API tokens
were revoked; the replacement publication credential is server-local and used
only through the forced-command SSH publisher. System administrator SSH remains
available independently of Forgejo. Read-only mode does not remove the need for
OS, SSH, Forgejo and Caddy security updates.
