<#
.SYNOPSIS
Runs an automated live WinUI 3 UI Automation click-through against the built
AfterTake.exe desktop window and benchmarks RTX 5090 DirectML stem separation
using strictly isolated synthetic projects.

.DESCRIPTION
Each run gets a folder of its own, $WorkDir\aftertake-qa-<guid> ($WorkDir is
C:\aftertake\build\win-verify\live-qa by default). The synthetic projects, the
crash log, the temporary files and everything AfterTake keeps for a user
(%APPDATA%\AfterTake and %LOCALAPPDATA%\AfterTake: preferences, link.json,
update.json, models, MCP state, stem runners) are inside it, so the real ones are
never read or written. A folder is only ever deleted when it carries the marker file
this script put there.

The run ends with $WorkDir\qa-result.json. Exit code 0: every step of the
click-through passed, the app logged no crash, and every stem benchmark passed (or
-SkipStemsBench was given, which reads SKIPPED, not PASS). A computer without a
microphone skips the recording: gui_status then reads PARTIAL, not PASS. Anything
else, a step that never reported included, is 1, and the run's folder is kept.

-RequireFullPass is for a release: a run that skipped something (PARTIAL or SKIPPED)
then ends with 3 instead of 0. A failure is 1 either way.

The benchmark has two kinds of rows. A GPU row (DIRECTML_BENCH) passes only when
stems.json says every session stayed on DirectML (execution_provider, cpu_fallback)
and nvidia-smi answers. A CPU row (CPU_BENCH) is a model DirectML cannot run, SCNet: it
shows that the split works, and nothing about the GPU.

-ModelSeedDir copies already downloaded stem models into the run, so the benchmark
does not download them again. It is only read.

Keep this file 7-bit ASCII so Windows PowerShell 5.1 parses it cleanly under
any system code page.
#>
[CmdletBinding()]
param(
    [string]$BundleDir = 'C:\aftertake\windows\dist\AfterTake-win-x64',
    [string]$WorkDir = 'C:\aftertake\build\win-verify\live-qa',
    [string]$ModelSeedDir = '',
    [switch]$SkipStemsBench,
    [switch]$KeepRun,
    [switch]$RequireFullPass,
    [switch]$LoadOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms
Add-Type @"
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;

public static class QaUtil {
    [DllImport("winmm.dll")]
    public static extern uint waveInGetNumDevs();

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("kernel32.dll")]
    public static extern uint GetCurrentThreadId();

    [DllImport("user32.dll")]
    public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);

    [DllImport("user32.dll")]
    public static extern bool BringWindowToTop(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool SetCursorPos(int X, int Y);

    [DllImport("user32.dll")]
    public static extern void mouse_event(uint dwFlags, int dx, int dy, uint dwData, UIntPtr dwExtraInfo);

    public static void ForceForeground(IntPtr hWnd) {
        IntPtr fg = GetForegroundWindow();
        uint pid;
        uint fgTid = fg != IntPtr.Zero ? GetWindowThreadProcessId(fg, out pid) : 0;
        uint curTid = GetCurrentThreadId();
        bool attached = false;
        try {
            if (fgTid != 0 && fgTid != curTid) {
                attached = AttachThreadInput(curTid, fgTid, true);
            }
            ShowWindowAsync(hWnd, 9);
            BringWindowToTop(hWnd);
            SetForegroundWindow(hWnd);
        }
        finally {
            if (attached) AttachThreadInput(curTid, fgTid, false);
        }
    }

    public static void ClickAt(int x, int y) {
        SetCursorPos(x, y);
        mouse_event(0x0002, 0, 0, 0, UIntPtr.Zero);
        mouse_event(0x0004, 0, 0, 0, UIntPtr.Zero);
    }

    public static string U(int[] codes) {
        var chars = new char[codes.Length];
        for (int i = 0; i < codes.Length; i++) chars[i] = (char)codes[i];
        return new string(chars);
    }

    private static void WriteWavHeader(BinaryWriter bw, int sampleRate, int dataBytes) {
        bw.Write(Encoding.ASCII.GetBytes("RIFF"));
        bw.Write(36 + dataBytes);
        bw.Write(Encoding.ASCII.GetBytes("WAVEfmt "));
        bw.Write(16);
        bw.Write((short)1);
        bw.Write((short)2);
        bw.Write(sampleRate);
        bw.Write(sampleRate * 4);
        bw.Write((short)4);
        bw.Write((short)16);
        bw.Write(Encoding.ASCII.GetBytes("data"));
        bw.Write(dataBytes);
    }

    private static short Clamp16(double v) {
        if (v > 1.0) v = 1.0;
        else if (v < -1.0) v = -1.0;
        int n = (int)Math.Round(v * 32767.0);
        if (n > 32767) return 32767;
        if (n < -32768) return -32768;
        return (short)n;
    }

    private static string Sha256Hex(string path) {
        using (var sha = SHA256.Create())
        using (var fs = File.OpenRead(path)) {
            byte[] hash = sha.ComputeHash(fs);
            var sb = new StringBuilder(hash.Length * 2);
            foreach (byte b in hash) sb.Append(b.ToString("x2"));
            return sb.ToString();
        }
    }

    public static string WriteSyntheticMix(string path, int sampleRate, double seconds) {
        string dir = Path.GetDirectoryName(path);
        if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
        int frames = (int)Math.Round(sampleRate * seconds);
        double twoPi = 2.0 * Math.PI;
        using (var fs = File.Create(path))
        using (var bw = new BinaryWriter(fs)) {
            WriteWavHeader(bw, sampleRate, frames * 4);
            for (int i = 0; i < frames; i++) {
                double t = i / (double)sampleRate;
                double beat = (t * 2.0) - Math.Floor(t * 2.0);
                double kickEnv = Math.Exp(-beat * 18.0);
                double snareGate = (((int)Math.Floor(t * 2.0) % 2) == 1) ? Math.Exp(-beat * 26.0) : 0.0;
                double voxGate = ((t >= 1.5 && t <= 5.5) || (t >= 7.5 && t <= 12.5)) ? (0.45 + 0.55 * Math.Sin(twoPi * 0.5 * t)) : 0.05;
                double vox = 0.24 * voxGate * (0.7 * Math.Sin(twoPi * 246.94 * t) + 0.3 * Math.Sin(twoPi * 493.88 * t));
                double bass = 0.22 * kickEnv * Math.Sin(twoPi * (55.0 + 75.0 * Math.Exp(-beat * 30.0)) * t);
                double chord = 0.10 * snareGate * (Math.Sin(twoPi * 261.63 * t) + Math.Sin(twoPi * 329.63 * t));
                double high = 0.05 * snareGate * Math.Sin(twoPi * 987.77 * t);
                bw.Write(Clamp16(vox + bass + chord + high));
                bw.Write(Clamp16((vox * 0.94) + bass + (chord * 1.04) - (high * 0.5)));
            }
        }
        return Sha256Hex(path);
    }

    public static string WriteRetakeSet(string songPath, string vocalsPath, string instPath, int sampleRate, double seconds) {
        foreach (string p in new[] { songPath, vocalsPath, instPath }) {
            string dir = Path.GetDirectoryName(p);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
        }
        int frames = (int)Math.Round(sampleRate * seconds);
        double twoPi = 2.0 * Math.PI;
        using (var fsSong = File.Create(songPath))
        using (var fsVox = File.Create(vocalsPath))
        using (var fsInst = File.Create(instPath))
        using (var bwSong = new BinaryWriter(fsSong))
        using (var bwVox = new BinaryWriter(fsVox))
        using (var bwInst = new BinaryWriter(fsInst)) {
            WriteWavHeader(bwSong, sampleRate, frames * 4);
            WriteWavHeader(bwVox, sampleRate, frames * 4);
            WriteWavHeader(bwInst, sampleRate, frames * 4);
            for (int i = 0; i < frames; i++) {
                double t = i / (double)sampleRate;
                short sv = Clamp16(0.22 * Math.Sin(twoPi * 246.94 * t));
                short si = Clamp16(0.20 * Math.Sin(twoPi * 110.0 * t));
                short ss = (short)(sv + si);
                bwSong.Write(ss); bwSong.Write(ss);
                bwVox.Write(sv); bwVox.Write(sv);
                bwInst.Write(si); bwInst.Write(si);
            }
        }
        return Sha256Hex(songPath);
    }
}
"@

