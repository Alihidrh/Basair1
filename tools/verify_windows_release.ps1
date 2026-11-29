param(
    [Parameter(Mandatory = $true)][string]$ReleaseDirectory,
    [Parameter(Mandatory = $true)][string]$ArchivePath
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

# Developer packaging check only: never executes/extracts the application.
# Assumes exclusive access to completed build outputs, not an adversarial writer.
function Assert-ReleaseName([string]$Name) {
    if (-not $Name -or $Name.Contains('\') -or $Name -match '[\x00-\x1f\x7f:<>"|?*]' -or $Name.StartsWith('/')) {
        throw 'Unsafe release path'
    }
    foreach ($part in $Name.Split('/')) {
        if (-not $part -or $part -in @('.', '..') -or $part.Trim() -cne $part -or $part.EndsWith('.') -or
            $part -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)') {
            throw 'Unsafe Windows path component'
        }
    }
    $seed = 'data/flutter_assets/assets/initial_data/bootstrap.sqlite.gz'
    if ($Name -cne $seed -and $Name -match '(?i)(\.(gguf|sqlite|db|dill|core)([.\-]|$)|(^|/)core([.\-]|$))') {
        throw 'Weights, databases or compiler diagnostics are not release payloads'
    }
    if ($Name -match '(?i)(^|/)(wineprefix[^/]*|browser[_-]?profiles?|\.git)(/|$)') {
        throw 'Private development profile in release'
    }
}
function Get-StreamHash([IO.Stream]$Stream) {
    $hasher = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($hasher.ComputeHash($Stream)).Replace('-', '').ToLowerInvariant() }
    finally { $hasher.Dispose() }
}
$release = Get-Item -LiteralPath $ReleaseDirectory -Force
$archiveFile = Get-Item -LiteralPath $ArchivePath -Force
if (-not $release.PSIsContainer -or $archiveFile.PSIsContainer -or
    ($release.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
    ($archiveFile.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'Expected a real release directory and archive, not a link'
}
$files = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
$allNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$queue = [Collections.Generic.Queue[string]]::new()
$queue.Enqueue($release.FullName)
while ($queue.Count -gt 0) {
    foreach ($item in Get-ChildItem -LiteralPath $queue.Dequeue() -Force) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Release links are forbidden' }
        $name = $item.FullName.Substring($release.FullName.TrimEnd([IO.Path]::DirectorySeparatorChar).Length + 1).Replace('\', '/')
        Assert-ReleaseName $name
        if (-not $allNames.Add($name) -or $allNames.Count -gt 100000) { throw 'Duplicate or excessive release paths' }
        if ($item.PSIsContainer) { $queue.Enqueue($item.FullName); continue }
        if ($item.Length -eq 0) { throw 'Empty release file' }
        $files.Add($name, $item)
    }
}
$required = @('Basair.exe', 'flutter_windows.dll', 'data/app.so', 'data/icudtl.dat',
    'msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll',
    'data/flutter_assets/assets/initial_data/bootstrap.sqlite.gz')
foreach ($name in $required) {
    if (-not $files.ContainsKey($name)) { throw "Missing application component: $name" }
}
$seedName = $required[-1]
$sourceSeed = Join-Path (Join-Path $PSScriptRoot '..') 'assets/initial_data/bootstrap.sqlite.gz'
if ((Get-FileHash -LiteralPath $files[$seedName].FullName -Algorithm SHA256).Hash -cne
    (Get-FileHash -LiteralPath $sourceSeed -Algorithm SHA256).Hash) { throw 'Bootstrap differs from source asset' }

$seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$seenFiles = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$zip = [IO.Compression.ZipFile]::OpenRead($archiveFile.FullName)
try {
    if ($zip.Entries.Count -gt 100000) { throw 'Excessive ZIP entries' }
    foreach ($entry in $zip.Entries) {
        $isDirectory = $entry.FullName.EndsWith('/')
        $name = if ($isDirectory) { $entry.FullName.Substring(0, $entry.FullName.Length - 1) } else { $entry.FullName }
        Assert-ReleaseName $name
        if (-not $seen.Add($name)) { throw 'Duplicate ZIP path, including Windows case aliases' }
        $unixType = ($entry.ExternalAttributes -shr 16) -band 0xF000
        if ($unixType -eq 0xA000 -or ($entry.ExternalAttributes -band 0x400)) { throw 'ZIP links are forbidden' }
        if ($isDirectory) {
            if ($entry.Length -ne 0 -or -not $allNames.Contains($name) -or $files.ContainsKey($name)) {
                throw 'Unexpected ZIP directory'
            }
            continue
        }
        if (-not $files.ContainsKey($name) -or $entry.Length -ne $files[$name].Length) {
            throw 'ZIP and release file sets or sizes differ'
        }
        $stream = $entry.Open()
        try { $hash = Get-StreamHash $stream } finally { $stream.Dispose() }
        $expected = (Get-FileHash -LiteralPath $files[$name].FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($hash -cne $expected) { throw 'ZIP bytes differ from release file' }
        [void]$seenFiles.Add($name)
    }
    if ($seenFiles.Count -ne $files.Count) { throw 'ZIP omits release files' }
} finally { $zip.Dispose() }
[pscustomobject]@{
    archive_sha256 = (Get-FileHash -LiteralPath $archiveFile.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    release_file_count = $files.Count
    zip_matches_release_every_file = $true
    bootstrap_matches_source = $true
    application_smoke_test_completed = $false
}
