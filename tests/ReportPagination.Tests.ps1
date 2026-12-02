# SPDX-License-Identifier: GPL-3.0-only

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root "ReportOData.ps1")
$originalRequest = (Get-Item Function:\Invoke-NspODataRequest).ScriptBlock

function Assert-True {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw $Message }
}

$script:mode = "large"
$script:requests = 0
$script:consumed = 0
$script:totalRows = 100513
function Invoke-NspODataRequest {
    param($Path, $Query)
    $script:requests++
    switch ($script:mode) {
        "large" {
            $skip = [long]$Query["`$skip"]
            if ($script:requests -gt 1 -and $script:consumed -ne $skip) {
                throw "The previous page was not consumed before requesting the next page."
            }
            $remaining = $script:totalRows - $skip
            $size = [int][Math]::Min(500, $remaining)
            $values = @(for ($i = 0; $i -lt $size; $i++) { $skip + $i })
            return [pscustomobject]@{ value = $values }
        }
        "nextlink" {
            switch ($script:requests) {
                1 { return [pscustomobject]@{ value = @(1); "@odata.nextLink" = "/page2" } }
                2 { return [pscustomobject]@{ value = @(2); "@odata.nextLink" = "/page3" } }
                3 { return [pscustomobject]@{ value = @(3) } }
                default { throw "Unexpected request." }
            }
        }
        "cycle" {
            $link = if ($script:requests -eq 2) { "/page-b" } else { "/page-a" }
            return [pscustomobject]@{ value = @($script:requests); "@odata.nextLink" = $link }
        }
        "repeated-group" {
            return [pscustomobject]@{ value = @(
                [pscustomobject]@{ Name = "filter"; Scl = 1; MessageTrackSummary = @{ MailId = "a" } },
                [pscustomobject]@{ Name = "filter"; Scl = 1; MessageTrackSummary = @{ MailId = "b" } }
            ) }
        }
        "repeated-id" {
            return [pscustomobject]@{ value = @(
                [pscustomobject]@{ Id = 1; Name = "same" },
                [pscustomobject]@{ Id = 2; Name = "same" }
            ) }
        }
        "distinct-id" {
            $skip = [int]$Query["`$skip"]
            if ($skip -ge 4) { return [pscustomobject]@{ value = @() } }
            return [pscustomobject]@{ value = @(
                [pscustomobject]@{ Id = $skip + 1; Name = "same" },
                [pscustomobject]@{ Id = $skip + 2; Name = "same" }
            ) }
        }
        "cursor" {
            $expectedFilter = if ($script:requests -eq 1) { $script:cursorFilter } else { "($script:cursorFilter) and Id lt $script:previousCursor" }
            if ($Query['$filter'] -ne $expectedFilter -or $Query['$skip'] -ne 0 -or
                $Query['$orderby'] -ne "Id desc" -or $Query['$top'] -ne 2) {
                throw "Cursor requests must retain the original filter and seek from the last ID without an offset."
            }
            if ($script:consumed -ne [Math]::Min(($script:requests - 1) * 2, $script:cursorTotal)) {
                throw "Cursor pages were not consumed before requesting the next page."
            }
            $ids = @(9000000000L, 8000000000L, 1009L, 700L, 500L, 200L, 1L) | Select-Object -First $script:cursorTotal
            if ($script:requests -gt 1) { $ids = @($ids | Where-Object { $_ -lt $script:previousCursor }) }
            $values = @($ids | Select-Object -First 2 | ForEach-Object { [pscustomobject]@{ Id = $_ } })
            if ($values.Count -gt 0) { $script:previousCursor = $values[-1].Id }
            return [pscustomobject]@{ value = $values }
        }
        "cursor-nextlink" {
            switch ($script:requests) {
                1 { return [pscustomobject]@{ value = @([pscustomobject]@{ Id = 20 }); '@odata.nextLink' = '/cursor-next' } }
                2 {
                    if ($Path -ne '/cursor-next') { throw "Cursor pagination must honor server continuation links." }
                    return [pscustomobject]@{ value = @([pscustomobject]@{ Id = 10 }, [pscustomobject]@{ Id = 5 }) }
                }
                3 {
                    if ($Query['$filter'] -ne "($script:cursorFilter) and Id lt 5" -or $Query['$skip'] -ne 0) {
                        throw "Cursor pagination must resume after the last ID returned by a continuation link."
                    }
                    return [pscustomobject]@{ value = @([pscustomobject]@{ Id = 1 }) }
                }
                default { throw "Unexpected cursor request." }
            }
        }
        "cursor-invalid" {
            return [pscustomobject]@{ value = $script:invalidCursorItems }
        }
        "report" {
            $inboundField = switch ($Path) {
                "/api/message-tracking/MessageTrackSummaries" { "WasReceivedFromRelayServer" }
                "/api/message-tracking/Actions" { "MessageTrackSummary/WasReceivedFromRelayServer" }
                "/api/message-tracking/Filters" { "MessageTrackSummary/WasReceivedFromRelayServer" }
                "/api/message-tracking/Attachments" { "MessageTrackSummary/WasReceivedFromRelayServer" }
                "/api/message-tracking/MessageOperations" { "MessageTrackSummary/WasReceivedFromRelayServer" }
                "/api/message-tracking/UrlVisits" { "Url/MessageTrackSummary/WasReceivedFromRelayServer" }
                default { throw "Unexpected report entity: $Path" }
            }
            if (-not $Query["`$apply"].Contains(" and $inboundField eq false")) {
                throw "Report entity $Path must be filtered to inbound tracks on the server."
            }
            [void]$script:inboundEntities.Add($Path)
            if ($Path -eq "/api/message-tracking/Actions") {
                if ($Query["`$apply"] -notmatch "compute\(MessageTrackSummary/MailId eq null as MissingMailId\)/groupby\(\(Name,Decision,MissingMailId\)" -or
                    $Query["`$apply"] -notmatch "with countdistinct as UniqueCount" -or $Query["`$orderby"] -ne "Name,Decision,MissingMailId") {
                    throw "Action counts must be aggregated together by MailId availability."
                }
                $script:actionRequests++
                $unique = if ($script:inconsistentActions) { 3 } else { 1 }
                $missing = if ($script:invalidMissingFlag) { $null } else { $false }
                return [pscustomobject]@{ value = @(
                    [pscustomobject]@{ Name = "malwareScan"; Decision = "RejectPermanent"; MissingMailId = $missing; n = 2; UniqueCount = $unique },
                    [pscustomobject]@{ Name = "malwareScan"; Decision = "RejectPermanent"; MissingMailId = $true; n = 3; UniqueCount = 0 },
                    [pscustomobject]@{ Name = "other"; Decision = "RejectPermanent"; MissingMailId = $true; n = 4; UniqueCount = 0 }
                ) }
            }
            if ($Path -eq "/api/message-tracking/Filters") {
                if ($Query["`$apply"] -notmatch "groupby\(\(Name,Scl\)," -or $Query["`$apply"] -match "MailId") {
                    throw "Filter events must be aggregated without per-message rows."
                }
                return [pscustomobject]@{ value = @(
                    [pscustomobject]@{ Name = "filter"; Scl = 1; n = 100000 },
                    [pscustomobject]@{ Name = "filter"; Scl = 2; n = 2 },
                    [pscustomobject]@{ Name = "filter"; Scl = $null; n = 3 }
                ) }
            }
            if ($Path -eq "/api/message-tracking/UrlVisits") {
                if ($Query['$apply'] -notmatch '^filter\(VisitedOn ge .+ and VisitedOn lt .+ and .+ and IsMalicious eq true\)/aggregate\(\$count as n\)$' -or
                    $Query.ContainsKey('$orderby')) {
                    throw "URL visits must count only malicious inbound clicks on the server, without grouping all click statuses."
                }
                return [pscustomobject]@{ value = @([pscustomobject]@{ n = 7 }) }
            }
            if ($Path -eq "/api/message-tracking/MessageTrackSummaries" -and $Query["`$apply"] -match "groupby\(\(MailId\)") {
                $script:inboundRecall = $true
                return [pscustomobject]@{ value = @(
                    [pscustomobject]@{ MailId = "mail-a"; n = 2 },
                    [pscustomobject]@{ MailId = $null; n = 3 }
                ) }
            }
            if ($Path -eq "/api/message-tracking/MessageTrackSummaries") {
                $rows = @(
                    [pscustomobject]@{ Status = "Success"; RejectReason = $null; WasReceivedFromRelayServer = $false; WasRecalled = $false; n = 11 }
                    [pscustomobject]@{ Status = "PermanentlyBlocked"; RejectReason = "Policy"; WasReceivedFromRelayServer = $false; WasRecalled = $false; n = 2 }
                    [pscustomobject]@{ Status = "TemporarilyBlocked"; RejectReason = "Policy"; WasReceivedFromRelayServer = $false; WasRecalled = $false; n = 7 }
                    [pscustomobject]@{ Status = "TemporarilyBlocked"; RejectReason = "TemporaryOnly"; WasReceivedFromRelayServer = $false; WasRecalled = $false; n = 4 }
                    [pscustomobject]@{ Status = "Success"; RejectReason = $null; WasReceivedFromRelayServer = $true; WasRecalled = $false; n = 20 }
                    [pscustomobject]@{ Status = "Success"; RejectReason = $null; WasReceivedFromRelayServer = $null; WasRecalled = $false; n = 30 }
                )
                return [pscustomobject]@{ value = @($rows | Where-Object { $null -ne $_.WasReceivedFromRelayServer -and $_.WasReceivedFromRelayServer -eq $false }) }
            }
            return [pscustomobject]@{ value = @() }
        }
        default { throw "Unexpected test mode." }
    }
}

