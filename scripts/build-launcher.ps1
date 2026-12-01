# Build Ocean Drive with the .NET Framework C# compiler supplied with Windows.
param([switch]$Package, [string]$StreamlineDir, [string]$OutputDirectory)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) { throw 'The .NET Framework C# compiler is missing.' }
$out = Join-Path $repo 'target\launcher'
New-Item -ItemType Directory -Force -Path $out | Out-Null
$exe = Join-Path $out 'OceanDrive.exe'
$resources = @(
    "-resource:$(Join-Path $repo 'launcher\action-catalog.txt'),OceanDrive.ActionCatalog",
    "-resource:$(Join-Path $repo 'launcher\defaults.txt'),OceanDrive.DefaultSettings",
    "-resource:$(Join-Path $repo 'CREDITS.txt'),OceanDrive.Credits"
)
& $csc @resources "-win32icon:$(Join-Path $repo 'launcher\OceanDrive.ico')" -nologo -target:winexe -platform:x64 -optimize+ "-out:$exe" -r:System.dll -r:System.Drawing.dll -r:System.Windows.Forms.dll -r:System.Web.Extensions.dll -r:System.IO.Compression.dll -r:System.IO.Compression.FileSystem.dll (Join-Path $repo 'launcher\Launcher.cs') (Join-Path $repo 'launcher\Updates.cs')
if ($LASTEXITCODE -ne 0) { throw 'The launcher did not compile.' }
"Built $exe"
if ($Package) {
    & (Join-Path $PSScriptRoot 'package-ocean-drive.ps1') -StreamlineDir $StreamlineDir -OutputDirectory $OutputDirectory
}
