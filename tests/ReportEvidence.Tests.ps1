# SPDX-License-Identifier: GPL-3.0-only

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root "ReportOData.ps1")

function Assert-True {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw $Message }
}

$script:end = [DateTime]::UtcNow.Date
$script:start = $script:end.AddDays(-1)
$script:mode = "analysis"
$script:consumed = 0
$script:checkStreaming = $false
$script:metadataRequests = 0
$script:tlsMetadata = @'
<Schema Namespace="NoSpamProxy">
  <EnumType Name="TlsCipherSuite">
    <Member Name="TLS_A" Value="1" />
    <Member Name="TLS_B" Value="2" />
  </EnumType>
  <EntityType Name="MessageTrackSummary"><Property Name="TlsCipherSuite" Type="NoSpamProxy.TlsCipherSuite" /></EntityType>
  <EntityType Name="MessageDeliveryAttempt"><Property Name="TlsCipherSuite" Type="NoSpamProxy.TlsCipherSuite" /></EntityType>
</Schema>
'@

function Invoke-NspODataRequest {
    param($Path, $Query, [switch] $RawMetadata)
    if ($Path -ne '/api/message-tracking/$metadata' -or -not $RawMetadata) { throw "Unexpected metadata request." }
    $script:metadataRequests++
    return $script:tlsMetadata
}

function New-OperationRow {
    param([string] $TrackId, [string] $Type, [string] $Data, [DateTime] $Created = $script:start)
    return [pscustomobject]@{
        MessageTrackId = $TrackId
        Created = $Created.ToString("o")
        Operation = [pscustomobject]@{ Type = $Type; Data = $Data }
    }
}