$S_NOTICES     = [QaUtil]::U(@(51060,50857,32,50504,45236,32,183,32,44256,51648))
$S_CLOSE_KR    = [QaUtil]::U(@(45803,44592))
$S_NEW_BEAT    = [QaUtil]::U(@(49352,32,48708,53944,8230))
$S_DETAIL      = [QaUtil]::U(@(51221,48128,32,48372,44592))
$S_MANUAL      = [QaUtil]::U(@(51649,51217,32,49688,51221))
$S_COMING_SOON = [QaUtil]::U(@(51456,48708,32,51473))
$S_BETA        = [QaUtil]::U(@(48288,53440))
$S_CANCEL      = [QaUtil]::U(@(52712,49548))
$S_PLAY        = [QaUtil]::U(@(51116,49373))
$S_PAUSE         = [QaUtil]::U(@(51068,49884,32,51221,51648))
$S_PAUSE_COMPACT = [QaUtil]::U(@(51068,49884,51221,51648))
$S_HUMANIZE    = [QaUtil]::U(@(49552,47579))
$S_EXPORT_SONG = [QaUtil]::U(@(44257,51004,47196,32,45236,48372,45236,44592))
$S_ROTATE_PIN  = [QaUtil]::U(@(80,73,78,32,48320,44221))
$S_STOP_LINK   = [QaUtil]::U(@(50672,44208,32,51473,51648))
$S_BACK_LIST   = [QaUtil]::U(@(8249,32,44257,32,47785,47197))
$S_SONGS       = [QaUtil]::U(@(44257,32,47785,47197))
$S_CHECKLIST   = [QaUtil]::U(@(48156,47588,32,51204,32,51216,44160,54364))
$S_MASTER_BTN  = [QaUtil]::U(@(50756,49457,48376,32,47564,46308,44592))
$S_MASTER_GO   = [QaUtil]::U(@(47564,46308,44592))
$S_MASTER_PLAY = [QaUtil]::U(@(50756,49457,48376,32,46307,44592))
$S_PLAY_SYM    = [QaUtil]::U(@(9654))
$S_PAUSE_SYM   = [QaUtil]::U(@(8545))
$S_RETAKE_BTN  = [QaUtil]::U(@(51649,51217,32,45796,49884,32,48512,47476,44592,8230))
$NewBeatNames  = @($S_NEW_BEAT, 'New Beat')
$BackNames     = @($S_SONGS, 'Songs', $S_BACK_LIST, "$([char]8249) Songs", "$([char]8249) Song list")
$PlayNames     = @($S_PLAY_SYM, $S_PLAY, 'Play')
$PauseNames    = @($S_PAUSE_SYM, $S_PAUSE, $S_PAUSE_COMPACT, 'Pause')
$HumanizeNames = @($S_HUMANIZE, 'Humanize')
$ExportNames   = @($S_EXPORT_SONG, 'Export to Song')
$RetakeNames   = @($S_RETAKE_BTN, 'Record Your Own Vocals')
$PhoneGate     = "$S_COMING_SOON|Phone app connection coming soon|AfterTake Link.*still in the works"
$BeatBeta      = "$S_BETA|Beat Maker.*beta"

$script:GuiPassed = New-Object 'System.Collections.Generic.List[string]'
$script:GuiFailed = New-Object 'System.Collections.Generic.List[string]'
$script:GuiSkipped = New-Object 'System.Collections.Generic.List[string]'
$script:BenchRows = New-Object 'System.Collections.Generic.List[string]'
$script:BenchPassed = New-Object 'System.Collections.Generic.List[string]'
$script:BenchFailed = New-Object 'System.Collections.Generic.List[string]'

# Every step the click-through reports, by what its name starts with. Single source of truth: contract/product/gates.json.
$GatesJsonPath = Join-Path $PSScriptRoot '..\contract\product\gates.json'
if (-not (Test-Path -LiteralPath $GatesJsonPath -PathType Leaf)) {
    throw "Missing contract/product/gates.json at $GatesJsonPath"
}
$GatesSpec = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $GatesJsonPath).Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$RequiredGuiSteps = @($GatesSpec.live_qa.required_steps | ForEach-Object { [string]$_ })
if ($RequiredGuiSteps.Count -eq 0) {
    throw 'contract/product/gates.json: live_qa.required_steps is empty'
}
# What may be skipped: only for a device this computer does not have.
$SkippableGuiSteps = @('7b')

# gpu: DirectML runs the whole model. cpu: SCNet is kept off DirectML (`ort_exclude` in the engine's models.py), so
# the row is no proof of the GPU. The hybrid is one of them: its first stage runs on DirectML, SCNet after it does not.
$BenchCases = @(
    @{ kind = 'gpu'; slug = 'bench-vocals';      args = @('--mode', 'vocals', '--accept-research-weights') },
    @{ kind = 'cpu'; slug = 'bench-scnet';       args = @('--mode', '4stems', '--model', 'scnet', '--accept-research-weights') },
    @{ kind = 'cpu'; slug = 'bench-hybrid';      args = @('--mode', '4stems', '--model', 'hybrid', '--accept-research-weights') },
    @{ kind = 'gpu'; slug = 'bench-subroformer'; args = @('--mode', '4stems', '--model', 'subroformer', '--accept-research-weights') }
)
$BenchLabels = @{ gpu = 'DIRECTML_BENCH'; cpu = 'CPU_BENCH' }

function Record-Result([string]$name, [bool]$ok, [string]$detail) {
    $detail = $detail -replace '(?i)(pin[ =:]+)\d+', '$1[redacted]'
    if ($ok) {
        $script:GuiPassed.Add($name)
        Write-Host ("[PASS] {0}: {1}" -f $name, $detail)
    } else {
        $script:GuiFailed.Add(("{0} ({1})" -f $name, $detail))
        Write-Host ("[FAIL] {0}: {1}" -f $name, $detail)
    }
}

# Not tested, for want of a device. It is counted apart, and never as passed.
function Record-Skip([string]$name, [string]$detail) {
    $script:GuiSkipped.Add($name)
    Write-Host ("[SKIP] {0}: {1}" -f $name, $detail)
}

function Write-Utf8NoBom([string]$path, [string]$text) {
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($path, $text, $enc)
}

# --- The run's own folder. Nothing outside it is written, and only it is ever deleted. ---

$RunMarkerName = '.aftertake-qa-run'

function New-QaRun([string]$Parent) {
    $name = 'aftertake-qa-' + [guid]::NewGuid().ToString('N')
    $root = [System.IO.Path]::GetFullPath((Join-Path $Parent $name))
    if (Test-Path -LiteralPath $root) { throw "The run folder is already there: $root" }
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    Write-Utf8NoBom (Join-Path $root $RunMarkerName) $name
    foreach ($sub in @('projects', 'AppData\Roaming', 'AppData\Local', 'temp', 'models', 'native', 'runners')) {
        New-Item -ItemType Directory -Path (Join-Path $root $sub) -Force | Out-Null
    }
    return $root
}

function Test-QaRun([string]$Root) {
    if ([string]::IsNullOrWhiteSpace($Root)) { return $false }
    $name = Split-Path -Leaf $Root
    if ($name -cnotmatch '^aftertake-qa-[0-9a-f]{32}$') { return $false }
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return $false }
    $attributes = (Get-Item -LiteralPath $Root -Force).Attributes
    if ($attributes -band [System.IO.FileAttributes]::ReparsePoint) { return $false }
    $marker = Join-Path $Root $RunMarkerName
    if (-not (Test-Path -LiteralPath $marker -PathType Leaf)) { return $false }
    return ([System.IO.File]::ReadAllText($marker).Trim() -ceq $name)
}

# The only recursive delete in this script.
function Remove-QaRun([string]$Root) {
    if (-not (Test-QaRun $Root)) { throw "Refusing to delete a folder this script did not make: $Root" }
    Remove-Item -LiteralPath $Root -Recurse -Force
}

# Everything AfterTake.exe, its core and its engine keep for a user, moved into the run.
function Get-QaEnvironment([string]$Root) {
    return [ordered]@{
        APPDATA                    = Join-Path $Root 'AppData\Roaming'
        LOCALAPPDATA               = Join-Path $Root 'AppData\Local'
        TEMP                       = Join-Path $Root 'temp'
        TMP                        = Join-Path $Root 'temp'
        AFTERTAKE_PROJECTS         = Join-Path $Root 'projects'
        AFTERTAKE_PREFERENCES      = Join-Path $Root 'preferences.json'
        AFTERTAKE_CRASH_LOG        = Join-Path $Root 'crash.log'
        AFTERTAKE_MODEL_CACHE      = Join-Path $Root 'models'
        AFTERTAKE_MCP_STATE        = Join-Path $Root 'mcp_seen.json'
        AFTERTAKE_STEM_RUNNERS     = Join-Path $Root 'stem_runners.json'
        AFTERTAKE_RUNNER_ROOT      = Join-Path $Root 'runners'
        AFTERTAKE_NATIVE_CACHE     = Join-Path $Root 'native'
        AFTERTAKE_TEST             = '1'
        AFTERTAKE_DISABLE_UPDATES  = '1'
    }
}

# A child's variables: no AFTERTAKE_* of this machine's reaches it, then the run's own are set.
function Set-ChildEnvironment($StartInfo, $Values) {
    foreach ($key in @($StartInfo.EnvironmentVariables.Keys)) {
        if ($key -like 'AFTERTAKE_*') { $StartInfo.EnvironmentVariables.Remove($key) }
    }
    foreach ($key in $Values.Keys) { $StartInfo.EnvironmentVariables[$key] = [string]$Values[$key] }
}

# The same for a command run from this shell. Returns what was there, for Restore-ShellEnvironment.
function Push-ShellEnvironment($Values) {
    $before = @{}
    foreach ($entry in @(Get-ChildItem Env:)) {
        if ($entry.Name -like 'AFTERTAKE_*') {
            $before[$entry.Name] = $entry.Value
            Remove-Item -LiteralPath ("Env:" + $entry.Name)
        }
    }
    foreach ($key in $Values.Keys) {
        if (-not $before.ContainsKey($key)) { $before[$key] = [Environment]::GetEnvironmentVariable($key) }
        [Environment]::SetEnvironmentVariable($key, [string]$Values[$key])
    }
    return $before
}

function Restore-ShellEnvironment($Before) {
    foreach ($key in $Before.Keys) { [Environment]::SetEnvironmentVariable($key, $Before[$key]) }
}

