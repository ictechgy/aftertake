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
    $needed = @('APPDATA', 'LOCALAPPDATA', 'TEMP', 'TMP', 'AFTERTAKE_PROJECTS', 'AFTERTAKE_PREFERENCES', 'AFTERTAKE_CRASH_LOG',
        'AFTERTAKE_MODEL_CACHE', 'AFTERTAKE_MCP_STATE', 'AFTERTAKE_STEM_RUNNERS', 'AFTERTAKE_RUNNER_ROOT', 'AFTERTAKE_NATIVE_CACHE')
    foreach ($name in $needed) {
        Assert ($values.Contains($name)) "$name is set for the run"
        Assert ($values[$name].StartsWith($run + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) "$name is inside the run"
    }
    foreach ($name in @('APPDATA', 'LOCALAPPDATA', 'TEMP', 'TMP')) { Assert (Test-Path -LiteralPath $values[$name] -PathType Container) "$name is a folder that is there" }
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
        $temporary = @($env:TEMP, $env:TMP, [System.IO.Path]::GetTempPath())
        $before = Push-ShellEnvironment $values
        try {
            Assert ($env:APPDATA -eq $values['APPDATA']) 'the benchmark runs with the run''s APPDATA'
            Assert (($env:TEMP -eq $values['TEMP']) -and ($env:TMP -eq $values['TMP'])) 'the benchmark runs with the run''s TEMP and TMP'
            Assert ([System.IO.Path]::GetTempPath().TrimEnd('\') -eq $values['TEMP']) 'a temporary file of the benchmark lands in the run'
            Assert ($null -eq $env:AFTERTAKE_ENGINE_DIR) 'the benchmark does not inherit AFTERTAKE_ENGINE_DIR'
        }
        finally { Restore-ShellEnvironment $before }
        Assert ($env:APPDATA -eq $roaming) 'APPDATA is put back after the benchmark'
        Assert ((@($env:TEMP, $env:TMP, [System.IO.Path]::GetTempPath()) -join '|') -eq ($temporary -join '|')) 'TEMP and TMP are put back after the benchmark'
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
    Assert ($null -eq (Get-BundleFact $run 'git_dirty')) 'a manifest that does not say whether the tree was clean says nothing'
    [System.IO.File]::WriteAllText((Join-Path $run 'bundle-manifest.json'), '{"git_commit":"0123456789abcdef0123456789abcdef01234567","git_dirty":true}')
    Assert ((Get-BundleFact $run 'git_dirty') -eq $true) 'a bundle made with changes in no commit says so'
    Assert ((Get-Sha256 (Join-Path $mine 'link.json')) -eq '44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a') 'the SHA-256 is lower-case hex'
}
finally { Remove-Item -LiteralPath $parent -Recurse -Force }

# --- what is a pass (H1) ---
$gatesJson = Join-Path $PSScriptRoot '..\..\..\contract\product\gates.json'
$expectedSteps = @(([System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $gatesJson).Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json).live_qa.required_steps | ForEach-Object { [string]$_ })
Assert (($RequiredGuiSteps -join ',') -ceq ($expectedSteps -join ',')) 'RequiredGuiSteps is loaded from contract/product/gates.json'
# Each required step is reported by the script under a name that starts with it, and nothing else is.
$reported = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -in @('Record-Result', 'Record-Skip') }, $true) |
    ForEach-Object { Get-StepId $_.CommandElements[1].Value } | Sort-Object -Unique)
foreach ($id in $RequiredGuiSteps) { Assert ($reported -ccontains $id) "step $id is reported by the click-through" }
foreach ($id in $reported) { Assert (($RequiredGuiSteps -ccontains $id) -or ($id -eq '4')) "step $id is in the list of required steps" }   # '4': the whole song step threw
Assert ((Get-StepId '4b. TextBox Focus Guard (F-03)') -ceq '4b') 'a step is known by what its name starts with'

