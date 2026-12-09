Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:BaselineRelease = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Release.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$script:BaselinePackageSha = $script:BaselineRelease.windowsPackageSha256
if ($script:BaselinePackageSha -notmatch '^[0-9a-f]{64}$' -or $script:BaselineRelease.binaryCommit -notmatch '^[0-9a-f]{40}$') { throw 'Invalid release receipt' }
function Save-Json($Value, [string]$Path) {
    [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $Value -Depth 80), [Text.UTF8Encoding]::new($false))
}
function Read-Json([string]$Path) { Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json }
function File-Identity([string]$Path) {
    $f = Get-Item -Force -LiteralPath $Path
    if ($f.PSIsContainer -or ($f.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Choose a regular file, not a link' }
    $hash = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    [ordered]@{ path=$f.FullName; bytes=$f.Length; sha256=$hash; modifiedUtc=$f.LastWriteTimeUtc.ToString('o') }
}
function Assert-Package([string]$Path) {
    if ((File-Identity $Path).sha256 -ne $script:BaselinePackageSha) { throw 'Windows package SHA256 mismatch; nothing launched' }
}
function Assert-SafeRoot([string]$Root, [string]$Source) {
    $full = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    $src = [IO.Path]::GetFullPath($Source)
    if ($full.StartsWith('\\') -or $full.Length -lt 8) { throw 'Use a dedicated local test folder' }
    if ($src.StartsWith($full+'\', [StringComparison]::OrdinalIgnoreCase)) { throw 'Original database must be outside the test folder' }
    $path=$full
    while ($path) {
        if ((Test-Path -LiteralPath $path) -and ((Get-Item -Force -LiteralPath $path).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Linked test roots are forbidden' }
        $parent=Split-Path $path -Parent
        if ($parent -eq $path) { break }; $path=$parent
    }
    $full
}
function App-Inventory([string]$App) {
    @((Get-ChildItem -LiteralPath $App -File -Recurse | Sort-Object FullName) | ForEach-Object {
        if ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked application file' }
        @{relative=$_.FullName.Substring($App.TrimEnd('\').Length+1);sha256=(Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()}
    })
}
function Assert-App([string]$App, $Expected) {
    foreach ($f in $Expected) {
        $actual=File-Identity (Join-Path $App $f.relative)
        if ($actual.sha256 -ne $f.sha256) { throw ('Packaged application changed: '+$f.relative) }
    }
}
function Initialize-Snapshot([string]$App) {
    if (-not ('BasairSnapshot' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'SqliteSnapshot.cs') }
    [BasairSnapshot]::Load((Join-Path $App 'sqlite3.dll'))
}
function Library-Identity([string]$Db) {
    $tables = @([BasairSnapshot]::Query($Db,"SELECT name FROM sqlite_master WHERE type='table'") | ForEach-Object { $_['name'] })
    if ('documents' -notin $tables -or 'segments' -notin $tables) { throw 'Not a Basair library' }
    $counts = [ordered]@{}
    foreach ($table in @('documents','segments','ai_indexed','ai_vectors')) {
        $counts[$table] = if ($table -in $tables) { [BasairSnapshot]::Query($Db,"SELECT count(*) AS n FROM $table")[0]['n'] } else { $null }
    }
    $models = if ('ai_indexed' -in $tables) { @([BasairSnapshot]::Query($Db,'SELECT DISTINCT model FROM ai_indexed ORDER BY model') | ForEach-Object { $_['model'] }) } else { @() }
    [ordered]@{ counts=$counts; indexedModelIds=@($models); semanticModelIdExpected='qwen3-embedding-0.6b-q8_0-1024-chunk650-v1' }
}
function New-Observation([string]$Question, [string]$Mode, [string]$Model) {
    [ordered]@{
        schema='basair-ia01-baseline-observation/1'; questionId=$Question; operationMode=$Mode; requestedModel=$Model
        status='unreviewed'; humanReviewer=''; goldApprovedBy=''; actualModelByStage=@(); settingsActual=$null
        evidence=@{retrieved=$null;read=$null;used=$null;source='not measured'}
        concepts=@{covered=@();missed=@();referenceApproved=$false}
        performance=@{loadMs=$null;promptTokensPerSecond=$null;generationTokensPerSecond=$null;stageTimes=@();inferenceMs=$null;source='copy engine diagnostics or measured timestamps; never estimate tokens'}
        checks=@{inventedQuote=$null;missingCitation=$null;misattributedInference=$null;semanticHumanReview=$false}
        scores=@{completeness=$null;fidelity=$null;analysis=$null;citations=$null;language=$null;speed=$null;resources=$null}
        failureReason=''; cancellationResume='not tested'; limitations=@('Process wall time includes user interaction','RAM is sampled working/private memory, not peak allocation','Stage events depend on the source in Release.json; export the existing IA-32 report when available, unknown measurements stay null')
    }
}
function Assert-Compatibility($Proof,[string]$Weights,[string]$Engine) {
    if ($Proof.weightsSha256 -ne $Weights -or $Proof.engineSha256 -ne $Engine -or -not $Proof.humanReviewer) { throw 'Compatibility identity/reviewer mismatch' }
    foreach ($field in @('catalogueArchitectureSupported','templateChecked','tokenizationPassed','shortGenerationPassed')) {
        if ($Proof.$field -isnot [bool] -or $Proof.$field -ne $true) { throw ('Compatibility not demonstrated: '+$field) }
    }
    if (-not $Proof.diagnosticEvidence) { throw 'Compatibility needs a local diagnostic evidence reference' }
}
function Score-Observation($Observation) {
    # Human sidecar to IA-01, not a replacement for EvalLab retrieval metrics.
    $weights = @{ completeness=25; fidelity=25; analysis=20; citations=10; language=10; speed=7; resources=3 }
    foreach ($k in @('inventedQuote','missingCitation','misattributedInference')) {
        if ($Observation.checks.$k -eq $true) { return @{ status='rejected'; weightedScore=$null; reason=$k } }
    }
    if ($Observation.failureReason -or $Observation.status -eq 'failed') { return @{status='rejected';weightedScore=$null;reason='Failed/incomplete answer must not be accepted'} }
    if ($Observation.status -ne 'completed' -or @($Observation.actualModelByStage).Count -eq 0 -or $null -eq $Observation.settingsActual) {
        return @{status='blocked';weightedScore=$null;reason='Completion and actual model/settings evidence required'}
    }
    if (-not $Observation.humanReviewer.Trim() -or -not $Observation.goldApprovedBy.Trim() -or $Observation.checks.semanticHumanReview -isnot [bool] -or -not $Observation.checks.semanticHumanReview -or $Observation.concepts.referenceApproved -isnot [bool] -or -not $Observation.concepts.referenceApproved) {
        return @{ status='blocked'; weightedScore=$null; reason='Named human review and approved reference required' }
    }
    foreach ($k in @('inventedQuote','missingCitation','misattributedInference')) {
        if ($Observation.checks.$k -isnot [bool]) { return @{status='blocked';weightedScore=$null;reason='Safety check unknown'} }
    }
    $total = 0.0
    foreach ($k in $weights.Keys) {
        $v=$Observation.scores.$k
        if ($null -eq $v -or $v -is [bool] -or $v -is [string] -or [double]::IsNaN([double]$v) -or [double]::IsInfinity([double]$v) -or [double]$v -lt 0 -or [double]$v -gt 100) {
            return @{status='blocked';weightedScore=$null;reason="Missing/invalid 0..100 score: $k"}
        }
        $total += [double]$v * $weights[$k] / 100
    }
    @{status='scored_requires_owner_acceptance';weightedScore=[math]::Round($total,2);reason='No automatic acceptance threshold; score is not semantic certification'}
}
