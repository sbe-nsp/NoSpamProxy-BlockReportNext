# SPDX-License-Identifier: GPL-3.0-only

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root "ReportOData.ps1")

function Assert-True {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw $Message }
}

function Write-Progress {
    param($Id, $Activity, $Status)
    $script:displayedActivity = $Activity
}
Write-NspReportProgress -Status "Aktueller Zeitraum: Sandbox-Analyse" -Stopwatch ([Diagnostics.Stopwatch]::StartNew())
Assert-True ($script:displayedActivity -match "Sandbox-Analyse.*Laufzeit: \d{2}:\d{2}") "Minimal progress views must show the step and elapsed time."
Remove-Item Function:\Write-Progress

$fixturePath = Join-Path $env:TEMP ("nsp-progress-test-" + [guid]::NewGuid().ToString("N") + ".ps1")
$fixture = @'
function Get-NspODataReportData {
    param($BaseUrl, $ApiKey, $Days, $Hours, $ComparisonDays, [switch] $NoComparison, [switch] $TlsReport)
    if ($ApiKey -eq "failure") {
        Write-Warning "fixture request will fail"
        throw "fixture request failed"
    }
    if ($ApiKey -eq "warnings") { Write-Warning "fixture retry warning before request" }
    Write-Progress -Activity "NoSpamProxy-Bericht" -Status "Aktueller Zeitraum: Sandbox-Analyse"
    Start-Sleep -Milliseconds 2300
    if ($ApiKey -eq "warnings") { Write-Warning "fixture retry warning at completion" }
    return [pscustomobject]@{ Days = $Days; Hours = $Hours; HasDays = $PSBoundParameters.ContainsKey("Days"); HasComparisonDays = $PSBoundParameters.ContainsKey("ComparisonDays"); ComparisonDays = $ComparisonDays; NoComparison = [bool]$NoComparison; TlsReport = [bool]$TlsReport; Nested = @{ Value = 42 } }
}
'@

function Write-NspReportProgress {
    param($Status, $Stopwatch)
    $script:updates.Add([pscustomobject]@{ Status = $Status; Elapsed = $Stopwatch.Elapsed.TotalSeconds })
}

try {
    [IO.File]::WriteAllText($fixturePath, $fixture, [Text.UTF8Encoding]::new($true))
    $script:updates = [System.Collections.Generic.List[object]]::new()
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $workerWarnings = @()
    $report = Get-NspODataReportDataWithProgress -BaseUrl "https://example.invalid" -ApiKey "warnings" `
        -Days 7 -ComparisonDays 14 -TlsReport -ODataScriptPath $fixturePath -Stopwatch $clock `
        -WarningVariable workerWarnings -WarningAction SilentlyContinue
    Assert-True ($report.Days -eq 7 -and $report.ComparisonDays -eq 14 -and -not $report.NoComparison -and $report.TlsReport -and $report.Nested.Value -eq 42) "Worker must forward TLS and the custom comparison and return the original report data."
    Assert-True (($workerWarnings -join "|") -eq "fixture retry warning before request|fixture retry warning at completion") "Worker warnings must reach the caller exactly once, including warnings at completion."
    $stepUpdates = @($script:updates | Where-Object { $_.Status -eq "Aktueller Zeitraum: Sandbox-Analyse" })
    Assert-True ($stepUpdates.Count -ge 2) "A long-running request must refresh its current step."
    Assert-True (($stepUpdates[-1].Elapsed - $stepUpdates[0].Elapsed) -ge 1) "Elapsed time must advance while the request is running."
    $report = Get-NspODataReportDataWithProgress -BaseUrl "https://example.invalid" -ApiKey "fixture" `
        -Days 7 -NoComparison -ODataScriptPath $fixturePath -Stopwatch ([Diagnostics.Stopwatch]::StartNew())
    Assert-True ($report.NoComparison -and -not $report.TlsReport) "Worker must forward disabled comparison and omit TLS by default."
    $report = Get-NspODataReportDataWithProgress -BaseUrl "https://example.invalid" -ApiKey "fixture" `
        -Hours 6 -TlsReport -ODataScriptPath $fixturePath -Stopwatch ([Diagnostics.Stopwatch]::StartNew())
    Assert-True ($report.Hours -eq 6 -and -not $report.HasDays -and -not $report.HasComparisonDays -and $report.TlsReport) "Worker must forward hours without implicit day options."

    $failed = $false
    $workerWarnings = @()
    try {
        Get-NspODataReportDataWithProgress -BaseUrl "https://example.invalid" -ApiKey "failure" `
            -Days 7 -ODataScriptPath $fixturePath -Stopwatch ([Diagnostics.Stopwatch]::StartNew()) `
            -WarningVariable workerWarnings -WarningAction SilentlyContinue | Out-Null
    }
    catch {
        if ($_.Exception.Message -like "*fixture request failed*") { $failed = $true }
        else { throw }
    }
    Assert-True $failed "Worker failures must be surfaced to the caller."
    Assert-True (($workerWarnings -join "|") -eq "fixture request will fail") "Warnings must remain visible when the worker fails."

    function Get-NspODataReportData {
        param($BaseUrl, $ApiKey, $Days, $Hours, $ComparisonDays, [switch] $NoComparison, [switch] $TlsReport)
        return [pscustomobject]@{ Days = $Days; Hours = $Hours; HasDays = $PSBoundParameters.ContainsKey("Days"); ComparisonDays = $ComparisonDays; NoComparison = [bool]$NoComparison; TlsReport = [bool]$TlsReport }
    }
    $savedPreference = $ProgressPreference
    try {
        $ProgressPreference = "SilentlyContinue"
        $before = $script:updates.Count
        $report = Get-NspODataReportDataWithProgress -BaseUrl "https://example.invalid" -ApiKey "fixture" `
            -Days 3 -ComparisonDays 5 -ODataScriptPath "not-used" -Stopwatch ([Diagnostics.Stopwatch]::StartNew())
        Assert-True ($report.Days -eq 3 -and $report.ComparisonDays -eq 5 -and -not $report.TlsReport -and $script:updates.Count -eq $before) "Suppressed progress must forward the custom comparison and omit TLS by default."
        $report = Get-NspODataReportDataWithProgress -BaseUrl "https://example.invalid" -ApiKey "fixture" `
            -Days 3 -NoComparison -TlsReport -ODataScriptPath "not-used" -Stopwatch ([Diagnostics.Stopwatch]::StartNew())
        Assert-True ($report.NoComparison -and $report.TlsReport) "Suppressed progress must forward disabled comparison and enabled TLS."
        $report = Get-NspODataReportDataWithProgress -BaseUrl "https://example.invalid" -ApiKey "fixture" `
            -Hours 6 -ComparisonDays 2 -ODataScriptPath "not-used" -Stopwatch ([Diagnostics.Stopwatch]::StartNew())
        Assert-True ($report.Hours -eq 6 -and -not $report.HasDays -and $report.ComparisonDays -eq 2) "Suppressed progress must forward hourly periods and custom comparison days."
    }
    finally { $ProgressPreference = $savedPreference }
}
finally {
    if (Test-Path -LiteralPath $fixturePath) { Remove-Item -LiteralPath $fixturePath -Force }
}

Write-Host "Report progress tests passed."
