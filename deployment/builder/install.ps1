# Install the fixed local builder and retire the old polling task.
param([Parameter(Mandatory = $true)][string]$ConfigPath, [Parameter(Mandatory = $true)][string]$InstalledAgent)
$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) { throw 'The private builder config is missing.' }
$source = Join-Path $PSScriptRoot 'watch.ps1'
if ([IO.Path]::GetFullPath($source) -eq [IO.Path]::GetFullPath($InstalledAgent)) { throw 'Install the builder outside the source checkout.' }
Copy-Item -LiteralPath $source -Destination $InstalledAgent -Force
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'publish-source.ps1') -Destination (Join-Path (Split-Path -Parent $InstalledAgent) 'publish-source.ps1') -Force
$task = Get-ScheduledTask -TaskName 'Ocean Drive automatic releases' -ErrorAction SilentlyContinue
if ($task) { Unregister-ScheduledTask -InputObject $task -Confirm:$false }
Write-Output 'Installed push-triggered releases and removed the polling task. Publish source with the installed publish-source.ps1; it builds immediately after a successful push.'
