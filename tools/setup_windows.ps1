$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $root
if ($env:OS -ne 'Windows_NT' -or -not [Environment]::Is64BitOperatingSystem) {
    throw 'Windows 10/11 x64 is required.'
}
if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    throw 'Install App Installer (winget) from Microsoft Store, then run SETUP_WINDOWS.bat again.'
}
function Install-Package([string]$id, [string[]]$extra = @()) {
    & winget install --id $id --exact --source winget --accept-package-agreements --accept-source-agreements @extra
    if ($LASTEXITCODE -notin @(0, -1978335189)) {
        throw "Could not install $id (exit $LASTEXITCODE). Install it manually and retry."
    }
}
Write-Host 'Installing Git, Visual Studio C++ build tools, Windows SDK and VC++ runtime. This can take a while and request administrator approval.'
Install-Package 'Git.Git'
Install-Package 'Microsoft.VisualStudio.2022.BuildTools' @('--override', '--wait --passive --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended')
Install-Package 'Microsoft.VCRedist.2015+.x64'
# Refresh PATH after winget so that Git is available in this process.
$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
$git = Get-Command git -ErrorAction SilentlyContinue
if (-not $git) { throw 'Git was installed. Restart Windows, then run SETUP_WINDOWS.bat again.' }
$sdk = Join-Path $root '.flutter-sdk'
if (-not (Test-Path (Join-Path $sdk 'bin\flutter.bat'))) {
    & git clone --depth 1 --branch 3.47.9 https://github.com/flutter/flutter.git $sdk
    if ($LASTEXITCODE -ne 0) { throw 'Could not download Flutter SDK.' }
}
$env:Path = (Join-Path $sdk 'bin') + ';' + $env:Path
& (Join-Path $sdk 'bin\flutter.bat') config --enable-windows-desktop
if ($LASTEXITCODE -ne 0) { throw 'Flutter initialization failed.' }
& (Join-Path $sdk 'bin\flutter.bat') doctor -v
Write-Host 'Setup finished. If doctor reports a pending restart, restart Windows first. Then run BUILD_WINDOWS.bat.' -ForegroundColor Green