function Get-NspODataItems {
    param($Path, $PageSize, $Query, $PageHandler, [switch] $DescendingIdCursor)
    if ($script:mode -like "tls-*") {
        $incoming = $script:mode -notin @("tls-outgoing", "tls-filter-outgoing")
        $expectedPath = if ($incoming) { "/api/message-tracking/MessageTrackSummaries" } else { "/api/message-tracking/MessageDeliveryAttempts" }
        $dateField = if ($incoming) { "Sent" } else { "DeliveryDate" }
        $ipField = if ($incoming) { "ClientIPAddress" } else { "MessageTrackSummary/ClientIPAddress" }
        $inboundField = if ($incoming) { "WasReceivedFromRelayServer" } else { "MessageTrackSummary/WasReceivedFromRelayServer" }
        $ipFilter = "($ipField eq null or $ipField ne '127.0.0.1')"
        if ($Path -ne $expectedPath -or $PageSize -ne 500 -or -not $PageHandler -or
            $Query['$orderby'] -ne "TlsProtocol,CipherCode" -or
            $Query['$apply'] -notmatch "^filter\($dateField ge .* and $dateField lt .*" -or
            -not $Query['$apply'].Contains($ipFilter) -or
            -not $Query['$apply'].Contains(" and $inboundField eq false") -or
            $Query['$apply'] -notmatch 'compute\(cast\(TlsCipherSuite,Edm\.String\) as CipherCode\)/groupby\(\(TlsProtocol,CipherCode\),aggregate\(\$count as n\)\)$' -or
            (($Query['$apply'] -match "Status eq 'Success'") -eq $incoming)) {
            throw "TLS request must group the correct entity, period and status on the server."
        }
        if ($script:mode -eq "tls-missing") {
            [void](& $PageHandler @([pscustomobject]@{ TlsProtocol = "Tls12"; n = 1 }))
            return
        }
        if ($script:mode -eq "tls-unknown") {
            [void](& $PageHandler @([pscustomobject]@{ TlsProtocol = "Tls12"; CipherCode = "999"; n = 1 }))
            return
        }
        if ($script:mode -eq "tls-invalid-count") {
            [void](& $PageHandler @([pscustomobject]@{ TlsProtocol = "Tls12"; CipherCode = "1" }))
            return
        }
        if ($script:mode -like "tls-filter-*") {
            $sourceRows = @(
                [pscustomobject]@{ Ip = "127.0.0.1"; Count = 5 }
                [pscustomobject]@{ Ip = "192.0.2.1"; Count = 3 }
                [pscustomobject]@{ Ip = $null; Count = 2 }
            )
            $retainedCount = ($sourceRows | Where-Object { $null -eq $_.Ip -or $_.Ip -ne "127.0.0.1" } |
                Measure-Object -Property Count -Sum).Sum
            [void](& $PageHandler @([pscustomobject]@{ TlsProtocol = "Tls12"; CipherCode = "1"; n = $retainedCount }))
            return
        }
        [void](& $PageHandler @(
            [pscustomobject]@{ TlsProtocol = "Tls12"; CipherCode = "1"; n = 100000 }
            [pscustomobject]@{ TlsProtocol = "Tls12"; CipherCode = "2"; n = 1 }
        ))
        [void](& $PageHandler @(
            [pscustomobject]@{ TlsProtocol = "Tls12"; CipherCode = "1"; n = 2 }
            [pscustomobject]@{ TlsProtocol = $null; CipherCode = $null; n = 1 }
        ))
        return
    }
    if ($Path -ne "/api/message-tracking/MessageOperations" -or $PageSize -ne 500) {
        throw "Operation records must use 500-row pages."
    }
    if (-not $Query['$filter'].Contains(" and MessageTrackSummary/WasReceivedFromRelayServer eq false")) {
        throw "Operation records must be filtered to inbound tracks."
    }
    if ($script:mode -notin @("malware", "many-malware", "wrong-malware-id") -and
        (-not $DescendingIdCursor -or $Query['$orderby'] -ne "Id desc" -or
            $Query['$select'] -ne "Id,MessageTrackId,Created" -or $Query['$expand'] -ne 'Operation($select=Type,Data)')) {
        throw "Analysis operations must use ID cursor pagination and select only the required fields."
    }
    if ($script:mode -eq "invalid-time") {
        New-OperationRow "one" "SandboxAnalysis" '{}' $script:end
        return
    }
    if ($script:mode -eq "local-time") {
        return [pscustomobject]@{
            MessageTrackId = "one"
            Created = $script:localCreated
            Operation = [pscustomobject]@{ Type = "SandboxAnalysis"; Data = '{}' }
        }
    }
    if ($script:mode -eq "invalid-type") {
        New-OperationRow "one" "Other" '{}'
        return
    }
    if ($script:mode -eq "invalid-json") {
        New-OperationRow "one" "SandboxAnalysis" 'not json'
        return
    }
    if ($script:mode -eq "many-malware") {
        $script:malwareRequests++
        if ($Query["`$filter"] -notmatch "^MessageTrackId in \(([^)]+)\)") { throw "Missing malware ID batch." }
        foreach ($id in $Matches[1].Split(",")) {
            New-OperationRow $id "MalwareScan" '{"infectedMailParts":[]}'
        }
        return
    }
    if ($script:mode -eq "malware") {
        New-OperationRow "111" "MalwareScan" '{"infectedMailParts":[{},{}]}'
        New-OperationRow "222" "MalwareScan" '{}'
        return
    }
    if ($script:mode -eq "wrong-malware-id") {
        New-OperationRow "999" "MalwareScan" '{"infectedMailParts":[]}'
        return
    }

    $type = if ($Query["`$filter"] -match "SandboxAnalysis") { "SandboxAnalysis" } else { "DeepFileAnalysis" }
    if ($type -eq "SandboxAnalysis") {
        New-OperationRow "one" $type '{"sandboxAnalysisStatus":"NoMalwareFound","executionStatus":"Completed","sandboxAnalysisResults":[{"status":"Clean"}]}'
        if ($script:checkStreaming -and $script:consumed -ne 1) { throw "Operation records were buffered before processing." }
        New-OperationRow "ONE" $type '{"sandboxAnalysisStatus":"Found","executionStatus":"Completed","sandboxAnalysisResults":[{"status":"Infected"}]}'
        New-OperationRow "two" $type '{"sandboxAnalysisStatus":"Unknown","sandboxAnalysisResults":[{"status":"Unknown"}]}'
    }
    else {
        New-OperationRow "track-a" $type '{"deepFileAnalysisStatus":"NoMalwareFound","results":[]}'
        New-OperationRow "track-a" $type '{"deepFileAnalysisStatus":"Found","results":[{"status":"Infected"},{"status":"Infected"}]}'
    }
}