# How many lines the app put in its crash log. A log that is there and cannot be read counts as one.
function Get-CrashLogLines([string]$CrashLog) {
    if (-not (Test-Path -LiteralPath $CrashLog)) { return 0 }
    try { $body = [System.IO.File]::ReadAllText($CrashLog) }
    catch { return 1 }
    return @($body -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count
}

# '4b' of '4b. TextBox Focus Guard (F-03)'.
function Get-StepId([string]$Name) { return ($Name -split '\.', 2)[0].Trim() }

# The one place a run becomes PASS or FAIL. The names of what passed, failed and was skipped are held to the steps and
# the benchmarks a run has to have ($RequiredGuiSteps, $BenchCases): nothing that did not run counts as passed.
function Get-QaVerdict([string[]]$GuiPassed, [string[]]$GuiFailed, [string[]]$GuiSkipped, [int]$CrashLogLines,
                       [string[]]$BenchPassed, [string[]]$BenchFailed, [bool]$SkipBench, [string]$ErrorText = '', [bool]$RequireFull = $false) {
    $passed = @($GuiPassed | Where-Object { $_ } | ForEach-Object { Get-StepId $_ })
    $failed = @($GuiFailed | Where-Object { $_ } | ForEach-Object { Get-StepId $_ })
    $skipped = @($GuiSkipped | Where-Object { $_ } | ForEach-Object { Get-StepId $_ })
    $missing = @($RequiredGuiSteps | Where-Object { ($passed -cnotcontains $_) -and ($failed -cnotcontains $_) -and ($skipped -cnotcontains $_) })
    $refused = @($skipped | Where-Object { $SkippableGuiSteps -cnotcontains $_ })
    $gui = 'PASS'
    if ($skipped.Count -gt 0) { $gui = 'PARTIAL' }
    if (($failed.Count -gt 0) -or ($missing.Count -gt 0) -or ($refused.Count -gt 0) -or ($CrashLogLines -gt 0)) { $gui = 'FAIL' }

    $broken = @($BenchFailed | Where-Object { $_ })
    $rows = @{}
    foreach ($kind in @('gpu', 'cpu')) {
        $expected = @($BenchCases | Where-Object { $_.kind -eq $kind } | ForEach-Object { $_.slug })
        $done = @($expected | Where-Object { ($BenchPassed -ccontains $_) -and ($broken -cnotcontains $_) })
        $rows[$kind] = 'FAIL'
        if ($SkipBench) { $rows[$kind] = 'SKIPPED' }
        elseif (($expected.Count -gt 0) -and ($done.Count -eq $expected.Count)) { $rows[$kind] = 'PASS' }
    }
    $bench = 'PASS'
    if ($SkipBench) { $bench = 'SKIPPED' }
    elseif (($rows['gpu'] -ne 'PASS') -or ($rows['cpu'] -ne 'PASS') -or ($broken.Count -gt 0)) { $bench = 'FAIL' }

    $code = 0
    if (($gui -eq 'FAIL') -or ($bench -eq 'FAIL') -or (-not [string]::IsNullOrEmpty($ErrorText))) { $code = 1 }
    elseif ($RequireFull -and (($gui -ne 'PASS') -or ($bench -ne 'PASS'))) { $code = 3 }
    return [pscustomobject]@{
        gui_status = $gui; gui_missing = $missing; bench_status = $bench
        gpu_bench_status = $rows['gpu']; cpu_bench_status = $rows['cpu']; exit_code = $code
    }
}

# --- What a benchmark row proves ---

# What nvidia-smi says of the GPU, and whether it answered. A program that is not there throws; one that fails (no
# driver, no GPU) only leaves an exit code.
function Get-GpuReport {
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $said = @(& nvidia-smi --query-gpu=name,driver_version,memory.used,memory.total --format=csv,noheader 2>&1 | ForEach-Object { [string]$_ }) -join ' | '
        $ok = ($LASTEXITCODE -eq 0) -and (-not [string]::IsNullOrWhiteSpace($said))
        return [pscustomobject]@{ ok = $ok; text = $said }
    }
    catch { return [pscustomobject]@{ ok = $false; text = $_.Exception.Message } }
    finally { $ErrorActionPreference = $oldEap }
}

function Get-Field($Object, [string]$Name) {
    if (($null -eq $Object) -or ($null -eq $Object.PSObject.Properties[$Name])) { return $null }
    return $Object.PSObject.Properties[$Name].Value
}

# Why a split that ended well still fails its row, or ''. onnxruntime goes over to the CPU without an error, so what ran
# is read from stems.json's `source` and never taken from the exit code.
function Get-BenchProblem([string]$Kind, $Source, [bool]$GpuAnswers) {
    $provider = Get-Field $Source 'execution_provider'
    $fallback = Get-Field $Source 'cpu_fallback'
    $wanted = if ($Kind -eq 'cpu') { 'CPUExecutionProvider' } else { 'DmlExecutionProvider' }
    if ($provider -cne $wanted) { return ("ran on '{0}', not on {1}" -f $provider, $wanted) }
    if (-not ($fallback -is [bool])) { return 'stems.json does not say whether the CPU took over' }
    if ($fallback) { return 'the CPU took over work that was asked of DirectML' }
    if (($Kind -ne 'cpu') -and (-not $GpuAnswers)) { return 'nvidia-smi does not answer, so no GPU is proven' }
    return ''
}

# --- What the screen has to show ---

$TimeText = '^(\d{2,}):(\d{2}(?:\.\d+)?) / \d{2,}:\d{2}(?:\.\d+)?$'

# The seconds played in a time text ('00:01.5 / 00:16.0'), or $null when it is none.
function Get-PlaybackSeconds([string]$Text) {
    $m = [regex]::Match($Text, $TimeText)
    if (-not $m.Success) { return $null }
    $invariant = [System.Globalization.CultureInfo]::InvariantCulture
    return (60.0 * [double]::Parse($m.Groups[1].Value, $invariant)) + [double]::Parse($m.Groups[2].Value, $invariant)
}

# The recording part of the retake step. A computer without a microphone has nothing to record with: that is a skip.
# With one, a capture that does not start, or does not stop, is a failure.
function Get-MicVerdict([int]$Devices, [bool]$Started, [bool]$Stopped) {
    if ($Started -and $Stopped) { return 'PASS' }
    if ((-not $Started) -and ($Devices -eq 0)) { return 'SKIPPED' }
    return 'FAIL'
}

# What the bundle was built from, as its own manifest says it (git_commit, and git_dirty: with changes that are in no
# commit). Never guessed from the folder's git.
function Get-BundleFact([string]$BundleDir, [string]$Name) {
    $manifest = Join-Path $BundleDir 'bundle-manifest.json'
    if (-not (Test-Path -LiteralPath $manifest)) { return $null }
    try {
        $doc = Get-Content -LiteralPath $manifest -Raw -Encoding UTF8 | ConvertFrom-Json
        return Get-Field $doc $Name
    }
    catch { return $null }
}

function Get-BundleCommit([string]$BundleDir) { return Get-BundleFact $BundleDir 'git_commit' }

function Get-Sha256([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Initialize-SyntheticProjects([string]$ProjectsRoot) {
    if (@(Get-ChildItem -LiteralPath $ProjectsRoot -Force -ErrorAction SilentlyContinue).Count -gt 0) {
        throw "The projects folder of a new run is not empty: $ProjectsRoot"
    }
    New-Item -ItemType Directory -Path $ProjectsRoot -Force | Out-Null

    $songDir = Join-Path $ProjectsRoot 'synthetic-qa-song'
    New-Item -ItemType Directory -Path $songDir -Force | Out-Null
    $songSha = [QaUtil]::WriteSyntheticMix((Join-Path $songDir 'audio.wav'), 48000, 16.0)
    $songProjJson = @{
        schema_version = 1
        title          = 'Synthetic QA Song'
        slug           = 'synthetic-qa-song'
        audio          = 'audio.wav'
        sample_rate    = 48000
        channels       = 2
        duration       = 16.0
        audio_sha256   = $songSha
    } | ConvertTo-Json -Depth 5
    Write-Utf8NoBom (Join-Path $songDir 'project.json') $songProjJson

    $songMarksJson = @{
        schema_version = 1
        marks = @(
            @{
                id      = 'm1'
                start   = 2.0
                end     = 5.0
                kind    = 'noise'
                note    = ''
                amount  = 'normal'
                keep    = @()
                status  = 'open'
                created = '2026-12-16T00:00:00Z'
                updated = '2026-12-16T00:00:00Z'
            }
        )
    } | ConvertTo-Json -Depth 6
    Write-Utf8NoBom (Join-Path $songDir 'marks.json') $songMarksJson

    $retakeDir = Join-Path $ProjectsRoot 'retake-qa-song'
    $stemsDir = Join-Path $retakeDir 'stems'
    New-Item -ItemType Directory -Path $stemsDir -Force | Out-Null
    $retakeSha = [QaUtil]::WriteRetakeSet(
        (Join-Path $retakeDir 'audio.wav'),
        (Join-Path $stemsDir 'vocals.wav'),
        (Join-Path $stemsDir 'instrumental.wav'),
        48000,
        6.0
    )

    $retakeProjJson = @{
        schema_version = 1
        title          = 'Retake QA Song'
        slug           = 'retake-qa-song'
        audio          = 'audio.wav'
        sample_rate    = 48000
        channels       = 2
        duration       = 6.0
        audio_sha256   = $retakeSha
    } | ConvertTo-Json -Depth 5
    Write-Utf8NoBom (Join-Path $retakeDir 'project.json') $retakeProjJson

    $retakeStemsJson = @{
        schema_version = 1
        audio_sha256   = $retakeSha
        source = @{
            provider        = 'aftertake-beat'
            license_tier    = 'cleared'
            commercial_safe = $true
            sample_locked   = $true
            residual_rms_db = -140.0
        }
        parts = @(
            @{
                part          = 'vocals'
                name          = 'Vocals'
                file          = 'stems/vocals.wav'
                fix           = $true
                pitch_ok      = $true
                sample_locked = $true
            },
            @{
                part          = 'instrumental'
                name          = 'Instrumental'
                file          = 'stems/instrumental.wav'
                fix           = $true
                pitch_ok      = $true
                sample_locked = $true
            }
        )
    } | ConvertTo-Json -Depth 6
    Write-Utf8NoBom (Join-Path $retakeDir 'stems.json') $retakeStemsJson

    $retakeMarksJson = @{
        schema_version = 1
        marks = @(
            @{
                id      = 'm1'
                start   = 1.5
                end     = 4.0
                kind    = 'noise'
                note    = ''
                amount  = 'normal'
                keep    = @()
                status  = 'open'
                created = '2026-12-16T00:00:00Z'
                updated = '2026-12-16T00:00:00Z'
            }
        )
    } | ConvertTo-Json -Depth 6
    Write-Utf8NoBom (Join-Path $retakeDir 'marks.json') $retakeMarksJson
}

function Get-AppRoots([int]$ProcessId) {
    $cond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty,
        $ProcessId
    )
    $found = [System.Windows.Automation.AutomationElement]::RootElement.FindAll(
        [System.Windows.Automation.TreeScope]::Children,
        $cond
    )
    $list = New-Object 'System.Collections.Generic.List[System.Windows.Automation.AutomationElement]'
    for ($i = 0; $i -lt $found.Count; $i = $i - (-1)) {
        $list.Add($found.Item($i))
    }
    return ,$list
}

function Find-ElementsByType([int]$ProcessId, [System.Windows.Automation.ControlType]$ControlType) {
    $out = New-Object 'System.Collections.Generic.List[System.Windows.Automation.AutomationElement]'
    $cond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        $ControlType
    )
    $roots = Get-AppRoots $ProcessId
    foreach ($root in $roots) {
        try {
            $all = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)
            for ($i = 0; $i -lt $all.Count; $i = $i - (-1)) {
                $out.Add($all.Item($i))
            }
        }
        catch {
            # Control tree may refresh mid-tick.
        }
    }
    return ,$out
}