Get-NspODataItems -Path "/large" | ForEach-Object {
    Assert-True ($_ -eq $script:consumed) "A paginated result was missing or duplicated."
    $script:consumed++
}
Assert-True ($script:consumed -eq 100513 -and $script:requests -eq 202) "More than 200 full pages must be processed completely."

$script:requests = 0
$script:consumed = 0
$script:totalRows = 100000
Get-NspODataItems -Path "/large" | ForEach-Object { $script:consumed++ }
Assert-True ($script:consumed -eq 100000 -and $script:requests -eq 201) "Exactly 200 full pages must be followed by an empty page."

$script:mode = "nextlink"
$script:requests = 0
$results = @(Get-NspODataItems -Path "/nextlink" -PageSize 2)
Assert-True (($results -join ",") -eq "1,2,3") "A short page with a next link must not end pagination."

$script:mode = "cycle"
$script:requests = 0
$failed = $false
try { Get-NspODataItems -Path "/cycle" -PageSize 2 | Out-Null }
catch {
    if ($_.Exception.Message -like "*repeated a next link*") { $failed = $true }
    else { throw }
}
Assert-True ($failed -and $script:requests -eq 3) "A multi-link pagination cycle must fail explicitly."

$script:mode = "repeated-group"
$script:requests = 0
$failed = $false
try {
    Get-NspODataItems -Path "/groups" -PageSize 2 -Query @{
        "`$apply" = "groupby((Name,Scl,MessageTrackSummary/MailId),aggregate(`$count as n))"
        "`$orderby" = "Name,Scl,MessageTrackSummary/MailId"
    } | Out-Null
}
catch {
    if ($_.Exception.Message -like "*repeated a page of ordered results*") { $failed = $true }
    else { throw }
}
Assert-True ($failed -and $script:requests -eq 2) "An ignored skip on grouped results must fail explicitly."

