<#
.SYNOPSIS
Signs and verifies AfterTake Windows binaries with Authenticode (SHA-256 + RFC 3161 timestamp).

.DESCRIPTION
Provider-agnostic signing helper supporting:
  - azure    : Microsoft Azure Artifact Signing (formerly Trusted Signing) via signtool.exe +
               Azure.CodeSigning.Dlib.dll. Requires AZURE_CODE_SIGNING_ENDPOINT,
               AZURE_CODE_SIGNING_ACCOUNT, and AZURE_CODE_SIGNING_CERT_PROFILE (plus Azure login /
               OIDC environment credentials).
  - signtool : Local certificate store thumbprint (AFTERTAKE_SIGN_THUMBPRINT, optional
               AFTERTAKE_SIGN_CSP / AFTERTAKE_SIGN_KEY_CONTAINER / AFTERTAKE_SIGN_MACHINE_STORE=1),
               PFX file (AFTERTAKE_SIGN_PFX, optional AFTERTAKE_SIGN_PFX_PASSWORD), or certificate
               subject (AFTERTAKE_SIGN_CERT_SUBJECT) via signtool.exe.
  - auto     : Selects azure when all three AZURE_CODE_SIGNING_* vars are set, else signtool when
               any AFTERTAKE_SIGN_* selector is set.

SignPath Foundation signs GitHub Actions artifacts asynchronously; use
.github/workflows/windows-release.yml for SignPath and call this script with -VerifyOnly to check
the returned binaries.

Runs on Windows PowerShell 5.1 and PowerShell 7+. Keep this file strictly 7-bit ASCII.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string[]]$Path,
    [ValidateSet('', 'auto', 'azure', 'signtool')]
    [string]$Provider = '',
    [switch]$VerifyOnly,
    [string]$Description = 'AfterTake for Windows',
    [string]$DescriptionUrl = 'https://justd2veloper.com/aftertake/',
    [string]$TimestampUrl = '',
    [string]$ExpectedSubject = '',
    [int]$MaxRetries = 3,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($MaxRetries -lt 1) { throw 'MaxRetries must be 1 or greater.' }
if ([string]::IsNullOrEmpty($Provider)) {
    if (-not [string]::IsNullOrEmpty($env:AFTERTAKE_SIGN_PROVIDER)) {
        $Provider = $env:AFTERTAKE_SIGN_PROVIDER.ToLowerInvariant()
    } else {
        $Provider = 'auto'
    }
}
if ($Provider -notin @('auto', 'azure', 'signtool')) {
    throw "Unsupported signing provider '$Provider'. Expected auto, azure, or signtool."
}
if ([string]::IsNullOrEmpty($ExpectedSubject) -and -not [string]::IsNullOrEmpty($env:AFTERTAKE_SIGN_EXPECTED_SUBJECT)) {
    $ExpectedSubject = $env:AFTERTAKE_SIGN_EXPECTED_SUBJECT
}

function Get-FullPath([string]$Target) {
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Target)
}

function Find-SignTool {
    if (-not [string]::IsNullOrEmpty($env:AFTERTAKE_SIGNTOOL_PATH)) {
        if (-not (Test-Path -LiteralPath $env:AFTERTAKE_SIGNTOOL_PATH -PathType Leaf)) {
            throw "AFTERTAKE_SIGNTOOL_PATH does not exist: $($env:AFTERTAKE_SIGNTOOL_PATH)"
        }
        return $env:AFTERTAKE_SIGNTOOL_PATH
    }
    $cmd = Get-Command signtool.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $hits = @(Get-ChildItem -Path 'C:\Program Files (x86)\Windows Kits\10\bin\*\x64\signtool.exe' -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending)
    if ($hits.Count -gt 0) { return $hits[0].FullName }
    if ($DryRun) { return 'signtool.exe' }
    throw 'signtool.exe was not found. Install Windows 10/11 SDK or set AFTERTAKE_SIGNTOOL_PATH.'
}

