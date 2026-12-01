# SPDX-License-Identifier: GPL-3.0-only

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root "ReportOData.ps1")

function Assert-True {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw $Message }
}

function Initialize-NspOData {
    param($BaseUrl, $ApiKey)
    $script:initializations++
}

function Get-NspODataPeriodReportData {
    param($StartUtc, $EndUtc, [switch] $TlsReport)
    $script:periodCalls++
    $script:tlsFlags.Add([bool]$TlsReport)
    return [pscustomobject]@{ StartUtc = $StartUtc; EndUtc = $EndUtc }
}

function Get-NspTopSpammers {
    param($StartUtc, $EndUtc)
    $script:topRange = [pscustomobject]@{ StartUtc = $StartUtc; EndUtc = $EndUtc }
    return @()
}

$script:tlsFlags = [System.Collections.Generic.List[bool]]::new()
foreach ($testCase in @(
        @{ Expected = 14; UseDefault = $true },
        @{ Expected = 1; UseDefault = $false },
        @{ Expected = 7; UseDefault = $false },
        @{ Expected = 30; UseDefault = $false }
    )) {
    $script:initializations = 0
    $script:periodCalls = 0
    $script:topRange = $null
    $arguments = @{ BaseUrl = "https://example.invalid"; ApiKey = "fixture" }
    if (-not $testCase.UseDefault) { $arguments.Days = $testCase.Expected }
    $before = (ConvertTo-NspReportTime ([DateTime]::UtcNow)).Date
    $report = Get-NspODataReportData @arguments
    $after = (ConvertTo-NspReportTime ([DateTime]::UtcNow)).Date
    $end = $report.Current.EndUtc
    $localEnd = (ConvertTo-NspReportTime $end).DateTime
    $localStart = (ConvertTo-NspReportTime $report.Current.StartUtc).DateTime
    $localComparisonStart = (ConvertTo-NspReportTime $report.Comparison.StartUtc).DateTime
    $days = $testCase.Expected
    Assert-True ($localEnd -eq $before -or $localEnd -eq $after) "Current period must end at today's German midnight."
    Assert-True ($end.Kind -eq [DateTimeKind]::Utc) "Period boundaries must use UTC."
    Assert-True ($localStart -eq $localEnd.AddDays(-$days)) "Current German calendar period length is incorrect."
    Assert-True ($report.Comparison.EndUtc -eq $report.Current.StartUtc) "Periods must be adjacent."
    Assert-True ($localComparisonStart -eq $localStart.AddDays(-$days)) "German calendar comparison length is incorrect."
    Assert-True ($script:topRange.StartUtc -eq $report.Current.StartUtc -and $script:topRange.EndUtc -eq $end) "Recipient ranking must use the current period."
    Assert-True ($script:initializations -eq 1) "Valid requests must initialize the OData connection."
    Assert-True ($script:periodCalls -eq 2) "Default reports must query both periods."
}
Assert-True (@($script:tlsFlags | Where-Object { $_ }).Count -eq 0) "Default reports must not request TLS in either period."

foreach ($testCase in @(
        @{ Now = "2026-03-30T12:00:00Z"; Start = "2026-03-28T23:00:00Z"; End = "2026-03-29T22:00:00Z"; Hours = 23 },
        @{ Now = "2026-10-26T12:00:00Z"; Start = "2026-10-24T22:00:00Z"; End = "2026-10-25T23:00:00Z"; Hours = 25 }
    )) {
    $now = [DateTime]::Parse($testCase.Now).ToUniversalTime()
    $bounds = Get-NspDayPeriodBounds -NowUtc $now -Days 1 -ComparisonDays 1
    $start = [DateTime]::Parse($testCase.Start).ToUniversalTime()
    $end = [DateTime]::Parse($testCase.End).ToUniversalTime()
    Assert-True ($bounds.StartUtc -eq $start -and $bounds.EndUtc -eq $end -and
        ($bounds.EndUtc - $bounds.StartUtc).TotalHours -eq $testCase.Hours) "DST calendar days must convert to the exact 23- or 25-hour UTC interval."
    Assert-True ((ConvertTo-NspReportTime $bounds.ComparisonStartUtc).DateTime -eq
        (ConvertTo-NspReportTime $bounds.StartUtc).DateTime.AddDays(-1)) "Comparison must use the previous German calendar day."
}
foreach ($testCase in @(
        @{ Now = "2026-01-15T23:30:00Z"; End = "2026-01-15T23:00:00Z" },
        @{ Now = "2026-07-15T22:30:00Z"; End = "2026-07-15T22:00:00Z" }
    )) {
    $bounds = Get-NspDayPeriodBounds -NowUtc ([DateTime]::Parse($testCase.Now).ToUniversalTime()) -Days 1 -ComparisonDays 1
    Assert-True ($bounds.EndUtc -eq [DateTime]::Parse($testCase.End).ToUniversalTime()) "German midnight must determine the current day even before UTC midnight."
}