function Get-SafeName($el) {
    try { return [string]$el.Current.Name }
    catch { return '' }
}

function Get-SafeAutomationId($el) {
    try { return [string]$el.Current.AutomationId }
    catch { return '' }
}

function Is-TitleBarButton($el) {
    $aid = Get-SafeAutomationId $el
    return ($aid -eq 'Close') -or ($aid -eq 'Minimize') -or ($aid -eq 'Maximize') -or ($aid -eq 'Restore')
}

function Find-Button([int]$ProcessId, [string[]]$ExactNames, [string[]]$ContainsNames = @()) {
    $buttons = Find-ElementsByType $ProcessId ([System.Windows.Automation.ControlType]::Button)
    # UIA may expose a trailing ellipsis as one character or three dots.
    $suffix = [char[]]@([char]8230, '.')
    foreach ($b in $buttons) {
        if (Is-TitleBarButton $b) { continue }
        $name = Get-SafeName $b
        if (-not $name) { continue }
        foreach ($ex in $ExactNames) {
            if ($ex -and $name.TrimEnd($suffix) -eq $ex.TrimEnd($suffix)) { return $b }
        }
    }
    foreach ($b in $buttons) {
        if (Is-TitleBarButton $b) { continue }
        $name = Get-SafeName $b
        if (-not $name) { continue }
        foreach ($sub in $ContainsNames) {
            if ($name.IndexOf($sub, [System.StringComparison]::Ordinal) -ge 0) { return $b }
        }
    }
    return $null
}

function Wait-Button([int]$ProcessId, [string[]]$ExactNames, [string[]]$ContainsNames = @(), [int]$TimeoutMs = 10000) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        $b = Find-Button -ProcessId $ProcessId -ExactNames $ExactNames -ContainsNames $ContainsNames
        if ($null -ne $b) { return $b }
        Start-Sleep -Milliseconds 120
    }
    return $null
}

function Invoke-Button($btn, [int]$WaitAfterMs = 180) {
    $pat = $btn.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
    $pat.Invoke()
    if ($WaitAfterMs -gt 0) { Start-Sleep -Milliseconds $WaitAfterMs }
}

function Get-AllTexts([int]$ProcessId) {
    $list = New-Object 'System.Collections.Generic.List[string]'
    $items = Find-ElementsByType $ProcessId ([System.Windows.Automation.ControlType]::Text)
    foreach ($el in $items) {
        $n = Get-SafeName $el
        if (-not [string]::IsNullOrWhiteSpace($n)) { $list.Add($n) }
    }
    return ,$list
}

function Wait-TextMatching([int]$ProcessId, [string]$Regex, [int]$TimeoutMs = 10000) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        $texts = Get-AllTexts $ProcessId
        foreach ($t in $texts) {
            if ($t -match $Regex) { return $t }
        }
        Start-Sleep -Milliseconds 120
    }
    return $null
}

function Read-PlaybackSeconds([int]$ProcessId, [int]$TimeoutMs = 2500) {
    return Get-PlaybackSeconds ([string](Wait-TextMatching -ProcessId $ProcessId -Regex $TimeText -TimeoutMs $TimeoutMs))
}

# The first time shown that is later than $Seconds, or $null. A text that stands still is no playback.
function Wait-PlaybackPast([int]$ProcessId, $Seconds, [int]$TimeoutMs = 4000) {
    if ($null -eq $Seconds) { return $null }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        foreach ($t in (Get-AllTexts $ProcessId)) {
            $now = Get-PlaybackSeconds $t
            if (($null -ne $now) -and ($now -gt $Seconds)) { return $now }
        }
        Start-Sleep -Milliseconds 120
    }
    return $null
}

function Get-UiSnapshot([int]$ProcessId) {
    $btnNames = New-Object 'System.Collections.Generic.List[string]'
    foreach ($b in (Find-ElementsByType $ProcessId ([System.Windows.Automation.ControlType]::Button))) {
        $n = Get-SafeName $b
        if (-not [string]::IsNullOrWhiteSpace($n)) { $btnNames.Add($n) }
    }
    $txtNames = New-Object 'System.Collections.Generic.List[string]'
    foreach ($t in (Get-AllTexts $ProcessId)) {
        $txtNames.Add($t)
        if ($txtNames.Count -ge 12) { break }
    }
    return ("buttons=[{0}] texts=[{1}]" -f ($btnNames -join ', '), ($txtNames -join ' | '))
}

function Require-Button([int]$ProcessId, [string[]]$ExactNames, [string[]]$ContainsNames = @(), [int]$TimeoutMs = 10000) {
    $b = Wait-Button -ProcessId $ProcessId -ExactNames $ExactNames -ContainsNames $ContainsNames -TimeoutMs $TimeoutMs
    if ($null -eq $b) {
        $allWant = New-Object 'System.Collections.Generic.List[string]'
        foreach ($x in $ExactNames) { if ($x) { $allWant.Add($x) } }
        foreach ($x in $ContainsNames) { if ($x) { $allWant.Add($x) } }
        $want = $allWant -join '/'
        $snap = Get-UiSnapshot $ProcessId
        throw ("Button not found [{0}] after {1}ms ({2})" -f $want, $TimeoutMs, $snap)
    }
    return $b
}

function Require-SongStage([int]$ProcessId) {
    Require-ShellControl $ProcessId 'DetailToggle' | Out-Null
    return Require-ShellControl $ProcessId 'StemsButton'
}

function Invoke-ToggleControl($el, [int]$WaitAfterMs = 180) {
    $togglePat = $null
    if ($el.TryGetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern, [ref]$togglePat) -and $null -ne $togglePat) {
        if ($togglePat.Current.ToggleState -ne [System.Windows.Automation.ToggleState]::On) {
            $togglePat.Toggle()
        }
    }
    else {
        Invoke-Button $el 0
    }
    if ($WaitAfterMs -gt 0) { Start-Sleep -Milliseconds $WaitAfterMs }
}

function Enable-SongSpectrogram([int]$ProcessId) {
    Require-SongStage $ProcessId | Out-Null
    Invoke-Button (Require-ShellControl $ProcessId 'Settings') 250
    $target = $null
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($timer.ElapsedMilliseconds -lt 5000) {
        foreach ($controlType in @([System.Windows.Automation.ControlType]::Button, [System.Windows.Automation.ControlType]::CheckBox)) {
            foreach ($item in (Find-ElementsByType $ProcessId $controlType)) {
                if ((Get-SafeAutomationId $item) -eq 'SpectrumToggle') {
                    # The rail has a plain Button with the same id behind the modal dialog; only the Settings switch toggles.
                    $tp = $null
                    if ($item.Current.IsEnabled -and $item.TryGetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern, [ref]$tp) -and $null -ne $tp) {
                        $target = $item
                        break
                    }
                }
            }
            if ($null -ne $target) { break }
        }
        if ($null -ne $target) { break }
        Start-Sleep -Milliseconds 100
    }
    if ($null -eq $target) {
        Close-DialogIfPresent $ProcessId | Out-Null
        throw 'Missing SpectrumToggle in Settings dialog'
    }
    Invoke-ToggleControl $target 180
    if (-not (Close-DialogIfPresent $ProcessId)) {
        throw 'Failed to close Settings dialog after enabling spectrogram'
    }
    Start-Sleep -Milliseconds 900
}

