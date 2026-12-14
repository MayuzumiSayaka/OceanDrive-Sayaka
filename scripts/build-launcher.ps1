# Build Ocean Drive with the .NET Framework C# compiler supplied with Windows.
param([switch]$Package, [string]$StreamlineDir, [string]$OutputDirectory, [string]$ReleaseVersion, [string]$BuildOutputDirectory)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) { throw 'The .NET Framework C# compiler is missing.' }
$out = if ($BuildOutputDirectory) { [IO.Path]::GetFullPath($BuildOutputDirectory) } else { Join-Path $repo 'target\launcher' }
New-Item -ItemType Directory -Force -Path $out | Out-Null
$exe = Join-Path $out 'OceanDrive.exe'
$resources = @(
    "-resource:$(Join-Path $repo 'launcher\action-catalog.txt'),OceanDrive.ActionCatalog",
    "-resource:$(Join-Path $repo 'launcher\defaults.txt'),OceanDrive.DefaultSettings",
    "-resource:$(Join-Path $repo 'CREDITS.txt'),OceanDrive.Credits",
    "-resource:$(Join-Path $repo 'launcher\update-public-key.txt'),OceanDrive.UpdatePublicKey",
    "-resource:$(Join-Path $repo 'launcher\KeroseneLogo.png'),OceanDrive.KeroseneLogo",
    "-resource:$(Join-Path $repo 'launcher\StopKillingGamesLogo.png'),OceanDrive.StopKillingGamesLogo",
    "-resource:$(Join-Path $repo 'launcher\FreePalestineLogo.png'),OceanDrive.FreePalestineLogo"
)
$versionArgs = @()
$versionSources = @()
if (-not $ReleaseVersion -and (Test-Path -LiteralPath (Join-Path $repo 'BUILD-VERSION.txt'))) { $ReleaseVersion = ([IO.File]::ReadAllText((Join-Path $repo 'BUILD-VERSION.txt'))).Trim() }
if ($ReleaseVersion) {
    if ($ReleaseVersion -notmatch '^\d+\.\d+\.\d+$' -or ([version]$ReleaseVersion).Build -gt 65534) { throw 'ReleaseVersion must have three numeric components below 65535.' }
    $versionFile = Join-Path $out 'ReleaseVersion.cs'
    [IO.File]::WriteAllText($versionFile, "using System.Reflection;`n[assembly: AssemblyVersion(`"$ReleaseVersion.0`")]`n[assembly: AssemblyFileVersion(`"$ReleaseVersion.0`")]`n")
    $versionArgs = @('-define:AUTOMATED_RELEASE')
    $versionSources = @($versionFile)
}
& $csc @resources @versionArgs "-win32icon:$(Join-Path $repo 'launcher\OceanDrive.ico')" -nologo -target:winexe -platform:x64 -optimize+ "-out:$exe" -r:System.dll -r:System.Drawing.dll -r:System.Windows.Forms.dll -r:System.Web.Extensions.dll -r:System.IO.Compression.dll -r:System.IO.Compression.FileSystem.dll (Join-Path $repo 'launcher\Launcher.cs') (Join-Path $repo 'launcher\Shell.cs') (Join-Path $repo 'launcher\IntroSplash.cs') (Join-Path $repo 'launcher\SettingsPage.cs') (Join-Path $repo 'launcher\ControlsPage.cs') (Join-Path $repo 'launcher\Kerosene.cs') (Join-Path $repo 'launcher\TrainerPage.cs') (Join-Path $repo 'launcher\Updates.cs') (Join-Path $repo 'launcher\Support.cs') @versionSources
if ($LASTEXITCODE -ne 0) { throw 'The launcher did not compile.' }
"Built $exe"
if ($Package) {
    & (Join-Path $PSScriptRoot 'package-ocean-drive.ps1') -StreamlineDir $StreamlineDir -OutputDirectory $OutputDirectory
}
