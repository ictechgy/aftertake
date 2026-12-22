# The live QA script without the app: it parses as 7-bit ASCII, its run is isolated and cleaned up safely,
# its exit code cannot be green by accident, and its matchers find the shipped strings in a synthetic UIA tree.
$qaScript = Join-Path $PSScriptRoot '..\..\..\scripts\qa-win-live.ps1'

function Assert([bool]$Ok, [string]$What) {
    if (-not $Ok) { throw "Live QA rule broken: $What" }
}
function Assert-Throws([scriptblock]$Block, [string]$What) {
    $threw = $false
    try { & $Block } catch { $threw = $true }
    Assert $threw $What
}

# --- the file itself ---
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path -LiteralPath $qaScript).Path, [ref]$tokens, [ref]$parseErrors)
Assert (@($parseErrors).Count -eq 0) ("it parses: " + (@($parseErrors) -join '; '))
Assert (@([System.IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $qaScript).Path) | Where-Object { $_ -gt 127 }).Count -eq 0) 'it is 7-bit ASCII'
$deletes = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and
    $n.GetCommandName() -in @('Remove-Item', 'rm', 'del', 'rd', 'ri', 'rmdir') -and $n.Extent.Text -match '(?i)-r(ecurse)?\b' }, $true))
Assert ($deletes.Count -eq 1) 'there is one recursive delete'
$owner = $deletes[0].Parent
while ($owner -and -not ($owner -is [System.Management.Automation.Language.FunctionDefinitionAst])) { $owner = $owner.Parent }
Assert ($owner -and $owner.Name -eq 'Remove-QaRun') 'the recursive delete is the one that checks the marker'

. $qaScript -LoadOnly

# --- one run, one folder; only a folder this script made is deleted ---
$parent = Join-Path ([System.IO.Path]::GetTempPath()) ('live-qa-rules-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $parent | Out-Null
try {
    $run = New-QaRun $parent
    $other = New-QaRun $parent
    Assert ($run -ne $other) 'every run has its own folder'
    Assert ((Split-Path -Leaf $run) -cmatch '^aftertake-qa-[0-9a-f]{32}$') 'the folder is aftertake-qa-<guid>'
    Assert ((Split-Path -Parent $run) -eq [System.IO.Path]::GetFullPath($parent)) 'the folder is inside the work folder'

    $values = Get-QaEnvironment $run
    $needed = @('APPDATA', 'LOCALAPPDATA', 'AFTERTAKE_PROJECTS', 'AFTERTAKE_PREFERENCES', 'AFTERTAKE_CRASH_LOG',
        'AFTERTAKE_MODEL_CACHE', 'AFTERTAKE_MCP_STATE', 'AFTERTAKE_STEM_RUNNERS', 'AFTERTAKE_RUNNER_ROOT', 'AFTERTAKE_NATIVE_CACHE')
    foreach ($name in $needed) {
        Assert ($values.Contains($name)) "$name is set for the run"
        Assert ($values[$name].StartsWith($run + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) "$name is inside the run"
    }
    Assert (($values['AFTERTAKE_TEST'] -eq '1') -and ($values['AFTERTAKE_DISABLE_UPDATES'] -eq '1')) 'no tour and no update check in a run'

    # What a child really gets: the run's folders, and nothing of this machine's own AFTERTAKE_*.
    $env:AFTERTAKE_ENGINE_DIR = 'C:\someone-elses-engine'
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $env:ComSpec
        $psi.Arguments = '/d /c set'
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        Set-ChildEnvironment $psi $values
        $child = [System.Diagnostics.Process]::Start($psi)
        $told = $child.StandardOutput.ReadToEnd() -split "`r?`n"
        $child.WaitForExit()
        foreach ($name in $values.Keys) { Assert ($told -ccontains ("{0}={1}" -f $name, $values[$name])) "a child sees $name as the run sets it" }
        Assert (@($told | Where-Object { $_ -like 'AFTERTAKE_ENGINE_DIR=*' }).Count -eq 0) 'a child does not inherit AFTERTAKE_ENGINE_DIR'

        $roaming = $env:APPDATA
        $before = Push-ShellEnvironment $values
        try {
            Assert ($env:APPDATA -eq $values['APPDATA']) 'the benchmark runs with the run''s APPDATA'
            Assert ($null -eq $env:AFTERTAKE_ENGINE_DIR) 'the benchmark does not inherit AFTERTAKE_ENGINE_DIR'
        }
        finally { Restore-ShellEnvironment $before }
        Assert ($env:APPDATA -eq $roaming) 'APPDATA is put back after the benchmark'
        Assert ($env:AFTERTAKE_ENGINE_DIR -eq 'C:\someone-elses-engine') 'AFTERTAKE_ENGINE_DIR is put back after the benchmark'
        Assert ([string]::IsNullOrEmpty($env:AFTERTAKE_CRASH_LOG)) 'the run''s variables do not stay in the shell'
    }
    finally { Remove-Item Env:AFTERTAKE_ENGINE_DIR -ErrorAction SilentlyContinue }

    $mine = Join-Path $parent 'AfterTake'
    New-Item -ItemType Directory -Path $mine | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $mine 'link.json'), '{}')
    Assert-Throws { Remove-QaRun $mine } 'a folder with another name is kept'
    Assert-Throws { Remove-QaRun $parent } 'the work folder is kept'
    Assert-Throws { Remove-QaRun '' } 'an empty path is refused'
    $bare = Join-Path $parent ('aftertake-qa-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $bare | Out-Null
    Assert-Throws { Remove-QaRun $bare } 'a folder without the marker is kept'
    [System.IO.File]::WriteAllText((Join-Path $bare $RunMarkerName), (Split-Path -Leaf $run))
    Assert-Throws { Remove-QaRun $bare } 'a marker copied from another run does not count'
    Assert ((Test-Path -LiteralPath (Join-Path $mine 'link.json')) -and (Test-Path -LiteralPath $bare)) 'a refused delete deletes nothing'
    Remove-QaRun $other
    Assert ((-not (Test-Path -LiteralPath $other)) -and (Test-Path -LiteralPath $run)) 'a run deletes its own folder and no other'

    # --- the crash log ---
    $log = $values['AFTERTAKE_CRASH_LOG']
    Assert ((Get-CrashLogLines $log) -eq 0) 'no crash log is no crash'
    [System.IO.File]::WriteAllText($log, "`r`n  `r`n")
    Assert ((Get-CrashLogLines $log) -eq 0) 'an empty crash log is no crash'
    [System.IO.File]::WriteAllText($log, "[2026-12-22] Xaml.UnhandledException: made up`n   at somewhere`n`n")
    Assert ((Get-CrashLogLines $log) -eq 2) 'crash log lines are counted'

    [System.IO.File]::WriteAllText((Join-Path $run 'bundle-manifest.json'), '{"git_commit":"0123456789abcdef0123456789abcdef01234567"}')
    Assert ((Get-BundleCommit $run) -eq '0123456789abcdef0123456789abcdef01234567') 'the commit is the one the bundle was built from'
    Assert ($null -eq (Get-BundleCommit $mine)) 'a bundle without a manifest has no commit'
    Assert ((Get-Sha256 (Join-Path $mine 'link.json')) -eq '44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a') 'the SHA-256 is lower-case hex'
}
finally { Remove-Item -LiteralPath $parent -Recurse -Force }