function Get-NspODataApplyRows {
    param($Path, $Apply, $OrderBy)
    if ($Path -ne "/api/message-tracking/Actions" -or
        -not $Apply.Contains(" and MessageTrackSummary/WasReceivedFromRelayServer eq false")) {
        throw "Malware action evidence must be filtered to inbound tracks."
    }
    if ($script:mode -eq "many-malware") {
        foreach ($id in 1..201) {
            [pscustomobject]@{ MessageTrackId = [string]$id; MessageTrackSummary = @{ MailId = "mail-$id" }; n = 1 }
        }
        return
    }
    [pscustomobject]@{ MessageTrackId = "111"; MessageTrackSummary = @{ MailId = "mail-a" }; n = 2 }
    [pscustomobject]@{ MessageTrackId = "222"; MessageTrackSummary = @{ MailId = $null }; n = 1 }
    [pscustomobject]@{ MessageTrackId = "333"; MessageTrackSummary = @{ MailId = "mail-a" }; n = 1 }
}

$script:mode = "tls-incoming"
$incoming = Get-NspTlsCounts -Direction Incoming -StartUtc $script:start -EndUtc $script:end
Assert-True ($incoming["Tls12"].Total -eq 100003 -and $incoming["Tls12"].Ciphers["TLS_A"] -eq 100002 -and
    $incoming["Tls12"].Ciphers["TLS_B"] -eq 1) "TLS counts must combine server-aggregated protocols and cipher suites across pages."
Assert-True ($incoming["(nicht angegeben)"].Ciphers["(nicht angegeben)"] -eq 1) "Missing TLS fields must be retained as unspecified, not interpreted as plaintext."
$script:mode = "tls-outgoing"
$outgoing = Get-NspTlsCounts -Direction Outgoing -StartUtc $script:start -EndUtc $script:end
Assert-True ($outgoing["Tls12"].Total -eq 100003 -and $script:metadataRequests -eq 1) "Outgoing TLS counts must process successful delivery attempts and reuse metadata."
foreach ($direction in @("Incoming", "Outgoing")) {
    $script:mode = "tls-filter-$($direction.ToLowerInvariant())"
    $filtered = Get-NspTlsCounts -Direction $direction -StartUtc $script:start -EndUtc $script:end
    Assert-True ($filtered["Tls12"].Total -eq 5) "$direction TLS must exclude localhost and keep other and unspecified source IPs."
}
$script:mode = "tls-missing"
$rejected = $false
try { Get-NspTlsCounts -Direction Incoming -StartUtc $script:start -EndUtc $script:end | Out-Null }
catch {
    if ($_.Exception.Message -like "*required field 'CipherCode'*") { $rejected = $true } else { throw }
}
Assert-True $rejected "A missing selected TLS property must fail explicitly."
foreach ($testCase in @(
        @{ Mode = "tls-unknown"; Error = "*cipher value not defined*" },
        @{ Mode = "tls-invalid-count"; Error = "*required numeric count field*" }
    )) {
    $script:mode = $testCase.Mode
    $rejected = $false
    try { Get-NspTlsCounts -Direction Incoming -StartUtc $script:start -EndUtc $script:end | Out-Null }
    catch { if ($_.Exception.Message -like $testCase.Error) { $rejected = $true } else { throw } }
    Assert-True $rejected "Invalid TLS aggregate data must fail explicitly."
}
$originalMetadata = $script:tlsMetadata
$script:tlsMetadata = '<Schema Namespace="NoSpamProxy" />'
$script:NspTlsCipherNames = $null
$rejected = $false
try { Get-NspTlsCounts -Direction Incoming -StartUtc $script:start -EndUtc $script:end | Out-Null }
catch { if ($_.Exception.Message -like "*does not define the TLS cipher type*") { $rejected = $true } else { throw } }
Assert-True $rejected "Missing cipher metadata must fail explicitly."
$script:tlsMetadata = $originalMetadata.Replace('Name="TLS_B" Value="2"', 'Name="TLS_B" Value="1"')
$rejected = $false
try { Get-NspTlsCipherNames | Out-Null }
catch { if ($_.Exception.Message -like "*ambiguous TLS cipher enum*") { $rejected = $true } else { throw } }
Assert-True $rejected "Ambiguous cipher metadata must fail explicitly."
$script:tlsMetadata = $originalMetadata
$script:NspTlsCipherNames = $null
$names = Get-NspTlsCipherNames
$beforeMetadataRequests = $script:metadataRequests
Initialize-NspOData -BaseUrl "https://example.invalid" -ApiKey "fixture"
$names = Get-NspTlsCipherNames
Assert-True ($script:metadataRequests -eq ($beforeMetadataRequests + 1) -and $names["2"] -eq "TLS_B") "A new connection must reload cipher metadata."
$script:mode = "analysis"