function Expand-ManualTools([int]$ProcessId) {
    $closed = @("$([char]9656) $S_MANUAL", "$([char]9656) Manual")
    $opened = @("$([char]9662) $S_MANUAL", "$([char]9662) Manual")
    $toggle = Require-Button -ProcessId $ProcessId -ExactNames ($closed + $opened) -TimeoutMs 5000
    if ($closed -contains (Get-SafeName $toggle)) {
        Invoke-Button $toggle
        Require-Button -ProcessId $ProcessId -ExactNames $opened -TimeoutMs 5000 | Out-Null
    }
}

function Require-ShellControl([int]$ProcessId, [string]$AutomationId, [switch]$Menu) {
    $type = if ($Menu) { [System.Windows.Automation.ControlType]::MenuItem } else { [System.Windows.Automation.ControlType]::Button }
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    do {
        foreach ($item in (Find-ElementsByType $ProcessId $type)) {
            if ((Get-SafeAutomationId $item) -eq $AutomationId) { return $item }
        }
        Start-Sleep -Milliseconds 100
    } while ($timer.ElapsedMilliseconds -lt 5000)
    throw "Missing shell control $AutomationId"
}

# Whether the record button came to show its name at rest ($AtRest) or another one, in time. Opening a device takes a while.
function Wait-RecordButton([int]$ProcessId, [string]$RestName, [bool]$AtRest, [int]$TimeoutMs = 5000) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        $resting = ((Get-SafeName (Require-ShellControl $ProcessId 'Retake.Record')) -eq $RestName)
        if ($resting -eq $AtRest) { return $true }
        Start-Sleep -Milliseconds 120
    }
    return $false
}

function Require-Edit([int]$ProcessId, [string]$AutomationId) {
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    do {
        foreach ($item in (Find-ElementsByType $ProcessId ([System.Windows.Automation.ControlType]::Edit))) {
            if ((Get-SafeAutomationId $item) -eq $AutomationId) { return $item }
        }
        Start-Sleep -Milliseconds 100
    } while ($timer.ElapsedMilliseconds -lt 5000)
    throw ("Missing text box {0} ({1})" -f $AutomationId, (Get-UiSnapshot $ProcessId))
}

function Find-DialogCloseButton([int]$ProcessId) {
    $buttons = Find-ElementsByType $ProcessId ([System.Windows.Automation.ControlType]::Button)
    foreach ($b in $buttons) {
        if ((Get-SafeAutomationId $b) -eq 'CloseButton') { return $b }
    }
    return $null
}

function Close-DialogIfPresent([int]$ProcessId) {
    $btn = Find-DialogCloseButton $ProcessId
    if ($null -ne $btn) {
        try { Invoke-Button $btn 150 } catch { }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($sw.ElapsedMilliseconds -lt 2500) {
            if ($null -eq (Find-DialogCloseButton $ProcessId)) {
                Start-Sleep -Milliseconds 250
                return $true
            }
            Start-Sleep -Milliseconds 100
        }
        return $false
    }
    foreach ($label in @('Close', $S_CLOSE_KR, 'Cancel', $S_CANCEL)) {
        $btn = Find-Button -ProcessId $ProcessId -ExactNames @($label)
        if ($null -ne $btn) {
            try { Invoke-Button $btn 150 } catch { }
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            while ($sw.ElapsedMilliseconds -lt 2500) {
                $still = Find-Button -ProcessId $ProcessId -ExactNames @($label)
                if ($null -eq $still) {
                    Start-Sleep -Milliseconds 250
                    return $true
                }
                Start-Sleep -Milliseconds 100
            }
            return $false
        }
    }
    return $false
}

function Dismiss-AnyAlert([int]$ProcessId) {
    $texts = ''
    try { $texts = (Get-AllTexts $ProcessId | Select-Object -First 8) -join ' | ' } catch { }
    Close-DialogIfPresent $ProcessId | Out-Null
    return $texts
}

function Assert-ProcessAlive($proc, [string]$StepName) {
    if ($proc.HasExited) {
        throw ("AfterTake.exe exited before {0} with code {1}" -f $StepName, $proc.ExitCode)
    }
}