# --- what is a pass (H1): gui passed, gui failed, crash lines, bench passed, bench failed, expected, skipped, error ---
$four = $BenchCases.Count
$verdicts = @(
    @{ why = 'everything passed';                want = 'PASS PASS 0';    given = @(11, 0, 0, $four, 0, $four, $false, '') },
    @{ why = 'the benchmark was skipped';        want = 'PASS SKIPPED 0'; given = @(11, 0, 0, 0, 0, $four, $true, '') },
    @{ why = 'a GUI step failed';                want = 'FAIL SKIPPED 1'; given = @(10, 1, 0, 0, 0, $four, $true, '') },
    @{ why = 'the app logged a crash';           want = 'FAIL SKIPPED 1'; given = @(11, 0, 3, 0, 0, $four, $true, '') },
    @{ why = 'no GUI step ran';                  want = 'FAIL SKIPPED 1'; given = @(0, 0, 0, 0, 0, $four, $true, '') },
    @{ why = 'a benchmark failed';               want = 'PASS FAIL 1';    given = @(11, 0, 0, ($four - 1), 1, $four, $false, '') },
    @{ why = 'the benchmark stopped early';      want = 'PASS FAIL 1';    given = @(11, 0, 0, 1, 0, $four, $false, '') },
    @{ why = 'the benchmark never ran';          want = 'PASS FAIL 1';    given = @(11, 0, 0, 0, 0, $four, $false, '') },
    @{ why = 'the script itself failed';         want = 'PASS SKIPPED 1'; given = @(11, 0, 0, 0, 0, $four, $true, 'line 1: made up') }
)
foreach ($v in $verdicts) {
    $list = $v.given
    $got = Get-QaVerdict $list[0] $list[1] $list[2] $list[3] $list[4] $list[5] $list[6] $list[7]
    $said = "{0} {1} {2}" -f $got.gui_status, $got.bench_status, $got.exit_code
    Assert ($said -eq $v.want) ("{0}: wanted {1}, got {2}" -f $v.why, $v.want, $said)
}
Write-Host 'Live QA isolation and exit code rules passed.'