$steps = @($RequiredGuiSteps | ForEach-Object { "$_. A made-up step (1.5)" })
$gpuRows = @($BenchCases | Where-Object { $_.kind -eq 'gpu' } | ForEach-Object { $_.slug })
$cpuRows = @($BenchCases | Where-Object { $_.kind -eq 'cpu' } | ForEach-Object { $_.slug })
$rows = $gpuRows + $cpuRows
Assert (($gpuRows -join ' ') -eq 'bench-vocals bench-subroformer') 'the GPU rows are the models DirectML runs whole'
Assert (($cpuRows -join ' ') -eq 'bench-scnet bench-hybrid') 'the SCNet rows are CPU rows'
function Without([string[]]$All, [string]$Id) { return @($All | Where-Object { (Get-StepId $_) -cne $Id }) }

# passed, failed, skipped, crash lines, bench passed, bench failed, bench skipped, error -> GUI, bench, DirectML, CPU, exit code
$verdicts = @(
    @{ why = 'everything passed';              want = 'PASS PASS PASS PASS 0';             given = @($steps, @(), @(), 0, $rows, @(), $false, '') },
    @{ why = 'the benchmark was skipped';      want = 'PASS SKIPPED SKIPPED SKIPPED 0';    given = @($steps, @(), @(), 0, @(), @(), $true, '') },
    @{ why = 'a GUI step failed';              want = 'FAIL SKIPPED SKIPPED SKIPPED 1';    given = @((Without $steps '5'), @('5. A made-up step (why)'), @(), 0, @(), @(), $true, '') },
    @{ why = 'the app logged a crash';         want = 'FAIL SKIPPED SKIPPED SKIPPED 1';    given = @($steps, @(), @(), 3, @(), @(), $true, '') },
    @{ why = 'no GUI step ran';                want = 'FAIL SKIPPED SKIPPED SKIPPED 1';    given = @(@(), @(), @(), 0, @(), @(), $true, '') },
    @{ why = 'one passed twice for another';   want = 'FAIL SKIPPED SKIPPED SKIPPED 1';    given = @(((Without $steps '8') + '9. Again'), @(), @(), 0, @(), @(), $true, '') },
    @{ why = 'there is no microphone';         want = 'PARTIAL SKIPPED SKIPPED SKIPPED 0'; given = @((Without $steps '7b'), @(), @('7b. Microphone Capture'), 0, @(), @(), $true, '') },
    @{ why = 'no microphone, rows passed';     want = 'PARTIAL PASS PASS PASS 0';          given = @((Without $steps '7b'), @(), @('7b. Microphone Capture'), 0, $rows, @(), $false, '') },
    @{ why = 'a step that may not be skipped'; want = 'FAIL SKIPPED SKIPPED SKIPPED 1';    given = @((Without $steps '8'), @(), @('8. Beat Workbench'), 0, @(), @(), $true, '') },
    @{ why = 'a benchmark failed';             want = 'PASS FAIL FAIL PASS 1';             given = @($steps, @(), @(), 0, @($cpuRows + 'bench-vocals'), @('bench-subroformer'), $false, '') },
    @{ why = 'a CPU row failed';               want = 'PASS FAIL PASS FAIL 1';             given = @($steps, @(), @(), 0, @($gpuRows + 'bench-scnet'), @('bench-hybrid'), $false, '') },
    @{ why = 'only the CPU rows passed';       want = 'PASS FAIL FAIL PASS 1';             given = @($steps, @(), @(), 0, $cpuRows, @(), $false, '') },
    @{ why = 'the engine was missing';         want = 'PASS FAIL FAIL FAIL 1';             given = @($steps, @(), @(), 0, @(), @('missing aftertake-engine.cmd'), $false, '') },
    @{ why = 'the benchmark never ran';        want = 'PASS FAIL FAIL FAIL 1';             given = @($steps, @(), @(), 0, @(), @(), $false, '') },
    @{ why = 'the script itself failed';       want = 'PASS SKIPPED SKIPPED SKIPPED 1';    given = @($steps, @(), @(), 0, @(), @(), $true, 'line 1: made up') }
)
function Get-Said($List) {
    $got = Get-QaVerdict $List[0] $List[1] $List[2] $List[3] $List[4] $List[5] $List[6] $List[7]
    return ("{0} {1} {2} {3} {4}" -f $got.gui_status, $got.bench_status, $got.gpu_bench_status, $got.cpu_bench_status, $got.exit_code)
}
foreach ($v in $verdicts) {
    $said = Get-Said $v.given
    Assert ($said -eq $v.want) ("{0}: wanted {1}, got {2}" -f $v.why, $v.want, $said)
}
# -RequireFullPass, for a release: what was skipped is no pass and has an exit code of its own. A failure stays a failure.
$noMic = @((Without $steps '7b'), @(), @('7b. Microphone Capture'))
$fullPass = @(
    @{ why = 'everything passed';           want = 0; given = @($steps, @(), @(), 0, $rows, @(), $false, '') },
    @{ why = 'there is no microphone';      want = 3; given = @($noMic[0], $noMic[1], $noMic[2], 0, $rows, @(), $false, '') },
    @{ why = 'the benchmark was skipped';   want = 3; given = @($steps, @(), @(), 0, @(), @(), $true, '') },
    @{ why = 'both were skipped';           want = 3; given = @($noMic[0], $noMic[1], $noMic[2], 0, @(), @(), $true, '') },
    @{ why = 'a GUI step failed';           want = 1; given = @((Without $steps '5'), @('5. A made-up step (why)'), @(), 0, @(), @(), $true, '') },
    @{ why = 'a benchmark failed';          want = 1; given = @($noMic[0], $noMic[1], $noMic[2], 0, $cpuRows, @(), $false, '') },
    @{ why = 'the script itself failed';    want = 1; given = @($steps, @(), @(), 0, @(), @(), $true, 'line 1: made up') }
)
foreach ($f in $fullPass) {
    $g = $f.given
    $full = Get-QaVerdict $g[0] $g[1] $g[2] $g[3] $g[4] $g[5] $g[6] $g[7] $true
    $usual = Get-QaVerdict $g[0] $g[1] $g[2] $g[3] $g[4] $g[5] $g[6] $g[7]
    Assert ($full.exit_code -eq $f.want) ("-RequireFullPass, {0}: wanted {1}, got {2}" -f $f.why, $f.want, $full.exit_code)
    Assert ($usual.exit_code -eq $(if ($f.want -eq 3) { 0 } else { $f.want })) ("without it, {0}: got {1}" -f $f.why, $usual.exit_code)
    Assert (($full.gui_status -eq $usual.gui_status) -and ($full.bench_status -eq $usual.bench_status)) "the switch changes the exit code and no status ($($f.why))"
}
$switches = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
Assert ($switches -ccontains 'RequireFullPass') 'the script has -RequireFullPass'
$verdictCall = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Get-QaVerdict' }, $true))
Assert (($verdictCall.Count -eq 1) -and $verdictCall[0].Extent.Text.Contains('-RequireFull ([bool]$RequireFullPass)')) 'the run hands -RequireFullPass to its verdict'
foreach ($id in $RequiredGuiSteps) {
    $dropped = Get-QaVerdict (Without $steps $id) @() @() 0 @() @() $true ''
    Assert (($dropped.gui_status -eq 'FAIL') -and ($dropped.exit_code -eq 1)) "a run whose step $id never reported fails"
    Assert ((@($dropped.gui_missing) -join ' ') -ceq $id) "the run says that step $id is missing"
}
Write-Host 'Live QA isolation and exit code rules passed.'

