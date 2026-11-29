$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$verifier = Join-Path $root 'tools/verify_windows_release.ps1'
$lab = Join-Path $root ('build/release-verifier-' + [guid]::NewGuid().ToString('N'))
$tree = Join-Path $lab 'release'
$archive = Join-Path $lab 'release.zip'
$results = [Collections.Generic.List[object]]::new()
function Put-File([string]$Name, [string]$Value) {
    $path = Join-Path $tree $Name
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    [IO.File]::WriteAllText($path, $Value)
}
function Reset-Fixture {
    if (Test-Path -LiteralPath $tree) { Remove-Item -LiteralPath $tree -Recurse -Force }
    foreach ($name in @('Basair.exe', 'flutter_windows.dll', 'data/app.so', 'data/icudtl.dat',
        'msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll', 'data/flutter_assets/Arabic.txt')) {
        Put-File $name ('synthetic-only-' + $name)
    }
    $seed = 'data/flutter_assets/assets/initial_data/bootstrap.sqlite.gz'
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName((Join-Path $tree $seed)))
    Copy-Item -LiteralPath (Join-Path $root ('assets/initial_data/bootstrap.sqlite.gz')) -Destination (Join-Path $tree $seed)
}
function Make-Zip {
    if (Test-Path -LiteralPath $archive) { Remove-Item -LiteralPath $archive -Force }
    [IO.Compression.ZipFile]::CreateFromDirectory($tree, $archive)
}
function Change-Zip([string]$Name, [string]$Value, [bool]$Delete = $false, [int]$Attributes = 0) {
    $zip = [IO.Compression.ZipFile]::Open($archive, [IO.Compression.ZipArchiveMode]::Update)
    try {
        if ($Delete) { $zip.GetEntry($Name).Delete(); return }
        $entry = $zip.CreateEntry($Name)
        $entry.ExternalAttributes = $Attributes
        $writer = [IO.StreamWriter]::new($entry.Open())
        try { $writer.Write($Value) } finally { $writer.Dispose() }
    } finally { $zip.Dispose() }
}
function Check([string]$Name, [scriptblock]$Mutate, [string]$ExpectedError = '') {
    Reset-Fixture
    Make-Zip
    & $Mutate
    $errorMessage = $null
    try { $result = & $verifier -ReleaseDirectory $tree -ArchivePath $archive }
    catch { $errorMessage = $_.Exception.Message }
    if ($ExpectedError) {
        if (-not $errorMessage -or $errorMessage -notlike $ExpectedError) {
            throw "${Name}: expected '$ExpectedError', got '$errorMessage'"
        }
    } else {
        if ($errorMessage) { throw "${Name}: unexpected error '$errorMessage'" }
        if (-not $result.zip_matches_release_every_file -or $result.application_smoke_test_completed) {
            throw "${Name}: incorrect verification flags"
        }
    }
    $results.Add([pscustomobject]@{ name = $Name; passed = $true; expected_rejection = [bool]$ExpectedError })
    Write-Host "PASS $Name"
}
try {
    Check 'valid synthetic package, not an executable smoke test' {}
    Check 'valid explicit ZIP directory' { Change-Zip 'data/' '' }
    Check 'PowerShell Compress-Archive output' {
        Remove-Item -LiteralPath $archive -Force
        Compress-Archive -Path (Join-Path $tree '*') -DestinationPath $archive
    }
    Check 'missing application AOT' { Remove-Item -LiteralPath (Join-Path $tree 'data/app.so'); Make-Zip } 'Missing application component*'
    Check 'empty required binary' { Put-File 'Basair.exe' ''; Make-Zip } 'Empty release file'
    Check 'altered bootstrap' { Put-File 'data/flutter_assets/assets/initial_data/bootstrap.sqlite.gz' 'not the seed'; Make-Zip } 'Bootstrap differs*'
    Check 'missing ZIP file' { Change-Zip 'Basair.exe' '' $true } 'ZIP omits release files'
    Check 'same length different ZIP bytes' {
        $z = [IO.Compression.ZipFile]::Open($archive, [IO.Compression.ZipArchiveMode]::Update)
        try { $length = $z.GetEntry('Basair.exe').Length; $z.GetEntry('Basair.exe').Delete() } finally { $z.Dispose() }
        Change-Zip 'Basair.exe' ('x' * $length)
    } 'ZIP bytes differ*'
    Check 'extra ZIP file' { Change-Zip 'extra.txt' 'extra' } 'ZIP and release file sets*'
    Check 'duplicate ZIP path' { Change-Zip 'Basair.exe' 'duplicate' } 'Duplicate ZIP path*'
    Check 'case alias ZIP path' { Change-Zip 'BASAIR.EXE' 'alias' } 'Duplicate ZIP path*'
    Check 'parent traversal' { Change-Zip '../escape.txt' 'no extraction' } 'Unsafe Windows path component'
    Check 'absolute path' { Change-Zip '/escape.txt' 'no extraction' } 'Unsafe release path'
    Check 'backslash path' { Change-Zip 'data\escape.txt' 'no extraction' } 'Unsafe release path'
    Check 'alternate data stream' { Change-Zip 'Basair.exe:secret' 'ads' } 'Unsafe release path'
    Check 'device alias' { Change-Zip 'data/CON.txt' 'device' } 'Unsafe Windows path component'
    Check 'trailing dot' { Change-Zip 'data/name.' 'alias' } 'Unsafe Windows path component'
    Check 'ZIP unix symlink' { Change-Zip 'link' 'Basair.exe' $false -Attributes (-1610612736) } 'ZIP links are forbidden'
    Check 'forbidden model weight' { Put-File 'model.gguf' 'synthetic'; Make-Zip } 'Weights, databases*'
    Check 'compressed user database' { Put-File 'user.sqlite.gz' 'synthetic'; Make-Zip } 'Weights, databases*'
    Check 'private Wine profile' { Put-File 'wineprefix/user.txt' 'synthetic'; Make-Zip } 'Private development profile*'
    Check 'unexpected ZIP directory' { Change-Zip 'extra/' '' } 'Unexpected ZIP directory'
    Check 'invalid ZIP bytes' { [IO.File]::WriteAllText($archive, 'not a zip') } '*'
    # A Windows junction needs no symlink privilege. Linux tests the symlink branch;
    # neither result alone certifies the other platform's filesystem semantics.
    Check 'release reparse link' {
        if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
            New-Item -ItemType Junction -Path (Join-Path $tree 'link') -Target (Join-Path $tree 'data') | Out-Null
        } else {
            New-Item -ItemType SymbolicLink -Path (Join-Path $tree 'link') -Target (Join-Path $tree 'data') | Out-Null
        }
    } 'Release links are forbidden'
    [pscustomobject]@{ passed = $results.Count; results = $results; synthetic_only = $true;
        application_build_performed = $false; native_windows_certified = $false } | ConvertTo-Json -Depth 5
} finally {
    if (Test-Path -LiteralPath $lab) { Remove-Item -LiteralPath $lab -Recurse -Force }
}