# A whole run against a bundle that is not there: it must say so, in its result and in its exit code.
$work = Join-Path ([System.IO.Path]::GetTempPath()) ('live-qa-missing-' + [guid]::NewGuid().ToString('N'))
try {
    $hostExe = (Get-Process -Id $PID).Path
    & $hostExe -NoProfile -ExecutionPolicy Bypass -File $qaScript -BundleDir (Join-Path $work 'no-bundle') -WorkDir $work -SkipStemsBench | Out-Null
    Assert ($LASTEXITCODE -eq 1) "a missing bundle exits 1, got $LASTEXITCODE"
    $result = Get-Content -LiteralPath (Join-Path $work 'qa-result.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($name in @('schema_version', 'gui_status', 'bench_status', 'exit_code', 'crash_log_lines', 'git_commit', 'exe_sha256', 'app_sha256', 'isolation_root')) {
        Assert ($null -ne $result.PSObject.Properties[$name]) "qa-result.json has $name"
    }
    Assert (($result.gui_status -eq 'FAIL') -and ($result.bench_status -eq 'SKIPPED') -and ($result.exit_code -eq 1)) 'qa-result.json says the run failed'
}
finally { if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force } }
Write-Host 'Live QA result file passed.'
$global:LASTEXITCODE = 0  # that run was meant to fail; a CI step ends with the last program's exit code

function Read-Labels([string]$Locale) {
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $PSScriptRoot "..\Strings\$Locale\Resources.resw"))
    $labels = @{}
    foreach ($row in $xml.SelectNodes('/root/data')) {
        $labels[$row.GetAttribute('name')] = $row.SelectSingleNode('value').InnerText
    }
    return $labels
}

# Only the UIA boundary is replaced. Fail on a second click that would fold the section again.
function Find-ElementsByType($ProcessId, $ControlType) {
    return [pscustomobject]@{ Current = [pscustomobject]@{ Name = $script:visible; AutomationId = $script:controlId } }
}
function Invoke-Button($btn) {
    if ($script:visible -eq $script:expanded) { throw "Refolding $script:visible" }
    $script:visible = $script:expanded
}

$script:visible = ''
$script:controlId = ''
foreach ($id in @('Overflow', 'Phone', 'Notices', 'Pane.Marks', 'Pane.Master', 'BackToLibrary', 'Retake.Record', 'Retake.Discard')) {
    $script:controlId = $id
    $item = Require-ShellControl 1 $id -Menu:($id -in @('Phone', 'Notices'))
    if ($item.Current.AutomationId -ne $id) { throw "Missing $id" }
}
$script:controlId = ''
$ko = Read-Labels 'ko-KR'
$en = Read-Labels 'en-US'
$keys = @{}
foreach ($id in $ko.Keys) { $keys[$ko[$id]] = $id }
foreach ($labels in @($ko, $en)) {
    $script:visible = $labels[$keys[$S_NEW_BEAT]]
    Require-Button 1 $NewBeatNames -TimeoutMs 500 | Out-Null
    $script:visible = $labels[$keys[$S_RETAKE_BTN]]
    Require-Button 1 $RetakeNames -TimeoutMs 500 | Out-Null
    $script:visible = $labels[$keys[$S_SONGS]]
    Require-Button 1 $BackNames -TimeoutMs 500 | Out-Null
    $script:visible = $labels[$keys[$S_HUMANIZE]]
    Require-Button 1 $HumanizeNames -TimeoutMs 500 | Out-Null
    $script:visible = $labels[$keys[$S_EXPORT_SONG]]
    Require-Button 1 $ExportNames -TimeoutMs 500 | Out-Null

    $script:visible = $labels[$keys[$S_DETAIL]]
    $script:expanded = $labels[$keys[$S_SPECTRUM]]
    Require-SpectrumButton 1 | Out-Null
    Require-SpectrumButton 1 | Out-Null
    if ($script:visible -ne $script:expanded) { throw 'Spectrum stayed hidden' }

    $manual = $labels[$keys[$S_MANUAL]]
    $script:visible = "$([char]9656) $manual"
    $script:expanded = "$([char]9662) $manual"
    Expand-ManualTools 1
    Expand-ManualTools 1
    if ($script:visible -ne $script:expanded) { throw 'Manual tools stayed hidden' }

    foreach ($title in @('Phone app connection coming soon', 'Beat Maker (Beta)')) {
        $id = $en.Keys | Where-Object { $en[$_] -eq $title } | Select-Object -First 1
        $script:visible = $labels[$id]
        $pattern = if ($title.StartsWith('Phone')) { $PhoneGate } else { $BeatBeta }
        if (-not (Wait-TextMatching 1 $pattern 500)) { throw "Missed $title" }
    }
}
Write-Host 'Live QA matchers passed with Korean and English WinUI resources.'
