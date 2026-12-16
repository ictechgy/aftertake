<#
.SYNOPSIS
Runs an automated live WinUI 3 UI Automation click-through against the built
AfterTake.exe desktop window and benchmarks RTX 5090 DirectML stem separation
using strictly isolated synthetic projects.

.DESCRIPTION
All paths and synthetic WAV fixtures live inside $WorkDir (defaulting to
C:\aftertake\build\win-verify\live-qa). Real user projects, Local Media, and
system environment variables outside this child process are never touched.
Keep this file 7-bit ASCII so Windows PowerShell 5.1 parses it cleanly under
any system code page.
#>
[CmdletBinding()]
param(
    [string]$BundleDir = 'C:\aftertake\windows\dist\AfterTake-win-x64',
    [string]$WorkDir = 'C:\aftertake\build\win-verify\live-qa',
    [switch]$SkipStemsBench
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function U([int[]]$codes) {
    return -join ($codes | ForEach-Object { [char]$_ })
}

$S_NOTICES      = U @(51060,50857,32,50504,45236,32,183,32,44256,51648)
$S_NOTICES_HDR  = U @(51060,50857,32,50504,45236,32,183,32,46972,51060,49440,49828,32,48143,32,47784,45944,32,44256,51648)
$S_CLOSE_KR     = U @(45803,44592)
$S_SONG_PREFIX  = U @(115,111,110,103,32,183,32)
$S_BACK_LIST    = U @(8249,32,44257,32,47785,47197)
$S_SPECTRUM     = U @(49828,54169,53944,47196,44536,47016)
$S_CHECKLIST    = U @(48156,47588,32,51204,32,51216,44160,54364)
$S_MASTER_BTN   = U @(50756,49457,48376,32,47564,46308,44592)
$S_MASTER_GO    = U @(47564,46308,44592)
$S_MASTER_PLAY  = U @(50756,49457,48376,32,46307,44592)
$S_PLAY_SYM     = U @(9654)
$S_PAUSE_SYM    = U @(8545)
$S_NOTE_HINT    = U @(47700,47784)
$S_RETAKE_BTN   = U @(51649,51217,32,45796,49884,32,48512,47476,44592,8230)
$S_RETAKE_REC   = U @(45433,51020)
$S_RETAKE_STOP  = U @(51221,51648)
$S_RETAKE_IMP   = U @(87,65,86,32,53580,51060,53356,32,44032,51256,50724,44592,8230)
$S_RETAKE_PUT   = U @(49688,51221,48376,51004,47196,32,45347,44592)

$script:GuiPassed = New-Object System.Collections.Generic.List[string]
$script:GuiFailed = New-Object System.Collections.Generic.List[string]
$script:BenchRows = New-Object System.Collections.Generic.List[string]

function Record-Result([string]$name, [bool]$ok, [string]$detail) {
    if ($ok) {
        $script:GuiPassed.Add($name)
        Write-Host ("[PASS] {0}: {1}" -f $name, $detail)
    } else {
        $script:GuiFailed.Add(("{0} ({1})" -f $name, $detail))
        Write-Host ("[FAIL] {0}: {1}" -f $name, $detail)
    }
}

function Write-Utf8NoBom([string]$path, [string]$text) {
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($path, $text, $enc)
}

function Write-StereoWav {
    param(
        [string]$Path,
        [int]$SampleRate,
        [double]$Seconds,
        [scriptblock]$SampleFn
    )
    $frames = [int]([Math]::Round($SampleRate * $Seconds))
    $pcm = New-Object byte[] ($frames * 4)
    $twoPi = 2.0 * [Math]::PI
    for ($i = 0; $i -lt $frames; $i++) {
        $t = $i / [double]$SampleRate
        $pair = & $SampleFn $t $twoPi
        $l = [Math]::Max(-1.0, [Math]::Min(1.0, [double]$pair[0]))
        $r = [Math]::Max(-1.0, [Math]::Min(1.0, [double]$pair[1]))
        $il = [int][Math]::Round($l * 32767.0)
        $ir = [int][Math]::Round($r * 32767.0)
        if ($il -gt 32767) { $il = 32767 } elseif ($il -lt -32768) { $il = -32768 }
        if ($ir -gt 32767) { $ir = 32767 } elseif ($ir -lt -32768) { $ir = -32768 }
        $o = $i * 4
        $pcm[$o]     = [byte]($il -band 0xFF)
        $pcm[$o + 1] = [byte](($il -shr 8) -band 0xFF)
        $pcm[$o + 2] = [byte]($ir -band 0xFF)
        $pcm[$o + 3] = [byte](($ir -shr 8) -band 0xFF)
    }
    Write-StereoPcmFile -Path $Path -SampleRate $SampleRate -PcmBytes $pcm
    return $pcm
}

function Write-StereoPcmFile {
    param([string]$Path, [int]$SampleRate, [byte[]]$PcmBytes)
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $fs = [System.IO.File]::Create($Path)
    $bw = New-Object System.IO.BinaryWriter($fs)
    try {
        $dataLen = $PcmBytes.Length
        $bw.Write([System.Text.Encoding]::ASCII.GetBytes('RIFF'))
        $bw.Write([int](36 + $dataLen))
        $bw.Write([System.Text.Encoding]::ASCII.GetBytes('WAVEfmt '))
        $bw.Write([int]16)
        $bw.Write([int16]1)
        $bw.Write([int16]2)
        $bw.Write([int]$SampleRate)
        $bw.Write([int]($SampleRate * 4))
        $bw.Write([int16]4)
        $bw.Write([int16]16)
        $bw.Write([System.Text.Encoding]::ASCII.GetBytes('data'))
        $bw.Write([int]$dataLen)
        $bw.Write($PcmBytes)
    }
    finally {
        $bw.Dispose()
        $fs.Dispose()
    }
}

function Get-FileSha256Hex([string]$Path) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $hash = $sha.ComputeHash($fs)
        return ([System.BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $fs.Dispose()
        $sha.Dispose()
    }
}

function Initialize-SyntheticProjects([string]$ProjectsRoot) {
    if (Test-Path -LiteralPath $ProjectsRoot) {
        Remove-Item -LiteralPath $ProjectsRoot -Recurse -Force
    }
    New-Item -ItemType Directory -Path $ProjectsRoot -Force | Out-Null

    # 1. synthetic-qa-song: 16s 4-harmonic mix + range marker m1 for live playback, spectrum, focus guard, checklist, master, and DirectML bench.
    $songDir = Join-Path $ProjectsRoot 'synthetic-qa-song'
    New-Item -ItemType Directory -Path $songDir -Force | Out-Null
    $songWav = Join-Path $songDir 'audio.wav'
    $null = Write-StereoWav -Path $songWav -SampleRate 48000 -Seconds 16.0 -SampleFn {
        param($t, $twoPi)
        $env = 0.65 + 0.30 * [Math]::Sin($twoPi * 0.25 * $t)
        $vox = 0.16 * [Math]::Sin($twoPi * 220.0 * $t) * $env
        $bass = 0.16 * [Math]::Sin($twoPi * 65.0 * $t)
        $chord = 0.11 * ([Math]::Sin($twoPi * 261.63 * $t) + [Math]::Sin($twoPi * 329.63 * $t))
        $high = 0.06 * [Math]::Sin($twoPi * 880.0 * $t)
        return @($vox + $bass + $chord + $high, ($vox * 0.94) + $bass + ($chord * 1.04) - ($high * 0.5))
    }
    $songSha = Get-FileSha256Hex $songWav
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
                id     = 'm1'
                start  = 2.0
                end    = 5.0
                kind   = 'noise'
                note   = ''
                amount = 'normal'
                status = 'open'
            }
        )
    } | ConvertTo-Json -Depth 6
    Write-Utf8NoBom (Join-Path $songDir 'marks.json') $songMarksJson

    # 2. retake-qa-song: 6s sample-locked stems (vocals + instrumental == audio.wav sample-for-sample).
    $retakeDir = Join-Path $ProjectsRoot 'retake-qa-song'
    $stemsDir = Join-Path $retakeDir 'stems'
    New-Item -ItemType Directory -Path $stemsDir -Force | Out-Null
    $frames = 48000 * 6
    $voxPcm = New-Object byte[] ($frames * 4)
    $instPcm = New-Object byte[] ($frames * 4)
    $sumPcm = New-Object byte[] ($frames * 4)
    $twoPi = 2.0 * [Math]::PI
    for ($i = 0; $i -lt $frames; $i++) {
        $t = $i / 48000.0
        $sv = [int][Math]::Round(0.22 * [Math]::Sin($twoPi * 246.94 * $t) * 32767.0)
        $si = [int][Math]::Round(0.20 * [Math]::Sin($twoPi * 110.0 * $t) * 32767.0)
        $ss = $sv + $si
        $o = $i * 4
        foreach ($pair in @(@($voxPcm, $sv), @($instPcm, $si), @($sumPcm, $ss))) {
            $buf = $pair[0]; $val = $pair[1]
            $buf[$o]     = [byte]($val -band 0xFF)
            $buf[$o + 1] = [byte](($val -shr 8) -band 0xFF)
            $buf[$o + 2] = [byte]($val -band 0xFF)
            $buf[$o + 3] = [byte](($val -shr 8) -band 0xFF)
        }
    }
    $retakeWav = Join-Path $retakeDir 'audio.wav'
    Write-StereoPcmFile -Path $retakeWav -SampleRate 48000 -PcmBytes $sumPcm
    Write-StereoPcmFile -Path (Join-Path $stemsDir 'vocals.wav') -SampleRate 48000 -PcmBytes $voxPcm
    Write-StereoPcmFile -Path (Join-Path $stemsDir 'instrumental.wav') -SampleRate 48000 -PcmBytes $instPcm
    $retakeSha = Get-FileSha256Hex $retakeWav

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
                fix           = $false
                pitch_ok      = $false
                sample_locked = $true
            }
        )
    } | ConvertTo-Json -Depth 6
    Write-Utf8NoBom (Join-Path $retakeDir 'stems.json') $retakeStemsJson

    $retakeMarksJson = @{
        schema_version = 1
        marks = @(
            @{
                id     = 'm1'
                start  = 1.5
                end    = 4.0
                kind   = 'noise'
                note   = ''
                amount = 'normal'
                status = 'open'
            }
        )
    } | ConvertTo-Json -Depth 6
    Write-Utf8NoBom (Join-Path $retakeDir 'marks.json') $retakeMarksJson
}

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms
Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class Win32Focus {
    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);
}
"@

