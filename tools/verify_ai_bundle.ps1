param([string]$Root = (Join-Path (Split-Path $PSScriptRoot -Parent) 'ai'))
$ErrorActionPreference = 'Stop'
$Root = [IO.Path]::GetFullPath($Root)
$manifestPath = Join-Path $Root 'BUNDLE_MANIFEST.json'
if (!(Test-Path -LiteralPath $manifestPath)) { throw "AI manifest missing: $manifestPath" }
$manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
$index = 0
foreach ($entry in $manifest.files) {
    $index++
    $file = [IO.Path]::GetFullPath((Join-Path $Root $entry.path))
    if (!$file.StartsWith($Root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { throw 'Unsafe manifest path' }
    Write-Progress -Activity 'Verify offline AI files' -Status $entry.path -PercentComplete (100 * $index / $manifest.files.Count)
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing file: $file" }
    if ((Get-Item -LiteralPath $file).Length -ne $entry.size) { throw "Incomplete file: $file" }
    $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($hash -ne $entry.sha256) { throw "SHA256 mismatch: $file" }
}
Write-Progress -Activity 'Verify offline AI files' -Completed
Write-Host 'All offline AI files verified. No network was used.' -ForegroundColor Green