$script:mode = "repeated-id"
$script:requests = 0
$failed = $false
try { Get-NspODataItems -Path "/entities" -PageSize 2 -Query @{ "`$orderby" = "Name,Id" } | Out-Null }
catch {
    if ($_.Exception.Message -like "*repeated a page of ordered results*") { $failed = $true }
    else { throw }
}
Assert-True ($failed -and $script:requests -eq 2) "An ignored skip on ID-ordered entities must fail explicitly."

$script:mode = "distinct-id"
$script:requests = 0
$results = @(Get-NspODataItems -Path "/entities" -PageSize 2 -Query @{ "`$orderby" = "Name,Id" })
Assert-True ($results.Count -eq 4 -and $script:requests -eq 3) "Different entities with identical names must not be mistaken for repeated pages."

$script:mode = "cursor"
$script:cursorFilter = "Type eq 'DeepFileAnalysis' and (State eq 'Ready' or State eq 'Done')"
$cursorQuery = @{ '$filter' = $script:cursorFilter; '$orderby' = "Id desc" }
foreach ($total in @(6, 7)) {
    $script:requests = 0
    $script:consumed = 0
    $script:cursorTotal = $total
    $results = @(Get-NspODataItems -Path "/cursor" -PageSize 2 -Query $cursorQuery -DescendingIdCursor |
        ForEach-Object { $script:consumed++; $_.Id })
    $expected = @(9000000000L, 8000000000L, 1009L, 700L, 500L, 200L, 1L) | Select-Object -First $total
    Assert-True (($results -join ",") -eq ($expected -join ",") -and $script:requests -eq 4) "Cursor pagination must stream every ID across gaps, including partial and exactly full final pages."
    Assert-True ($cursorQuery['$filter'] -eq $script:cursorFilter -and -not $cursorQuery.ContainsKey('$skip')) "Cursor pagination must not mutate the caller's query."
}
$script:mode = "cursor-nextlink"
$script:requests = 0
$results = @(Get-NspODataItems -Path "/cursor" -PageSize 2 -Query $cursorQuery -DescendingIdCursor)
Assert-True (($results.Id -join ",") -eq "20,10,5,1" -and $script:requests -eq 3) "Cursor pagination must follow short continuation pages and then resume from their last ID."