function Get-AppRoots([int]$ProcessId) {
    $cond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty,
        $ProcessId
    )
    $found = [System.Windows.Automation.AutomationElement]::RootElement.FindAll(
        [System.Windows.Automation.TreeScope]::Children,
        $cond
    )
    $list = New-Object System.Collections.Generic.List[System.Windows.Automation.AutomationElement]
    for ($i = 0; $i -lt $found.Count; $i++) {
        $list.Add($found.Item($i))
    }
    return $list
}

function Find-ElementsByType([int]$ProcessId, [System.Windows.Automation.ControlType]$ControlType) {
    $out = New-Object System.Collections.Generic.List[System.Windows.Automation.AutomationElement]
    $cond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        $ControlType
    )
    foreach ($root in (Get-AppRoots $ProcessId)) {
        try {
            $all = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)
            for ($i = 0; $i -lt $all.Count; $i++) {
                $out.Add($all.Item($i))
            }
        }
        catch {
            # Control tree may refresh mid-tick.
        }
    }
    return $out
}

function Get-SafeName($el) {
    try { return [string]$el.Current.Name }
    catch { return '' }
}

function Find-Button([int]$ProcessId, [string[]]$ExactNames, [string[]]$ContainsNames = @()) {
    $buttons = Find-ElementsByType $ProcessId ([System.Windows.Automation.ControlType]::Button)
    foreach ($b in $buttons) {
        $name = Get-SafeName $b
        if (-not $name) { continue }
        foreach ($ex in $ExactNames) {
            if ($name -eq $ex) { return $b }
        }
    }
    foreach ($b in $buttons) {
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
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($el in (Find-ElementsByType $ProcessId ([System.Windows.Automation.ControlType]::Text))) {
        $n = Get-SafeName $el
        if (-not [string]::IsNullOrWhiteSpace($n)) { $list.Add($n) }
    }
    return $list
}

function Wait-TextMatching([int]$ProcessId, [string]$Regex, [int]$TimeoutMs = 10000) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        foreach ($t in (Get-AllTexts $ProcessId)) {
            if ($t -match $Regex) { return $t }
        }
        Start-Sleep -Milliseconds 120
    }
    return $null
}