$script:periodCalls = 0
$report = Get-NspODataReportData -BaseUrl "https://example.invalid" -ApiKey "fixture" -Days 7 -ComparisonDays 14
Assert-True ($report.Comparison.EndUtc -eq $report.Current.StartUtc -and
    (ConvertTo-NspReportTime $report.Comparison.StartUtc).DateTime -eq (ConvertTo-NspReportTime $report.Current.StartUtc).DateTime.AddDays(-14)) "Custom comparison must span the requested adjacent German calendar days."
Assert-True ($script:periodCalls -eq 2) "Custom comparison must query both periods."

foreach ($hours in @(1, 6, 48)) {
    $script:periodCalls = 0
    $before = [DateTime]::UtcNow.AddSeconds(-1)
    $report = Get-NspODataReportData -BaseUrl "https://example.invalid" -ApiKey "fixture" -Hours $hours
    $after = [DateTime]::UtcNow
    Assert-True ($report.Current.EndUtc -ge $before -and $report.Current.EndUtc -le $after -and
        $report.Current.EndUtc.Kind -eq [DateTimeKind]::Utc -and $report.Current.EndUtc.Ticks % [TimeSpan]::TicksPerSecond -eq 0) "Hourly period must end at the current UTC time, aligned with OData seconds."
    Assert-True ($report.Current.StartUtc -eq $report.Current.EndUtc.AddHours(-$hours)) "Current hourly period length is incorrect."
    Assert-True ($report.Comparison.EndUtc -eq $report.Current.StartUtc -and
        $report.Comparison.StartUtc -eq $report.Comparison.EndUtc.AddHours(-$hours)) "Hourly comparison must be adjacent and equally long."
    Assert-True ($script:topRange.StartUtc -eq $report.Current.StartUtc -and $script:topRange.EndUtc -eq $report.Current.EndUtc -and
        $script:periodCalls -eq 2) "Hourly ranking and requests must use the same periods."
}
$report = Get-NspODataReportData -BaseUrl "https://example.invalid" -ApiKey "fixture" -Hours 6 -ComparisonDays 2
Assert-True ($report.Comparison.EndUtc -eq $report.Current.StartUtc -and $report.Comparison.StartUtc -eq $report.Current.StartUtc.AddDays(-2)) "An explicit comparison length must remain in days for hourly reports."
$script:periodCalls = 0
$report = Get-NspODataReportData -BaseUrl "https://example.invalid" -ApiKey "fixture" -Hours 6 -NoComparison -TlsReport
Assert-True ($null -eq $report.Comparison -and $script:periodCalls -eq 1 -and $script:tlsFlags[-1]) "Hourly reports must support TLS without comparison."

$script:periodCalls = 0
$report = Get-NspODataReportData -BaseUrl "https://example.invalid" -ApiKey "fixture" -Days 7 -NoComparison
Assert-True ($null -eq $report.Comparison -and $script:periodCalls -eq 1) "Disabled comparison must not query a comparison period."
Assert-True ($script:topRange.StartUtc -eq $report.Current.StartUtc) "Ranking must still use the current period."

$script:tlsFlags.Clear()
$report = Get-NspODataReportData -BaseUrl "https://example.invalid" -ApiKey "fixture" -TlsReport
Assert-True ($script:tlsFlags.Count -eq 2 -and $script:tlsFlags[0] -and $script:tlsFlags[1]) "TLS must be enabled for both comparison periods."
$script:tlsFlags.Clear()
$report = Get-NspODataReportData -BaseUrl "https://example.invalid" -ApiKey "fixture" -TlsReport -NoComparison
Assert-True ($script:tlsFlags.Count -eq 1 -and $script:tlsFlags[0] -and $null -eq $report.Comparison) "TLS without comparison must query only the current period."

