# Ocean Drive website

The public website is https://oceanport.site/ . Its homepage opens the Ocean Drive
repository, with a Windows download button, Source ZIP link and release notes.
Visitors can browse source, clone the repository and download releases.
Accounts and public changes are unavailable.

## Appearance

Repository pages, source views, diffs, Markdown and releases use Ocean Drive's
dark surfaces and pink accents. The branded header replaces the global
navigation. Source clone controls and downloads remain available on desktop
and mobile. Existing VPS-hostname links redirect to the main domain.

Custom templates are in `templates/custom/`; visual assets are in `assets/`.
The custom stylesheet extends the native dark theme and preserves syntax
highlighting, semantic diff colors and visible keyboard focus.

## Downloads

The Windows download button and launcher update feed use the latest completed,
signature-verified release. Packages include source and required runtimes,
never game files. Published release archives remain unchanged.

Private configuration, credentials, certificates, operator documentation and
backups are not part of this repository. Deployment details should not appear
in public pages, error messages, commit descriptions or release notes.