# --- what a benchmark row proves ---
function Get-Source($Provider, $Fallback) { return [pscustomobject]@{ provider = 'local-onnx'; execution_provider = $Provider; cpu_fallback = $Fallback } }
$dml = 'DmlExecutionProvider'
$cpu = 'CPUExecutionProvider'
$sources = @(
    @{ why = 'DirectML ran it';                          kind = 'gpu'; gpu = $true;  source = (Get-Source $dml $false);   ok = $true },
    @{ why = 'nvidia-smi does not answer';               kind = 'gpu'; gpu = $false; source = (Get-Source $dml $false);   ok = $false },
    @{ why = 'it went over to the CPU';                  kind = 'gpu'; gpu = $true;  source = (Get-Source $cpu $true);    ok = $false },
    @{ why = 'there was no DirectML at all';             kind = 'gpu'; gpu = $true;  source = (Get-Source $cpu $false);   ok = $false },
    @{ why = 'DirectML is named over a fallback';        kind = 'gpu'; gpu = $true;  source = (Get-Source $dml $true);    ok = $false },
    @{ why = 'the fallback is a word and no truth';      kind = 'gpu'; gpu = $true;  source = (Get-Source $dml 'false');  ok = $false },
    @{ why = 'nothing is said of a fallback';            kind = 'gpu'; gpu = $true;  source = ([pscustomobject]@{ execution_provider = $dml }); ok = $false },
    @{ why = 'nothing is said of what ran (an old engine)'; kind = 'gpu'; gpu = $true; source = ([pscustomobject]@{ provider = 'local-onnx' }); ok = $false },
    @{ why = 'there is no source';                       kind = 'gpu'; gpu = $true;  source = $null;                      ok = $false },
    @{ why = 'a CPU model on the CPU';                   kind = 'cpu'; gpu = $false; source = (Get-Source $cpu $false);   ok = $true },
    @{ why = 'a hybrid whose first stage lost DirectML'; kind = 'cpu'; gpu = $true;  source = (Get-Source $cpu $true);    ok = $false },
    @{ why = 'a CPU model on DirectML';                  kind = 'cpu'; gpu = $true;  source = (Get-Source $dml $false);   ok = $false }
)
foreach ($s in $sources) {
    $problem = Get-BenchProblem $s.kind $s.source $s.gpu
    Assert ([string]::IsNullOrEmpty($problem) -eq $s.ok) ("{0} row, {1}: '{2}'" -f $s.kind, $s.why, $problem)
}