function Find-AzureDlib {
    if (-not [string]::IsNullOrEmpty($env:AZURE_CODE_SIGNING_DLIB)) {
        if (-not (Test-Path -LiteralPath $env:AZURE_CODE_SIGNING_DLIB -PathType Leaf)) {
            throw "AZURE_CODE_SIGNING_DLIB does not exist: $($env:AZURE_CODE_SIGNING_DLIB)"
        }
        return $env:AZURE_CODE_SIGNING_DLIB
    }
    $candidates = @(
        'C:\azsign\Microsoft.Trusted.Signing.Client\bin\x64\Azure.CodeSigning.Dlib.dll'
    )
    if (-not [string]::IsNullOrEmpty($env:RUNNER_TEMP)) {
        $candidates += (Join-Path $env:RUNNER_TEMP 'azsign\Microsoft.Trusted.Signing.Client\bin\x64\Azure.CodeSigning.Dlib.dll')
    }
    if (-not [string]::IsNullOrEmpty($env:LOCALAPPDATA)) {
        $candidates += (Get-ChildItem -Path (Join-Path $env:LOCALAPPDATA 'Microsoft\MicrosoftArtifactSigningClientTools') -Recurse -Filter 'Azure.CodeSigning.Dlib.dll' -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending | ForEach-Object { $_.FullName })
    }
    if (-not [string]::IsNullOrEmpty($env:USERPROFILE)) {
        $candidates += (Get-ChildItem -Path (Join-Path $env:USERPROFILE '.nuget\packages\microsoft.trusted.signing.client\*\bin\x64\Azure.CodeSigning.Dlib.dll') -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending | ForEach-Object { $_.FullName })
    }
    foreach ($candidate in $candidates) {
        if (-not [string]::IsNullOrEmpty($candidate) -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            return $candidate
        }
    }
    if ($DryRun) { return 'Azure.CodeSigning.Dlib.dll' }
    throw 'Azure.CodeSigning.Dlib.dll was not found. Install Microsoft.Trusted.Signing.Client or set AZURE_CODE_SIGNING_DLIB.'
}

function Resolve-Provider {
    if ($Provider -ne 'auto') { return $Provider }
    $hasAzure = (-not [string]::IsNullOrEmpty($env:AZURE_CODE_SIGNING_ENDPOINT)) -and
                (-not [string]::IsNullOrEmpty($env:AZURE_CODE_SIGNING_ACCOUNT)) -and
                (-not [string]::IsNullOrEmpty($env:AZURE_CODE_SIGNING_CERT_PROFILE))
    if ($hasAzure) { return 'azure' }
    $hasLocal = (-not [string]::IsNullOrEmpty($env:AFTERTAKE_SIGN_THUMBPRINT)) -or
                (-not [string]::IsNullOrEmpty($env:AFTERTAKE_SIGN_PFX)) -or
                (-not [string]::IsNullOrEmpty($env:AFTERTAKE_SIGN_CERT_SUBJECT))
    if ($hasLocal) { return 'signtool' }
    throw ('No Windows code-signing provider is configured. Set AZURE_CODE_SIGNING_* for Azure Artifact ' +
           'Signing (-Provider azure), AFTERTAKE_SIGN_THUMBPRINT/PFX/CERT_SUBJECT for signtool.exe ' +
           '(-Provider signtool), or use .github/workflows/windows-release.yml for SignPath Foundation.')
}

function Resolve-TimestampUrl([string]$ActiveProvider) {
    if (-not [string]::IsNullOrEmpty($TimestampUrl)) { return $TimestampUrl }
    if ($ActiveProvider -eq 'azure') { return 'http://timestamp.acs.microsoft.com' }
    if (-not [string]::IsNullOrEmpty($env:AFTERTAKE_TIMESTAMP_URL)) { return $env:AFTERTAKE_TIMESTAMP_URL }
    return 'http://timestamp.digicert.com'
}

