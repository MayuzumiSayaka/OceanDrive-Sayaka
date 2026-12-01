# Generate the public updater feed after the final release ZIP is built.
param(
    [Parameter(Mandatory = $true)][string]$ZipPath,
    [Parameter(Mandatory = $true)][string]$PackageUrl,
    [Parameter(Mandatory = $true)][string]$OutputPath,
    [Parameter(Mandatory = $true)][string]$SigningKeyPath,
    [string]$Notes = ''
)
$ErrorActionPreference = 'Stop'
$url = [uri]$PackageUrl
if (-not $url.IsAbsoluteUri -or $url.Scheme -ne 'https' -or $url.UserInfo) { throw 'PackageUrl must be a public HTTPS URL without credentials.' }
$zip = Get-Item -LiteralPath $ZipPath
if ($zip.Length -le 0 -or $zip.Length -gt 512MB) { throw 'The release ZIP must be between 1 byte and 512 MB.' }
Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [IO.Compression.ZipFile]::OpenRead($zip.FullName)
try {
    $entry = $archive.GetEntry('OceanDrive.exe')
    if (-not $entry) { throw 'The ZIP must contain OceanDrive.exe at its root.' }
    $stream = $entry.Open()
    $temporary = [IO.Path]::GetTempFileName()
    try {
        if ($entry.Length -gt 16MB) { throw 'Unexpected launcher size.' }
        $output = [IO.File]::OpenWrite($temporary)
        try { $stream.CopyTo($output) } finally { $output.Dispose() }
        $version = ([version][Diagnostics.FileVersionInfo]::GetVersionInfo($temporary).FileVersion).ToString(3)
    } finally { $stream.Dispose(); [IO.File]::Delete($temporary) }
} finally { $archive.Dispose() }
$feed = [ordered]@{
    version = $version
    url = $url.AbsoluteUri
    sha256 = (Get-FileHash -LiteralPath $zip.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    size = $zip.Length
    notes = $Notes
}
Add-Type -AssemblyName System.Security
$keyBytes = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($SigningKeyPath), $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
$rsa = New-Object Security.Cryptography.RSACryptoServiceProvider
$rsa.PersistKeyInCsp = $false
try {
    $rsa.FromXmlString([Text.Encoding]::UTF8.GetString($keyBytes))
    $payload = [string]::Join("`n", @('OceanDrive release v1', $feed.version, $feed.sha256, [string]$feed.size, $url.AbsolutePath, $Notes.Replace("`r`n", "`n")))
    $feed.signature = [Convert]::ToBase64String($rsa.SignData([Text.Encoding]::UTF8.GetBytes($payload), [Security.Cryptography.CryptoConfig]::MapNameToOID('SHA256')))
} finally { $rsa.Dispose(); [Array]::Clear($keyBytes, 0, $keyBytes.Length) }
$output = [IO.Path]::GetFullPath($OutputPath)
[IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($output)) | Out-Null
[IO.File]::WriteAllText($output, ($feed | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
"Created $output for Ocean Drive $version"