function Close-DialogIfPresent([int]$ProcessId) {
    foreach ($label in @('Close', $S_CLOSE_KR, 'Cancel')) {
        $btn = Find-Button -ProcessId $ProcessId -ExactNames @($label)
        if ($null -ne $btn) {
            try { Invoke-Button $btn 250; return $true } catch { }
        }
    }
    return $false
}

function Run-LiveGuiQA([string]$ExePath, [string]$ProjectsRoot) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ExePath
    $psi.WorkingDirectory = Split-Path -Parent $ExePath
    $psi.UseShellExecute = $false
    $psi.EnvironmentVariables['AFTERTAKE_PROJECTS'] = $ProjectsRoot

    $proc = [System.Diagnostics.Process]::Start($psi)
    if ($null -eq $proc) { throw "Failed to start $ExePath" }

    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $mainWin = $null
        while ($sw.ElapsedMilliseconds -lt 20000) {
            if ($proc.HasExited) { throw "AfterTake.exe exited prematurely with code $($proc.ExitCode)" }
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
        $linkBtn = Wait-Button -ProcessId $proc.Id -ExactNames @('AfterTake Link') -TimeoutMs 10000
        $newBeatBtn = Wait-Button -ProcessId $proc.Id -ExactNames @('New Beat') -TimeoutMs 5000
        $songBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($S_SONG_PREFIX + 'Synthetic QA Song') -TimeoutMs 5000
        $noticesBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($S_NOTICES, 'Terms & Notices') -TimeoutMs 3000

        $libOk = ($hwnd -ne [IntPtr]::Zero) -and ($rect.Width -ge 400) -and ($null -ne $linkBtn) -and ($null -ne $newBeatBtn) -and ($null -ne $songBtn) -and ($null -ne $noticesBtn)
        Record-Result '1. Library Window & Projects' $libOk ("rect={0}x{1} hwnd={2}" -f [int]$rect.Width, [int]$rect.Height, $hwnd)

        # 2. Link Dialog (P0-5)
        try {
            Invoke-Button $linkBtn 300
            $pinBefore = Wait-TextMatching -ProcessId $proc.Id -Regex 'PIN \d{6}' -TimeoutMs 6000
            $texts = Get-AllTexts $proc.Id
            $uriLine = ($texts | Where-Object { $_ -match '^aftertake://' } | Select-Object -First 1)
            $hasPrivateLan = $false
            if ($uriLine -and $uriLine -match 'https?://(192\.168\.|10\.|172\.(1[6-9]|2[0-9]|3[01])\.)') {
                $hasPrivateLan = $true
            }
            $rotateBtn = Wait-Button -ProcessId $proc.Id -ExactNames @('Rotate PIN') -TimeoutMs 3000
            $pinAfter = $pinBefore
            if ($null -ne $rotateBtn) {
                Invoke-Button $rotateBtn 300
                $pinAfter = Wait-TextMatching -ProcessId $proc.Id -Regex 'PIN \d{6}' -TimeoutMs 4000
            }
            $stopBtn = Find-Button -ProcessId $proc.Id -ExactNames @('Stop Link')
            if ($null -ne $stopBtn) { Invoke-Button $stopBtn 200 }
            $closed = Close-DialogIfPresent $proc.Id
            $linkOk = ($null -ne $pinBefore) -and ($null -ne $pinAfter) -and ($pinBefore -ne $pinAfter) -and (-not $hasPrivateLan) -and $closed
            Record-Result '2. Link Dialog (Tailscale-default & PIN rotate)' $linkOk ("before='{0}' after='{1}' lanInUri={2}" -f $pinBefore, $pinAfter, $hasPrivateLan)
        }
        catch {
            Close-DialogIfPresent $proc.Id | Out-Null
            Record-Result '2. Link Dialog (Tailscale-default & PIN rotate)' $false $_.Exception.Message
        }

        # 3. Notices Dialog
        try {
            $noticesBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($S_NOTICES, 'Terms & Notices') -TimeoutMs 4000
            Invoke-Button $noticesBtn 350
            $allTexts = Get-AllTexts $proc.Id
            $hasTexts = ($allTexts.Count -gt 4)
            $closed = Close-DialogIfPresent $proc.Id
            Record-Result '3. Terms & Notices Dialog' ($hasTexts -and $closed) ("texts=$($allTexts.Count) closed=$closed")
        }
        catch {
            Close-DialogIfPresent $proc.Id | Out-Null
            Record-Result '3. Terms & Notices Dialog' $false $_.Exception.Message
        }

        # 4. Song Workbench: Spectrogram, Live WASAPI Play/Pause, TextBox Focus Guard (F-03)
        try {
            $songBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($S_SONG_PREFIX + 'Synthetic QA Song') -TimeoutMs 5000
            Invoke-Button $songBtn 600
            $specBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($S_SPECTRUM) -TimeoutMs 8000
            $playBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($S_PLAY_SYM) -TimeoutMs 5000
            Invoke-Button $specBtn 900

            Invoke-Button $playBtn 750
            $pauseBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($S_PAUSE_SYM) -TimeoutMs 3000
            $playingTime = Wait-TextMatching -ProcessId $proc.Id -Regex '^\d{2}:\d{2} / \d{2}:\d{2}$' -TimeoutMs 2000
            $advanced = ($null -ne $playingTime) -and (-not $playingTime.StartsWith('00:00 /'))
            if ($null -ne $pauseBtn) { Invoke-Button $pauseBtn 250 }
            $backPlay = Wait-Button -ProcessId $proc.Id -ExactNames @($S_PLAY_SYM) -TimeoutMs 3000
            $playOk = ($null -ne $pauseBtn) -and $advanced -and ($null -ne $backPlay)
            Record-Result '4a. Song Spectrogram & Live WASAPI Play/Pause' $playOk ("time='{0}'" -f $playingTime)

            # Focus Guard (F-03)
            $markBtn = Wait-Button -ProcessId $proc.Id -ExactNames @() -ContainsNames @('00:02') -TimeoutMs 4000
            $markersBefore = @((Find-ElementsByType $proc.Id ([System.Windows.Automation.ControlType]::Button)) | Where-Object { (Get-SafeName $_) -match '^\d{2}:\d{2}\s+' }).Count
            Invoke-Button $markBtn 350
            $edits = Find-ElementsByType $proc.Id ([System.Windows.Automation.ControlType]::Edit)
            if ($edits.Count -eq 0) { throw 'Marker note TextBox not found' }
            $noteBox = $edits[0]
            [Win32Focus]::ShowWindowAsync($hwnd, 9) | Out-Null
            [Win32Focus]::SetForegroundWindow($hwnd) | Out-Null
            Start-Sleep -Milliseconds 120
            $noteBox.SetFocus()
            Start-Sleep -Milliseconds 120
            [System.Windows.Forms.SendKeys]::SendWait('m r l 1 test')
            Start-Sleep -Milliseconds 250
            $vp = $noteBox.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
            $noteVal = [string]$vp.Current.Value
            $stillPaused = ($null -ne (Find-Button -ProcessId $proc.Id -ExactNames @($S_PLAY_SYM)))
            $markersAfter = @((Find-ElementsByType $proc.Id ([System.Windows.Automation.ControlType]::Button)) | Where-Object { (Get-SafeName $_) -match '^\d{2}:\d{2}\s+' }).Count
            $focusOk = ($noteVal -eq 'm r l 1 test') -and $stillPaused -and ($markersAfter -eq $markersBefore)
            Record-Result '4b. TextBox Focus Guard (F-03)' $focusOk ("note='{0}' stillPaused={1} markers={2}->{3}" -f $noteVal, $stillPaused, $markersBefore, $markersAfter)
        }
        catch {
            Record-Result '4. Song Workbench' $false $_.Exception.Message
        }

        # 5. Release Checklist Dialog
        try {
            $chkBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($S_CHECKLIST) -TimeoutMs 4000
            Invoke-Button $chkBtn 400
            $texts = Get-AllTexts $proc.Id
            $closed = Close-DialogIfPresent $proc.Id
            Record-Result '5. Release Checklist Dialog' (($texts.Count -ge 6) -and $closed) ("texts=$($texts.Count) closed=$closed")
        }
        catch {
            Close-DialogIfPresent $proc.Id | Out-Null
            Record-Result '5. Release Checklist Dialog' $false $_.Exception.Message
        }

        # 6. Master Render via Bundled Engine (F-07)
        try {
            $masterBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($S_MASTER_BTN) -TimeoutMs 4000
            Invoke-Button $masterBtn 300
            $goBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($S_MASTER_GO) -TimeoutMs 3000
            Invoke-Button $goBtn 300
            $masterJsonPath = Join-Path (Join-Path $ProjectsRoot 'synthetic-qa-song') 'master.json'
            $waitMaster = [System.Diagnostics.Stopwatch]::StartNew()
            while (($waitMaster.ElapsedMilliseconds -lt 60000) -and (-not (Test-Path -LiteralPath $masterJsonPath))) {
                Start-Sleep -Milliseconds 400
            }
            $listenBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($S_MASTER_PLAY) -TimeoutMs 6000
            $masterOk = (Test-Path -LiteralPath $masterJsonPath) -and ($null -ne $listenBtn)
            Record-Result '6. Master Render via Bundled Engine (F-07)' $masterOk ("masterJson={0} listenBtn={1}" -f (Test-Path -LiteralPath $masterJsonPath), ($null -ne $listenBtn))
        }
        catch {
            Close-DialogIfPresent $proc.Id | Out-Null
            Record-Result '6. Master Render via Bundled Engine (F-07)' $false $_.Exception.Message
        }

        # 7. Vocal Retake Dialog
        try {
            $backBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($S_BACK_LIST) -TimeoutMs 5000
            Invoke-Button $backBtn 400
            $retakeSongBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($S_SONG_PREFIX + 'Retake QA Song') -TimeoutMs 6000
            Invoke-Button $retakeSongBtn 600
            $retakeMarkBtn = Wait-Button -ProcessId $proc.Id -ExactNames @() -ContainsNames @('00:01') -TimeoutMs 5000
            Invoke-Button $retakeMarkBtn 350
            $openRetakeBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($S_RETAKE_BTN, 'Record Your Own Vocals...') -TimeoutMs 4000
            Invoke-Button $openRetakeBtn 450
            $recBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($S_RETAKE_REC) -TimeoutMs 4000
            $impBtn = Find-Button -ProcessId $proc.Id -ExactNames @($S_RETAKE_IMP)
            $putBtn = Find-Button -ProcessId $proc.Id -ExactNames @($S_RETAKE_PUT)
            $micNote = 'no-rec-btn'
            if ($null -ne $recBtn) {
                Invoke-Button $recBtn 550
                $stopRec = Find-Button -ProcessId $proc.Id -ExactNames @($S_RETAKE_STOP)
                if ($null -ne $stopRec) {
                    Invoke-Button $stopRec 300
                    $micNote = 'wasapi-capture-started-and-stopped'
                } else {
                    $micNote = 'no-mic-handled-cleanly'
                }
            }
            $closed = Close-DialogIfPresent $proc.Id
            $retakeOk = ($null -ne $recBtn) -and ($null -ne $impBtn) -and ($null -ne $putBtn) -and $closed -and (-not $proc.HasExited)
            Record-Result '7. Vocal Retake Dialog & Capture Guard' $retakeOk ("mic=$micNote closed=$closed")
        }
        catch {
            Close-DialogIfPresent $proc.Id | Out-Null
            Record-Result '7. Vocal Retake Dialog & Capture Guard' $false $_.Exception.Message
        }

        # 8. Beat Workbench, Playback Edit (F-04), Export to Song (P0-3)
        try {
            $backBtn = Wait-Button -ProcessId $proc.Id -ExactNames @($S_BACK_LIST) -TimeoutMs 5000
            if ($null -ne $backBtn) { Invoke-Button $backBtn 400 }
            $newBeatBtn = Wait-Button -ProcessId $proc.Id -ExactNames @('New Beat') -TimeoutMs 5000
            Invoke-Button $newBeatBtn 350
            $edits = Find-ElementsByType $proc.Id ([System.Windows.Automation.ControlType]::Edit)
            if ($edits.Count -eq 0) { throw 'New Beat title box not found' }
            ($edits[0].GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)).SetValue('Live QA Beat')
            $createBtn = Wait-Button -ProcessId $proc.Id -ExactNames @('Create') -TimeoutMs 3000
            Invoke-Button $createBtn 700

            $beatPlay = Wait-Button -ProcessId $proc.Id -ExactNames @('Play', $S_PLAY_SYM) -TimeoutMs 8000
            $humanizeBtn = Wait-Button -ProcessId $proc.Id -ExactNames @('Toggle humanize') -TimeoutMs 4000
            $exportBtn = Wait-Button -ProcessId $proc.Id -ExactNames @('Export to Song') -TimeoutMs 4000
            Invoke-Button $beatPlay 400
            Invoke-Button $humanizeBtn 400
            $beatTime = Wait-TextMatching -ProcessId $proc.Id -Regex '^\d{2}:\d{2} / \d{2}:\d{2}$' -TimeoutMs 2000
            $beatPause = Wait-Button -ProcessId $proc.Id -ExactNames @($S_PAUSE_SYM) -TimeoutMs 2500
            if ($null -ne $beatPause) { Invoke-Button $beatPause 250 }

            Invoke-Button $exportBtn 500
            $exportedBack = Wait-Button -ProcessId $proc.Id -ExactNames @($S_BACK_LIST) -TimeoutMs 25000
            $exportedSpec = Wait-Button -ProcessId $proc.Id -ExactNames @($S_SPECTRUM) -TimeoutMs 8000
            $stemsFiles = @(Get-ChildItem -LiteralPath $ProjectsRoot -Directory | Where-Object {
                ($_.Name -ne 'synthetic-qa-song') -and ($_.Name -ne 'retake-qa-song') -and ($_.Name -notlike '*beat*') -and (Test-Path -LiteralPath (Join-Path $_.FullName 'stems.json'))
            })
            $stemsOk = $false
            $partCount = 0
            if ($stemsFiles.Count -gt 0) {
                $stemsDoc = Get-Content -LiteralPath (Join-Path $stemsFiles[0].FullName 'stems.json') -Raw -Encoding UTF8 | ConvertFrom-Json
                $partCount = @($stemsDoc.parts).Count
                $allNamed = (@($stemsDoc.parts | Where-Object { (-not [string]::IsNullOrWhiteSpace($_.name)) -and ($null -ne $_.fix) -and ($null -ne $_.pitch_ok) -and ($_.sample_locked -eq $true) }).Count -eq $partCount)
                $stemsOk = ($partCount -gt 0) -and $allNamed
            }
            $beatOk = ($null -ne $exportedBack) -and ($null -ne $exportedSpec) -and $stemsOk -and ($null -ne $beatTime)
            Record-Result '8. Beat Workbench Play/Edit & Export to Song (P0-3)' $beatOk ("beatTime='{0}' exportedParts={1} stemsSchemaOk={2}" -f $beatTime, $partCount, $stemsOk)
        }
        catch {
            Close-DialogIfPresent $proc.Id | Out-Null
            Record-Result '8. Beat Workbench Play/Edit & Export to Song (P0-3)' $false $_.Exception.Message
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
            Record-Result '9. Clean Window Shutdown' ($exited -and ($code -eq 0)) ("exited=$exited exitCode=$code")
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
    }
}