foreach ($invalid in @(0, -1)) {
    $rejected = $false
    try { Get-NspODataReportData -BaseUrl "https://example.invalid" -ApiKey "fixture" -Days $invalid | Out-Null }
    catch [System.Management.Automation.ParameterBindingException] { $rejected = $_.FullyQualifiedErrorId -like "ParameterArgumentValidationError*" }
    Assert-True $rejected "Non-positive period lengths must be rejected."

    $rejected = $false
    try { & (Join-Path $root "Get-PermanentlyBlocked.ps1") -Help -Days $invalid | Out-Null }
    catch [System.Management.Automation.ParameterBindingException] { $rejected = $_.FullyQualifiedErrorId -like "ParameterArgumentValidationError*" }
    Assert-True $rejected "The public script must reject non-positive period lengths."
    $rejected = $false
    try { & (Join-Path $root "Get-PermanentlyBlocked.ps1") -Help -ComparisonDays $invalid | Out-Null }
    catch [System.Management.Automation.ParameterBindingException] { $rejected = $true }
    Assert-True $rejected "The public script must reject non-positive comparison lengths."
    $rejected = $false
    try { Get-NspODataReportData -BaseUrl "https://example.invalid" -ApiKey "fixture" -Hours $invalid | Out-Null }
    catch [System.Management.Automation.ParameterBindingException] { $rejected = $true }
    Assert-True $rejected "Non-positive hour lengths must be rejected."
    $rejected = $false
    try { & (Join-Path $root "Get-PermanentlyBlocked.ps1") -Help -Hours $invalid | Out-Null }
    catch [System.Management.Automation.ParameterBindingException] { $rejected = $true }
    Assert-True $rejected "The public script must reject non-positive hour lengths."
}

foreach ($arguments in @(
        @{ Days = [int]::MaxValue },
        @{ Days = 1; ComparisonDays = [int]::MaxValue },
        @{ Days = [int]::MaxValue; NoComparison = $true },
        @{ Hours = [int]::MaxValue },
        @{ Hours = 1; ComparisonDays = [int]::MaxValue },
        @{ Hours = [int]::MaxValue; NoComparison = $true }
    )) {
    $script:initializations = 0
    $rejected = $false
    try { Get-NspODataReportData -BaseUrl "https://example.invalid" -ApiKey "fixture" @arguments | Out-Null }
    catch {
        if ($_.Exception.Message -like "*too large to calculate valid UTC periods*") { $rejected = $true }
        else { throw }
    }
    Assert-True ($rejected -and $script:initializations -eq 0) "Out-of-range dates must fail before OData initialization."
}

$available = [int]((ConvertTo-NspReportTime ([DateTime]::UtcNow)).Date - [DateTime]::MinValue).TotalDays - 1
$report = Get-NspODataReportData -BaseUrl "https://example.invalid" -ApiKey "fixture" -Days $available -NoComparison
Assert-True ((ConvertTo-NspReportTime $report.Current.StartUtc).Date -eq [DateTime]::MinValue.AddDays(1)) "Valid early German calendar boundaries must be supported."
foreach ($public in @($false, $true)) {
    $script:initializations = 0
    $rejected = $false
    try {
        if ($public) { & (Join-Path $root "Get-PermanentlyBlocked.ps1") -Help -NoComparison -ComparisonDays 2 | Out-Null }
        else { Get-NspODataReportData -BaseUrl "https://example.invalid" -ApiKey "fixture" -NoComparison -ComparisonDays 2 | Out-Null }
    }
    catch {
        if ($_.Exception.Message -like "*cannot be combined*") { $rejected = $true } else { throw }
    }
    Assert-True ($rejected -and $script:initializations -eq 0) "Conflicting options must fail before initialization."
}
foreach ($public in @($false, $true)) {
    $script:initializations = 0
    $rejected = $false
    try {
        if ($public) { & (Join-Path $root "Get-PermanentlyBlocked.ps1") -Help -Hours 6 -Days 1 | Out-Null }
        else { Get-NspODataReportData -BaseUrl "https://example.invalid" -ApiKey "fixture" -Hours 6 -Days 1 | Out-Null }
    }
    catch {
        if ($_.Exception.Message -like "*-Hours cannot be combined with -Days*") { $rejected = $true } else { throw }
    }
    Assert-True ($rejected -and $script:initializations -eq 0) "Conflicting hour and day options must fail before initialization."
}
Write-Host "Report period tests passed."
