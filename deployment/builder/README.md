# Local automatic releases

The Windows PC initiates every connection: public Git over HTTPS and the Forgejo
release API over HTTPS. The VPS has no PC login, SSH key, callback port or remote
execution access. No pull-request workflows or server-supplied commands are run.

The fixed local watcher fetches `main`, verifies each new commit against a signing
key pinned locally, then checks out and builds that exact signed tree. An unsigned
commit fails without running its build scripts. The signing private keys never
leave the PC; the publishing token is restricted to this repository and encrypted
for the current Windows user. Git commit signing protects against a compromised
Git server substituting build scripts. This is not an operating-system sandbox;
code the owner intentionally signs is trusted to run during the build.

The task runs once a minute while the account is signed in. It uses below-normal
priority and four Cargo jobs. The PC can be locked, but must be on, awake and
online. Pushes wait in Git history until it returns. No additional build-hosting
subscription is needed.

## Publication

Each verified revision gets a new three-part version. The matching launcher
assembly version is generated during compilation; `source/BUILD-VERSION.txt`
records how to reproduce it. The ZIP includes source, Streamline, D3D12, notices
and checksums, never game files or local configuration. The builder creates a
draft release, uploads the ZIP and signed `stable.json`, then publishes it. Failed
builds do not replace the last working release. The next push can fix a failed
build; `-RetryFailed` retries the most recent failed source revision manually.

The VPS's release gateway discovers completed signed releases through Forgejo's
local public API. This automatically updates the website's `/download` button and
`/updates/stable.json`, without SSH or a separate server-deployment credential.
Both the gateway and launcher verify the publisher signature. The signature binds
version, path, size, hash and notes, while allowing the same paths on a new domain.

## Operator setup

Keep the watcher, config, DPAPI-protected token and release key, and the Git
allowed-signers file outside Git. Point the config at the independent builder
workspace and licensed NVIDIA/Microsoft runtimes. `install.ps1` registers the
current-user task; it never stores a Windows password or requires elevation.
Configure commit signing in the publishing checkout so ordinary local commits
are signed automatically. Another PC needs its public signing key explicitly
added to the local allowlist before its commits can trigger builds.

Task: `Ocean Drive automatic releases`. Build transcripts and state live in the
configured builder workspace. Review failures there; they are never included in
public packages. Updating the local watcher or resetting a rewritten history is
an explicit operator action, not something instructed by the remote Git server.