$script:checkStreaming = $true
Get-NspOperationRecords -OperationType "SandboxAnalysis" -StartUtc $script:start -EndUtc $script:end | ForEach-Object { $script:consumed++ }
Assert-True ($script:consumed -eq 3) "Operation records must be validated and delivered as they arrive."
$script:checkStreaming = $false

$script:mode = "local-time"
$boundary = [DateTime]::SpecifyKind([DateTime]::new(2026, 11, 27, 12, 0, 0), [DateTimeKind]::Utc)
$script:localCreated = $boundary.AddMilliseconds(200).ToLocalTime()
$typedRows = @(Get-NspOperationRecords -OperationType "SandboxAnalysis" -StartUtc $boundary.AddMilliseconds(100) -EndUtc $boundary.AddSeconds(1))
Assert-True ($typedRows.Count -eq 1) "Typed local DateTime values must retain their UTC offset and subsecond precision."
$script:localCreated = [DateTimeOffset]::new($boundary.AddMilliseconds(200)).ToOffset([TimeSpan]::FromHours(2))
$typedRows = @(Get-NspOperationRecords -OperationType "SandboxAnalysis" -StartUtc $boundary.AddMilliseconds(100) -EndUtc $boundary.AddSeconds(1))
Assert-True ($typedRows.Count -eq 1) "DateTimeOffset values must be compared in UTC."
$script:localCreated = $boundary.AddSeconds(1).ToLocalTime()
$failed = $false
try { Get-NspOperationRecords -OperationType "SandboxAnalysis" -StartUtc $boundary -EndUtc $boundary.AddSeconds(1) | Out-Null }
catch { if ($_.Exception.Message -like "*out-of-period Created timestamp*") { $failed = $true } else { throw } }
Assert-True $failed "Typed timestamps at the exclusive end must still be rejected."
$script:mode = "analysis"

$sandbox = Get-NspAnalysisEvidence -OperationType "SandboxAnalysis" -StartUtc $script:start -EndUtc $script:end
Assert-True ($sandbox.OperationCount -eq 3 -and $sandbox.UniqueTrackCount -eq 2) "Sandbox operation and case-insensitive unique track counts must be preserved."
Assert-True ($sandbox.ConfirmedOperationCount -eq 1 -and $sandbox.ConfirmedTrackCount -eq 1 -and $sandbox.ConfirmedFileCount -eq 1 -and $sandbox.InconclusiveOperationCount -eq 1) "Sandbox findings and inconclusive results must be preserved."
Assert-True ($sandbox.StatusCounts["NoMalwareFound"] -eq 1 -and $sandbox.FileStatusCounts["Infected"] -eq 1 -and $sandbox.ExecutionStatusCounts["Completed"] -eq 2) "Sandbox status counts must be preserved."