# The whole benchmark, with an engine and an nvidia-smi that answer as told.
function nvidia-smi { $global:LASTEXITCODE = $script:smiExit; if ($script:smiThrows) { throw 'no such program' }; $script:smiSaid }
$script:smiThrows = $false
$bench = Join-Path ([System.IO.Path]::GetTempPath()) ('live-qa-bench-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path (Join-Path $bench 'bundle'), (Join-Path $bench 'seed'), (Join-Path $bench 'said') | Out-Null
try {
    [System.IO.File]::WriteAllText((Join-Path $bench 'seed\project.json'), '{"title":"seed","slug":"seed"}')
    # aftertake-engine.cmd stems-local <slug> ...: what a split leaves behind, taken from said\<slug>.json
    [System.IO.File]::WriteAllText((Join-Path $bench 'bundle\aftertake-engine.cmd'),
        "@echo off`r`nif not exist `"%~dp0..\said\%2.json`" exit /b 1`r`ncopy /y `"%~dp0..\said\%2.json`" `"%AFTERTAKE_PROJECTS%\%2\stems.json`" >nul`r`nexit /b 0`r`n")
    $benchRun = New-QaRun $bench
    function Get-BenchSaid([string]$GpuProvider, [bool]$GpuFallback, [int]$SmiExit, [string]$SmiSaid) {
        foreach ($c in $BenchCases) {
            $source = if ($c.kind -eq 'gpu') { Get-Source $GpuProvider $GpuFallback } else { Get-Source $cpu $false }
            [System.IO.File]::WriteAllText((Join-Path $bench ('said\' + $c.slug + '.json')), (@{ source = $source } | ConvertTo-Json -Depth 4))
        }
        $script:smiExit = $SmiExit
        $script:smiSaid = $SmiSaid
        $script:BenchRows.Clear(); $script:BenchPassed.Clear(); $script:BenchFailed.Clear()
        Run-DirectMLStemBench (Join-Path $bench 'bundle') (Join-Path $bench 'seed') (Join-Path $bench ('songs-' + [guid]::NewGuid().ToString('N'))) (Get-QaEnvironment $benchRun)
        return Get-Said @($steps, @(), @(), 0, $script:BenchPassed.ToArray(), $script:BenchFailed.ToArray(), $false, '')
    }
    $said = Get-BenchSaid $dml $false 0 'Synthetic GPU, 1.0, 1 MiB, 2 MiB'
    Assert ($said -eq 'PASS PASS PASS PASS 0') "DirectML and a GPU that answers pass, got $said ($($script:BenchRows -join ' || '))"
    Assert (@($script:BenchRows | Where-Object { $_.StartsWith('DIRECTML_BENCH PASS ') }).Count -eq $gpuRows.Count) 'the GPU rows are labelled DIRECTML_BENCH'
    Assert (@($script:BenchRows | Where-Object { $_.StartsWith('CPU_BENCH PASS ') }).Count -eq $cpuRows.Count) 'the SCNet rows are labelled CPU_BENCH, never as DirectML'
    $said = Get-BenchSaid $cpu $true 0 'Synthetic GPU, 1.0, 1 MiB, 2 MiB'
    Assert ($said -eq 'PASS FAIL FAIL PASS 1') "a CPU fallback fails the GPU rows and the run, got $said"
    Assert (($script:BenchFailed -join ' ') -eq ($gpuRows -join ' ')) 'the rows that fell back are the failed ones'
    $said = Get-BenchSaid $dml $false 9 'NVIDIA-SMI has failed because it could not communicate with the NVIDIA driver.'
    Assert ($said -eq 'PASS FAIL FAIL PASS 1') "an nvidia-smi that fails fails the GPU rows, got $said"
    $said = Get-BenchSaid $dml $false 0 ''
    Assert ($said -eq 'PASS FAIL FAIL PASS 1') "an nvidia-smi that says nothing fails the GPU rows, got $said"
    $script:smiThrows = $true
    $said = Get-BenchSaid $dml $false 0 'Synthetic GPU'
    Assert ($said -eq 'PASS FAIL FAIL PASS 1') "a computer without nvidia-smi fails the GPU rows, got $said"
}
finally {
    Remove-Item -LiteralPath $bench -Recurse -Force
    Remove-Item -LiteralPath Function:nvidia-smi
    $script:BenchRows.Clear(); $script:BenchPassed.Clear(); $script:BenchFailed.Clear()
}
Write-Host 'Live QA benchmark rules passed.'

# --- playback and the microphone ---
Assert ((Get-PlaybackSeconds '00:00.0 / 00:16.0') -eq 0) 'a time at the start is zero seconds'
Assert ((Get-PlaybackSeconds '02:03.5 / 10:00.0') -eq 123.5) 'minutes and tenths are read'
foreach ($text in @('', '1 / 7', '00:02', '00:01.5 - 00:16.0', 'at 00:01.5 / 00:16.0')) { Assert ($null -eq (Get-PlaybackSeconds $text)) "'$text' is no time of playback" }
$mics = @(
    @{ devices = 1; started = $true;  stopped = $true;  want = 'PASS' },
    @{ devices = 0; started = $false; stopped = $false; want = 'SKIPPED' },
    @{ devices = 1; started = $false; stopped = $false; want = 'FAIL' },
    @{ devices = 2; started = $true;  stopped = $false; want = 'FAIL' },
    @{ devices = 0; started = $true;  stopped = $false; want = 'FAIL' }
)
foreach ($m in $mics) {
    $got = Get-MicVerdict $m.devices $m.started $m.stopped
    Assert ($got -eq $m.want) ("{0} microphones, started={1}, stopped={2}: wanted {3}, got {4}" -f $m.devices, $m.started, $m.stopped, $m.want, $got)
}
Assert ([QaUtil]::waveInGetNumDevs() -ge 0) 'the microphones of this computer can be counted'

# A whole run against a bundle that is not there: it must say so, in its result and in its exit code.
$work = Join-Path ([System.IO.Path]::GetTempPath()) ('live-qa-missing-' + [guid]::NewGuid().ToString('N'))
try {
    $hostExe = (Get-Process -Id $PID).Path
    & $hostExe -NoProfile -ExecutionPolicy Bypass -File $qaScript -BundleDir (Join-Path $work 'no-bundle') -WorkDir $work -SkipStemsBench | Out-Null
    Assert ($LASTEXITCODE -eq 1) "a missing bundle exits 1, got $LASTEXITCODE"
    $result = Get-Content -LiteralPath (Join-Path $work 'qa-result.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($name in @('schema_version', 'gui_status', 'bench_status', 'gpu_bench_status', 'cpu_bench_status', 'exit_code', 'crash_log_lines', 'full_pass_required', 'git_commit', 'git_dirty',
            'exe_sha256', 'app_sha256', 'isolation_root', 'gui_skipped', 'gui_missing')) {
        Assert ($null -ne $result.PSObject.Properties[$name]) "qa-result.json has $name"
    }
    Assert (($result.gui_status -eq 'FAIL') -and ($result.bench_status -eq 'SKIPPED') -and ($result.exit_code -eq 1)) 'qa-result.json says the run failed'
    Assert ((@($result.gui_missing) -join ' ') -ceq ($RequiredGuiSteps -join ' ')) 'qa-result.json names every step that never ran'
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

# A time that stands still is no playback, and one that goes on is.
$script:controlId = ''
$script:visible = '00:00.0 / 00:20.0'
Assert ((Read-PlaybackSeconds 1 500) -eq 0) 'the time is read from the screen'
Assert ($null -eq (Wait-PlaybackPast 1 0 400)) 'a time that stands still is no playback'
$script:visible = '00:01.4 / 00:20.0'
Assert ((Wait-PlaybackPast 1 0 400) -eq 1.4) 'a time that went on is'
Assert ($null -eq (Wait-PlaybackPast 1 1.4 400)) 'and it has to go on again after an edit'
Assert ($null -eq (Wait-PlaybackPast 1 $null 400)) 'without a time before there is nothing to compare'

# The record button says whether a recording runs by its name.
$script:controlId = 'Retake.Record'
$script:visible = 'Record'
Assert (Wait-RecordButton 1 'Record' $true 400) 'the button rests'
Assert (-not (Wait-RecordButton 1 'Record' $false 400)) 'a capture that did not start leaves the button as it was'
$script:visible = 'Stop'
Assert (Wait-RecordButton 1 'Record' $false 400) 'a capture that started changes it'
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

# Song stage helper verifies both DetailToggle and StemsButton.
$script:stageIds = @('DetailToggle', 'StemsButton')
function Find-ElementsByType($ProcessId, $ControlType) {
    $out = @()
    foreach ($id in $script:stageIds) {
        $out += [pscustomobject]@{ Current = [pscustomobject]@{ Name = $id; AutomationId = $id } }
    }
    return ,$out
}
$stageBtn = Require-SongStage 1
Assert ($null -ne $stageBtn -and $stageBtn.Current.AutomationId -eq 'StemsButton') 'Require-SongStage returns StemsButton'
$script:stageIds = @('DetailToggle')
Assert-Throws { Require-SongStage 1 | Out-Null } 'Require-SongStage rejects missing StemsButton'

# Helper factory for synthetic UIA toggle controls (works in PS 5.1 and PS 7).
function New-FakeToggle([string]$Id, [System.Windows.Automation.ToggleState]$InitialState, [bool]$SupportsToggle = $true, [bool]$IsEnabled = $true) {
    $obj = [pscustomobject]@{
        Current = [pscustomobject]@{ Name = $Id; AutomationId = $Id; IsEnabled = $IsEnabled }
        State = $InitialState
        ToggleCalls = 0
        SupportsToggle = $SupportsToggle
    }
    $pat = [pscustomobject]@{
        Owner = $obj
        Current = [pscustomobject]@{ ToggleState = $InitialState }
    }
    Add-Member -InputObject $pat -MemberType ScriptMethod -Name Toggle -Value {
        $this.Owner.ToggleCalls = $this.Owner.ToggleCalls + 1
        if ($this.Owner.State -eq [System.Windows.Automation.ToggleState]::On) {
            $this.Owner.State = [System.Windows.Automation.ToggleState]::Off
        }
        else {
            $this.Owner.State = [System.Windows.Automation.ToggleState]::On
        }
        $this.Current.ToggleState = $this.Owner.State
    }
    Add-Member -InputObject $obj -MemberType NoteProperty -Name PatternObj -Value $pat
    Add-Member -InputObject $obj -MemberType ScriptMethod -Name TryGetCurrentPattern -Value {
        param($Pattern, [ref]$OutPattern)
        if ($this.SupportsToggle -and $Pattern -eq [System.Windows.Automation.TogglePattern]::Pattern) {
            $OutPattern.Value = $this.PatternObj
            return $true
        }
        $OutPattern.Value = $null
        return $false
    }
    return $obj
}

$script:settingsOpened = $false
$script:settingsClosed = $false
$script:closeResult = $true
$script:invokeFallbackCount = 0
$script:railControl = $null
$script:specControl = $null
$script:specControlType = [System.Windows.Automation.ControlType]::Button
function Find-ElementsByType($ProcessId, $ControlType) {
    if ($ControlType -eq [System.Windows.Automation.ControlType]::Button) {
        $items = @(
            [pscustomobject]@{ Current = [pscustomobject]@{ Name = 'Detail'; AutomationId = 'DetailToggle' } },
            [pscustomobject]@{ Current = [pscustomobject]@{ Name = 'Stems'; AutomationId = 'StemsButton' } },
            [pscustomobject]@{ Current = [pscustomobject]@{ Name = 'Settings'; AutomationId = 'Settings' } }
        )
        if ($null -ne $script:railControl) { $items += $script:railControl }
        if ($script:settingsOpened -and $null -ne $script:specControl -and $script:specControlType -eq [System.Windows.Automation.ControlType]::Button) {
            $items += $script:specControl
        }
        return ,$items
    }
    if ($ControlType -eq [System.Windows.Automation.ControlType]::CheckBox) {
        if ($script:settingsOpened -and $null -ne $script:specControl -and $script:specControlType -eq [System.Windows.Automation.ControlType]::CheckBox) {
            return ,@($script:specControl)
        }
        return ,@()
    }
    return ,@()
}
function Invoke-Button($btn, [int]$WaitAfterMs = 180) {
    if ($btn.Current.AutomationId -eq 'Settings') {
        $script:settingsOpened = $true
        return
    }
    if ($btn.Current.AutomationId -eq 'SpectrumToggle') {
        $script:invokeFallbackCount = $script:invokeFallbackCount + 1
        $btn.State = [System.Windows.Automation.ToggleState]::On
    }
}
function Close-DialogIfPresent([int]$ProcessId) {
    $script:settingsOpened = $false
    $script:settingsClosed = $true
    return $script:closeResult
}

# Off -> On via TogglePattern
$script:settingsOpened = $false
$script:settingsClosed = $false
$script:closeResult = $true
$script:specControlType = [System.Windows.Automation.ControlType]::Button
$script:specControl = New-FakeToggle 'SpectrumToggle' ([System.Windows.Automation.ToggleState]::Off)
Enable-SongSpectrogram 1
Assert ($script:specControl.ToggleCalls -eq 1 -and $script:specControl.State -eq [System.Windows.Automation.ToggleState]::On) 'Off SpectrumToggle toggles On once'
Assert $script:settingsClosed 'Settings dialog closes after enabling spectrogram'

# Already On stays On without toggling off
$script:settingsOpened = $false
$script:settingsClosed = $false
$script:specControl = New-FakeToggle 'SpectrumToggle' ([System.Windows.Automation.ToggleState]::On)
Enable-SongSpectrogram 1
Assert ($script:specControl.ToggleCalls -eq 0 -and $script:specControl.State -eq [System.Windows.Automation.ToggleState]::On) 'already-On SpectrumToggle is not toggled off'
Assert $script:settingsClosed 'Settings dialog closes when spectrogram was already On'

# CheckBox control type with TogglePattern is toggled
$script:settingsOpened = $false
$script:settingsClosed = $false
$script:invokeFallbackCount = 0
$script:specControlType = [System.Windows.Automation.ControlType]::CheckBox
$script:specControl = New-FakeToggle 'SpectrumToggle' ([System.Windows.Automation.ToggleState]::Off)
Enable-SongSpectrogram 1
Assert ($script:specControl.ToggleCalls -eq 1 -and $script:specControl.State -eq [System.Windows.Automation.ToggleState]::On) 'CheckBox SpectrumToggle toggles On once'
Assert ($script:invokeFallbackCount -eq 0) 'CheckBox SpectrumToggle does not use InvokePattern'
Assert $script:settingsClosed 'Settings dialog closes after toggling the CheckBox'

# Plain rail Button with the same id, listed first, is skipped; the Settings switch is toggled
$script:settingsOpened = $false
$script:settingsClosed = $false
$script:invokeFallbackCount = 0
$script:specControlType = [System.Windows.Automation.ControlType]::Button
$script:railControl = New-FakeToggle 'SpectrumToggle' ([System.Windows.Automation.ToggleState]::Off) $false
$script:specControl = New-FakeToggle 'SpectrumToggle' ([System.Windows.Automation.ToggleState]::Off)
Enable-SongSpectrogram 1
Assert ($script:specControl.ToggleCalls -eq 1 -and $script:specControl.State -eq [System.Windows.Automation.ToggleState]::On) 'Settings SpectrumToggle toggles On behind a rail button with the same id'
Assert ($script:invokeFallbackCount -eq 0 -and $script:railControl.ToggleCalls -eq 0 -and $script:railControl.State -eq [System.Windows.Automation.ToggleState]::Off) 'rail SpectrumToggle button is not pressed'
Assert $script:settingsClosed 'Settings dialog closes after skipping the rail button'
$script:railControl = $null

# Missing SpectrumToggle throws and closes dialog
$script:settingsOpened = $false
$script:settingsClosed = $false
$script:specControl = $null
Assert-Throws { Enable-SongSpectrogram 1 } 'missing SpectrumToggle throws'
Assert $script:settingsClosed 'Settings dialog is closed even when SpectrumToggle is missing'

# Failed dialog close throws
$script:settingsOpened = $false
$script:settingsClosed = $false
$script:closeResult = $false
$script:specControlType = [System.Windows.Automation.ControlType]::Button
$script:specControl = New-FakeToggle 'SpectrumToggle' ([System.Windows.Automation.ToggleState]::Off)
Assert-Throws { Enable-SongSpectrogram 1 } 'failed Settings close throws'
Write-Host 'Live QA Require-SongStage and Enable-SongSpectrogram passed.'