$script:mode = "cursor-invalid"
foreach ($testCase in @(
        @{ Items = @([pscustomobject]@{ Other = 1 }); Error = "*requires an integer Id*"; Requests = 1 },
        @{ Items = @([pscustomobject]@{ Id = 1.5 }); Error = "*requires an integer Id*"; Requests = 1 },
        @{ Items = @([pscustomobject]@{ Id = 5 }, [pscustomobject]@{ Id = 6 }); Error = "*strictly descending*"; Requests = 1 },
        @{ Items = @([pscustomobject]@{ Id = 5 }, [pscustomobject]@{ Id = 5 }); Error = "*strictly descending*"; Requests = 1 },
        @{ Items = @([pscustomobject]@{ Id = 5 }, [pscustomobject]@{ Id = 4 }); Error = "*strictly descending*"; Requests = 2 }
    )) {
    $script:requests = 0
    $script:invalidCursorItems = $testCase.Items
    $failed = $false
    try { Get-NspODataItems -Path "/cursor" -PageSize 2 -Query $cursorQuery -DescendingIdCursor | Out-Null }
    catch { if ($_.Exception.Message -like $testCase.Error) { $failed = $true } else { throw } }
    Assert-True ($failed -and $script:requests -eq $testCase.Requests) "Invalid IDs, incorrect ordering and ignored cursor filters must fail explicitly."
}

function Get-NspMalwareRejectEvidence { param($StartUtc, $EndUtc) return @{} }
function Get-NspAnalysisEvidence { param($OperationType, $StartUtc, $EndUtc) return @{} }
function Get-NspObservedUrlCounts { param($StartUtc, $EndUtc) return @{} }
function Get-NspTlsCounts {
    param($Direction, $StartUtc, $EndUtc)
    $script:tlsDirections.Add($Direction)
    return @{ Tls12 = @{ Total = 1; Ciphers = @{ TLS_A = 1 } } }
}

