$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $root
if ($env:OS -ne 'Windows_NT' -or -not [Environment]::Is64BitOperatingSystem) {
    throw 'Build on Windows 10/11 x64. Cross-compiling Windows from Linux is not supported by Flutter.'
}
$localFlutter = Join-Path $root '.flutter-sdk\bin\flutter.bat'
if (Test-Path $localFlutter) {
    $flutter = $localFlutter
} else {
    $command = Get-Command flutter -ErrorAction SilentlyContinue
    if (-not $command) { throw 'Run SETUP_WINDOWS.bat first, then restart Windows if requested.' }
    $flutter = $command.Source
}
function Invoke-Flutter([string[]]$Arguments) {
    & $flutter @Arguments
    if ($LASTEXITCODE -ne 0) { throw "flutter $($Arguments -join ' ') failed (exit $LASTEXITCODE)" }
}
Write-Host 'Checking Windows build toolchain...' -ForegroundColor Cyan
Invoke-Flutter -Arguments @('doctor', '-v')
if (-not (Test-Path (Join-Path $root 'windows\runner\main.cpp'))) {
    Invoke-Flutter -Arguments @('create', '--platforms=windows', '--project-name', 'albaynat_true_rebuild', '--no-pub', '.')
}
Invoke-Flutter -Arguments @('pub', 'get', '--enforce-lockfile')
Invoke-Flutter -Arguments @('analyze', 'lib', 'test', '--no-pub')
Invoke-Flutter -Arguments @('test', '--no-pub', '--concurrency=1')
$sourceCommit = ((& git rev-parse HEAD) -join '').Trim()
if ($LASTEXITCODE -ne 0 -or $sourceCommit -notmatch '^[0-9a-f]{40}$') { throw 'Cannot bind binary to source commit' }
Invoke-Flutter -Arguments @('build', 'windows', '--release', '--no-pub', "--dart-define=BASAIR_SOURCE_COMMIT=$sourceCommit")
$release = Join-Path $root 'build\windows\x64\runner\Release'
foreach ($required in @('Basair.exe', 'flutter_windows.dll', 'data\app.so', 'data\icudtl.dat', 'data\flutter_assets\assets\initial_data\bootstrap.sqlite.gz')) {
    if (-not (Test-Path (Join-Path $release $required))) { throw "Missing release component: $required" }
}
# Ship app-local MSVC runtime DLLs; users should not need Visual Studio to run the app.
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
if (-not (Test-Path $vswhere)) { throw 'Visual Studio Installer/vswhere not found. Run SETUP_WINDOWS.bat.' }
$vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $vs) { throw 'Visual Studio C++ workload not found. Run SETUP_WINDOWS.bat.' }
$crt = Get-ChildItem (Join-Path $vs 'VC\Redist\MSVC\*\x64\Microsoft.VC*.CRT') -Directory |
    Sort-Object FullName -Descending | Select-Object -First 1
if (-not $crt) { throw 'Redistributable MSVC runtime DLLs were not found.' }
Copy-Item (Join-Path $crt.FullName '*.dll') $release -Force
foreach ($dll in @('msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll')) {
    if (-not (Test-Path (Join-Path $release $dll))) { throw "Missing runtime dependency: $dll" }
}
$outDir = Join-Path $root 'Releases'
New-Item -ItemType Directory -Path $outDir -Force | Out-Null
$zip = Join-Path $outDir 'Basair_Windows_x64.zip'
$verificationPath = Join-Path $outDir 'windows-package-verification.json'
# Never leave a previous checksum/verification beside a newly rejected ZIP.
Remove-Item -LiteralPath "$zip.sha256", $verificationPath -Force -ErrorAction SilentlyContinue
Compress-Archive -Path (Join-Path $release '*') -DestinationPath $zip -Force
$verification = & (Join-Path $PSScriptRoot 'verify_windows_release.ps1') -ReleaseDirectory $release -ArchivePath $zip
$verification | ConvertTo-Json -Depth 4 | Set-Content -Encoding utf8 $verificationPath
$hash = $verification.archive_sha256
[IO.File]::WriteAllText("$zip.sha256", "$hash  Basair_Windows_x64.zip`n")
Write-Host "Package verified (application smoke test still required): $zip" -ForegroundColor Green
Write-Host 'Extract the WHOLE ZIP, then run Basair.exe. Do not distribute the EXE alone.' -ForegroundColor Yellow
