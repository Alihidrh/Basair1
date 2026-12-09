param([ValidateSet('Menu','Prepare','Run','Export')][string]$Action='Menu',
      [string]$Root=(Join-Path $env:LOCALAPPDATA 'BasairBaseline'), [string]$Database='',
      [string]$Package='',
      [string]$Jais='', [string]$Lfm='', [string]$Engine='', [switch]$IncludePrivateResults)
. (Join-Path $PSScriptRoot 'Common.ps1')
if (-not $Package) { $Package=Join-Path $PSScriptRoot $script:BaselineRelease.packageFile }
Add-Type -AssemblyName System.Windows.Forms
function Pick-File([string]$Title, [string]$Filter) {
    $dialog=[Windows.Forms.OpenFileDialog]::new(); $dialog.Title=$Title; $dialog.Filter=$Filter
    try { if ($dialog.ShowDialog() -ne [Windows.Forms.DialogResult]::OK) { throw 'Cancelled; no changes' }; $dialog.FileName } finally { $dialog.Dispose() }
}
function Prepare-Test {
    if (-not [Environment]::Is64BitProcess) { throw 'Run 64-bit Windows PowerShell' }
    if (Get-Process -Name Basair,albaynat_true_rebuild -ErrorAction SilentlyContinue) { throw 'Close the original Basair first, then prepare the snapshot' }
    if (-not $Database) { $script:Database=Pick-File 'Choose existing Basair library (basair.sqlite)' 'SQLite|*.sqlite;*.db|All|*.*' }
    $source=File-Identity $Database
    $script:Root=Assert-SafeRoot $Root $source.path
    if (Test-Path -LiteralPath $Root) { throw 'Test directory exists. Reuse Run, or choose a NEW directory. No files were replaced.' }
    Assert-Package $Package
    if (-not $Jais) { $script:Jais=Pick-File 'Choose existing Jais-3-7B-Q4_K_M weights (no copying)' 'GGUF|*.gguf' }
    if (-not $Lfm -and (Read-Host 'Also record existing LFM weights? Y / Enter to skip') -eq 'Y') { $script:Lfm=Pick-File 'Choose existing LFM GGUF (compatibility not yet approved)' 'GGUF|*.gguf' }
    if (-not $Engine) { $script:Engine=Pick-File 'Choose existing llama-server.exe used by Basair' 'Executable|*.exe' }
    $identities=@(); foreach ($path in @($Jais,$Lfm) | Where-Object { $_ }) {
        $stream=[IO.File]::OpenRead($path)
        try { $magic=[byte[]]::new(4); if ($stream.Read($magic,0,4) -ne 4 -or [Text.Encoding]::ASCII.GetString($magic) -ne 'GGUF') { throw 'Not GGUF weights' } } finally { $stream.Dispose() }
        Write-Host 'Hashing local weights once; this may take several minutes. No copying or upload.'
        $identities += File-Identity $path
    }
    $engineIdentity=File-Identity $Engine
    [void][IO.Directory]::CreateDirectory($Root)
    $app=Join-Path $Root 'app'; Expand-Archive -LiteralPath $Package -DestinationPath $app
    if (-not (Test-Path -LiteralPath (Join-Path $app 'Basair.exe'))) { throw 'Package root is not the verified Windows application' }
    Initialize-Snapshot $app
    $db=Join-Path $Root 'profile/Basair/basair.sqlite'
    [BasairSnapshot]::Copy($source.path,$db)
    $identity=Library-Identity $db
    # No settings/index mutations: the whole database, including vectors and
    # model bindings, is retained. Configure existing paths through the app UI.
    Save-Json ([ordered]@{
        schema='basair-ia01-baseline-environment/1'; createdUtc=[DateTime]::UtcNow.ToString('o')
        planCommit=$script:BaselineRelease.approvedPlanCommit; binaryCommit=$script:BaselineRelease.binaryCommit
        packageSha256=$script:BaselinePackageSha; appInventory=@(App-Inventory $app); original=$source; snapshot=File-Identity $db
        library=$identity; weights=$identities; engine=$engineIdentity
        compatibility='not tested; GGUF magic and hash do not prove architecture/template compatibility'
        hardware=@{os=@(Get-CimInstance Win32_OperatingSystem | Select-Object Caption,Version,BuildNumber,TotalVisibleMemorySize);cpu=@(Get-CimInstance Win32_Processor | Select-Object Name,NumberOfCores,NumberOfLogicalProcessors);gpu=@(Get-CimInstance Win32_VideoController | Select-Object Name,DriverVersion,AdapterRAM);ram=@(Get-CimInstance Win32_PhysicalMemory | Select-Object Capacity,Speed);disks=@(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | Select-Object DeviceID,Size,FreeSpace)}
        notes=@('GPU AdapterRAM may be truncated by WMI; verify VRAM in driver tooling','Original source only read; SQLite backup includes committed WAL','Local test snapshot duplicates the database/index for isolation, never the weights','Existing local model bindings/settings are retained; verify paths in UI','No Flutter, Python, download or admin required')
    }) (Join-Path $Root 'environment.json')
    [void][IO.Directory]::CreateDirectory((Join-Path $Root 'runs'))
    Write-Host "Prepared: $Root. Original library unchanged. See README_AR.md before Run."
}
function Capture-Private([string]$Out) {
    $db=Join-Path $Root 'profile/Basair/basair.sqlite'
    Initialize-Snapshot (Join-Path $Root 'app')
    $allowed=@('ai_sessions','ai_messages','ai_reader_runs','ai_reader_marks','ai_synthesis_stages','ai_supplementary_queries','ai_execution_tasks','ai_execution_events','ai_execution_artifacts','ai_execution_artifact_history','ai_rerank_batches','ai_language_policies','ai_term_candidates')
    $tables=@([BasairSnapshot]::Query($db,"SELECT name FROM sqlite_master WHERE type='table'") | ForEach-Object { $_['name'] })
    $raw=[ordered]@{schema='basair-existing-checkpoints/1';scope='Entire isolated test profile; local private evidence, not just latest run';tables=@{};settings=@();originalReadBodies=@()}
    foreach ($table in $allowed) { if ($table -in $tables) { $raw.tables[$table]=@([BasairSnapshot]::Query($db,"SELECT * FROM $table")) } }
    if ('ai_reader_marks' -in $tables) { $raw.originalReadBodies=@([BasairSnapshot]::Query($db,'SELECT id,document_id,sequence,body FROM segments WHERE id IN (SELECT DISTINCT segment_id FROM ai_reader_marks) ORDER BY id')) }
    if ('local_meta' -in $tables) {
        # Explicit local configuration allowlist; avoid environment endpoints,
        # update credentials and unrelated original user preferences.
        $raw.settings=@([BasairSnapshot]::Query($db,"SELECT key,value FROM local_meta WHERE key IN ('ai_performance','ai_acceleration','ai_jais_model','ai_local_paths_v1','ai_pipeline_v1','ai_operation_mode_v1','ai_model_registry_v1','ai_generic_chat_v1','ai_library_identity_v1','ai_library_language_active_v1','ai_term_candidate_cursor_v1','ai_run_profiles_x4_v1')"))
    }
    Save-Json $raw (Join-Path $Out 'private-existing-evidence.json')
    Save-Json (Library-Identity $db) (Join-Path $Out 'library-after.json')
}
function Run-Test {
    $manifest=Read-Json (Join-Path $Root 'environment.json')
    $script:Root=Assert-SafeRoot $Root $manifest.original.path
    Assert-App (Join-Path $Root 'app') $manifest.appInventory
    if (-not (Test-Path -LiteralPath (Join-Path $Root 'profile/Basair/basair.sqlite'))) { throw 'Missing isolated snapshot; launch refused to prevent legacy fallback' }
    foreach ($path in @('profile','profile/Basair','profile/Basair/basair.sqlite')) {
        if ((Get-Item -Force -LiteralPath (Join-Path $Root $path)).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked test profile refused' }
    }
    if (Get-Process -Name Basair,albaynat_true_rebuild -ErrorAction SilentlyContinue) { throw 'Close all Basair windows before launching isolated test' }
    Write-Host 'Use Jais first. LFM is blocked until catalog inspection + engine probe + tokenization + short local generation pass.'
    $qid=Read-Host 'Question ID from approval sheet (or setup for compatibility only)'
    if (-not $qid) { $qid='setup' }
    $mode=Read-Host 'Operation mode: single / auto / manual'
    if (-not $mode) { $mode='single' }
    if ($mode -notin @('single','auto','manual')) { throw 'Unknown operation mode' }
    $known=@($manifest.weights)
    for ($i=0;$i -lt $known.Count;$i++) { Write-Host (($i+1).ToString()+': '+$known[$i].path) }
    $choice=Read-Host 'Choose weights number (Enter = first/Jais); confirm actual model in app diagnostics'
    if (-not $choice) { $choice='1' }
    $number=0
    if (-not [int]::TryParse($choice,[ref]$number) -or $number -lt 1 -or $number -gt $known.Count) { throw 'Unknown weights selection' }
    $model=$known[$number-1].path
    $currentModel=File-Identity $model
    if ($currentModel.sha256 -notin @($manifest.weights | ForEach-Object {$_.sha256})) { throw 'Weights not in this environment manifest; prepare a separate test folder with these existing weights' }
    $selectedEngine=File-Identity $manifest.engine.path
    if ($selectedEngine.sha256 -ne $manifest.engine.sha256) { throw 'Engine changed; prepare a separate environment' }
    if ($currentModel.sha256 -ne @($manifest.weights)[0].sha256 -and $qid -ne 'setup') {
        $proof=Read-Json (Join-Path $Root 'LFM-compatibility.json')
        Assert-Compatibility $proof $currentModel.sha256 $selectedEngine.sha256
    }
    $temperature=Read-Host 'cold (no resident engine) / warm (same resident engine) / unknown'
    $run=Join-Path $Root ('runs/'+[DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ'))
    [void][IO.Directory]::CreateDirectory($run)
    $obs=New-Observation $qid $mode $model
    $obs['thermalConditionDeclared']=$temperature; $obs['weightsIdentity']=$currentModel
    Save-Json $obs (Join-Path $run 'observation.json')
    Write-Host 'Configure local paths in the isolated app only. Do not index, update library, change embedding, or activate Ollama.'
    Write-Host 'Run ONE measured question. Copy performance diagnostics before closing. Record stage timing/model from actual evidence, or leave unknown.'
    $psi=[Diagnostics.ProcessStartInfo]::new()
    $psi.FileName=Join-Path $Root 'app/Basair.exe'; $psi.WorkingDirectory=Join-Path $Root 'app'; $psi.UseShellExecute=$false
    $psi.EnvironmentVariables['APPDATA']=Join-Path $Root 'profile'
    $psi.EnvironmentVariables['LOCALAPPDATA']=Join-Path $Root 'local'
    $psi.EnvironmentVariables['TEMP']=Join-Path $Root 'temp'; $psi.EnvironmentVariables['TMP']=Join-Path $Root 'temp'
    foreach ($folder in @('local','temp')) { [void][IO.Directory]::CreateDirectory((Join-Path $Root $folder)) }
    $start=[DateTime]::UtcNow; $process=[Diagnostics.Process]::Start($psi)
    $ids=[Collections.Generic.HashSet[int]]::new(); [void]$ids.Add($process.Id)
    $samples=Join-Path $run 'process-resources.jsonl'; $lastCpu=$null; $lastTime=$null; $failures=@()
    try {
        while (-not $process.HasExited) {
            try {
                $all=@(Get-CimInstance Win32_Process)
                do {
                    $added=$false
                    foreach ($p in $all) { if ($ids.Contains([int]$p.ParentProcessId) -and $ids.Add([int]$p.ProcessId)) { $added=$true } }
                } while ($added)
                $rows=@($all | Where-Object { $ids.Contains([int]$_.ProcessId) })
                $cpu=0.0; $working=0L; $private=0L
                foreach ($p in $rows) { $cpu+=([double]$p.KernelModeTime+[double]$p.UserModeTime)/10000000; $working+=[long]$p.WorkingSetSize; $private+=[long]$p.PrivatePageCount }
                $now=[DateTime]::UtcNow; $percent=$null
                if ($null -ne $lastCpu -and $cpu -ge $lastCpu) { $percent=100*($cpu-$lastCpu)/($now-$lastTime).TotalSeconds/[Environment]::ProcessorCount }
                $gpu=$null; $gpuReason='Counter unavailable or permission denied'
                try {
                    $counters=(Get-Counter '\GPU Process Memory(*)\Dedicated Usage' -ErrorAction Stop).CounterSamples
                    $matches=@($counters | Where-Object { $_.InstanceName -match '^pid_(\d+)_' -and $ids.Contains([int]$Matches[1]) })
                    if ($matches.Count -gt 0) { $gpu=($matches | Measure-Object CookedValue -Sum).Sum; $gpuReason='Windows dedicated allocation counter; not total VRAM or exact engine usage' }
                } catch { }
                $sample=@{utc=$now.ToString('o');pids=@($rows | ForEach-Object {$_.ProcessId});workingSetBytes=$working;privateBytes=$private;cpuSeconds=$cpu;cpuHostPercent=$percent;gpuDedicatedBytes=$gpu;gpuNote=$gpuReason}
                [IO.File]::AppendAllText($samples, (ConvertTo-Json $sample -Compress -Depth 6)+[Environment]::NewLine,[Text.UTF8Encoding]::new($false))
                $lastCpu=$cpu; $lastTime=$now
            } catch { $failures+=$_.Exception.Message }
            Start-Sleep -Seconds 2; $process.Refresh()
        }
    } finally {
        $process.Refresh()
        Save-Json @{startUtc=$start.ToString('o');endUtc=[DateTime]::UtcNow.ToString('o');appExited=$process.HasExited;processWallMs=([DateTime]::UtcNow-$start).TotalMilliseconds;wallMeaning='App lifetime including setup and operator delays, NOT inference time';samplingErrors=$failures} (Join-Path $run 'session-timing.json')
    }
    if ((Read-Host 'Save CURRENT clipboard copied via Basair performance diagnostic? D / Enter to skip') -eq 'D') {
        [IO.File]::WriteAllText((Join-Path $run 'engine-diagnostic.txt'),[Windows.Forms.Clipboard]::GetText(),[Text.UTF8Encoding]::new($false))
    }
    Capture-Private $run
    Write-Host "Collected locally: $run. Edit observation.json using approval sheet; unknown values stay null."
}
function Export-Test {
    $manifest=Read-Json (Join-Path $Root 'environment.json')
    $stamp=[DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ'); $out=Join-Path $Root ('exports/'+$stamp)
    [void][IO.Directory]::CreateDirectory($out)
    $results=@()
    foreach ($dir in Get-ChildItem -LiteralPath (Join-Path $Root 'runs') -Directory) {
        $observation=Join-Path $dir.FullName 'observation.json'
        if (Test-Path -LiteralPath $observation) { $o=Read-Json $observation; $results+=@{run=$dir.Name;questionId=$o.questionId;score=Score-Observation $o} }
        # Default report excludes full text, source/model paths and clipboard.
        foreach ($name in @('process-resources.jsonl','session-timing.json','library-after.json')) {
            $from=Join-Path $dir.FullName $name
            if (Test-Path -LiteralPath $from) { Copy-Item -LiteralPath $from -Destination (Join-Path $out ($dir.Name+'-'+$name)) }
        }
    }
    Save-Json @{schema='basair-ia01-baseline-summary/1';binaryCommit=$manifest.binaryCommit;planCommit=$manifest.planCommit;packageSha256=$manifest.packageSha256;hardware=$manifest.hardware;library=$manifest.library;results=$results;realModelQualityCertified=$false;ownerAcceptanceRequired=$true;excluded='Text, clipboard, paths and local database are omitted. Review remaining hardware details before sharing.'} (Join-Path $out 'summary.json')
    if ($IncludePrivateResults) {
        Copy-Item -LiteralPath (Join-Path $Root 'environment.json') -Destination $out
        Copy-Item -LiteralPath (Join-Path $Root 'runs') -Destination (Join-Path $out 'private-runs') -Recurse
    }
    $zip="$out.zip"; Compress-Archive -Path (Join-Path $out '*') -DestinationPath $zip
    Write-Host "Export: $zip"; Write-Host ((File-Identity $zip).sha256)
    Write-Host 'Nothing uploaded. Private export contains prompts, answers, source passages and paths. Inspect before sharing.'
}
if ($Action -eq 'Menu') {
    Write-Host 'Basair X4 / IA-01 local baseline. No model download or upload.'
    Write-Host "Test folder: $Root"
    Write-Host '1 Prepare safe snapshot | 2 Run isolated app + collect | 3 Export diagnosis | 4 Open approval sheet | 5 Export PRIVATE results | Q Exit'
    switch (Read-Host 'Choose') {
        '1' { Prepare-Test }; '2' { Run-Test }; '3' { Export-Test }
        '4' { Start-Process (Join-Path $PSScriptRoot 'Approval.html') }
        '5' { if ((Read-Host 'Private results remain LOCAL. Type PRIVATE to include texts and paths') -eq 'PRIVATE') { $IncludePrivateResults=$true; Export-Test } }
        default { return }
    }
    Read-Host 'Press Enter to close'
} elseif ($Action -eq 'Prepare') { Prepare-Test } elseif ($Action -eq 'Run') { Run-Test } else { Export-Test }
