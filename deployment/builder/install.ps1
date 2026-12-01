# Register a current-user task. No inbound service, listening port or PC password.
param([Parameter(Mandatory = $true)][string]$ConfigPath, [Parameter(Mandatory = $true)][string]$InstalledAgent)
$ErrorActionPreference = 'Stop'
$fallback = (Get-Command pwsh -ErrorAction Stop).Source
$configLiteral = $ConfigPath.Replace("'", "''")
$agentLiteral = $InstalledAgent.Replace("'", "''")
$fallbackLiteral = $fallback.Replace("'", "''")
$command = '$package = Get-AppxPackage -Name OpenAI.CodexPrimaryRuntime* | Sort-Object Version -Descending | Select-Object -First 1; ' +
    '$runtime = if ($package) { Join-Path $package.InstallLocation ''dependencies\native\powershell\pwsh.exe'' } else { ''' + $fallbackLiteral + ''' }; ' +
    '& $runtime -NoProfile -File ''' + $agentLiteral + ''' -ConfigPath ''' + $configLiteral + ''''
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
$action = New-ScheduledTaskAction -Execute (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') -Argument ('-NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand ' + $encoded)
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1)
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 4) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
$principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
Register-ScheduledTask -TaskName 'Ocean Drive automatic releases' -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description 'Read-only HTTPS fetches; publication through restricted outbound SSH. Builds locally signed main commits. No PR jobs or inbound access.' -Force | Out-Null
Write-Output 'Registered the current-user release builder. It checks for signed pushes every minute while this Windows account is signed in.'