function Run-DirectMLStemBench([string]$BundleDir, [string]$SeedSongDir, [string]$BenchRoot) {
    if (Test-Path -LiteralPath $BenchRoot) {
        Remove-Item -LiteralPath $BenchRoot -Recurse -Force
    }
    New-Item -ItemType Directory -Path $BenchRoot -Force | Out-Null

    try {
        $gpu = (& nvidia-smi --query-gpu=name,driver_version,memory.used,memory.total --format=csv,noheader 2>&1) -join ' | '
        Write-Host ("GPU: {0}" -f $gpu)
    }
    catch {
        Write-Host ("GPU query note: {0}" -f $_.Exception.Message)
    }

    $engineCmd = Join-Path $BundleDir 'aftertake-engine.cmd'
    if (-not (Test-Path -LiteralPath $engineCmd)) {
        Write-Host ("DIRECTML_BENCH: missing {0}" -f $engineCmd)
        return
    }

    $cases = @(
        @{ slug = 'bench-vocals';      args = @('--mode', 'vocals', '--accept-research-weights') },
        @{ slug = 'bench-scnet';       args = @('--mode', '4stems', '--model', 'scnet', '--accept-research-weights') },
        @{ slug = 'bench-hybrid';      args = @('--mode', '4stems', '--model', 'hybrid', '--accept-research-weights') },
        @{ slug = 'bench-subroformer'; args = @('--mode', '4stems', '--model', 'subroformer', '--accept-research-weights') }
    )

    $prevProjects = $env:AFTERTAKE_PROJECTS
    $env:AFTERTAKE_PROJECTS = $BenchRoot
    try {
        foreach ($c in $cases) {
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

            $outText = ($out | ForEach-Object { [string]$_ }) -join "`n"
            $stemsPath = Join-Path $dst 'stems.json'
            if (($exit -eq 0) -and (Test-Path -LiteralPath $stemsPath)) {
                $stems = Get-Content -LiteralPath $stemsPath -Raw -Encoding UTF8 | ConvertFrom-Json
                $line = "{0}: exit=0 time={1:N2}s provider={2} model={3} locked={4} residual_db={5}" -f $c.slug, $sw.Elapsed.TotalSeconds, $stems.source.provider, $stems.source.model, $stems.source.sample_locked, $stems.source.residual_rms_db
                $script:BenchRows.Add($line)
                Write-Host ("[BENCH] {0}" -f $line)
            } else {
                $firstErr = (($outText -split "`r?`n") | Where-Object { $_ -match 'Error|Exception|10013|failed' } | Select-Object -Last 3) -join ' | '
                if (-not $firstErr) { $firstErr = ($outText -split "`r?`n" | Select-Object -Last 2) -join ' | ' }
                $line = "{0}: exit={1} time={2:N2}s error={3}" -f $c.slug, $exit, $sw.Elapsed.TotalSeconds, $firstErr
                $script:BenchRows.Add($line)
                Write-Host ("[BENCH] {0}" -f $line)
                if ($outText -match '10013|WinError 10013|Connection|NameResolutionError|offline') {
                    Write-Host '[BENCH] Network/socket block detected; stopping remaining download attempts cleanly.'
                    break
                }
            }
        }
    }
    finally {
        if ($null -eq $prevProjects) { Remove-Item Env:AFTERTAKE_PROJECTS -ErrorAction SilentlyContinue }
        else { $env:AFTERTAKE_PROJECTS = $prevProjects }
    }
}