$script:mode = "report"
$script:requests = 0
$script:inconsistentActions = $false
$script:invalidMissingFlag = $false
$script:actionRequests = 0
$script:inboundEntities = [System.Collections.Generic.HashSet[string]]::new()
$script:inboundRecall = $false
$script:tlsDirections = [System.Collections.Generic.List[string]]::new()
$end = [DateTime]::UtcNow.Date
$report = Get-NspODataPeriodReportData -StartUtc $end.AddDays(-1) -EndUtc $end
Assert-True ($script:tlsDirections.Count -eq 0 -and $null -eq $report.TlsIncoming -and $null -eq $report.TlsOutgoing) "Default period collection must skip TLS requests."
Assert-True ($report.MessageTotal -eq 24 -and $report.StatusCounts["Success"] -eq 11 -and $report.StatusCounts["TemporarilyBlocked"] -eq 11) "Outgoing and unknown-direction tracks must not affect summary totals; temporary status remains separate."
Assert-True ($report.RejectReasonCounts["Policy"] -eq 2 -and -not $report.RejectReasonCounts.ContainsKey("TemporaryOnly")) "Only permanently blocked tracks must contribute to block reasons."
foreach ($entity in @("MessageTrackSummaries", "Actions", "Filters", "Attachments", "MessageOperations", "UrlVisits")) {
    Assert-True ($script:inboundEntities.Contains("/api/message-tracking/$entity")) "$entity must be queried with the inbound filter."
}
Assert-True $script:inboundRecall "Recall groups must be queried with the inbound filter."
$filter = $report.FilterCounts["filter"]
Assert-True ($filter.Total -eq 100005 -and $filter.PositiveScl -eq 100002 -and $filter.Scl["(null)"] -eq 3) "Aggregated filter event counts must preserve their meaning."
Assert-True ($report.UrlVisitCounts.True -eq 7) "The report must retain the server's malicious inbound click count."
Assert-True ($report.ActionCounts["malwareScan|RejectPermanent"] -eq 5 -and $report.ActionUniqueMessages["malwareScan|RejectPermanent"] -eq 1 -and $report.ActionUnattributedEvents["malwareScan|RejectPermanent"] -eq 3 -and $report.ActionUnattributedEvents["other|RejectPermanent"] -eq 4) "Aggregated action counts must preserve their meaning."
Assert-True ($script:actionRequests -eq 1) "Action totals and distinct counts must come from the same aggregate request."
Assert-True ($report.RecalledMessages -eq 1 -and $report.UnattributedRecallCount -eq 1) "Streamed recall groups must preserve unique and unattributed counts."
$report = Get-NspODataPeriodReportData -StartUtc $end.AddDays(-1) -EndUtc $end -TlsReport
Assert-True (($script:tlsDirections -join ",") -eq "Incoming,Outgoing" -and $report.TlsIncoming.Tls12.Total -eq 1 -and $report.TlsOutgoing.Tls12.Total -eq 1) "Enabled TLS must query and retain both directions."

$script:inconsistentActions = $true
$failed = $false
try { Get-NspODataPeriodReportData -StartUtc $end.AddDays(-1) -EndUtc $end | Out-Null }
catch {
    if ($_.Exception.Message -like "*inconsistent action aggregates*") { $failed = $true }
    else { throw }
}
Assert-True $failed "Inconsistent aggregate results must fail instead of producing incorrect counts."
$script:inconsistentActions = $false
$script:invalidMissingFlag = $true
$failed = $false
try { Get-NspODataPeriodReportData -StartUtc $end.AddDays(-1) -EndUtc $end | Out-Null }
catch {
    if ($_.Exception.Message -like "*inconsistent action aggregates*") { $failed = $true }
    else { throw }
}
Assert-True $failed "An absent MailId availability flag must fail instead of producing incorrect counts."