function Format-SafeCommand([string]$Exe, [string[]]$Arguments) {
    $parts = @($Exe)
    $redactNext = $false
    foreach ($arg in $Arguments) {
        if ($redactNext) {
            $parts += '<redacted>'
            $redactNext = $false
            continue
        }
        if ($arg -eq '/p') {
            $parts += $arg
            $redactNext = $true
            continue
        }
        if ($arg -match '\s') {
            $parts += ('"' + $arg + '"')
        } else {
            $parts += $arg
        }
    }
    return ($parts -join ' ')
}

function Invoke-SignWithRetry([string]$SignTool, [string[]]$Arguments) {
    Write-Host ('  > ' + (Format-SafeCommand $SignTool $Arguments))
    if ($DryRun) { return }
    for ($attempt = 1; $attempt -le $MaxRetries; $attempt++) {
        $global:LASTEXITCODE = 0
        & $SignTool @Arguments
        if ($LASTEXITCODE -eq 0) { return }
        if ($attempt -lt $MaxRetries) {
            $wait = 3 * $attempt
            Write-Host ("  signtool exited $LASTEXITCODE (attempt $attempt/$MaxRetries); retrying in $wait s...") -ForegroundColor Yellow
            Start-Sleep -Seconds $wait
        }
    }
    throw "signtool failed after $MaxRetries attempts (last exit code $LASTEXITCODE)."
}

function Assert-AuthenticodeSigned([string]$TargetPath, [string]$SubjectPattern) {
    if ($DryRun) {
        $note = ''
        if (-not [string]::IsNullOrEmpty($SubjectPattern)) { $note = " (expected subject: $SubjectPattern)" }
        Write-Host ('  dry-run verify: ' + $TargetPath + $note)
        return
    }
    if (-not (Test-Path -LiteralPath $TargetPath -PathType Leaf)) {
        throw "Signed target not found: $TargetPath"
    }
    $sig = Get-AuthenticodeSignature -LiteralPath $TargetPath
    if ($sig.Status -ne 'Valid') {
        throw "Invalid Authenticode signature on $TargetPath (Status=$($sig.Status): $($sig.StatusMessage))"
    }
    if ($null -eq $sig.SignerCertificate) {
        throw "Missing signer certificate on $TargetPath"
    }
    if ($null -eq $sig.TimeStamperCertificate) {
        throw "Missing RFC 3161 timestamp certificate on $TargetPath"
    }
    if (-not [string]::IsNullOrEmpty($SubjectPattern) -and ($sig.SignerCertificate.Subject -notlike $SubjectPattern)) {
        throw ("Signer subject mismatch on $TargetPath. Got '$($sig.SignerCertificate.Subject)', " +
               "expected pattern '$SubjectPattern'.")
    }
    Write-Host ('  verified: ' + $TargetPath + ' | ' + $sig.SignerCertificate.Subject +
                ' | thumb=' + $sig.SignerCertificate.Thumbprint +
                ' | tsa=' + $sig.TimeStamperCertificate.Subject)
}

