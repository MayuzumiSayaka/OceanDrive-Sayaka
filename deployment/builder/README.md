# Local automatic releases

The Windows PC initiates every connection: read-only public Git over HTTPS and
publication over host-pinned SSH. The VPS has no PC login, private key, callback port or remote
execution access. No pull-request workflows or server-supplied commands are run.

The fixed local watcher fetches `main`, verifies each new commit against a signing
key pinned locally, then checks out and builds that exact signed tree. An unsigned
commit fails without running its build scripts. The signing private keys never
leave the PC. The restricted SSH publishing key permits only bounded artifact
uploads, signed source publication, releases and build statuses. It cannot open
a shell, allocate a terminal or forward ports. Git commit signing protects against a compromised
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
draft release through SSH, uploads the ZIP and signed `stable.json`, then publishes it. Failed
builds do not replace the last working release. The next push can fix a failed
build; `-RetryFailed` retries the most recent failed source revision manually.

The VPS's release gateway discovers completed signed releases through Forgejo's
local public API. This automatically updates the website's `/download` button and
`/updates/stable.json` without another deployment step.
Both the gateway and launcher verify the publisher signature. The signature binds
version, path, size, hash and notes, while allowing the same paths on a new domain.

## Operator setup

Keep the watcher, SSH key/config and host pins, DPAPI-protected release key, and Git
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

## SSH-only publication

`ssh-client.py` requires Python and Paramiko. Its private JSON config contains
`host`, `port`, `username`, `identity` and `known_hosts`. Unknown host keys are
rejected. The builder config contains `PythonExe`, `SshClientScript` and
`SshConfigPath`; the installed scripts and credentials live outside the checkout.

The server installs `ssh-gate.py` root-owned at
`/usr/local/sbin/ocean-drive-ssh-gate`. A dedicated `oceandrive-publish` account
has a root-owned authorized-keys file with the `restrict` key option. Its sshd
Match block requires public-key authentication, disables forwarding, terminals
and user startup files, and forces `sudo -n /usr/local/sbin/ocean-drive-ssh-gate`.
The sole sudoers rule permits this exact command without arguments and preserves
only `SSH_ORIGINAL_COMMAND`. The gate parses a small command allowlist; it never
passes the original command to a shell.

The gate verifies source commit signatures against
`/etc/ocean-drive/allowed-signers`, and verifies release signatures, hashes and
sizes before publication. Temporary artifacts stay root-private under
`/var/lib/ocean-drive-publisher` and are removed after success. The internal
repository-limited token in `/etc/ocean-drive/publisher-token` is root-readable
only. It is used solely against Forgejo on loopback; no public API writes or PC
copy of that token are required. Published releases are immutable.

Publish signed source with `publish-source.ps1 -ConfigPath <private builder config>
-Repository <sanitized public checkout>`. It sends a Git bundle through SSH;
ordinary HTTPS Git pushes are disabled. The local watcher then notices the new
revision through its read-only fetch and builds/publishes the release over SSH.
Never pass the development checkout containing private Git history.