$exe = Join-Path $BundleDir 'AfterTake.exe'
if (-not (Test-Path -LiteralPath $exe)) {
    throw "Missing AfterTake.exe at $exe"
}

$projectsRoot = Join-Path $WorkDir 'projects'
Initialize-SyntheticProjects $projectsRoot

Write-Host "=== Part A: Live WinUI 3 GUI Click-Through ($exe) ==="
Run-LiveGuiQA -ExePath $exe -ProjectsRoot $projectsRoot

if (-not $SkipStemsBench) {
    Write-Host "=== Part B: RTX 5090 DirectML Stem Separation ($BundleDir) ==="
    Run-DirectMLStemBench -BundleDir $BundleDir -SeedSongDir (Join-Path $projectsRoot 'synthetic-qa-song') -BenchRoot (Join-Path $WorkDir 'stems-bench')
}

Write-Host "=== Summary ==="
Write-Host ("LIVE_GUI_PASSED={0}" -f $script:GuiPassed.Count)
Write-Host ("LIVE_GUI_FAILED={0}" -f $script:GuiFailed.Count)
if ($script:GuiFailed.Count -gt 0) {
    Write-Host ("FAILED_ITEMS=" + ($script:GuiFailed -join '; '))
}
if ($script:BenchRows.Count -gt 0) {
    Write-Host ("DIRECTML_BENCH=" + ($script:BenchRows -join ' || '))
}

if ($script:GuiFailed.Count -gt 0) { exit 1 }
exit 0
