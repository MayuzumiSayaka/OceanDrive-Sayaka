# Publish signed source through SSH; the public Git server accepts reads only.
param([Parameter(Mandatory = $true)][string]$ConfigPath, [Parameter(Mandatory = $true)][string]$Repository)
$ErrorActionPreference = 'Stop'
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