Set-Item -Path Function:\Invoke-NspODataRequest -Value $originalRequest
function Invoke-WebRequest {
    param($Uri, $Method, $Headers, [switch] $UseBasicParsing, $TimeoutSec)
    if ($Uri -like "*/api/identity-service/account/login/pat") {
        $script:tokenLogins++
        return [pscustomobject]@{ Content = '{"token":"renewed-fixture"}' }
    }
    $script:requestUrls.Add([string]$Uri)
    $script:requestTokens.Add([string]$Headers.Authorization)
    if ($script:requestUrls.Count -gt $script:requestStatuses.Count) { throw "Unexpected extra HTTP attempt." }
    $status = $script:requestStatuses[$script:requestUrls.Count - 1]
    if ($status -ne 200) {
        $exception = [Exception]::new("Fixture HTTP failure.")
        $exception | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = $status })
        throw $exception
    }
    return [pscustomobject]@{ Content = $script:responseContent }
}
function Start-Sleep {
    param([int] $Seconds)
    $script:retrySleeps.Add($Seconds)
}

foreach ($testCase in @(
        @{ Statuses = @(500, 200); Delays = @(2); Logins = 0; Error = $null },
        @{ Statuses = @(500, 500, 500); Delays = @(2, 4); Logins = 0; Error = "*HTTP 500*" },
        @{ Statuses = @(500, 401, 500, 200); Delays = @(2, 4); Logins = 1; Error = $null },
        @{ Statuses = @(401, 401); Delays = @(); Logins = 1; Error = "*rejected the renewed OData token*HTTP 401*" },
        @{ Statuses = @(400); Delays = @(); Logins = 0; Error = "*HTTP 400*" },
        @{ Statuses = @(403); Delays = @(); Logins = 0; Error = "*denied access*HTTP 403*" },
        @{ Statuses = @(200); Delays = @(); Logins = 0; Error = "*contained invalid JSON*" }
    )) {
    Initialize-NspOData -BaseUrl "https://example.invalid" -ApiKey "fixture"
    $script:NspODataToken = "initial-fixture"
    $script:NspODataTokenExpiry = [DateTimeOffset]::UtcNow.AddMinutes(55)
    $script:requestUrls = [Collections.Generic.List[string]]::new()
    $script:requestTokens = [Collections.Generic.List[string]]::new()
    $script:retrySleeps = [Collections.Generic.List[int]]::new()
    $script:tokenLogins = 0
    $script:requestStatuses = $testCase.Statuses
    $script:responseContent = if ($testCase.Error -eq "*contained invalid JSON*") { "not JSON" } else { '{"value":[{"n":3}]}' }
    $warnings = @()
    $results = @()
    $failed = $false
    try {
        $results = @(Get-NspODataItems -Path "/api/message-tracking/UrlVisits" -Query @{
            '$apply' = "filter(VisitedOn ge 2026-12-01T00:00:00Z and Url/MessageTrackSummary/WasReceivedFromRelayServer eq false)/groupby((IsMalicious),aggregate(`$count as n))"
            '$orderby' = "IsMalicious"
        } -WarningVariable warnings -WarningAction SilentlyContinue)
    }
    catch {
        if ($testCase.Error -and $_.Exception.Message -like $testCase.Error) { $failed = $true }
        else { throw }
    }
    if ($testCase.Error) {
        Assert-True ($failed -and $results.Count -eq 0) "Permanent HTTP failures and invalid JSON must not produce report data."
    }
    else {
        Assert-True ($results.Count -eq 1 -and $results[0].n -eq 3) "A recovered request must emit its page exactly once."
    }
    Assert-True ($script:requestUrls.Count -eq $testCase.Statuses.Count -and
        ($script:retrySleeps -join ",") -eq ($testCase.Delays -join ",") -and
        $script:tokenLogins -eq $testCase.Logins) "Server retries and token renewal must have independent, bounded budgets."
    Assert-True (@($script:requestUrls | Select-Object -Unique).Count -eq 1) "Retries must preserve the complete original OData query."
    Assert-True ($warnings.Count -eq $testCase.Delays.Count -and
        @($warnings | Where-Object { [string]$_ -notlike "*UrlVisits*HTTP 500*retry*" }).Count -eq 0) "Every server retry must emit a resource-specific warning."
    if ($testCase.Logins -gt 0) {
        Assert-True ($script:requestTokens[-1] -eq "Bearer renewed-fixture") "A renewed token must be used for subsequent attempts."
    }
}
Write-Host "Report pagination tests passed."