function Run-LiveGuiQA([string]$ExePath, $Environment) {
    $ProjectsRoot = $Environment['AFTERTAKE_PROJECTS']
    $CrashLog = $Environment['AFTERTAKE_CRASH_LOG']
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ExePath
    $psi.WorkingDirectory = Split-Path -Parent $ExePath
    $psi.UseShellExecute = $false
    Set-ChildEnvironment $psi $Environment

    $proc = [System.Diagnostics.Process]::Start($psi)
    if ($null -eq $proc) { throw ("Failed to start {0}" -f $ExePath) }

    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $mainWin = $null
        while ($sw.ElapsedMilliseconds -lt 20000) {
            if ($proc.HasExited) { throw ("AfterTake.exe exited prematurely with code {0}" -f $proc.ExitCode) }
            $roots = Get-AppRoots $proc.Id
            if ($roots.Count -gt 0) {
                $mainWin = $roots[0]
                break
            }
            Start-Sleep -Milliseconds 150
        }
        if ($null -eq $mainWin) { throw 'Timed out waiting for AfterTake.exe main window' }
        $rect = $mainWin.Current.BoundingRectangle
        $hwnd = [IntPtr]$mainWin.Current.NativeWindowHandle
        $songLabel = 'Synthetic QA Song'
        $retakeSongLabel = 'Retake QA Song'

        $newBeatBtn = Wait-Button -ProcessId $proc.Id -ExactNames $NewBeatNames -TimeoutMs 5000
        $songBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($songLabel) -TimeoutMs 5000
        Invoke-Button (Require-ShellControl $proc.Id 'Overflow')
        $linkBtn = Require-ShellControl $proc.Id 'Phone' -Menu
        $noticesBtn = Require-ShellControl $proc.Id 'Notices' -Menu

        $libOk = ($hwnd -ne [IntPtr]::Zero) -and ($rect.Width -ge 400) -and ($null -ne $linkBtn) -and ($null -ne $newBeatBtn) -and ($null -ne $songBtn) -and ($null -ne $noticesBtn)
        Record-Result '1. Library Window & Projects' $libOk ("rect={0}x{1} hwnd={2}" -f [int]$rect.Width, [int]$rect.Height, $hwnd)

        # 2. Link Dialog (P0-5)
        try {
            Invoke-Button $linkBtn 300
            $notice = Wait-TextMatching -ProcessId $proc.Id -Regex $PhoneGate -TimeoutMs 4000
            if ($notice) {
                $closed = Close-DialogIfPresent $proc.Id
                Record-Result '2. Phone Link gated' $closed 'Coming soon notice'
            } else {
                $pinBefore = Wait-TextMatching -ProcessId $proc.Id -Regex 'PIN \d{6}' -TimeoutMs 6000
                $texts = Get-AllTexts $proc.Id
                $uriLine = ($texts | Where-Object { $_ -match '^aftertake-link://' } | Select-Object -First 1)
                $hasPrivateLan = $false
                if ($uriLine -and $uriLine -match 'https?://(192\.168\.|10\.|172\.(1[6-9]|2[0-9]|3[01])\.)') {
                    $hasPrivateLan = $true
                }
                $rotateBtn = Wait-Button -ProcessId $proc.Id -ExactNames @('Rotate PIN', $S_ROTATE_PIN) -TimeoutMs 3000
                $pinAfter = $pinBefore
                if ($null -ne $rotateBtn) {
                    Invoke-Button $rotateBtn 300
                    $pinAfter = Wait-TextMatching -ProcessId $proc.Id -Regex 'PIN \d{6}' -TimeoutMs 4000
                }
                $stopBtn = Find-Button -ProcessId $proc.Id -ExactNames @('Stop Link', $S_STOP_LINK)
                if ($null -ne $stopBtn) { Invoke-Button $stopBtn 200 }
                $closed = Close-DialogIfPresent $proc.Id
                $linkOk = ($null -ne $uriLine) -and ($null -ne $pinBefore) -and ($null -ne $pinAfter) -and ($pinBefore -ne $pinAfter) -and (-not $hasPrivateLan) -and $closed
                Record-Result '2. Link Dialog (Tailscale-default & PIN rotate)' $linkOk ("rotated={0} lanInUri={1}" -f ($pinBefore -ne $pinAfter), $hasPrivateLan)
            }
        }
        catch {
            Close-DialogIfPresent $proc.Id | Out-Null
            Record-Result '2. Link Dialog (Tailscale-default & PIN rotate)' $false $_.Exception.Message
        }

        # 3. Notices Dialog
        try {
            Invoke-Button (Require-ShellControl $proc.Id 'Overflow')
            $noticesBtn = Require-ShellControl $proc.Id 'Notices' -Menu
            Invoke-Button $noticesBtn 350
            $allTexts = Get-AllTexts $proc.Id
            $hasTexts = ($allTexts.Count -gt 4)
            $closed = Close-DialogIfPresent $proc.Id
            Record-Result '3. Terms & Notices Dialog' ($hasTexts -and $closed) ("texts={0} closed={1}" -f $allTexts.Count, $closed)
        }
        catch {
            Close-DialogIfPresent $proc.Id | Out-Null
            Record-Result '3. Terms & Notices Dialog' $false $_.Exception.Message
        }

        # 4. Song Workbench: Spectrogram, Live WASAPI Play/Pause, TextBox Focus Guard (F-03)
        try {
            Assert-ProcessAlive $proc 'Step 4'
            $songBtn = Require-Button -ProcessId $proc.Id -ExactNames @($songLabel) -TimeoutMs 6000
            Invoke-Button $songBtn 600
            Enable-SongSpectrogram $proc.Id
            $playBtn = Require-Button -ProcessId $proc.Id -ExactNames $PlayNames -TimeoutMs 5000
            $timeBefore = Read-PlaybackSeconds $proc.Id

            Invoke-Button $playBtn 950
            if ($null -ne (Find-DialogCloseButton $proc.Id)) {
                $audioAlert = Dismiss-AnyAlert $proc.Id
                Record-Result '4a. Song Spectrogram & Live WASAPI Play/Pause' $false ("audio alert dismissed: '{0}'" -f $audioAlert)
            } else {
                $pauseBtn = Wait-Button -ProcessId $proc.Id -ExactNames $PauseNames -TimeoutMs 3000
                $timePlaying = Wait-PlaybackPast $proc.Id $timeBefore
                if ($null -ne $pauseBtn) { Invoke-Button $pauseBtn 250 }
                $backPlay = Wait-Button -ProcessId $proc.Id -ExactNames $PlayNames -TimeoutMs 3000
                $playOk = ($null -ne $pauseBtn) -and ($null -ne $timePlaying) -and ($null -ne $backPlay)
                Record-Result '4a. Song Spectrogram & Live WASAPI Play/Pause' $playOk ("time='{0}'->'{1}' pause={2} playAgain={3}" -f $timeBefore, $timePlaying, ($null -ne $pauseBtn), ($null -ne $backPlay))
            }

            $markBtn = Require-Button -ProcessId $proc.Id -ExactNames @() -ContainsNames @('00:02') -TimeoutMs 4000
            $markersBefore = Get-SafeName (Require-ShellControl $proc.Id 'Pane.Marks')
            Invoke-Button $markBtn 450
            $noteBox = $null
            $manualClosed = @("$([char]9656) $S_MANUAL", "$([char]9656) Manual")
            $waitNote = [System.Diagnostics.Stopwatch]::StartNew()
            while ($waitNote.ElapsedMilliseconds -lt 2500) {
                foreach ($item in (Find-ElementsByType $proc.Id ([System.Windows.Automation.ControlType]::Edit))) {
                    if ((Get-SafeAutomationId $item) -eq 'MarkNote') { $noteBox = $item; break }
                }
                if ($null -ne $noteBox) { break }
                if ($null -ne (Find-Button -ProcessId $proc.Id -ExactNames $manualClosed) -and $waitNote.ElapsedMilliseconds -ge 1000) {
                    Expand-ManualTools $proc.Id
                    break
                }
                Start-Sleep -Milliseconds 100
            }
            if ($null -eq $noteBox) {
                if ($null -ne (Find-Button -ProcessId $proc.Id -ExactNames $manualClosed)) {
                    Expand-ManualTools $proc.Id
                }
                $noteBox = Require-Edit $proc.Id 'MarkNote'
            }
            [QaUtil]::ForceForeground($hwnd)
            Start-Sleep -Milliseconds 150
            try { $noteBox.SetFocus() } catch { }
            Start-Sleep -Milliseconds 150
            if (-not $noteBox.Current.HasKeyboardFocus) {
                $r = $noteBox.Current.BoundingRectangle
                if (($r.Width -gt 4) -and ($r.Height -gt 4)) {
                    [QaUtil]::ClickAt([int]($r.Left + $r.Width / 2), [int]($r.Top + $r.Height / 2))
                    Start-Sleep -Milliseconds 150
                }
            }
            $focused = $noteBox.Current.HasKeyboardFocus
            [System.Windows.Forms.SendKeys]::SendWait('m r l 1 test')
            Start-Sleep -Milliseconds 250
            $vp = $noteBox.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
            $noteVal = [string]$vp.Current.Value
            $stillPaused = ($null -ne (Find-Button -ProcessId $proc.Id -ExactNames $PlayNames))
            $markersAfter = Get-SafeName (Require-ShellControl $proc.Id 'Pane.Marks')
            $focusOk = ($noteVal.Length -ge 8) -and $stillPaused -and ($markersAfter -eq $markersBefore)
            Record-Result '4b. TextBox Focus Guard (F-03)' $focusOk ("note='{0}' stillPaused={1} markers={2}->{3} focused={4}" -f $noteVal, $stillPaused, $markersBefore, $markersAfter, $focused)
        }
        catch {
            $errCtx = Dismiss-AnyAlert $proc.Id
            Record-Result '4. Song Workbench' $false ("{0} | ui='{1}'" -f $_.Exception.Message, $errCtx)
        }

        # 5. Release Checklist Dialog
        try {
            Assert-ProcessAlive $proc 'Step 5'
            Invoke-Button (Require-ShellControl $proc.Id 'Pane.Master')
            $chkBtn = Require-Button -ProcessId $proc.Id -ExactNames @($S_CHECKLIST, 'Release checklist') -TimeoutMs 5000
            Invoke-Button $chkBtn 450
            $texts = Get-AllTexts $proc.Id
            $closed = Close-DialogIfPresent $proc.Id
            Record-Result '5. Release Checklist Dialog' (($texts.Count -ge 6) -and $closed) ("texts={0} closed={1}" -f $texts.Count, $closed)
        }
        catch {
            $errCtx = Dismiss-AnyAlert $proc.Id
            Record-Result '5. Release Checklist Dialog' $false ("{0} | ui='{1}'" -f $_.Exception.Message, $errCtx)
        }

        # 6. Master Render via Bundled Engine (F-07)
        try {
            Assert-ProcessAlive $proc 'Step 6'
            $masterBtn = Require-Button -ProcessId $proc.Id -ExactNames @($S_MASTER_BTN, 'Build master') -TimeoutMs 5000
            Invoke-Button $masterBtn 350
            $goBtn = Require-Button -ProcessId $proc.Id -ExactNames @($S_MASTER_GO, 'Make') -TimeoutMs 4000
            Invoke-Button $goBtn 350
            $masterJsonPath = Join-Path (Join-Path $ProjectsRoot 'synthetic-qa-song') 'master.json'
            $waitMaster = [System.Diagnostics.Stopwatch]::StartNew()
            while (($waitMaster.ElapsedMilliseconds -lt 60000) -and (-not (Test-Path -LiteralPath $masterJsonPath))) {
                Start-Sleep -Milliseconds 400
            }
            $listenBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($S_MASTER_PLAY, 'Listen to master') -TimeoutMs 8000
            $hasMasterFile = Test-Path -LiteralPath $masterJsonPath
            $masterOk = $hasMasterFile -and ($null -ne $listenBtn)
            if (-not $masterOk) {
                $alertNote = (Get-AllTexts $proc.Id | Select-Object -Last 4) -join ' | '
                Close-DialogIfPresent $proc.Id | Out-Null
                Record-Result '6. Master Render via Bundled Engine (F-07)' $false ("masterJson={0} listenBtn={1} ui='{2}'" -f $hasMasterFile, ($null -ne $listenBtn), $alertNote)
            } else {
                Record-Result '6. Master Render via Bundled Engine (F-07)' $true 'masterJson=True listenBtn=True'
            }
        }
        catch {
            $errCtx = Dismiss-AnyAlert $proc.Id
            Record-Result '6. Master Render via Bundled Engine (F-07)' $false ("{0} | ui='{1}'" -f $_.Exception.Message, $errCtx)
        }

        # 7. Vocal Retake: the dialog (7a), and a recording where there is a microphone (7b)
        $micReported = $false
        try {
            Assert-ProcessAlive $proc 'Step 7'
            $backBtn = Require-Button -ProcessId $proc.Id -ExactNames $BackNames -TimeoutMs 5000
            Invoke-Button $backBtn 450
            $retakeSongBtn = Require-Button -ProcessId $proc.Id -ExactNames @($retakeSongLabel) -TimeoutMs 6000
            Invoke-Button $retakeSongBtn 600
            $retakeMarkBtn = Require-Button -ProcessId $proc.Id -ExactNames @() -ContainsNames @('00:01') -TimeoutMs 6000
            Invoke-Button $retakeMarkBtn 400
            # Some markers expose Retake directly. For the rest it lives inside DirectEdit or Manual.
            $manualClosed = @("$([char]9656) $S_MANUAL", "$([char]9656) Manual")
            $waitRetake = [System.Diagnostics.Stopwatch]::StartNew()
            while ($waitRetake.ElapsedMilliseconds -lt 2500) {
                if ($null -ne (Find-Button -ProcessId $proc.Id -ExactNames $RetakeNames)) { break }
                $directBtn = $null
                foreach ($item in (Find-ElementsByType $proc.Id ([System.Windows.Automation.ControlType]::Button))) {
                    if ((Get-SafeAutomationId $item) -eq 'DirectEdit') { $directBtn = $item; break }
                }
                if ($null -ne $directBtn) {
                    Invoke-Button $directBtn 350
                    break
                }
                if ($null -ne (Find-Button -ProcessId $proc.Id -ExactNames $manualClosed) -and $waitRetake.ElapsedMilliseconds -ge 1000) {
                    Expand-ManualTools $proc.Id
                    break
                }
                Start-Sleep -Milliseconds 100
            }
            if ($null -eq (Find-Button -ProcessId $proc.Id -ExactNames $RetakeNames) -and $null -ne (Find-Button -ProcessId $proc.Id -ExactNames $manualClosed)) {
                Expand-ManualTools $proc.Id
            }
            $openRetakeBtn = Require-Button -ProcessId $proc.Id -ExactNames $RetakeNames -TimeoutMs 5000
            Invoke-Button $openRetakeBtn 500
            $recBtn = Require-ShellControl $proc.Id 'Retake.Record'
            $impBtn = Require-ShellControl $proc.Id 'Retake.Import'
            $putBtn = Require-ShellControl $proc.Id 'Retake.Commit'
            $restName = Get-SafeName $recBtn
            $micDevices = [int][QaUtil]::waveInGetNumDevs()
            Invoke-Button $recBtn 300
            $micStarted = Wait-RecordButton $proc.Id $restName $false
            $micStopped = $false
            $micSaid = ''
            if ($micStarted) {
                Start-Sleep -Milliseconds 500
                $recBtn = Require-ShellControl $proc.Id 'Retake.Record'
                # At the end of the marker it stops by itself; a press then would start another take.
                if ((Get-SafeName $recBtn) -ne $restName) { Invoke-Button $recBtn 300 }
                $micStopped = Wait-RecordButton $proc.Id $restName $true
            }
            else { $micSaid = (Get-AllTexts $proc.Id | Select-Object -Last 6) -join ' | ' }
            $micVerdict = Get-MicVerdict $micDevices $micStarted $micStopped
            $micNote = "devices={0} started={1} stopped={2}" -f $micDevices, $micStarted, $micStopped
            $micReported = $true
            if ($micVerdict -eq 'SKIPPED') { Record-Skip '7b. Microphone Capture' "no capture device, nothing recorded ($micNote)" }
            else { Record-Result '7b. Microphone Capture' ($micVerdict -eq 'PASS') ("{0} ui='{1}'" -f $micNote, $micSaid) }
            $closed = Close-DialogIfPresent $proc.Id
            if (-not $closed) {
                # A recorded take is not thrown away by closing: the dialog asks first.
                Invoke-Button (Require-ShellControl $proc.Id 'Retake.Discard') 500
                $closed = ($null -eq (Find-DialogCloseButton $proc.Id))
            }
            $retakeOk = ($null -ne $impBtn) -and ($null -ne $putBtn) -and $closed -and (-not $proc.HasExited)
            Record-Result '7a. Vocal Retake Dialog' $retakeOk ("mic={0} closed={1}" -f $micVerdict, $closed)
        }
        catch {
            $errCtx = Dismiss-AnyAlert $proc.Id
            if (-not $micReported) { Record-Result '7b. Microphone Capture' $false 'the retake dialog failed before a recording' }
            Record-Result '7a. Vocal Retake Dialog' $false ("{0} | ui='{1}'" -f $_.Exception.Message, $errCtx)
        }

        # 8. Beat Workbench, Playback Edit (F-04), Export to Song (P0-3)
        try {
            Assert-ProcessAlive $proc 'Step 8'
            $backBtn = Wait-Button -ProcessId $proc.Id -ExactNames $BackNames -TimeoutMs 5000
            if ($null -ne $backBtn) { Invoke-Button $backBtn 450 }
            $newBeatBtn = Require-Button -ProcessId $proc.Id -ExactNames $NewBeatNames -TimeoutMs 5000
            Invoke-Button $newBeatBtn 400
            # The beta notice comes before anything is made, and a Beat needs a title.
            $beta = Wait-TextMatching -ProcessId $proc.Id -Regex $BeatBeta -TimeoutMs 8000
            if (-not $beta) { throw 'Expected the Beat beta notice before the title' }
            Invoke-Button (Require-ShellControl $proc.Id 'PrimaryButton') 500
            $titleBox = Require-Edit $proc.Id 'Beat.Title'
            if ((Require-ShellControl $proc.Id 'PrimaryButton').Current.IsEnabled) { throw 'A Beat without a title could be made' }
            ($titleBox.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)).SetValue('Live QA Beat')
            Start-Sleep -Milliseconds 200
            Invoke-Button (Require-ShellControl $proc.Id 'PrimaryButton') 500

            # It plays when the pause button is there and the time goes on, and an edit does not stop it (F-04).
            $beatPlay = Require-Button -ProcessId $proc.Id -ExactNames $PlayNames -TimeoutMs 8000
            $beatBefore = Read-PlaybackSeconds $proc.Id
            Invoke-Button $beatPlay 400
            $beatPause = Wait-Button -ProcessId $proc.Id -ExactNames $PauseNames -TimeoutMs 4000
            $beatTime = Wait-PlaybackPast $proc.Id $beatBefore
            $humanizeBtn = Require-Button -ProcessId $proc.Id -ExactNames $HumanizeNames -TimeoutMs 4000
            Invoke-Button $humanizeBtn 750
            $beatEdited = Wait-PlaybackPast $proc.Id $beatTime
            $beatStillPlays = Wait-Button -ProcessId $proc.Id -ExactNames $PauseNames -TimeoutMs 2000
            if ($null -ne $beatStillPlays) { Invoke-Button $beatStillPlays 250 }
            $beatPlayed = ($null -ne $beatPause) -and ($null -ne $beatTime) -and ($null -ne $beatEdited) -and ($null -ne $beatStillPlays)

            $exportBtn = Require-Button -ProcessId $proc.Id -ExactNames $ExportNames -TimeoutMs 4000
            Invoke-Button $exportBtn 500
            $exportedBack = Require-Button -ProcessId $proc.Id -ExactNames $BackNames -TimeoutMs 25000
            $exportedStage = Require-SongStage $proc.Id
            $stemsDirs = @(Get-ChildItem -LiteralPath $ProjectsRoot -Directory | Where-Object {
                ($_.Name -ne 'synthetic-qa-song') -and ($_.Name -ne 'retake-qa-song') -and (Test-Path -LiteralPath (Join-Path $_.FullName 'stems.json'))
            })
            $stemsOk = $false
            $partCount = 0
            if ($stemsDirs.Count -gt 0) {
                $stemsDoc = Get-Content -LiteralPath (Join-Path $stemsDirs[0].FullName 'stems.json') -Raw -Encoding UTF8 | ConvertFrom-Json
                $parts = @($stemsDoc.parts)
                $partCount = $parts.Count
                $goodParts = 0
                foreach ($p in $parts) {
                    $hasName = ($null -ne $p.PSObject.Properties['name']) -and (-not [string]::IsNullOrWhiteSpace([string]$p.name))
                    $hasFix = ($null -ne $p.PSObject.Properties['fix'])
                    $hasPitch = ($null -ne $p.PSObject.Properties['pitch_ok'])
                    $locked = ($null -ne $p.PSObject.Properties['sample_locked']) -and ($p.sample_locked -eq $true)
                    if ($hasName -and $hasFix -and $hasPitch -and $locked) {
                        $goodParts = $goodParts - (-1)
                    }
                }
                $stemsOk = ($partCount -gt 0) -and ($goodParts -eq $partCount)
            }
            $beatOk = ($null -ne $exportedBack) -and ($null -ne $exportedStage) -and $stemsOk -and $beatPlayed
            Record-Result '8. Beat Workbench Play/Edit & Export to Song (P0-3)' $beatOk ("beatTime='{0}'->'{1}' edited='{2}' pause={3} pauseAfterEdit={4} exportedParts={5} stemsSchemaOk={6}" -f $beatBefore, $beatTime, $beatEdited, ($null -ne $beatPause), ($null -ne $beatStillPlays), $partCount, $stemsOk)
        }
        catch {
            $errCtx = Dismiss-AnyAlert $proc.Id
            Record-Result '8. Beat Workbench Play/Edit & Export to Song (P0-3)' $false ("{0} | ui='{1}'" -f $_.Exception.Message, $errCtx)
        }

        # 9. Clean Shutdown
        try {
            $roots = Get-AppRoots $proc.Id
            if ($roots.Count -gt 0) {
                $wp = $roots[0].GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                $wp.Close()
            }
            $exited = $proc.WaitForExit(10000)
            $code = if ($exited) { $proc.ExitCode } else { -1 }
            Record-Result '9. Clean Window Shutdown' ($exited -and ($code -eq 0)) ("exited={0} exitCode={1}" -f $exited, $code)
        }
        catch {
            Record-Result '9. Clean Window Shutdown' $false $_.Exception.Message
        }
    }
    finally {
        if (-not $proc.HasExited) {
            try { $proc.Kill() } catch { }
            $proc.WaitForExit(3000) | Out-Null
        }
        if (Test-Path -LiteralPath $CrashLog) {
            $logBody = Get-Content -LiteralPath $CrashLog -Raw -ErrorAction SilentlyContinue
            if (-not [string]::IsNullOrWhiteSpace($logBody)) {
                Write-Host '=== CRASH_LOG ==='
                Write-Host $logBody.Trim()
            }
        }
    }
}

