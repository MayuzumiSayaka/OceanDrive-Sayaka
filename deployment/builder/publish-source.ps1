# Publish signed source through SSH; the public Git server accepts reads only.
param([Parameter(Mandatory = $true)][string]$ConfigPath, [Parameter(Mandatory = $true)][string]$Repository, [string]$InstalledAgent)
$ErrorActionPreference = 'Stop'
if (-not $InstalledAgent) { $InstalledAgent = Join-Path (Split-Path -Parent ([IO.Path]::GetFullPath($ConfigPath))) 'watch.ps1' }
if (-not (Test-Path -LiteralPath $InstalledAgent -PathType Leaf)) { throw 'The installed release builder is missing.' }
$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$commit = (& git -C $Repository rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0 -or $commit -notmatch '^[a-f0-9]{40}$') { throw 'Cannot read the source revision.' }
& git -C $Repository -c gpg.format=ssh -c ("gpg.ssh.allowedSignersFile=" + $config.AllowedSigners) verify-commit $commit
if ($LASTEXITCODE -ne 0) { throw 'Only locally trusted signed source can be published.' }
$bundle = Join-Path ([IO.Path]::GetTempPath()) ('ocean-drive-' + [Guid]::NewGuid().ToString('N') + '.bundle')
try {
    & git -C $Repository bundle create $bundle HEAD
    if ($LASTEXITCODE -ne 0) { throw 'Source bundle creation failed.' }
    & $config.PythonExe $config.SshClientScript --config $config.SshConfigPath source $bundle $commit
    if ($LASTEXITCODE -ne 0) { throw 'SSH source publication failed.' }
} finally { if (Test-Path -LiteralPath $bundle) { [IO.File]::Delete($bundle) } }
# Build only after a successful source push, in this console rather than a new window.
& (Get-Process -Id $PID).Path -NoProfile -File $InstalledAgent -ConfigPath $ConfigPath -WaitForLock
if ($LASTEXITCODE -ne 0) { throw 'Source was published, but the release build failed. Review the builder logs.' }
