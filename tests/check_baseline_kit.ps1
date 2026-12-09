# Synthetic Windows checks. No owner library, models, network or GUI launch.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$root=Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'tools/baseline/Common.ps1')
$lab=Join-Path ([IO.Path]::GetTempPath()) ('BasairKitTest-'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($lab)
$passed=0
function Check([string]$Name,[scriptblock]$Body) { & $Body; $script:passed++; Write-Host "PASS $Name" }
function Reject([scriptblock]$Body) { $rejected=$false; try { & $Body | Out-Null } catch { $rejected=$true }; if (-not $rejected) { throw 'Expected rejection' } }
function Read-JsonTest($Value) { $Value | ConvertTo-Json -Depth 40 | ConvertFrom-Json }
function Shared-Hash([string]$Path) {
    $stream=[IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite)
    $sha=[Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($sha.ComputeHash($stream)) } finally { $sha.Dispose(); $stream.Dispose() }
}
try {
    Check 'PowerShell 5 parser validates every kit script' {
        foreach ($p in Get-ChildItem (Join-Path $root 'tools/baseline') -Filter '*.ps1') {
            $tokens=$null; $errors=$null
            [void][Management.Automation.Language.Parser]::ParseFile($p.FullName,[ref]$tokens,[ref]$errors)
            if ($errors.Count) { throw ($errors | Out-String) }
        }
    }
    Check 'unknown observations cannot receive a score' {
        $r=Score-Observation (Read-JsonTest (New-Observation 'q01' 'single' 'synthetic'))
        if ($r.status -ne 'blocked' -or $null -ne $r.weightedScore) { throw 'Unknown approved' }
    }
} catch { Remove-Item -LiteralPath $lab -Recurse -Force; throw }

# JSON roundtrip deliberately exercises the actual owner-edit/export boundary.
try {
    Check 'weighted sidecar follows owner weights and never auto-accepts' {
        $script:approved=Read-JsonTest (New-Observation 'q01' 'single' 'synthetic')
        $approved.status='completed'; $approved.actualModelByStage=@(@{stage='synthetic-only';model='fixture';evidence='fixture'}); $approved.settingsActual=@{context=128}
        $approved.humanReviewer='Human'; $approved.goldApprovedBy='Owner'; $approved.checks.semanticHumanReview=$true; $approved.concepts.referenceApproved=$true
        foreach ($k in @('inventedQuote','missingCitation','misattributedInference')) { $approved.checks.$k=$false }
        foreach ($k in @('completeness','fidelity','analysis','citations','language','speed','resources')) { $approved.scores.$k=100 }
        if ((Score-Observation $approved).weightedScore -ne 100 -or (Score-Observation $approved).status -ne 'scored_requires_owner_acceptance') { throw 'Weights or status' }
        $approved.scores.completeness=0
        if ((Score-Observation $approved).weightedScore -ne 75) { throw 'Completeness weight' }; $approved.scores.completeness=100
    }
    Check 'each fatal attribution/citation error vetoes perfect average' {
        foreach ($k in @('inventedQuote','missingCitation','misattributedInference')) {
            $approved.checks.$k=$true
            if ((Score-Observation $approved).status -ne 'rejected') { throw 'Veto missed' }
            $approved.checks.$k=$false
        }
    }
    Check 'unknown/invalid scores and safety checks block instead of zero filling' {
        $approved.scores.speed=$null; if ((Score-Observation $approved).status -ne 'blocked') { throw 'Missing score' }
        $approved.scores.speed=101; if ((Score-Observation $approved).status -ne 'blocked') { throw 'Out of range' }
        $approved.scores.speed='100'; if ((Score-Observation $approved).status -ne 'blocked') { throw 'String score' }
        $approved.scores.speed=100; $approved.checks.missingCitation=$null
        if ((Score-Observation $approved).status -ne 'blocked') { throw 'Unknown check' }; $approved.checks.missingCitation=$false
    }
    Check 'incomplete answers and unproved LFM compatibility cannot pass' {
        $approved.failureReason='fixture interruption'; if ((Score-Observation $approved).status -ne 'rejected') { throw 'Failure scored' }; $approved.failureReason=''
        $proof=Read-Json (Join-Path $root 'tools/baseline/Compatibility.template.json')
        Reject { Assert-Compatibility $proof 'weights' 'engine' }
        $proof.weightsSha256='weights'; $proof.engineSha256='engine'; $proof.humanReviewer='Human'; $proof.diagnosticEvidence='local fixture'
        foreach ($field in @('catalogueArchitectureSupported','templateChecked','tokenizationPassed','shortGenerationPassed')) { $proof.$field=$true }
        Assert-Compatibility $proof 'weights' 'engine'; Reject { Assert-Compatibility $proof 'different' 'engine' }
    }
    Check 'overlapping source and test folder refused' { Reject { Assert-SafeRoot $lab (Join-Path $lab 'original.sqlite') } }
    Check 'hidden AppData ancestors remain inspectable without changing attributes' {
        $hidden=Join-Path $lab 'AppData hidden';[void][IO.Directory]::CreateDirectory($hidden)
        (Get-Item -Force -LiteralPath $hidden).Attributes=[IO.FileAttributes]::Directory -bor [IO.FileAttributes]::Hidden
        $test=Join-Path $hidden 'NewTestProfile'
        $resolved=Assert-SafeRoot $test (Join-Path $lab 'original.sqlite')
        if($resolved -ne $test -or -not ((Get-Item -Force -LiteralPath $hidden).Attributes -band [IO.FileAttributes]::Hidden)) { throw 'Hidden source profile was changed or refused' }
        (Get-Item -Force -LiteralPath $hidden).Attributes=[IO.FileAttributes]::Directory
    }
    Check 'bad package hash refused before extraction' {
        $file=Join-Path $lab 'fake.zip'; [IO.File]::WriteAllText($file,'synthetic'); Reject { Assert-Package $file }
    }
    Check 'application hash change refused' {
        $app=Join-Path $lab 'app'; [void][IO.Directory]::CreateDirectory($app)
        $f=Join-Path $app 'Basair.exe'; [IO.File]::WriteAllText($f,'fixture'); $inventory=@(App-Inventory $app)
        Assert-App $app $inventory; [IO.File]::WriteAllText($f,'tampered'); Reject { Assert-App $app $inventory }
    }
    # Windows ships this SQLite implementation. It is only a synthetic CI
    # fixture; the delivered kit uses the SHA-pinned application's sqlite3.dll.
    Copy-Item -LiteralPath (Join-Path $env:WINDIR 'System32/winsqlite3.dll') -Destination (Join-Path $lab 'sqlite3.dll')
    Initialize-Snapshot $lab
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class KitFixture {
 [DllImport("sqlite3",CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_open_v2(byte[] s,out IntPtr db,int flags,IntPtr vfs);
 [DllImport("sqlite3",CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_exec(IntPtr db,byte[] sql,IntPtr cb,IntPtr p,IntPtr err);
 [DllImport("sqlite3",CallingConvention=CallingConvention.Cdecl)] public static extern int sqlite3_close(IntPtr db);
 public static IntPtr Create(string path) {
   IntPtr db;if(sqlite3_open_v2(Encoding.UTF8.GetBytes(path+"\0"),out db,6,IntPtr.Zero)!=0)throw new Exception("fixture open");
   string sql="PRAGMA journal_mode=WAL; CREATE TABLE documents(id TEXT PRIMARY KEY); CREATE TABLE segments(id INTEGER PRIMARY KEY,body TEXT); CREATE TABLE ai_indexed(model TEXT); INSERT INTO documents VALUES('arabic:1'); INSERT INTO segments VALUES(1,'نص عربي مع مسافات'); INSERT INTO ai_indexed VALUES('qwen3-embedding-0.6b-q8_0-1024-chunk650-v1');";
   if(sqlite3_exec(db,Encoding.UTF8.GetBytes(sql+"\0"),IntPtr.Zero,IntPtr.Zero,IntPtr.Zero)!=0)throw new Exception("fixture schema"); return db;
 }
}
'@
    $source=Join-Path $lab 'المكتبة الأصلية.sqlite'; $handle=[KitFixture]::Create($source)
    try {
        $before=Shared-Hash $source; $walBefore=Shared-Hash "$source-wal"
        $target=Join-Path $lab 'نسخة آمنة/basair.sqlite'
        Check 'consistent SQLite backup includes committed WAL, Arabic paths and body' {
            [BasairSnapshot]::Copy($source,$target)
            if ([BasairSnapshot]::Query($target,'SELECT body FROM segments')[0]['body'] -ne 'نص عربي مع مسافات') { throw 'Lost WAL/text' }
            if ((Library-Identity $target).indexedModelIds[0] -ne 'qwen3-embedding-0.6b-q8_0-1024-chunk650-v1') { throw 'Index changed' }
        }
        Check 'snapshot leaves source database and WAL byte-identical' {
            if ((Shared-Hash $source) -ne $before -or (Shared-Hash "$source-wal") -ne $walBefore) { throw 'Original modified' }
        }
        Check 'existing snapshot never overwritten' { Reject { [BasairSnapshot]::Copy($source,$target) } }
        Check 'collection SQL cannot write even to test snapshot' { Reject { [BasairSnapshot]::Query($target,"DELETE FROM segments") } }
    } finally { [void][KitFixture]::sqlite3_close($handle) }
    Write-Host "Baseline kit: $passed synthetic checks passed. Real model baseline NOT executed."
} finally {
    # Windows pins a P/Invoke DLL until process exit. Do not mask a real test
    # exception with an attempt to remove the loaded native fixture.
    Get-ChildItem -Force -LiteralPath $lab | Where-Object { $_.Name -ne 'sqlite3.dll' } | Remove-Item -Recurse -Force
}
