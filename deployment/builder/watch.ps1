# One outbound-only build run. Installed outside the checkout; invoked after source publication.
param([Parameter(Mandatory = $true)][string]$ConfigPath, [switch]$Once, [switch]$RetryFailed, [switch]$WaitForLock)
$ErrorActionPreference = 'Stop'
$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$root = [IO.Path]::GetFullPath($config.WorkDirectory)
[IO.Directory]::CreateDirectory($root) | Out-Null
$lock = $null
while (-not $lock) {
    try { $lock = [IO.File]::Open((Join-Path $root 'builder.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
    catch [IO.IOException] {
        if (-not $WaitForLock) { exit 0 }
        Start-Sleep -Seconds 1
    }
}
$transcript = $false
function Set-BuildStatus([string]$Revision, [string]$Status, [string]$Description, [string]$Link) {
    try {
        & $config.PythonExe $config.SshClientScript --config $config.SshConfigPath status $Revision $Status $Description $Link
        if ($LASTEXITCODE -ne 0) { throw 'SSH status update failed.' }
    } catch { Write-Output 'Could not update the website build-status indicator.' }
}
try {
    [Diagnostics.Process]::GetCurrentProcess().PriorityClass = 'BelowNormal'
    $logDir = Join-Path $root 'logs'
    [IO.Directory]::CreateDirectory($logDir) | Out-Null
    Start-Transcript -LiteralPath (Join-Path $logDir ('build-' + (Get-Date -Format yyyyMMdd-HHmmss) + '.log')) | Out-Null
    $transcript = $true
    $env:PATH = $config.CargoBin + ';' + $env:PATH
    $env:CARGO_BUILD_JOBS = '4'
    $env:GIT_TERMINAL_PROMPT = '0'
    $env:GIT_CONFIG_NOSYSTEM = '1'
    $repo = Join-Path $root 'repo'
    if (-not (Test-Path -LiteralPath (Join-Path $repo '.git'))) {
        & git -c core.hooksPath= clone --no-checkout $config.Repository $repo
        if ($LASTEXITCODE -ne 0) { throw 'Public Git clone failed.' }
    }
    & git -C $repo -c core.hooksPath= fetch origin '+refs/heads/main:refs/remotes/origin/main'
    if ($LASTEXITCODE -ne 0) { throw 'Could not fetch main over HTTPS.' }
    $statePath = Join-Path $root 'state.json'
    $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
    if ($RetryFailed -and $state.LastFailureParent) { $state.LastCommit = $state.LastFailureParent }
    $activeCommit = ''
    $head = (& git -C $repo rev-parse refs/remotes/origin/main).Trim()
    if ($head -eq $state.LastCommit) { return }
    & git -C $repo merge-base --is-ancestor $state.LastCommit $head
    if ($LASTEXITCODE -ne 0) { throw 'Main history changed. Review the new history before resetting the local build baseline.' }
    $commits = @(& git -C $repo rev-list --reverse ($state.LastCommit + '..' + $head))
    foreach ($commit in $commits) {
        $previousCommit = $state.LastCommit; $activeCommit = $commit
        if ($commit -notmatch '^[a-f0-9]{40,64}$') { throw 'Invalid source revision.' }
        & git -C $repo -c gpg.format=ssh -c ("gpg.ssh.allowedSignersFile=" + $config.AllowedSigners) verify-commit $commit
        if ($LASTEXITCODE -ne 0) { throw "Commit $commit is not signed by a locally trusted key. No build scripts were run." }
        Set-BuildStatus $commit 'pending' 'Verified source; Windows release building locally.' ($config.Site + '/SpaYco/OceanDrive/commit/' + $commit)
        & git -C $repo -c core.hooksPath= checkout --detach $commit
        if ($LASTEXITCODE -ne 0) { throw 'Could not select the verified source revision.' }
        $version = if ($state.PendingCommit -eq $commit) { $state.PendingVersion } else {
            $previous = [version]$state.LastVersion
            '{0}.{1}.{2}' -f $previous.Major, $previous.Minor, ($previous.Build + 1)
        }
        if (([version]$version).Build -gt 65534) { throw 'Version range exhausted; set a new minor release baseline.' }
        $state.PendingCommit = $commit; $state.PendingVersion = $version
        $state | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding utf8
        # Native Visual C++ environment; captured values are applied, never printed.
        $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
        $visualStudio = (& $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath).Trim()
        if (-not $visualStudio) { throw 'Visual Studio C++ build tools are missing.' }
        $dev = Join-Path $visualStudio 'Common7\Tools\VsDevCmd.bat'
        $variables = & $env:ComSpec /d /s /c ('call "' + $dev + '" -no_logo -arch=x64 -host_arch=x64 >nul && set')
        if ($LASTEXITCODE -ne 0) { throw 'Visual C++ environment initialization failed.' }
        foreach ($line in $variables) { if ($line -match '^([^=]+)=(.*)$') { [Environment]::SetEnvironmentVariable($matches[1],$matches[2],'Process') } }
        $agility = Join-Path $repo 'target\agility-runtime\D3D12'
        [IO.Directory]::CreateDirectory($agility) | Out-Null
        Copy-Item -LiteralPath (Join-Path $config.AgilityDirectory 'D3D12Core.dll'),(Join-Path $config.AgilityDirectory 'LICENSE.txt') -Destination $agility -Force
        $output = Join-Path $root ('releases\' + $version + '-' + $commit.Substring(0,12))
        $name = "OceanDrive-$version-by-SpaYco-windows-x64"
        $zip = Join-Path $output ($name + '.zip')
        if (-not (Test-Path -LiteralPath $zip)) {
            & (Join-Path $repo 'scripts\package-ocean-drive.ps1') -StreamlineDir $config.StreamlineDirectory -OutputDirectory $output -ReleaseVersion $version -SourceRevision $commit
        }
        $feed = Join-Path $output 'stable.json'
        $url = $config.Site.TrimEnd('/') + '/SpaYco/OceanDrive/releases/download/v' + $version + '/' + $name + '.zip'
        & (Join-Path $repo 'scripts\new-update-feed.ps1') -ZipPath $zip -PackageUrl $url -OutputPath $feed -SigningKeyPath $config.ReleaseSigningKey -Notes ("Automatic build from signed commit " + $commit + '. Includes source and required runtimes; no game files.')
        # Transfer artifacts through a restricted, host-pinned SSH connection.
        & $config.PythonExe $config.SshClientScript --config $config.SshConfigPath release $zip $feed $commit
        if ($LASTEXITCODE -ne 0) { throw 'SSH release publication failed.' }
        $releaseUrl = $config.Site.TrimEnd('/') + '/SpaYco/OceanDrive/releases/tag/v' + $version
        Set-BuildStatus $commit 'success' ('Published Ocean Drive ' + $version) $releaseUrl
        $state.LastCommit = $commit; $state.LastVersion = $version; $state.PendingCommit = ''; $state.PendingVersion = ''; $state.LastFailureParent = ''
        $state | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding utf8
    }
} catch {
    if ($activeCommit -and $state) {
        Set-BuildStatus $activeCommit 'failure' 'Release failed; the last working release is unchanged.' ($config.Site + '/SpaYco/OceanDrive/commit/' + $activeCommit)
        $state.LastFailureParent = $previousCommit
        $state.LastCommit = $activeCommit
        if ($state.PendingCommit -eq $activeCommit -and $state.PendingVersion) { $state.LastVersion = $state.PendingVersion }
        $state | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding utf8
    }
    Write-Output ('BUILD FAILED: ' + $_.Exception.Message)
    exit 1
} finally {
    if ($transcript) { Stop-Transcript | Out-Null }
    if ($lock) { $lock.Dispose() }
}
