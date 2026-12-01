# Release builds

Official releases are built from signed source revisions. Each completed build
includes the Windows launcher, runtime, corresponding source, required runtime
components, licenses and checksums. Game files, local settings and caches are
never included.

Release packages and update manifests are signed. The website download and
launcher feed select the latest completed release. Failed builds do not replace
the last working version; published archives remain unchanged.

Build versions are recorded in `source/BUILD-VERSION.txt`. See
[packaging and updates](../../docs/launcher-updates.md) for the public package
format. Deployment configuration and operator instructions are maintained
privately and are not part of the user-facing website.