$deep = Get-NspAnalysisEvidence -OperationType "DeepFileAnalysis" -StartUtc $script:start -EndUtc $script:end
Assert-True ($deep.OperationCount -eq 2 -and $deep.UniqueTrackCount -eq 1 -and $deep.ConfirmedOperationCount -eq 1 -and $deep.ConfirmedFileCount -eq 2 -and $deep.InconclusiveOperationCount -eq 0) "DeepFile counts must be preserved."

$script:mode = "malware"
$malware = Get-NspMalwareRejectEvidence -StartUtc $script:start -EndUtc $script:end
Assert-True ($malware.RejectActionEventCount -eq 4 -and $malware.RejectedTrackCount -eq 3 -and $malware.RejectedMessageCount -eq 1 -and $malware.UnattributedActionCount -eq 1) "Malware reject event and unique ID counts must be preserved."
Assert-True ($malware.MatchingOperationCount -eq 2 -and $malware.InfectedPartCount -eq 2 -and $malware.UnverifiedOperationCount -eq 2 -and -not $malware.EvidenceComplete) "Incomplete malware evidence must remain visible."

$script:mode = "many-malware"
$script:malwareRequests = 0
$many = Get-NspMalwareRejectEvidence -StartUtc $script:start -EndUtc $script:end
Assert-True ($many.RejectedTrackCount -eq 201 -and $many.MatchingOperationCount -eq 201 -and $many.EvidenceComplete -and $script:malwareRequests -eq 2) "Unsorted malware IDs must be processed completely across batches."

$script:mode = "wrong-malware-id"
$failed = $false
try { Get-NspMalwareRejectEvidence -StartUtc $script:start -EndUtc $script:end | Out-Null }
catch {
    if ($_.Exception.Message -like "*did not match the requested message IDs*") { $failed = $true }
    else { throw }
}
Assert-True $failed "Malware operations outside the requested ID batch must still fail explicitly."

function Get-NspSingleAggregateCount {
    param($Path, $Apply)
    if ($Path -ne "/api/message-tracking/MessageUrlSummaries" -or
        -not $Apply.Contains(" and MessageTrackSummary/WasReceivedFromRelayServer eq false")) {
        throw "Observed URL counts must be filtered to inbound tracks."
    }
    $script:observedUrlQueries++
    if ($Apply -match "Sha256Hash eq null") { return [long]0 }
    if ($Apply -match "IsMalicious eq true") { return [long]2 }
    return [long]5
}
$script:observedUrlQueries = 0
$urls = Get-NspObservedUrlCounts -StartUtc $script:start -EndUtc $script:end
Assert-True ($script:observedUrlQueries -eq 3 -and $urls.Total -eq 5 -and $urls.Malicious -eq 2) "All observed URL aggregates must use inbound tracks."

foreach ($test in @(
        @{ Mode = "invalid-time"; Error = "*out-of-period Created timestamp*" },
        @{ Mode = "invalid-type"; Error = "*did not honor the requested operation type filter*" },
        @{ Mode = "invalid-json"; Error = "*contained invalid JSON*" }
    )) {
    $script:mode = $test.Mode
    $failed = $false
    try { Get-NspAnalysisEvidence -OperationType "SandboxAnalysis" -StartUtc $script:start -EndUtc $script:end | Out-Null }
    catch {
        if ($_.Exception.Message -like $test.Error) { $failed = $true }
        else { throw }
    }
    Assert-True $failed "Invalid streamed evidence must still fail explicitly."
}
Write-Host "Report evidence tests passed."