function Run-DirectMLStemBench([string]$BundleDir, [string]$SeedSongDir, [string]$BenchRoot, $Environment) {
    New-Item -ItemType Directory -Path $BenchRoot -Force | Out-Null

    $gpu = Get-GpuReport
    $gpuWord = if ($gpu.ok) { 'GPU' } else { 'NO GPU (nvidia-smi did not answer, so every GPU row fails)' }
    Write-Host ("{0}: {1}" -f $gpuWord, $gpu.text)

    $engineCmd = Join-Path $BundleDir 'aftertake-engine.cmd'
    if (-not (Test-Path -LiteralPath $engineCmd)) {
        Write-Host ("[BENCH] missing {0}" -f $engineCmd)
        $script:BenchFailed.Add('missing aftertake-engine.cmd')
        return
    }

    $before = Push-ShellEnvironment $Environment
    $env:AFTERTAKE_PROJECTS = $BenchRoot
    try {
        foreach ($c in $BenchCases) {
            $dst = Join-Path $BenchRoot $c.slug
            Copy-Item -LiteralPath $SeedSongDir -Destination $dst -Recurse -Force
            $pjson = Get-Content -LiteralPath (Join-Path $dst 'project.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            $pjson.slug = $c.slug
            $pjson.title = $c.slug
            Write-Utf8NoBom (Join-Path $dst 'project.json') ($pjson | ConvertTo-Json -Depth 5)

            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $oldEap = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            $out = & $engineCmd stems-local $c.slug @($c.args) 2>&1
            $exit = $LASTEXITCODE
            $ErrorActionPreference = $oldEap
            $sw.Stop()

            $label = $BenchLabels[$c.kind]
            $outText = ($out | ForEach-Object { [string]$_ }) -join "`n"
            $stemsPath = Join-Path $dst 'stems.json'
            if (($exit -eq 0) -and (Test-Path -LiteralPath $stemsPath)) {
                $stems = Get-Content -LiteralPath $stemsPath -Raw -Encoding UTF8 | ConvertFrom-Json
                $problem = Get-BenchProblem $c.kind $stems.source $gpu.ok
                $word = if ($problem) { 'FAIL' } else { 'PASS' }
                $line = "{0} {1} {2}: exit=0 time={3:N2}s execution_provider={4} cpu_fallback={5} model={6} locked={7} residual_db={8}" -f $label, $word, $c.slug, $sw.Elapsed.TotalSeconds,
                    (Get-Field $stems.source 'execution_provider'), (Get-Field $stems.source 'cpu_fallback'), (Get-Field $stems.source 'model'),
                    (Get-Field $stems.source 'sample_locked'), (Get-Field $stems.source 'residual_rms_db')
                if ($problem) { $line = "$line error=$problem" }
                $script:BenchRows.Add($line)
                if ($problem) { $script:BenchFailed.Add($c.slug) } else { $script:BenchPassed.Add($c.slug) }
                Write-Host ("[BENCH] {0}" -f $line)
            } else {
                $firstErr = (($outText -split "`r?`n") | Where-Object { $_ -match 'Error|Exception|10013|failed' } | Select-Object -Last 3) -join ' | '
                if (-not $firstErr) { $firstErr = ($outText -split "`r?`n" | Select-Object -Last 2) -join ' | ' }
                $line = "{0} FAIL {1}: exit={2} time={3:N2}s error={4}" -f $label, $c.slug, $exit, $sw.Elapsed.TotalSeconds, $firstErr
                $script:BenchRows.Add($line)
                $script:BenchFailed.Add($c.slug)
                Write-Host ("[BENCH] {0}" -f $line)
                if ($outText -match '10013|WinError 10013|Connection|NameResolutionError|offline') {
                    Write-Host '[BENCH] Network/socket block detected; stopping remaining download attempts cleanly.'
                    break
                }
            }
        }
    }
    finally {
        Restore-ShellEnvironment $before
    }
}

if ($LoadOnly) { return }  # Headless tests load the matchers without starting the app or creating projects.

$runRoot = $null
$runError = ''
$crashLines = 0
$exe = Join-Path $BundleDir 'AfterTake.exe'
$started = [DateTime]::UtcNow
try {
    if (-not (Test-Path -LiteralPath $exe)) {
        throw ("Missing AfterTake.exe at {0}" -f $exe)
    }

    $runRoot = New-QaRun $WorkDir
    $runEnv = Get-QaEnvironment $runRoot
    $projectsRoot = $runEnv['AFTERTAKE_PROJECTS']
    Write-Host ("ISOLATION_ROOT={0}" -f $runRoot)
    Initialize-SyntheticProjects $projectsRoot

    Write-Host ("=== Part A: Live WinUI 3 GUI Click-Through ({0}) ===" -f $exe)
    Run-LiveGuiQA -ExePath $exe -Environment $runEnv

    if (-not $SkipStemsBench) {
        Write-Host ("=== Part B: Stem Separation, DirectML and CPU-only rows ({0}) ===" -f $BundleDir)
        if ($ModelSeedDir) {
            Copy-Item -Path (Join-Path $ModelSeedDir '*') -Destination $runEnv['AFTERTAKE_MODEL_CACHE'] -Recurse -Force
        }
        Run-DirectMLStemBench -BundleDir $BundleDir -SeedSongDir (Join-Path $projectsRoot 'synthetic-qa-song') -BenchRoot (Join-Path $runRoot 'stems-bench') -Environment $runEnv
    }
}
catch {
    $runError = "line {0}: {1}" -f $_.InvocationInfo.ScriptLineNumber, $_.Exception.Message
    Write-Host ("UNHANDLED_ERROR at {0}`n{1}" -f $runError, $_.ScriptStackTrace)
}

if ($runRoot) { $crashLines = Get-CrashLogLines (Join-Path $runRoot 'crash.log') }
$verdict = Get-QaVerdict -GuiPassed $script:GuiPassed.ToArray() -GuiFailed $script:GuiFailed.ToArray() -GuiSkipped $script:GuiSkipped.ToArray() `
    -CrashLogLines $crashLines -BenchPassed $script:BenchPassed.ToArray() -BenchFailed $script:BenchFailed.ToArray() `
    -SkipBench ([bool]$SkipStemsBench) -ErrorText $runError -RequireFull ([bool]$RequireFullPass)

Write-Host '=== Summary ==='
Write-Host ("LIVE_GUI_PASSED={0}" -f $script:GuiPassed.Count)
Write-Host ("LIVE_GUI_FAILED={0}" -f $script:GuiFailed.Count)
if ($script:GuiFailed.Count -gt 0) {
    Write-Host ("FAILED_ITEMS={0}" -f ($script:GuiFailed -join '; '))
}
if ($script:GuiSkipped.Count -gt 0) {
    Write-Host ("SKIPPED_ITEMS={0}" -f ($script:GuiSkipped -join '; '))
}
if (@($verdict.gui_missing).Count -gt 0) {
    Write-Host ("NEVER_REPORTED={0}" -f (@($verdict.gui_missing) -join '; '))
}
Write-Host ("CRASH_LOG_LINES={0}" -f $crashLines)
foreach ($kind in @('gpu', 'cpu')) {
    $rows = @($script:BenchRows | Where-Object { $_.StartsWith($BenchLabels[$kind] + ' ') })
    if ($rows.Count -gt 0) { Write-Host ("{0}={1}" -f $BenchLabels[$kind], ($rows -join ' || ')) }
}
Write-Host ("GUI_STATUS={0} BENCH_STATUS={1} DIRECTML_BENCH_STATUS={2} CPU_BENCH_STATUS={3}" -f $verdict.gui_status, $verdict.bench_status, $verdict.gpu_bench_status, $verdict.cpu_bench_status)

$exitCode = $verdict.exit_code
try {
    $result = [ordered]@{
        schema_version  = 1
        kind            = 'qa-win-live'
        gui_status      = $verdict.gui_status
        bench_status    = $verdict.bench_status
        # DirectML's rows and the CPU-only ones, apart: only the first say anything of the GPU.
        gpu_bench_status = $verdict.gpu_bench_status
        cpu_bench_status = $verdict.cpu_bench_status
        exit_code       = $exitCode
        crash_log_lines = $crashLines
        full_pass_required = [bool]$RequireFullPass
        git_commit      = Get-BundleCommit $BundleDir
        git_dirty       = Get-BundleFact $BundleDir 'git_dirty'
        exe_sha256      = Get-Sha256 $exe
        # AfterTake.exe only starts the program: this is the program.
        app_sha256      = Get-Sha256 (Join-Path (Split-Path -Parent $exe) 'AfterTake.dll')
        isolation_root  = $runRoot
        started_at      = $started.ToString('yyyy-MM-ddTHH:mm:ssZ')
        gui_passed      = $script:GuiPassed.ToArray()
        gui_failed      = $script:GuiFailed.ToArray()
        gui_skipped     = $script:GuiSkipped.ToArray()
        gui_missing     = @($verdict.gui_missing)
        bench_rows      = $script:BenchRows.ToArray()
        bench_failed    = $script:BenchFailed.ToArray()
        error           = $runError
    }
    New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
    $resultPath = Join-Path $WorkDir 'qa-result.json'
    Write-Utf8NoBom $resultPath ($result | ConvertTo-Json -Depth 5)
    Write-Host ("QA_RESULT={0}" -f $resultPath)
}
catch {
    Write-Host ("Could not write qa-result.json: {0}" -f $_.Exception.Message)
    $exitCode = 1
}

if ($runRoot) {
    if (($exitCode -eq 0) -and (-not $KeepRun)) {
        try { Remove-QaRun $runRoot }
        catch { Write-Host ("The run folder stays: {0}" -f $_.Exception.Message) }
    }
    else { Write-Host ("The run folder stays for a look: {0}" -f $runRoot) }
}
exit $exitCode
