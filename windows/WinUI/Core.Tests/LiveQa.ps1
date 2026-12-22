# Run the live QA matchers in Windows PowerShell using the shipped strings and a synthetic UIA tree.
. (Join-Path $PSScriptRoot '..\..\..\scripts\qa-win-live.ps1') -LoadOnly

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
