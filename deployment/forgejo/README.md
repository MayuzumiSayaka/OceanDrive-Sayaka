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
  `oceanport.site` and `ROOT_URL` to `https://oceanport.site/`.

No private configuration, database, passwords or certificates belong in this
source directory. They remain on the VPS and in private operator backups.

After changing templates, restart Forgejo. Validate the Caddy configuration
before reloading it. Template slots come from the installed Forgejo LTS binary;
the Git interface and its own scripts remain intact. The scoped banner uses no
third-party scripts, fonts or image services.

## Publishing the next download

1. Upload a new versioned Windows ZIP under `/srv/ocean-drive/downloads/` and
   verify its SHA-256. Keep previously published archives unchanged.
2. Generate the updater feed with `scripts/new-update-feed.ps1`, using the new
   `https://oceanport.site/downloads/...zip` address.
3. Create a temporary relative symlink to the new ZIP in the downloads folder,
   then rename it over `latest.zip`. This changes the banner's `/download`
   endpoint without editing templates and does not duplicate the archive.
4. Publish the feed to `/srv/ocean-drive/updates/stable.json` by atomic rename.
   Add the matching Git tag and release through the owner account.

The feed and latest-download aliases use `Cache-Control: no-store`. Versioned
ZIPs can be cached. `/download` supplies an attachment filename so clicking the
banner starts a Windows package download, without going through release pages.
The package includes port source and required runtime components, never game
files. Release notes stay accessible beside the primary download button.

Daily server backups already include the custom templates, assets, update feed,
downloads and private service configuration. Operator credentials and backup
archives are intentionally excluded from Git and public release packages.