function Invoke-SignAzure([string]$SignTool, [string]$TargetPath, [string]$TsUrl) {
    if (-not $DryRun) {
        foreach ($name in @('AZURE_CODE_SIGNING_ENDPOINT', 'AZURE_CODE_SIGNING_ACCOUNT', 'AZURE_CODE_SIGNING_CERT_PROFILE')) {
            if ([string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($name))) {
                throw "Azure Artifact Signing requires environment variable $name."
            }
        }
    }
    $dlib = Find-AzureDlib
    $metaPath = Join-Path ([System.IO.Path]::GetTempPath()) ('aftertake-azsign-' + [guid]::NewGuid().ToString('N') + '.json')
    try {
        if (-not $DryRun) {
            $meta = @{
                Endpoint = $env:AZURE_CODE_SIGNING_ENDPOINT
                CodeSigningAccountName = $env:AZURE_CODE_SIGNING_ACCOUNT
                CertificateProfileName = $env:AZURE_CODE_SIGNING_CERT_PROFILE
            } | ConvertTo-Json -Depth 2
            [System.IO.File]::WriteAllText($metaPath, $meta, (New-Object System.Text.UTF8Encoding($false)))
        }
        $argsList = @(
            'sign', '/v', '/fd', 'SHA256',
            '/tr', $TsUrl, '/td', 'SHA256',
            '/d', $Description, '/du', $DescriptionUrl,
            '/dlib', $dlib, '/dmdf', $metaPath,
            $TargetPath
        )
        Invoke-SignWithRetry $SignTool $argsList
    } finally {
        if (Test-Path -LiteralPath $metaPath) {
            Remove-Item -LiteralPath $metaPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-SignToolLocal([string]$SignTool, [string]$TargetPath, [string]$TsUrl) {
    $argsList = @('sign', '/v', '/fd', 'SHA256', '/tr', $TsUrl, '/td', 'SHA256',
                  '/d', $Description, '/du', $DescriptionUrl)
    if (-not [string]::IsNullOrEmpty($env:AFTERTAKE_SIGN_THUMBPRINT)) {
        if ($env:AFTERTAKE_SIGN_MACHINE_STORE -eq '1') { $argsList += '/sm' }
        $argsList += @('/sha1', $env:AFTERTAKE_SIGN_THUMBPRINT)
        if (-not [string]::IsNullOrEmpty($env:AFTERTAKE_SIGN_CSP)) {
            $argsList += @('/csp', $env:AFTERTAKE_SIGN_CSP)
        }
        if (-not [string]::IsNullOrEmpty($env:AFTERTAKE_SIGN_KEY_CONTAINER)) {
            $argsList += @('/kc', $env:AFTERTAKE_SIGN_KEY_CONTAINER)
        }
    } elseif (-not [string]::IsNullOrEmpty($env:AFTERTAKE_SIGN_PFX)) {
        if (-not $DryRun -and -not (Test-Path -LiteralPath $env:AFTERTAKE_SIGN_PFX -PathType Leaf)) {
            throw "AFTERTAKE_SIGN_PFX does not exist: $($env:AFTERTAKE_SIGN_PFX)"
        }
        $argsList += @('/f', $env:AFTERTAKE_SIGN_PFX)
        if (-not [string]::IsNullOrEmpty($env:AFTERTAKE_SIGN_PFX_PASSWORD)) {
            $argsList += @('/p', $env:AFTERTAKE_SIGN_PFX_PASSWORD)
        }
    } elseif (-not [string]::IsNullOrEmpty($env:AFTERTAKE_SIGN_CERT_SUBJECT)) {
        if ($env:AFTERTAKE_SIGN_MACHINE_STORE -eq '1') { $argsList += '/sm' }
        $argsList += @('/n', $env:AFTERTAKE_SIGN_CERT_SUBJECT)
    } elseif ($DryRun) {
        $argsList += @('/sha1', '<thumbprint-or-pfx>')
    } else {
        throw 'signtool provider requires AFTERTAKE_SIGN_THUMBPRINT, AFTERTAKE_SIGN_PFX, or AFTERTAKE_SIGN_CERT_SUBJECT.'
    }
    $argsList += $TargetPath
    Invoke-SignWithRetry $SignTool $argsList
}

$resolvedPaths = @($Path | ForEach-Object { Get-FullPath $_ })
if ($VerifyOnly) {
    foreach ($target in $resolvedPaths) {
        Assert-AuthenticodeSigned $target $ExpectedSubject
    }
    $global:LASTEXITCODE = 0
    exit 0
}

$activeProvider = Resolve-Provider
$signTool = Find-SignTool
$tsUrl = Resolve-TimestampUrl $activeProvider

Write-Host ("AfterTake Windows signing: provider=$activeProvider, timestamp=$tsUrl")
foreach ($target in $resolvedPaths) {
    if (-not $DryRun -and -not (Test-Path -LiteralPath $target -PathType Leaf)) {
        throw "Target file not found for signing: $target"
    }
    if ($activeProvider -eq 'azure') {
        Invoke-SignAzure $signTool $target $tsUrl
    } else {
        Invoke-SignToolLocal $signTool $target $tsUrl
    }
    Assert-AuthenticodeSigned $target $ExpectedSubject
}

$global:LASTEXITCODE = 0
exit 0
