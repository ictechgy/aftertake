<#
.SYNOPSIS
Builds AfterTake for Windows (x64) into one folder: the Rust core, the engine with its own Python and
ffmpeg, the native stretch library, the WinUI resources and, when the WinUI project is there, the app.

.DESCRIPTION
Steps (each native program's exit code is checked; the first failure stops the build):
  1. WinUI resources from the Mac app's sources: scripts\export-winui-strings.py, export-winui-theme.py,
     export-winui-icons.py (windows\WinUI\Strings, Themes\ThemeResources.xaml, Assets).
  2. The core (unless -SkipCore): cargo test (unless -SkipTests), cargo build, then
     scripts\check-core-exports.py on aftertake_core.dll.
  3. The native stretch library (unless -SkipStretch or -StretchPrebuilt):
     uv run --project engine python -m aftertake_engine._stretch_native (needs cl.exe or clang++: run
     from a "Developer PowerShell for VS 2022").
  4. The engine bundle (unless -SkipEngine): scripts\bundle-win-engine.py --out $OutDir.
  5. aftertake_core.dll and the WinUI resources into $OutDir; dotnet publish of
     windows\WinUI\AfterTake.csproj when it exists (unless -SkipWinUI).
  6. bundle-manifest.json refreshed, then bundle-win-engine.py --verify (and --run-smoke unless -SkipTests).
  7. With -Zip: $OutDir.zip (written to a temp name, then moved) and $OutDir.zip.sha256.
  8. With -Installer: AfterTake-<version>-win-x64-setup.exe (Inno Setup 6, VC++ x64 redistributable
     when found or required) and .sha256.

Runs on Windows PowerShell 5.1 and PowerShell 7+. Keep this file ASCII: 5.1 reads a file without a BOM
in the system's code page.

.EXAMPLE
scripts\build-win.ps1 -Zip -Installer -FfmpegPath build\ffmpeg-lgpl-win-x64\bin\ffmpeg.exe
.EXAMPLE
scripts\build-win.ps1 -MlExtra ml-win -FfmpegPath C:\tools\ffmpeg-lgpl\bin\ffmpeg.exe -IncludeUv
.EXAMPLE
scripts\build-win.ps1 -DryRun -Zip -Installer
#>
[CmdletBinding()]
param(
    [ValidateSet('Release', 'Debug')]
    [string]$Configuration = 'Release',
    [string]$OutDir = '',
    [ValidateSet('ml-onnx', 'ml-win', 'none')]
    [string]$MlExtra = 'ml-onnx',
    [string]$FfmpegPath = '',
    [string]$StretchPrebuilt = '',
    [switch]$IncludeUv,
    [switch]$SkipCore,
    [switch]$SkipEngine,
    [switch]$SkipWinUI,
    [switch]$SkipStretch,
    [switch]$SkipTests,
    [switch]$Zip,
    [switch]$Installer,
    [string]$VcRedistPath = '',
    [switch]$RequireVcRedist,
    [string]$InnoSetupPath = '',
    [int]$BuildNumber = 1,
    [string]$UpdatePublicKey = $env:AFTERTAKE_UPDATE_PUBLIC_KEY,
    [string]$SignToolCommand = '',
    [switch]$PackageOnly,
    [switch]$RequireSigned,
    [switch]$RequireSignedPayload,
    [string]$ExpectedSignerSubject = '',
    [switch]$RequireCustomFfmpeg,
    [switch]$DevZip,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($BuildNumber -lt 1) { throw 'BuildNumber must be 1 or greater.' }
if ($PackageOnly) {
    $SkipCore = $true
    $SkipEngine = $true
    $SkipWinUI = $true
    $SkipStretch = $true
}
if (($Zip -or $Installer) -and -not $DevZip) {
    if (-not $PackageOnly -and ($SkipCore -or $SkipEngine -or $SkipWinUI)) {
        throw 'A release ZIP or installer needs the core, engine and WinUI.'
    }
    $RequireCustomFfmpeg = $true
}
if ($RequireCustomFfmpeg -and -not $SkipEngine -and -not $FfmpegPath -and -not $DryRun) {
    throw 'Supply -FfmpegPath to an LGPL build from scripts/build-lgpl-ffmpeg-win.sh.'
}
if ($RequireSigned -and [string]::IsNullOrEmpty($SignToolCommand) -and -not $PackageOnly -and -not $DryRun) {
    throw '-RequireSigned requires -SignToolCommand (or -PackageOnly with already-signed binaries).'
}

$RepoRoot = Split-Path -Parent $PSScriptRoot
$script:IsDryRun = [bool]$DryRun
$script:Py = @('python')

function Get-FullPath([string]$Path) {
    # relative to where the command was given (PowerShell's location, not the process's directory)
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function Join-Parts([string]$Base, [string[]]$Parts) {
    # Join-Path takes one child on Windows PowerShell 5.1
    $path = $Base
    foreach ($part in $Parts) { $path = Join-Path $path $part }
    return $path
}

function Write-Stage([string]$Title) {
    Write-Host ''
    Write-Host ('== ' + $Title + ' ==') -ForegroundColor Cyan
}

function Format-Command([string[]]$Command) {
    $shown = foreach ($part in $Command) {
        if ($part -match '\s') { '"' + $part + '"' } else { $part }
    }
    return ($shown -join ' ')
}

function Invoke-Native([string[]]$Command) {
    Write-Host ('  > ' + (Format-Command $Command))
    if ($script:IsDryRun) { return }
    $exe = $Command[0]
    $rest = @()
    if ($Command.Count -gt 1) { $rest = $Command[1..($Command.Count - 1)] }
    & $exe @rest
    if ($LASTEXITCODE -ne 0) {
        throw ("'" + (Format-Command $Command) + "' failed with exit code " + $LASTEXITCODE)
    }
}

function Invoke-Python([string[]]$Arguments) {
    Invoke-Native ($script:Py + $Arguments)
}

function Resolve-Python {
    # python, else the py launcher; the Microsoft Store's python.exe stub fails the probe and is passed over
    foreach ($candidate in @(@('python'), @('py', '-3'))) {
        if (-not (Get-Command $candidate[0] -ErrorAction SilentlyContinue)) { continue }
        $rest = @($candidate | Select-Object -Skip 1)
        $saved = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & $candidate[0] @rest -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' | Out-Null
            $ok = ($LASTEXITCODE -eq 0)
        } catch {
            $ok = $false
        } finally {
            $ErrorActionPreference = $saved
        }
        if ($ok) { return , $candidate }
    }
    if ($script:IsDryRun) { return , @('python') }
    throw 'Python 3.9 or later is not on PATH (python, or the py launcher).'
}

function Copy-Fresh([string]$Source, [string]$Destination) {
    # Destination becomes a copy of Source (a file or a folder); what was there before goes
    Write-Host ('  copy ' + $Source + ' -> ' + $Destination)
    if ($script:IsDryRun) { return }
    if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Recurse -Force }
    $parent = Split-Path -Parent $Destination
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    Copy-Item -LiteralPath $Source -Destination $Destination -Recurse -Force
}

function Test-Tool([string[]]$Names) {
    foreach ($name in $Names) {
        if (Get-Command $name -ErrorAction SilentlyContinue) { return $true }
    }
    return $false
}

if ([string]::IsNullOrEmpty($OutDir)) {
    $OutDir = Join-Parts $RepoRoot @('windows', 'dist', 'AfterTake-win-x64')
}
$OutDir = Get-FullPath $OutDir
if (-not [string]::IsNullOrEmpty($FfmpegPath)) { $FfmpegPath = Get-FullPath $FfmpegPath }
if (-not [string]::IsNullOrEmpty($StretchPrebuilt)) { $StretchPrebuilt = Get-FullPath $StretchPrebuilt }
if (-not [string]::IsNullOrEmpty($VcRedistPath)) { $VcRedistPath = Get-FullPath $VcRedistPath }
if (-not [string]::IsNullOrEmpty($InnoSetupPath)) { $InnoSetupPath = Get-FullPath $InnoSetupPath }

function Write-Sha256File([string]$Path) {
    $hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    $line = $hash + '  ' + (Split-Path -Leaf $Path) + "`n"
    [System.IO.File]::WriteAllText($Path + '.sha256', $line, (New-Object System.Text.UTF8Encoding($false)))
    return $hash
}

function Find-InnoSetup {
    if (-not [string]::IsNullOrEmpty($InnoSetupPath)) {
        if (-not (Test-Path -LiteralPath $InnoSetupPath -PathType Leaf)) { throw "Inno Setup not found at $InnoSetupPath" }
        return $InnoSetupPath
    }
    $cmd = Get-Command iscc.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $cmd2 = Get-Command iscc -ErrorAction SilentlyContinue
    if ($cmd2) { return $cmd2.Source }
    foreach ($candidate in @(
        'C:\Program Files (x86)\Inno Setup 6\ISCC.exe',
        'C:\Program Files\Inno Setup 6\ISCC.exe'
    )) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    if ($script:IsDryRun) { return 'ISCC.exe' }
    throw 'Inno Setup 6 (ISCC.exe) was not found. Pass -InnoSetupPath or install Inno Setup 6.'
}

function Find-VcRedist {
    if (-not [string]::IsNullOrEmpty($VcRedistPath)) {
        if (-not (Test-Path -LiteralPath $VcRedistPath -PathType Leaf)) { throw "VC++ Redistributable not found at $VcRedistPath" }
        return $VcRedistPath
    }
    $candidates = @()
    if (-not [string]::IsNullOrEmpty($env:VCToolsRedistDir)) {
        $candidates += (Join-Path $env:VCToolsRedistDir 'vc_redist.x64.exe')
    }
    foreach ($pattern in @(
        'C:\Program Files\Microsoft Visual Studio\2022\*\VC\Redist\MSVC\*\vc_redist.x64.exe',
        'C:\Program Files\Microsoft Visual Studio\18\*\VC\Redist\MSVC\*\vc_redist.x64.exe',
        'C:\Program Files (x86)\Microsoft Visual Studio\*\VC\Redist\MSVC\*\vc_redist.x64.exe'
    )) {
        $hits = @(Get-ChildItem -Path $pattern -ErrorAction SilentlyContinue | Sort-Object FullName -Descending)
        foreach ($h in $hits) { $candidates += $h.FullName }
    }
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    if ($RequireVcRedist -and -not $script:IsDryRun) {
        throw 'vc_redist.x64.exe was not found. Pass -VcRedistPath or install Visual Studio C++ redistributables.'
    }
    return ''
}

function Assert-MicrosoftSignedVcRedist([string]$Path) {
    if ([string]::IsNullOrEmpty($Path) -or $script:IsDryRun) { return }
    $sig = Get-AuthenticodeSignature -LiteralPath $Path
    if ($sig.Status -ne 'Valid' -or $null -eq $sig.SignerCertificate -or ($sig.SignerCertificate.Subject -notlike '*CN=Microsoft Corporation*')) {
        throw "vc_redist.x64.exe signature invalid or not Microsoft-signed: $Path (Status=$($sig.Status))"
    }
    Write-Host ('  verified Microsoft signature: ' + $Path)
}

function Resolve-SignToolCommand([string]$Command) {
    if ([string]::IsNullOrEmpty($Command)) { return '' }
    if (Test-Path -LiteralPath $Command -PathType Leaf) { return (Get-FullPath $Command) }
    $fromRepo = Join-Path $RepoRoot $Command
    if (Test-Path -LiteralPath $fromRepo -PathType Leaf) { return (Get-FullPath $fromRepo) }
    if ($script:IsDryRun -and ($Command -match '[\\/]' -or $Command -like '*.ps1')) {
        return (Get-FullPath $fromRepo)
    }
    return $Command
}

function Get-OwnedSignTargets([string]$BundleDir) {
    $targets = @(
        (Join-Path $BundleDir 'AfterTake.exe'),
        (Join-Path $BundleDir 'aftertake_core.dll'),
        (Join-Parts $BundleDir @('engine', 'ffmpeg.exe'))
    )
    $stretchDir = Join-Parts $BundleDir @('engine', 'python', 'Lib', 'site-packages', 'aftertake_engine', '_native', 'prebuilt', 'win32-amd64')
    if (Test-Path -LiteralPath $stretchDir -PathType Container) {
        $stretchHits = @(Get-ChildItem -Path $stretchDir -Filter 'aftertake_stretch-*.dll' -File -ErrorAction SilentlyContinue | Sort-Object FullName)
        foreach ($hit in $stretchHits) { $targets += $hit.FullName }
    }
    return $targets
}

function Invoke-SignHook([string]$TargetPath) {
    if ([string]::IsNullOrEmpty($script:ResolvedSignCmd)) { return }
    Write-Host ('  sign: ' + $script:ResolvedSignCmd + ' "' + $TargetPath + '"')
    if ($script:IsDryRun) { return }
    $global:LASTEXITCODE = 0
    & $script:ResolvedSignCmd $TargetPath
    if ($LASTEXITCODE -ne 0) { throw "SignToolCommand failed with exit code $LASTEXITCODE on $TargetPath" }
}

function Invoke-VerifySigned([string[]]$Targets) {
    $verifyScript = Join-Parts $RepoRoot @('scripts', 'sign-win.ps1')
    $verifyParams = @{
        VerifyOnly = $true
        Path = $Targets
    }
    if (-not [string]::IsNullOrEmpty($ExpectedSignerSubject)) {
        $verifyParams.ExpectedSubject = $ExpectedSignerSubject
    }
    if ($script:IsDryRun) { $verifyParams.DryRun = $true }
    Write-Host ('  verify signatures: ' + $verifyScript + ' (' + $Targets.Count + ' file(s))')
    $global:LASTEXITCODE = 0
    & $verifyScript @verifyParams
    if ($LASTEXITCODE -ne 0) { throw "Signature verification failed with exit code $LASTEXITCODE" }
}

$script:ResolvedSignCmd = Resolve-SignToolCommand $SignToolCommand

$CargoProfile = 'debug'
if ($Configuration -eq 'Release') { $CargoProfile = 'release' }
$CargoManifest = Join-Parts $RepoRoot @('windows', 'Cargo.toml')
$CoreDll = Join-Parts $RepoRoot @('windows', 'target', $CargoProfile, 'aftertake_core.dll')
$WinUI = Join-Parts $RepoRoot @('windows', 'WinUI')
$Csproj = Join-Path $WinUI 'AfterTake.csproj'
$version = ([xml](Get-Content -Raw -LiteralPath $Csproj)).Project.PropertyGroup.Version
$engineVersion = (Select-String -Path (Join-Parts $RepoRoot @('engine', 'pyproject.toml')) -Pattern '^version\s*=\s*"([^"]+)"').Matches[0].Groups[1].Value
if ($version -ne $engineVersion) { throw "App version $version differs from engine $engineVersion" }
$CargoConfig = Join-Parts $RepoRoot @('windows', '.cargo', 'config.toml')
$Bundler = Join-Parts $RepoRoot @('scripts', 'bundle-win-engine.py')
$StretchDefault = Join-Parts $RepoRoot @('engine', 'src', 'aftertake_engine', '_native', 'prebuilt', 'win32-amd64')
$Started = Get-Date

Write-Host ('AfterTake for Windows: ' + $Configuration + ', ' + $MlExtra + ' -> ' + $OutDir)
if ($script:IsDryRun) { Write-Host 'Dry run: the commands are shown and nothing is run or written.' -ForegroundColor Yellow }

Push-Location $RepoRoot
try {
    $script:Py = Resolve-Python

    # 1 ------------------------------------------------------------------------------------------------
    Write-Stage '1/8 WinUI resources (strings, theme, icons)'
    if ($PackageOnly) {
        Write-Host '  skipped (-PackageOnly): pre-built WinUI resources are kept as staged'
    } else {
        Invoke-Python @((Join-Parts $RepoRoot @('scripts', 'export-winui-strings.py')))
        Invoke-Python @((Join-Parts $RepoRoot @('scripts', 'export-winui-theme.py')))
        Invoke-Python @((Join-Parts $RepoRoot @('scripts', 'export-winui-icons.py')))
    }

    # 2 ------------------------------------------------------------------------------------------------
    Write-Stage '2/8 Rust core (aftertake_core.dll)'
    if ($SkipCore) {
        Write-Host '  skipped (-SkipCore): an aftertake_core.dll already built is staged when it is there'
    } else {
        if (-not $SkipTests) {
            Invoke-Native @('cargo', 'test', '--config', $CargoConfig, '--manifest-path', $CargoManifest, '--locked')
        }
        $build = @('cargo', 'build', '--config', $CargoConfig, '--manifest-path', $CargoManifest, '--locked')
        if ($Configuration -eq 'Release') { $build += '--release' }
        Invoke-Native $build
        Invoke-Python @((Join-Parts $RepoRoot @('scripts', 'check-core-exports.py')), $CoreDll)
    }

    # 3 ------------------------------------------------------------------------------------------------
    Write-Stage '3/8 Native stretch library (aftertake_stretch-*.dll)'
    $StretchSource = ''
    if (-not [string]::IsNullOrEmpty($StretchPrebuilt)) {
        Write-Host ('  given: ' + $StretchPrebuilt)
        $StretchSource = $StretchPrebuilt
    } elseif ($SkipStretch) {
        Write-Host '  skipped (-SkipStretch): a library already in the package folder is used if it matches'
    } else {
        if (-not $script:IsDryRun -and -not (Test-Tool @('cl.exe', 'clang++.exe'))) {
            throw ('No C++ compiler (cl.exe or clang++.exe) on PATH. Run this from a "Developer PowerShell ' +
                'for VS 2022" (Desktop development with C++), or pass -StretchPrebuilt <dll or folder>, or ' +
                '-SkipStretch to ship without formant-preserving pitch shifts.')
        }
        Invoke-Native @('uv', 'run', '--locked', '--project', (Join-Path $RepoRoot 'engine'), 'python', '-m',
            'aftertake_engine._stretch_native')
        $StretchSource = $StretchDefault
    }

    # 4 ------------------------------------------------------------------------------------------------
    Write-Stage '4/8 Engine bundle (Python, dependencies, ffmpeg, launchers)'
    if ($SkipEngine) {
        Write-Host ('  skipped (-SkipEngine): the bundle already at ' + $OutDir + ' is staged and verified')
        if (-not $script:IsDryRun -and -not (Test-Path -LiteralPath (Join-Path $OutDir 'bundle-manifest.json'))) {
            throw ('-SkipEngine needs an engine bundle already at ' + $OutDir + ' (bundle-manifest.json)')
        }
    } else {
        $bundle = @($Bundler, '--out', $OutDir, '--ml-extra', $MlExtra)
        if (-not [string]::IsNullOrEmpty($FfmpegPath)) { $bundle += @('--ffmpeg', $FfmpegPath) }
        if (-not [string]::IsNullOrEmpty($StretchSource)) { $bundle += @('--stretch-prebuilt', $StretchSource) }
        if ($RequireCustomFfmpeg) { $bundle += '--require-custom-ffmpeg' }
        if ($IncludeUv) { $bundle += '--include-uv' }
        Invoke-Python $bundle
    }

    # 5 ------------------------------------------------------------------------------------------------
    Write-Stage '5/8 Core, WinUI resources and app into the bundle'
    if ($PackageOnly) {
        Write-Host '  skipped (-PackageOnly): pre-built bundle binaries and resources are kept as staged'
    } else {
        if ($script:IsDryRun -or (Test-Path -LiteralPath $CoreDll)) {
            Copy-Fresh $CoreDll (Join-Path $OutDir 'aftertake_core.dll')
        } else {
            Write-Host ('  no ' + $CoreDll + ': the bundle goes without the core')
        }
        Copy-Fresh (Join-Path $WinUI 'Strings') (Join-Path $OutDir 'Strings')
        Copy-Fresh (Join-Parts $WinUI @('Themes', 'ThemeResources.xaml')) (Join-Parts $OutDir @('Themes', 'ThemeResources.xaml'))
        Copy-Fresh (Join-Path $WinUI 'Assets') (Join-Path $OutDir 'Assets')
        if ($SkipWinUI) {
            Write-Host '  WinUI app: skipped (-SkipWinUI); the core and engine bundle are staged without AfterTake.exe'
        } elseif (Test-Path -LiteralPath $Csproj) {
            $publish = @('dotnet', 'publish', $Csproj, '-c', $Configuration, '-r', 'win-x64', '-p:Platform=x64',
                "-p:AfterTakeBuild=$BuildNumber", '-o', $OutDir)
            if ($UpdatePublicKey) {
                $UpdatePublicKey = $UpdatePublicKey.Trim()
                if ($UpdatePublicKey -cnotmatch '^[A-Za-z0-9+/]+={0,2}$') { throw 'Expected a Base64 update public key.' }
                $publish += "-p:AfterTakeUpdatePublicKey=$UpdatePublicKey"
            }
            Invoke-Native $publish
            if (-not [string]::IsNullOrEmpty($script:ResolvedSignCmd)) {
                foreach ($signTarget in (Get-OwnedSignTargets $OutDir)) {
                    Invoke-SignHook $signTarget
                }
            }
        } else {
            Write-Host ('  WinUI app: ' + $Csproj + ' is not there yet (windows\README.md, "Starting the WinUI 3 ' +
                'app"); the core and engine bundle are staged without AfterTake.exe') -ForegroundColor Yellow
        }
    }

    # 6 ------------------------------------------------------------------------------------------------
    Write-Stage '6/8 Manifest and checks'
    if ($PackageOnly -and -not $script:IsDryRun) {
        foreach ($rel in @('AfterTake.exe', 'aftertake_core.dll', 'engine\python\python.exe', 'engine\ffmpeg.exe',
                           'bundle-manifest.json', 'Strings\strings.manifest.json',
                           'Themes\ThemeResources.xaml', 'Assets\AppIcon.ico')) {
            if (-not (Test-Path -LiteralPath (Join-Path $OutDir $rel) -PathType Leaf)) {
                throw "-PackageOnly missing staged file: $rel"
            }
        }
    }
    Invoke-Python @($Bundler, '--refresh-manifest', $OutDir)
    $verify = @($Bundler, '--verify', $OutDir)
    if ($RequireCustomFfmpeg) { $verify += '--require-custom-ffmpeg' }
    if (-not $SkipTests) { $verify += '--run-smoke' }
    Invoke-Python $verify
    if ($RequireSigned -or $RequireSignedPayload) {
        Invoke-VerifySigned (Get-OwnedSignTargets $OutDir)
    }

    # 7 ------------------------------------------------------------------------------------------------
    Write-Stage '7/8 Zip'
    if (-not $Zip) {
        Write-Host '  skipped (no -Zip)'
    } else {
        if (-not $DevZip -and -not $DryRun) {
            foreach ($file in @('AfterTake.exe', 'aftertake_core.dll', 'engine\python\python.exe')) {
                if (-not (Test-Path -LiteralPath (Join-Path $OutDir $file) -PathType Leaf)) { throw "Missing $file" }
            }
        }
        $zipPath = $OutDir + '.zip'
        $partial = $OutDir + '.partial.zip'
        Write-Host ('  ' + $OutDir + ' -> ' + $zipPath + ' (+ .sha256)')
        if (-not $script:IsDryRun) {
            if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force }
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            [System.IO.Compression.ZipFile]::CreateFromDirectory($OutDir, $partial,
                [System.IO.Compression.CompressionLevel]::Optimal, $true)
            Move-Item -LiteralPath $partial -Destination $zipPath -Force
            $hash = Write-Sha256File $zipPath
            $size = (Get-Item -LiteralPath $zipPath).Length / 1MB
            Write-Host ('  ' + (Split-Path -Leaf $zipPath) + ': ' + [math]::Round($size, 1) + ' MB, sha256 ' + $hash)
        }
    }

    # 8 ------------------------------------------------------------------------------------------------
    Write-Stage '8/8 Installer (Inno Setup 6)'
    if (-not $Installer) {
        Write-Host '  skipped (no -Installer)'
    } else {
        if (-not $DevZip -and -not $DryRun) {
            foreach ($file in @('AfterTake.exe', 'aftertake_core.dll', 'engine\python\python.exe', 'Assets\AppIcon.ico')) {
                if (-not (Test-Path -LiteralPath (Join-Path $OutDir $file) -PathType Leaf)) { throw "Missing $file" }
            }
        }
        $iss = Join-Parts $RepoRoot @('windows', 'installer', 'AfterTake.iss')
        $iscc = Find-InnoSetup
        $vcRedist = Find-VcRedist
        if (-not [string]::IsNullOrEmpty($vcRedist)) {
            Assert-MicrosoftSignedVcRedist $vcRedist
        } else {
            Write-Host '  warning: vc_redist.x64.exe not found; installer will be built without embedded VC++ runtime' -ForegroundColor Yellow
        }
        $installerOutDir = Split-Path -Parent $OutDir
        $installerBase = 'AfterTake-' + $version + '-win-x64-setup'
        $isccArgs = @(
            $iscc,
            ('/DMyAppVersion=' + $version),
            ('/DMyAppBuild=' + $BuildNumber),
            ('/DMySourceDir=' + $OutDir),
            ('/DMyOutputDir=' + $installerOutDir),
            ('/DMyOutputBaseFilename=' + $installerBase)
        )
        if (-not [string]::IsNullOrEmpty($vcRedist)) {
            $isccArgs += ('/DMyVcRedistPath=' + $vcRedist)
        }
        if (-not [string]::IsNullOrEmpty($script:ResolvedSignCmd)) {
            $isccArgs += '/DMyUseSignTool=1'
            if ($script:ResolvedSignCmd -like '*.ps1') {
                $innoSign = '/Saftertake=powershell.exe -NoProfile -ExecutionPolicy Bypass -File $q' + $script:ResolvedSignCmd + '$q $f'
            } else {
                $innoSign = '/Saftertake=$q' + $script:ResolvedSignCmd + '$q $f'
            }
            $isccArgs += $innoSign
        }
        $isccArgs += $iss
        Invoke-Native $isccArgs
        $setupPath = Join-Path $installerOutDir ($installerBase + '.exe')
        if ($RequireSigned) {
            Invoke-VerifySigned @($setupPath)
        }
        if (-not $script:IsDryRun) {
            $setupHash = Write-Sha256File $setupPath
            $setupSize = (Get-Item -LiteralPath $setupPath).Length / 1MB
            Write-Host ('  ' + (Split-Path -Leaf $setupPath) + ': ' + [math]::Round($setupSize, 1) + ' MB, sha256 ' + $setupHash)
        }
    }
} finally {
    Pop-Location
}

$elapsed = [math]::Round(((Get-Date) - $Started).TotalSeconds)
if ($script:IsDryRun) {
    Write-Host ''
    Write-Host 'Dry run finished: nothing was run or written.' -ForegroundColor Yellow
} else {
    Write-Host ''
    Write-Host ('Done in ' + $elapsed + ' s: ' + $OutDir) -ForegroundColor Green
}
