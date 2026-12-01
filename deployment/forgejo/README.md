# Ocean Port domain and Git download banner

The public Git website is https://oceanport.site/ . Its root opens
`/SpaYco/OceanDrive`, with a compact Ocean Drive by SpaYco banner and a direct
Windows download button. `www.oceanport.site` redirects to the primary domain.
The previous VPS hostname redirects while preserving the path, so existing
launcher update URLs and source links continue to work.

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

Push signed source to `main`. The outbound-only local Windows builder builds and
publishes the next release with its ZIP and signed `stable.json`. The support
gateway selects the newest completed signed release automatically. No server
SSH or manual symlink replacement is part of release publication. See
[builder setup](../builder/README.md) and [gateway setup](../support/README.md).

The feed and latest-download aliases use `Cache-Control: no-store`. Versioned
ZIPs can be cached. `/download` supplies an attachment filename so clicking the
banner redirects to the Git release asset, without going through release pages.
The package includes port source and required runtime components, never game
files. Release notes stay accessible beside the primary download button.

Daily server backups already include the custom templates, assets, update feed,
downloads and private service configuration. Operator credentials and backup
archives are intentionally excluded from Git and public release packages.
