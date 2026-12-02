# SPDX-License-Identifier: GPL-3.0-only

$script:NspODataBaseUrl = $null
$script:NspODataApiKey = $null
$script:NspODataToken = $null
$script:NspODataTokenExpiry = [DateTimeOffset]::MinValue
$script:NspTlsCipherNames = $null
$script:NspODataProgressEnabled = $false
$script:NspODataProgressPeriod = ""

function Get-NspReportTimeZone {
    return [TimeZoneInfo]::FindSystemTimeZoneById("W. Europe Standard Time")
}

function Get-NspInboundFilter {
    param([string] $SummaryPath)
    if ($SummaryPath) { return "$SummaryPath/WasReceivedFromRelayServer eq false" }
    return "WasReceivedFromRelayServer eq false"
}

function ConvertTo-NspReportTime {
    param([Parameter(Mandatory = $true)][DateTime] $Utc)
    if ($Utc.Kind -ne [DateTimeKind]::Utc) { throw "Report timestamps must be UTC." }
    return [TimeZoneInfo]::ConvertTime([DateTimeOffset]::new($Utc), (Get-NspReportTimeZone))
}

function Get-NspDayPeriodBounds {
    param(
        [Parameter(Mandatory = $true)][DateTime] $NowUtc,
        [Parameter(Mandatory = $true)][int] $Days,
        [Parameter(Mandatory = $true)][int] $ComparisonDays,
        [switch] $NoComparison
    )

    $zone = Get-NspReportTimeZone
    $localEnd = (ConvertTo-NspReportTime $NowUtc).Date
    $requiredDays = [long]$Days + $(if ($NoComparison) { 0 } else { [long]$ComparisonDays })
    $availableDays = [long][Math]::Floor(($localEnd - [DateTime]::MinValue).TotalDays)
    if ($requiredDays -gt $availableDays) { throw "The requested days are too large to calculate valid UTC periods." }
    $localStart = $localEnd.AddDays(-$Days)
    $localComparisonStart = if (-not $NoComparison) { $localStart.AddDays(-$ComparisonDays) }
    $boundaries = @($localEnd, $localStart)
    if (-not $NoComparison) { $boundaries += $localComparisonStart }
    $utcBoundaries = foreach ($boundary in $boundaries) {
        if ($zone.IsInvalidTime($boundary) -or $zone.IsAmbiguousTime($boundary)) {
            throw "A requested German calendar-day boundary is invalid or ambiguous."
        }
        $utc = [TimeZoneInfo]::ConvertTimeToUtc($boundary, $zone)
        if (([TimeZoneInfo]::ConvertTimeFromUtc($utc, $zone)) -ne $boundary) {
            throw "The requested days are too large to calculate valid UTC periods."
        }
        $utc
    }
    return [pscustomobject]@{
        EndUtc = $utcBoundaries[0]
        StartUtc = $utcBoundaries[1]
        ComparisonStartUtc = if (-not $NoComparison) { $utcBoundaries[2] } else { $null }
    }
}

function Write-NspODataProgress {
    param([Parameter(Mandatory = $true)][string] $Status)

    if ($script:NspODataProgressEnabled) {
        $description = if ($script:NspODataProgressPeriod) { "${script:NspODataProgressPeriod}: $Status" } else { $Status }
        Write-Progress -Activity "NoSpamProxy-Bericht" -Status $description
    }
}

function Write-NspReportProgress {
    param(
        [Parameter(Mandatory = $true)][string] $Status,
        [Parameter(Mandatory = $true)][System.Diagnostics.Stopwatch] $Stopwatch
    )

    $elapsed = $Stopwatch.Elapsed
    $duration = "{0:00}:{1:00}" -f [Math]::Floor($elapsed.TotalMinutes), $elapsed.Seconds
    Write-Progress -Id 42 -Activity "NoSpamProxy-Bericht | $Status | Laufzeit: $duration" -Status "In Bearbeitung"
}

function Get-NspODataReportDataWithProgress {
    param(
        [Parameter(Mandatory = $true)][string] $BaseUrl,
        [Parameter(Mandatory = $true)][string] $ApiKey,
        [ValidateRange(1, 2147483647)][int] $Days = 14,
        [ValidateRange(1, 2147483647)][int] $Hours,
        [Parameter(Mandatory = $true)][string] $ODataScriptPath,
        [Parameter(Mandatory = $true)][System.Diagnostics.Stopwatch] $Stopwatch,
        [ValidateRange(1, 2147483647)][int] $ComparisonDays = $Days,
        [switch] $NoComparison,
        [switch] $TlsReport
    )

    if ($PSBoundParameters.ContainsKey("Hours") -and $PSBoundParameters.ContainsKey("Days")) {
        throw "-Hours cannot be combined with -Days."
    }
    if ($NoComparison -and $PSBoundParameters.ContainsKey("ComparisonDays")) {
        throw "-NoComparison cannot be combined with -ComparisonDays."
    }
    $arguments = @{ BaseUrl = $BaseUrl; ApiKey = $ApiKey; TlsReport = [bool]$TlsReport }
    if ($PSBoundParameters.ContainsKey("Hours")) { $arguments.Hours = $Hours } else { $arguments.Days = $Days }
    if ($NoComparison) { $arguments.NoComparison = $true }
    elseif ($PSBoundParameters.ContainsKey("ComparisonDays")) { $arguments.ComparisonDays = $ComparisonDays }
    if ($ProgressPreference -in @("SilentlyContinue", "Ignore")) {
        return Get-NspODataReportData @arguments
    }

    $worker = [PowerShell]::Create()
    $async = $null
    try {
        [void]$worker.AddScript({
            param($Path, $Arguments)
            $ErrorActionPreference = "Stop"
            $ProgressPreference = "Continue"
            . $Path
            $script:NspODataProgressEnabled = $true
            Get-NspODataReportData @Arguments
        }.ToString()).AddArgument($ODataScriptPath).AddArgument($arguments)
        $async = $worker.BeginInvoke()
        $nextProgress = 0
        $status = "OData-Abfrage wird vorbereitet"
        do {
            while ($nextProgress -lt $worker.Streams.Progress.Count) {
                $record = $worker.Streams.Progress[$nextProgress++]
                if ($record.Activity -eq "NoSpamProxy-Bericht" -and $record.RecordType -eq "Processing") {
                    $status = $record.StatusDescription
                }
            }
            foreach ($warning in $worker.Streams.Warning.ReadAll()) { Write-Warning $warning.Message }
            Write-NspReportProgress -Status $status -Stopwatch $Stopwatch
            if (-not $async.IsCompleted) { [void]$async.AsyncWaitHandle.WaitOne(1000) }
        } while (-not $async.IsCompleted)

        $result = $worker.EndInvoke($async)
        if ($worker.HadErrors) { throw $worker.Streams.Error[0] }
        if ($result.Count -ne 1) { throw "OData report collection returned an unexpected number of results." }
        return $result[0]
    }
    finally {
        try {
            if ($null -ne $async -and -not $async.IsCompleted) { $worker.Stop() }
            foreach ($warning in $worker.Streams.Warning.ReadAll()) { Write-Warning $warning.Message }
        }
        finally { $worker.Dispose() }
    }
}

function Initialize-NspOData {
    param(
        [Parameter(Mandatory = $true)][string] $BaseUrl,
        [Parameter(Mandatory = $true)][string] $ApiKey
    )

    $parsedBaseUrl = $null
    if (-not [System.Uri]::TryCreate($BaseUrl, [System.UriKind]::Absolute, [ref]$parsedBaseUrl) -or
        $parsedBaseUrl.Scheme -ne "https" -or $parsedBaseUrl.UserInfo -or
        $parsedBaseUrl.Query -or $parsedBaseUrl.Fragment) {
        throw "ODataBaseUrl must be an HTTPS URL without credentials, query, or fragment."
    }
    if ([string]::IsNullOrWhiteSpace($ApiKey)) {
        throw "Set the NSP_API_KEY environment variable to use the NoSpamProxy OData API."
    }

    $script:NspODataBaseUrl = $BaseUrl.TrimEnd("/")
    $script:NspODataApiKey = $ApiKey
    $script:NspODataToken = $null
    $script:NspODataTokenExpiry = [DateTimeOffset]::MinValue
    $script:NspTlsCipherNames = $null
}

function Get-NspHttpStatusCode {
    param([Parameter(Mandatory = $true)] $ErrorRecord)

    try { return [int]$ErrorRecord.Exception.Response.StatusCode }
    catch { return 0 }
}

function Get-NspODataToken {
    if ($script:NspODataToken -and
        $script:NspODataTokenExpiry -gt [DateTimeOffset]::UtcNow.AddSeconds(60)) {
        return $script:NspODataToken
    }

    $loginUrl = $script:NspODataBaseUrl + "/api/identity-service/account/login/pat"
    try {
        $response = Invoke-WebRequest -Uri $loginUrl -Method Get `
            -Headers @{ Authorization = "Bearer $($script:NspODataApiKey)"; Accept = "application/json" } `
            -UseBasicParsing -TimeoutSec 30
    }
    catch {
        $statusCode = Get-NspHttpStatusCode $_
        if ($statusCode -eq 401) {
            throw "NoSpamProxy OData authentication failed (HTTP 401). Check the configured PAT."
        }
        if ($statusCode -eq 403) {
            throw "NoSpamProxy denied OData authentication (HTTP 403)."
        }
        if ($statusCode -gt 0) {
            throw "NoSpamProxy OData authentication failed (HTTP $statusCode)."
        }
        throw "NoSpamProxy OData authentication failed because the service could not be reached."
    }

    try { $login = $response.Content | ConvertFrom-Json -ErrorAction Stop }
    catch { throw "NoSpamProxy OData authentication returned invalid JSON." }

    $token = [string](Get-NspODataProperty $login "token")
    if (-not $token) { $token = [string](Get-NspODataProperty $login "access_token") }
    if (-not $token) { throw "NoSpamProxy OData authentication response contained no token." }

    $script:NspODataToken = $token
    $script:NspODataTokenExpiry = [DateTimeOffset]::UtcNow.AddMinutes(55)
    return $script:NspODataToken
}

function Test-NspODataUrlOrigin {
    param([Parameter(Mandatory = $true)][string] $Url)

    $parsedUrl = $null
    if (-not [System.Uri]::TryCreate($Url, [System.UriKind]::Absolute, [ref]$parsedUrl)) {
        throw "OData returned an invalid pagination URL."
    }
    $baseUri = [System.Uri]$script:NspODataBaseUrl
    if ($parsedUrl.Scheme -ne "https" -or
        $parsedUrl.Host -ne $baseUri.Host -or
        $parsedUrl.Port -ne $baseUri.Port -or
        $parsedUrl.UserInfo) {
        throw "OData returned a pagination URL outside the configured HTTPS origin."
    }
    return $parsedUrl.AbsoluteUri
}

function Invoke-NspODataRequest {
    param(
        [Parameter(Mandatory = $true)][string] $Path,
        [System.Collections.IDictionary] $Query,
        [switch] $RawMetadata
    )

    if ($Path -match "^https?://") {
        $url = Test-NspODataUrlOrigin $Path
    }
    else {
        if (-not $Path.StartsWith("/") -or $Path.StartsWith("//") -or $Path.Contains("://")) {
            throw "OData paths must be relative to the configured API origin."
        }
        $url = $script:NspODataBaseUrl + $Path
        if ($Query -and $Query.Count -gt 0) {
            $queryParts = [System.Collections.Generic.List[string]]::new()
            foreach ($key in $Query.Keys) {
                $encodedKey = [System.Uri]::EscapeDataString([string]$key)
                $encodedValue = [System.Uri]::EscapeDataString([string]$Query[$key])
                $queryParts.Add($encodedKey + "=" + $encodedValue)
            }
            $url += "?" + ($queryParts -join "&")
        }
    }

    $tokenRenewed = $false
    $serverRetries = 0
    $retryDelays = @(2, 4)
    while ($true) {
        $token = Get-NspODataToken
        try {
            $accept = if ($RawMetadata) { "application/xml" } else { "application/json" }
            $response = Invoke-WebRequest -Uri $url -Method Get `
                -Headers @{ Authorization = "Bearer $token"; Accept = $accept } `
                -UseBasicParsing -TimeoutSec 60
        }
        catch {
            $statusCode = Get-NspHttpStatusCode $_
            if ($statusCode -eq 401 -and -not $tokenRenewed) {
                $script:NspODataToken = $null
                $script:NspODataTokenExpiry = [DateTimeOffset]::MinValue
                $tokenRenewed = $true
                continue
            }
            if ($statusCode -eq 401) {
                throw "NoSpamProxy rejected the renewed OData token (HTTP 401)."
            }
            if ($statusCode -eq 403) {
                throw "NoSpamProxy denied access to OData resource '$Path' (HTTP 403)."
            }
            if ($statusCode -eq 500 -and $serverRetries -lt $retryDelays.Count) {
                $delaySeconds = $retryDelays[$serverRetries]
                $serverRetries++
                Write-Warning "OData request for '$Path' failed (HTTP 500); retry $serverRetries of $($retryDelays.Count) in $delaySeconds seconds."
                Start-Sleep -Seconds $delaySeconds
                continue
            }
            if ($statusCode -gt 0) {
                throw "OData request for '$Path' failed (HTTP $statusCode)."
            }
            if ($_.Exception -is [System.Management.Automation.PSInvalidOperationException] -or
                $_.Exception -is [System.ArgumentException]) {
                throw
            }
            throw "OData request for '$Path' failed because the service could not be reached."
        }
        if ($RawMetadata) { return $response.Content }
        try { return $response.Content | ConvertFrom-Json -ErrorAction Stop }
        catch { throw "OData response for '$Path' contained invalid JSON." }
    }
}

function Get-NspODataItems {
    param(
        [Parameter(Mandatory = $true)][string] $Path,
        [System.Collections.IDictionary] $Query,
        [ValidateRange(1, 500)][int] $PageSize = 500,
        [scriptblock] $PageHandler,
        [switch] $DescendingIdCursor
    )

    if ($DescendingIdCursor -and (-not $Query -or $Query["`$apply"] -or $Query["`$orderby"] -ne "Id desc")) {
        throw "OData ID cursor pagination requires ungrouped results ordered by Id desc."
    }
    $skip = [long]0
    $lastId = $null
    $nextLink = $null
    $seenNextLinks = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $seenPageBoundaries = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $groupKeys = @()
    $hasGroupBy = $Query -and $Query["`$apply"] -match "groupby\(\(([^)]+)\)"
    if ($hasGroupBy -and $Query["`$orderby"]) {
        $keys = @($Matches[1].Split(",") | ForEach-Object { $_.Trim() })
        $orderKeys = @(([string]$Query["`$orderby"]).Split(",") | ForEach-Object { $_.Trim() -replace "\s+(asc|desc)$", "" })
        if (@($keys | Where-Object { $_ -notin $orderKeys }).Count -eq 0) {
            $groupKeys = $keys
        }
    }
    $checkEntityId = $Query -and -not $hasGroupBy -and $Query["`$orderby"] -match "(^|,)\s*Id(?:\s+(?:asc|desc))?\s*(,|$)"

    while ($true) {
        if ($nextLink) {
            $page = Invoke-NspODataRequest -Path $nextLink
        }
        else {
            $pageQuery = @{}
            if ($Query) {
                foreach ($key in $Query.Keys) { $pageQuery[$key] = $Query[$key] }
            }
            $pageQuery["`$top"] = $PageSize
            $pageQuery["`$skip"] = if ($DescendingIdCursor) { 0 } else { $skip }
            if ($DescendingIdCursor -and $null -ne $lastId) {
                $cursorFilter = "Id lt $lastId"
                $pageQuery["`$filter"] = if ($Query["`$filter"]) { "($($Query["`$filter"])) and $cursorFilter" } else { $cursorFilter }
            }
            $page = Invoke-NspODataRequest -Path $Path -Query $pageQuery
        }

        if ($null -eq $page -or $null -eq $page.PSObject.Properties["value"]) {
            throw "OData response for '$Path' did not contain a value collection."
        }
        $pageItems = @($page.value)
        if ($DescendingIdCursor) {
            foreach ($item in $pageItems) {
                $id = [long]0
                if (-not [long]::TryParse([string](Get-NspODataProperty $item "Id"), [ref]$id)) {
                    throw "OData ID cursor pagination for '$Path' requires an integer Id on every result."
                }
                if ($null -ne $lastId -and $id -ge $lastId) {
                    throw "OData ID cursor pagination for '$Path' did not return strictly descending Id values."
                }
                $lastId = $id
            }
        }
        $boundaryKeys = $groupKeys
        if ($pageItems.Count -gt 0 -and $checkEntityId -and
            $null -ne (Get-NspODataProperty $pageItems[0] "Id") -and
            $null -ne (Get-NspODataProperty $pageItems[-1] "Id")) {
            $boundaryKeys = @("Id")
        }
        if ($pageItems.Count -gt 0 -and $boundaryKeys.Count -gt 0) {
            $first = [object[]]::new($boundaryKeys.Count)
            $last = [object[]]::new($boundaryKeys.Count)
            for ($i = 0; $i -lt $boundaryKeys.Count; $i++) {
                $first[$i] = Get-NspODataPathValue $pageItems[0] $boundaryKeys[$i]
                $last[$i] = Get-NspODataPathValue $pageItems[-1] $boundaryKeys[$i]
            }
            $boundary = ConvertTo-Json -InputObject ([ordered]@{ First = $first; Last = $last }) -Compress -Depth 10
            if (-not $seenPageBoundaries.Add($boundary)) {
                throw "OData pagination for '$Path' repeated a page of ordered results."
            }
        }
        if ($PageHandler) {
            if (& $PageHandler $pageItems) { return }
        }
        else {
            $pageItems
        }
        $skip += $pageItems.Count

        $nextLink = [string](Get-NspODataProperty $page "@odata.nextLink")
        if ($nextLink) {
            if (-not $seenNextLinks.Add($nextLink)) {
                throw "OData pagination for '$Path' repeated a next link."
            }
            continue
        }

        if ($pageItems.Count -lt $PageSize) { return }
    }
}

function Get-NspODataApplyRows {
    param(
        [Parameter(Mandatory = $true)][string] $Path,
        [Parameter(Mandatory = $true)][string] $Apply,
        [Parameter(Mandatory = $true)][string] $OrderBy
    )

    return Get-NspODataItems -Path $Path -Query @{ "`$apply" = $Apply; "`$orderby" = $OrderBy }
}

function Get-NspSingleAggregateCount {
    param(
        [Parameter(Mandatory = $true)][string] $Path,
        [Parameter(Mandatory = $true)][string] $Apply
    )

    $rows = @(Get-NspODataItems -Path $Path -Query @{ "`$apply" = $Apply })
    if ($rows.Count -eq 0) { return [long]0 }
    if ($rows.Count -ne 1) { throw "OData aggregate for '$Path' returned more than one row." }
    return Get-NspAggregateCount $rows[0]
}

function Get-NspObservedUrlCounts {
    param(
        [Parameter(Mandatory = $true)][DateTime] $StartUtc,
        [Parameter(Mandatory = $true)][DateTime] $EndUtc
    )

    $from = ConvertTo-NspODataDate $StartUtc
    $to = ConvertTo-NspODataDate $EndUtc
    $filter = "MessageTrackSummary/Sent ge $from and MessageTrackSummary/Sent lt $to and $(Get-NspInboundFilter 'MessageTrackSummary')"
    $path = "/api/message-tracking/MessageUrlSummaries"
    $missing = Get-NspSingleAggregateCount $path "filter($filter and (Sha256Hash eq null or Sha256Hash eq ''))/aggregate(`$count as n)"
    if ($missing -gt 0) {
        return [pscustomobject]@{ Total = $null; Malicious = $null }
    }

    $total = Get-NspSingleAggregateCount $path "filter($filter)/aggregate(Sha256Hash with countdistinct as n)"
    $malicious = Get-NspSingleAggregateCount $path "filter($filter and IsMalicious eq true)/aggregate(Sha256Hash with countdistinct as n)"
    return [pscustomobject]@{ Total = $total; Malicious = $malicious }
}

function Get-NspODataProperty {
    param(
        [AllowNull()] $InputObject,
        [Parameter(Mandatory = $true)][string] $Name
    )

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) {
            $value = $InputObject[$Name]
            if ($value -is [System.Array]) { return ,$value }
            return $value
        }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    if ($property.Value -is [System.Array]) { return ,$property.Value }
    return $property.Value
}

function Get-NspODataPathValue {
    param(
        [AllowNull()] $InputObject,
        [Parameter(Mandatory = $true)][string] $Path
    )

    $value = $InputObject
    foreach ($part in $Path.Split("/")) {
        $value = Get-NspODataProperty -InputObject $value -Name $part
    }
    return $value
}

function Get-NspAggregateCount {
    param(
        [Parameter(Mandatory = $true)] $Row,
        [string] $Name = "n"
    )

    $value = Get-NspODataProperty $Row $Name
    if ($null -eq $value) {
        throw "OData aggregate row did not contain the required numeric count field $Name."
    }
    $count = [long]0
    if ($value -is [string]) {
        if (-not [long]::TryParse($value, [Globalization.NumberStyles]::Integer,
                [Globalization.CultureInfo]::InvariantCulture, [ref]$count)) {
            throw "OData aggregate field $Name was not an integer."
        }
    }
    else {
        try { $count = [long]$value }
        catch { throw "OData aggregate field $Name was not an integer." }
    }
    if ($count -lt 0) { throw "OData aggregate field $Name was negative." }
    return $count
}

function Add-NspCount {
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary] $Counts,
        [Parameter(Mandatory = $true)][string] $Key,
        [Parameter(Mandatory = $true)][long] $Value
    )

    if (-not $Counts.Contains($Key)) { $Counts[$Key] = [long]0 }
    $Counts[$Key] += $Value
}

function ConvertTo-NspODataDate {
    param([Parameter(Mandatory = $true)][DateTime] $Date)
    return $Date.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
}

function Get-NspTlsCipherNames {
    if ($null -ne $script:NspTlsCipherNames) { return $script:NspTlsCipherNames }

    $metadata = Invoke-NspODataRequest -Path '/api/message-tracking/$metadata' -RawMetadata
    $settings = [System.Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $reader = [System.Xml.XmlReader]::Create([System.IO.StringReader]::new($metadata), $settings)
    try {
        $document = [System.Xml.XmlDocument]::new()
        $document.XmlResolver = $null
        $document.Load($reader)
    }
    finally { $reader.Dispose() }

    $types = @()
    foreach ($entityName in @("MessageTrackSummary", "MessageDeliveryAttempt")) {
        $properties = @($document.SelectNodes("//*[local-name()='EntityType']") | Where-Object { $_.GetAttribute("Name") -eq $entityName } |
            ForEach-Object { $_.SelectNodes("*[local-name()='Property' and @Name='TlsCipherSuite']") })
        if ($properties.Count -ne 1 -or -not $properties[0].GetAttribute("Type")) {
            throw "OData metadata does not define the TLS cipher type for '$entityName'."
        }
        $types += $properties[0].GetAttribute("Type")
    }
    if ($types[0] -ne $types[1]) { throw "OData metadata defines different TLS cipher types for message tracks and delivery attempts." }
    $enums = @($document.SelectNodes("//*[local-name()='EnumType']") | Where-Object {
        ($_.ParentNode.GetAttribute("Namespace") + "." + $_.GetAttribute("Name")) -eq $types[0]
    })
    if ($enums.Count -ne 1 -or $enums[0].GetAttribute("IsFlags") -eq "true") {
        throw "OData metadata does not define a supported TLS cipher enum."
    }

    $names = @{}
    $nextValue = [long]0
    foreach ($member in $enums[0].SelectNodes("*[local-name()='Member']")) {
        $name = $member.GetAttribute("Name")
        $value = $nextValue
        if ($member.HasAttribute("Value") -and -not [long]::TryParse($member.GetAttribute("Value"),
                [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$value)) {
            throw "OData metadata contains an invalid TLS cipher value."
        }
        $key = $value.ToString([Globalization.CultureInfo]::InvariantCulture)
        if (-not $name -or $names.ContainsKey($key)) { throw "OData metadata contains an ambiguous TLS cipher enum." }
        $names[$key] = $name
        if ($value -eq [long]::MaxValue) { throw "OData metadata contains an unsupported TLS cipher value." }
        $nextValue = $value + 1
    }
    if ($names.Count -eq 0) { throw "OData metadata contains an empty TLS cipher enum." }
    $script:NspTlsCipherNames = $names
    return $names
}

function Get-NspTlsCounts {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("Incoming", "Outgoing")][string] $Direction,
        [Parameter(Mandatory = $true)][DateTime] $StartUtc,
        [Parameter(Mandatory = $true)][DateTime] $EndUtc
    )

    $from = ConvertTo-NspODataDate $StartUtc
    $to = ConvertTo-NspODataDate $EndUtc
    if ($Direction -eq "Incoming") {
        $path = "/api/message-tracking/MessageTrackSummaries"
        $filter = "Sent ge $from and Sent lt $to and $(Get-NspInboundFilter) and (ClientIPAddress eq null or ClientIPAddress ne '127.0.0.1')"
    }
    else {
        $path = "/api/message-tracking/MessageDeliveryAttempts"
        $filter = "DeliveryDate ge $from and DeliveryDate lt $to and $(Get-NspInboundFilter 'MessageTrackSummary') and Status eq 'Success' and (MessageTrackSummary/ClientIPAddress eq null or MessageTrackSummary/ClientIPAddress ne '127.0.0.1')"
    }

    $cipherNames = Get-NspTlsCipherNames
    $counts = @{}
    $processPage = {
        param($Items)
        foreach ($item in $Items) {
            foreach ($field in @("TlsProtocol", "CipherCode")) {
                if ($null -eq $item.PSObject.Properties[$field]) {
                    throw "OData TLS data for '$path' did not contain the required field '$field'."
                }
            }
            $protocol = [string]$item.TlsProtocol
            $cipherCode = [string]$item.CipherCode
            if ([string]::IsNullOrWhiteSpace($protocol)) { $protocol = "(nicht angegeben)" }
            if ([string]::IsNullOrWhiteSpace($cipherCode)) { $cipher = "(nicht angegeben)" }
            elseif ($cipherNames.ContainsKey($cipherCode)) { $cipher = $cipherNames[$cipherCode] }
            else { throw "OData TLS data for '$path' contained a cipher value not defined in its metadata." }
            $count = Get-NspAggregateCount $item
            if (-not $counts.ContainsKey($protocol)) {
                $counts[$protocol] = @{ Total = [long]0; Ciphers = @{} }
            }
            $counts[$protocol].Total += $count
            Add-NspCount $counts[$protocol].Ciphers $cipher $count
        }
        return $false
    }
    Get-NspODataItems -Path $path -PageSize 500 -Query @{
        "`$apply" = "filter($filter)/compute(cast(TlsCipherSuite,Edm.String) as CipherCode)/groupby((TlsProtocol,CipherCode),aggregate(`$count as n))"
        "`$orderby" = "TlsProtocol,CipherCode"
    } -PageHandler $processPage
    return $counts
}

function Get-NspOperationRecords {
    param(
        [Parameter(Mandatory = $true)][string] $OperationType,
        [Parameter(Mandatory = $true)][DateTime] $StartUtc,
        [Parameter(Mandatory = $true)][DateTime] $EndUtc
    )

    $from = ConvertTo-NspODataDate $StartUtc
    $to = ConvertTo-NspODataDate $EndUtc
    $filter = "Operation/Type eq '$OperationType' and Created ge $from and Created lt $to and $(Get-NspInboundFilter 'MessageTrackSummary')"
    Get-NspODataItems -Path "/api/message-tracking/MessageOperations" -PageSize 500 -DescendingIdCursor `
        -Query @{
            "`$filter" = $filter
            "`$select" = "Id,MessageTrackId,Created"
            "`$expand" = "Operation(`$select=Type,Data)"
            "`$orderby" = "Id desc"
        } | ForEach-Object {
        $row = $_
        $operation = Get-NspODataProperty $row "Operation"
        if ((Get-NspODataProperty $operation "Type") -ne $OperationType) {
            throw "MessageOperations did not honor the requested operation type filter."
        }
        $createdValue = Get-NspODataProperty $row "Created"
        $createdUtc = [DateTime]::MinValue
        if ($createdValue -is [DateTimeOffset]) {
            $createdUtc = $createdValue.UtcDateTime
            $parsed = $true
        }
        elseif ($createdValue -is [DateTime] -and $createdValue.Kind -ne [DateTimeKind]::Unspecified) {
            $createdUtc = $createdValue.ToUniversalTime()
            $parsed = $true
        }
        else {
            $parsed = [DateTime]::TryParse([string]$createdValue, [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$createdUtc)
        }
        if (-not $parsed -or $createdUtc -lt $StartUtc -or $createdUtc -ge $EndUtc) {
            throw "MessageOperations returned an invalid or out-of-period Created timestamp."
        }
        Write-Output $row
    }
}

function ConvertFrom-NspOperationData {
    param([Parameter(Mandatory = $true)] $Operation)

    $data = Get-NspODataProperty $Operation "Data"
    if (-not ($data -is [string]) -or [string]::IsNullOrWhiteSpace($data)) {
        throw "NoSpamProxy operation evidence did not contain JSON Data."
    }
    try { $parsed = $data | ConvertFrom-Json -ErrorAction Stop }
    catch { throw "NoSpamProxy operation evidence contained invalid JSON." }
    if ($null -eq $parsed -or $parsed -is [System.Array]) {
        throw "NoSpamProxy operation evidence JSON was not an object."
    }
    return $parsed
}

function Get-NspAnalysisEvidence {
    param(
        [Parameter(Mandatory = $true)][string] $OperationType,
        [Parameter(Mandatory = $true)][DateTime] $StartUtc,
        [Parameter(Mandatory = $true)][DateTime] $EndUtc
    )

    $statusCounts = @{}
    $fileStatusCounts = @{}
    $executionStatusCounts = @{}
    $trackIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::CurrentCultureIgnoreCase)
    $confirmedTrackIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $operationCount = [long]0
    $confirmedOperationCount = [long]0
    $confirmedFileCount = [long]0
    $inconclusiveOperationCount = [long]0

    Get-NspOperationRecords -OperationType $OperationType -StartUtc $StartUtc -EndUtc $EndUtc | ForEach-Object {
        $row = $_
        $trackId = [string](Get-NspODataProperty $row "MessageTrackId")
        if (-not $trackId) { throw "MessageOperations omitted MessageTrackId." }
        [void]$trackIds.Add($trackId)
        $operationCount++
        $operation = Get-NspODataProperty $row "Operation"
        $data = ConvertFrom-NspOperationData $operation
        $rootStatusName = if ($OperationType -eq "SandboxAnalysis") { "sandboxAnalysisStatus" } else { "deepFileAnalysisStatus" }
        $rootStatus = [string](Get-NspODataProperty $data $rootStatusName)
        if ($rootStatus) { Add-NspCount $statusCounts $rootStatus 1 }

        $executionStatus = [string](Get-NspODataProperty $data "executionStatus")
        if ($executionStatus) { Add-NspCount $executionStatusCounts $executionStatus 1 }

        $isConfirmed = $false
        $hasKnownOutcome = $false
        if ($OperationType -eq "SandboxAnalysis") {
            if ($rootStatus -eq "NoMalwareFound") {
                $hasKnownOutcome = $true
            }
            $results = Get-NspODataProperty $data "sandboxAnalysisResults"
            foreach ($result in @($results)) {
                if ($null -eq $result) { continue }
                $fileStatus = [string](Get-NspODataProperty $result "status")
                if ($fileStatus) { Add-NspCount $fileStatusCounts $fileStatus 1 }
                if (-not $fileStatus -or $fileStatus -eq "Unknown") { $hasKnownOutcome = $false }
                if ($fileStatus -eq "Infected") {
                    $isConfirmed = $true
                    $confirmedFileCount++
                }
            }
        }
        else {
            if ($rootStatus -eq "NoMalwareFound") { $hasKnownOutcome = $true }
            $results = Get-NspODataProperty $data "results"
            foreach ($result in @($results)) {
                $fileStatus = [string](Get-NspODataProperty $result "status")
                if ($fileStatus) { Add-NspCount $fileStatusCounts $fileStatus 1 }
                if ($fileStatus -eq "Infected") {
                    $isConfirmed = $true
                    $confirmedFileCount++
                }
            }
        }

        if ($isConfirmed) { $hasKnownOutcome = $true }
        if (-not $hasKnownOutcome) { $inconclusiveOperationCount++ }
        if ($isConfirmed) {
            [void]$confirmedTrackIds.Add($trackId)
            $confirmedOperationCount++
        }
    }

    return [pscustomobject]@{
        OperationType = $OperationType
        OperationCount = $operationCount
        UniqueTrackCount = [long]$trackIds.Count
        ConfirmedOperationCount = [long]$confirmedOperationCount
        ConfirmedTrackCount = [long]$confirmedTrackIds.Count
        ConfirmedFileCount = [long]$confirmedFileCount
        InconclusiveOperationCount = [long]$inconclusiveOperationCount
        StatusCounts = $statusCounts
        FileStatusCounts = $fileStatusCounts
        ExecutionStatusCounts = $executionStatusCounts
    }
}

function Get-NspMalwareRejectEvidence {
    param(
        [Parameter(Mandatory = $true)][DateTime] $StartUtc,
        [Parameter(Mandatory = $true)][DateTime] $EndUtc
    )

    $from = ConvertTo-NspODataDate $StartUtc
    $to = ConvertTo-NspODataDate $EndUtc
    $filter = "Name eq 'malwareScan' and Decision eq 'RejectPermanent' and MessageTrackSummary/Sent ge $from and MessageTrackSummary/Sent lt $to and $(Get-NspInboundFilter 'MessageTrackSummary')"
    $actionApply = "filter($filter)/groupby((MessageTrackId,MessageTrackSummary/MailId),aggregate(`$count as n))"
    $trackIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $mailIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $actionEventCount = [long]0
    $unattributedActionCount = [long]0
    Get-NspODataApplyRows "/api/message-tracking/Actions" $actionApply "MessageTrackId,MessageTrackSummary/MailId" | ForEach-Object {
        $row = $_
        $actionEventCount += Get-NspAggregateCount $row
        $trackId = [string](Get-NspODataProperty $row "MessageTrackId")
        if (-not $trackId) { throw "MalwareScan RejectPermanent action omitted MessageTrackId." }
        [void]$trackIds.Add($trackId)
        $mailId = [string](Get-NspODataPathValue $row "MessageTrackSummary/MailId")
        if ($mailId) { [void]$mailIds.Add($mailId) }
        else { $unattributedActionCount++ }
    }
    $messageIds = @($trackIds)
    $infectedPartCount = [long]0
    $matchingOperationCount = [long]0
    $unverifiedOperationCount = [long]0
    $matchedMessageIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)

    for ($start = 0; $start -lt $messageIds.Count; $start += 200) {
        $length = [Math]::Min(200, $messageIds.Count - $start)
        $chunk = [string[]]$messageIds[$start..($start + $length - 1)]
        $chunkLookup = [System.Collections.Generic.HashSet[string]]::new($chunk, [StringComparer]::InvariantCultureIgnoreCase)
        $filterIds = "MessageTrackId in (" + ($chunk -join ",") + ") and Operation/Type eq 'MalwareScan' and Created ge $from and Created lt $to and $(Get-NspInboundFilter 'MessageTrackSummary')"
        Get-NspODataItems -Path "/api/message-tracking/MessageOperations" -PageSize 500 `
            -Query @{ "`$filter" = $filterIds; "`$expand" = "Operation"; "`$orderby" = "Id" } | ForEach-Object {
            $row = $_
            $trackId = [string](Get-NspODataProperty $row "MessageTrackId")
            $operation = Get-NspODataProperty $row "Operation"
            if ((Get-NspODataProperty $operation "Type") -ne "MalwareScan" -or -not $chunkLookup.Contains($trackId)) {
                throw "MalwareScan operation evidence did not match the requested message IDs."
            }
            [void]$matchedMessageIds.Add($trackId)
            $matchingOperationCount++
            $data = ConvertFrom-NspOperationData $operation
            $infectedParts = Get-NspODataProperty $data "infectedMailParts"
            if ($infectedParts -is [System.Array]) {
                $infectedPartCount += $infectedParts.Count
            }
            else {
                $unverifiedOperationCount++
            }
        }
    }

    $missingMessages = $messageIds.Count - $matchedMessageIds.Count
    return [pscustomobject]@{
        RejectActionEventCount = $actionEventCount
        RejectedMessageCount = [long]$mailIds.Count
        RejectedTrackCount = [long]$trackIds.Count
        MatchingOperationCount = $matchingOperationCount
        InfectedPartCount = $infectedPartCount
        UnattributedActionCount = [long]$unattributedActionCount
        EvidenceComplete = ($missingMessages -eq 0 -and $unverifiedOperationCount -eq 0 -and $unattributedActionCount -eq 0)
        UnverifiedOperationCount = [long]($unverifiedOperationCount + $missingMessages)
    }
}

function Get-NspTopSpammers {
    param(
        [Parameter(Mandatory = $true)][DateTime] $StartUtc,
        [Parameter(Mandatory = $true)][DateTime] $EndUtc
    )

    $domains = @(Get-NspODataItems -Path "/odata/v4/OwnedDomains" -Query @{ "`$select" = "Name,Id"; "`$orderby" = "Name,Id" })
    $domainConditions = [System.Collections.Generic.List[string]]::new()
    foreach ($domain in $domains) {
        $name = [string](Get-NspODataProperty $domain "Name")
        if (-not [string]::IsNullOrWhiteSpace($name)) {
            $escapedName = $name.Trim().Replace("'", "''")
            $domainConditions.Add("endswith(tolower(Address),'@$escapedName')")
        }
    }
    if ($domainConditions.Count -eq 0) { return @() }

    $from = ConvertTo-NspODataDate $StartUtc
    $to = ConvertTo-NspODataDate $EndUtc
    $apply = "filter(MessageTrackSummary/Sent ge $from and MessageTrackSummary/Sent lt $to and $(Get-NspInboundFilter 'MessageTrackSummary') and MessageTrackSummary/Status eq 'PermanentlyBlocked' and AddressType eq 'Recipient' and (" + ($domainConditions -join " or ") + "))/groupby((Address),aggregate(`$count as n))"
    $rankingState = @{
        Cutoff = $null
        LastCount = $null
        ValidCount = 0
        RequiresLegacySort = $false
        Best = [System.Collections.Generic.List[object]]::new()
        AddressComparer = [StringComparer]::CurrentCultureIgnoreCase
    }
    $processPage = {
        param([object[]] $rows)
        foreach ($row in $rows) {
            $address = [string](Get-NspODataProperty $row "Address")
            if ([string]::IsNullOrWhiteSpace($address)) { continue }
            $count = Get-NspAggregateCount $row
            if ($null -ne $rankingState.LastCount -and $count -gt $rankingState.LastCount) {
                throw "OData returned recipient groups out of count order."
            }
            $rankingState.LastCount = $count
            if ($null -ne $rankingState.Cutoff -and $count -lt $rankingState.Cutoff) { return $true }
            $rankingState.ValidCount++
            if ($rankingState.ValidCount -eq 10) { $rankingState.Cutoff = $count }
            if ($rankingState.Best.Count -ge 10) {
                $tenth = $rankingState.Best[9]
                if ($count -lt $tenth.Count -or ($count -eq $tenth.Count -and
                        $rankingState.AddressComparer.Compare($address, $tenth.Address) -gt 0)) { continue }
            }
            $position = 0
            while ($position -lt $rankingState.Best.Count) {
                $other = $rankingState.Best[$position]
                if ($count -gt $other.Count) { break }
                if ($count -eq $other.Count) {
                    $comparison = $rankingState.AddressComparer.Compare($address, $other.Address)
                    if ($comparison -eq 0 -and $address -cne $other.Address) {
                        # Preserve the original full-sort ordering for indistinguishable address keys.
                        $rankingState.RequiresLegacySort = $true
                        return $true
                    }
                    if ($comparison -lt 0) { break }
                }
                $position++
            }
            $rankingState.Best.Insert($position, [pscustomobject]@{ Address = $address; Count = $count })
            if ($rankingState.Best.Count -gt 10) {
                $tenth = $rankingState.Best[9]
                while ($rankingState.Best.Count -gt 10) {
                    $last = $rankingState.Best[$rankingState.Best.Count - 1]
                    if ($last.Count -eq $tenth.Count -and
                        $rankingState.AddressComparer.Compare($last.Address, $tenth.Address) -eq 0) { break }
                    $rankingState.Best.RemoveAt($rankingState.Best.Count - 1)
                }
            }
        }
        return $false
    }
    Get-NspODataItems -Path "/api/message-tracking/MessageAddresses" `
        -Query @{ "`$apply" = $apply; "`$orderby" = "n desc,Address" } -PageHandler $processPage
    if ($rankingState.RequiresLegacySort) {
        $candidates = Get-NspODataApplyRows "/api/message-tracking/MessageAddresses" $apply "Address" | ForEach-Object {
            $address = [string](Get-NspODataProperty $_ "Address")
            if (-not [string]::IsNullOrWhiteSpace($address)) {
                [pscustomobject]@{ Address = $address; Count = Get-NspAggregateCount $_ }
            }
        }
    }
    else {
        $candidates = $rankingState.Best
    }
    return @($candidates | Sort-Object -Property @{ Expression = "Count"; Descending = $true }, @{ Expression = "Address"; Ascending = $true } |
        Select-Object -First 10)
}

function Get-NspODataPeriodReportData {
    param(
        [Parameter(Mandatory = $true)][DateTime] $StartUtc,
        [Parameter(Mandatory = $true)][DateTime] $EndUtc,
        [switch] $TlsReport
    )

    $from = ConvertTo-NspODataDate $StartUtc
    $to = ConvertTo-NspODataDate $EndUtc
    $summaryApply = "filter(Sent ge $from and Sent lt $to and $(Get-NspInboundFilter))/groupby((Status,RejectReason,WasReceivedFromRelayServer,WasRecalled),aggregate(`$count as n))"
    $actionTargets = @(
        "(Name eq 'OutbreakDetection' and Decision eq 'RejectPermanent')",
        "(Name eq 'OutbreakDetection' and Decision eq 'RejectTemporarily')",
        "(Name eq 'validateSignatureAndDecrypt' and Decision eq 'RejectPermanent')",
        "(Name eq 'malwareScan' and Decision eq 'RejectPermanent')",
        "(Name eq 'fraudDetection' and Decision eq 'RejectPermanent')",
        "(Name eq 'greylisting' and Decision eq 'RejectTemporarily')",
        "(Name eq 'ContentFiltering' and Decision eq 'RejectPermanent')",
        "(Name eq 'ContentFiltering' and Decision eq 'RejectTemporarily')"
    ) -join " or "
    $actionFilter = "MessageTrackSummary/Sent ge $from and MessageTrackSummary/Sent lt $to and $(Get-NspInboundFilter 'MessageTrackSummary') and ($actionTargets)"
    $actionApply = "filter($actionFilter)/compute(MessageTrackSummary/MailId eq null as MissingMailId)/groupby((Name,Decision,MissingMailId),aggregate(`$count as n,MessageTrackSummary/MailId with countdistinct as UniqueCount))"
    $filterApply = "filter(MessageTrackSummary/Sent ge $from and MessageTrackSummary/Sent lt $to and $(Get-NspInboundFilter 'MessageTrackSummary') and MessageTrackSummary/Status eq 'PermanentlyBlocked')/groupby((Name,Scl),aggregate(`$count as n))"
    $attachmentApply = "filter(MessageTrackSummary/Sent ge $from and MessageTrackSummary/Sent lt $to and $(Get-NspInboundFilter 'MessageTrackSummary'))/groupby((MimeType,MessageTrackSummary/Status,IsQuarantined),aggregate(`$count as n))"
    $operationApply = "filter(Created ge $from and Created lt $to and $(Get-NspInboundFilter 'MessageTrackSummary'))/groupby((Operation/Type),aggregate(`$count as n))"
    $visitApply = "filter(VisitedOn ge $from and VisitedOn lt $to and $(Get-NspInboundFilter 'Url/MessageTrackSummary') and IsMalicious eq true)/aggregate(`$count as n)"

    $recallApply = "filter(Sent ge $from and Sent lt $to and $(Get-NspInboundFilter) and WasRecalled eq true)/groupby((MailId),aggregate(`$count as n))"

    Write-NspODataProgress "Nachrichten und Blockierungsgründe"
    $summaryRows = @(Get-NspODataApplyRows "/api/message-tracking/MessageTrackSummaries" $summaryApply "Status,RejectReason,WasReceivedFromRelayServer,WasRecalled")

    $actions = @{}
    $actionUniqueMessages = @{}
    $actionUnattributedEvents = @{}
    Write-NspODataProgress "Prüfaktionen"
    Get-NspODataApplyRows "/api/message-tracking/Actions" $actionApply "Name,Decision,MissingMailId" | ForEach-Object {
        $row = $_
        $name = [string](Get-NspODataProperty $row "Name")
        $decision = [string](Get-NspODataProperty $row "Decision")
        if (-not $name) { $name = "(unknown action)" }
        if (-not $decision) { $decision = "(unknown decision)" }
        $key = "$name|$decision"
        $eventCount = Get-NspAggregateCount $row
        $uniqueCount = Get-NspAggregateCount $row "UniqueCount"
        $missingMailId = Get-NspODataProperty $row "MissingMailId"
        if ($missingMailId -isnot [bool] -or $uniqueCount -gt $eventCount -or
            ($missingMailId -and $uniqueCount -ne 0) -or
            (-not $missingMailId -and $eventCount -gt 0 -and $uniqueCount -eq 0)) {
            throw "OData returned inconsistent action aggregates."
        }
        Add-NspCount $actions $key $eventCount
        if ($missingMailId) { Add-NspCount $actionUnattributedEvents $key $eventCount }
        elseif ($uniqueCount -gt 0) { Add-NspCount $actionUniqueMessages $key $uniqueCount }
    }

    $filters = @{}
    Write-NspODataProgress "Filtertreffer"
    Get-NspODataApplyRows "/api/message-tracking/Filters" $filterApply "Name,Scl" | ForEach-Object {
        $row = $_
        $name = [string](Get-NspODataProperty $row "Name")
        if (-not $name) { $name = "(unknown filter)" }
        $scl = [string](Get-NspODataProperty $row "Scl")
        if ($null -eq (Get-NspODataProperty $row "Scl")) { $scl = "(null)" }
        if (-not $filters.ContainsKey($name)) {
            $filters[$name] = @{
                Total = [long]0
                PositiveScl = [long]0
                Scl = @{}
            }
        }
        $count = Get-NspAggregateCount $row
        $filters[$name].Total += $count
        Add-NspCount $filters[$name].Scl $scl $count
        $sclNumber = 0.0
        if ([double]::TryParse($scl, [Globalization.NumberStyles]::Float,
                [Globalization.CultureInfo]::InvariantCulture, [ref]$sclNumber) -and $sclNumber -gt 0) {
            $filters[$name].PositiveScl += $count
        }
    }

    Write-NspODataProgress "Anhänge"
    $attachmentRows = @(Get-NspODataApplyRows "/api/message-tracking/Attachments" $attachmentApply "MimeType,MessageTrackSummary/Status,IsQuarantined")
    Write-NspODataProgress "Analyseoperationen"
    $operationRows = @(Get-NspODataApplyRows "/api/message-tracking/MessageOperations" $operationApply "Operation/Type")
    Write-NspODataProgress "URL-Aufrufe"
    $maliciousVisitCount = Get-NspSingleAggregateCount "/api/message-tracking/UrlVisits" $visitApply
    $recalledCount = [long]0
    $unattributedRecallCount = [long]0
    Write-NspODataProgress "Zurückgerufene Nachrichten"
    Get-NspODataApplyRows "/api/message-tracking/MessageTrackSummaries" $recallApply "MailId" | ForEach-Object {
        if ([string](Get-NspODataPathValue $_ "MailId")) { $recalledCount++ }
        else { $unattributedRecallCount++ }
    }

    Write-NspODataProgress "Ergebnisse auswerten"
    $statusCounts = @{}
    $reasonCounts = @{}
    $directionCounts = @{}
    $messageTotal = [long]0
    foreach ($row in $summaryRows) {
        $count = Get-NspAggregateCount $row
        $status = [string](Get-NspODataProperty $row "Status")
        if (-not $status) { $status = "(unknown status)" }
        $reason = [string](Get-NspODataProperty $row "RejectReason")
        if (-not $reason) { $reason = "(unspecified)" }
        $direction = [string](Get-NspODataProperty $row "WasReceivedFromRelayServer")
        if (-not $direction) { $direction = "(unspecified)" }
        Add-NspCount $statusCounts $status $count
        Add-NspCount $directionCounts $direction $count
        $messageTotal += $count
        if ($status -eq "PermanentlyBlocked") {
            Add-NspCount $reasonCounts $reason $count
        }
    }
    $attachments = @{}
    $quarantineCounts = @{ True = [long]0; False = [long]0; Null = [long]0 }
    $totalAttachmentCount = [long]0
    foreach ($row in $attachmentRows) {
        $mimeType = [string](Get-NspODataProperty $row "MimeType")
        if ([string]::IsNullOrWhiteSpace($mimeType)) { $mimeType = "(unknown MIME type)" }
        $status = [string](Get-NspODataPathValue $row "MessageTrackSummary/Status")
        if (-not $status) { $status = "(unknown message status)" }
        $count = Get-NspAggregateCount $row
        if (-not $attachments.ContainsKey($mimeType)) {
            $attachments[$mimeType] = @{ Total = [long]0; Status = @{}; Quarantined = [long]0 }
        }
        $attachments[$mimeType].Total += $count
        Add-NspCount $attachments[$mimeType].Status $status $count
        $totalAttachmentCount += $count
        $isQuarantined = Get-NspODataProperty $row "IsQuarantined"
        if ($null -eq $isQuarantined) {
            $quarantineCounts.Null += $count
        }
        elseif ($isQuarantined -eq $true) {
            $quarantineCounts.True += $count
            $attachments[$mimeType].Quarantined += $count
        }
        else {
            $quarantineCounts.False += $count
        }
    }

    $operationCounts = @{}
    foreach ($row in $operationRows) {
        $type = [string](Get-NspODataPathValue $row "Operation/Type")
        if (-not $type) { $type = "(unknown operation type)" }
        Add-NspCount $operationCounts $type (Get-NspAggregateCount $row)
    }

    Write-NspODataProgress "Malware-Analyse"
    $malwareEvidence = Get-NspMalwareRejectEvidence -StartUtc $StartUtc -EndUtc $EndUtc
    Write-NspODataProgress "Sandbox-Analyse"
    $sandboxEvidence = Get-NspAnalysisEvidence -OperationType "SandboxAnalysis" -StartUtc $StartUtc -EndUtc $EndUtc
    Write-NspODataProgress "DeepFile-Analyse"
    $deepFileEvidence = Get-NspAnalysisEvidence -OperationType "DeepFileAnalysis" -StartUtc $StartUtc -EndUtc $EndUtc
    Write-NspODataProgress "Erkannte URLs"
    $observedUrls = Get-NspObservedUrlCounts -StartUtc $StartUtc -EndUtc $EndUtc
    $tlsIncoming = $null
    $tlsOutgoing = $null
    if ($TlsReport) {
        Write-NspODataProgress "TLS-Empfang"
        $tlsIncoming = Get-NspTlsCounts -Direction Incoming -StartUtc $StartUtc -EndUtc $EndUtc
        Write-NspODataProgress "TLS-Zustellung"
        $tlsOutgoing = Get-NspTlsCounts -Direction Outgoing -StartUtc $StartUtc -EndUtc $EndUtc
    }

    return [pscustomobject]@{
        StartUtc = $StartUtc
        EndUtc = $EndUtc
        MessageTotal = $messageTotal
        StatusCounts = $statusCounts
        RejectReasonCounts = $reasonCounts
        DirectionCounts = $directionCounts
        RecalledMessages = $recalledCount
        UnattributedRecallCount = $unattributedRecallCount
        ActionCounts = $actions
        ActionUniqueMessages = $actionUniqueMessages
        ActionUnattributedEvents = $actionUnattributedEvents
        FilterCounts = $filters
        AttachmentCounts = $attachments
        TotalAttachments = $totalAttachmentCount
        QuarantineCounts = $quarantineCounts
        OperationCounts = $operationCounts
        MalwareRejectEvidence = $malwareEvidence
        SandboxEvidence = $sandboxEvidence
        DeepFileEvidence = $deepFileEvidence
        ObservedUrls = $observedUrls
        UrlVisitCounts = @{ True = $maliciousVisitCount }
        TlsIncoming = $tlsIncoming
        TlsOutgoing = $tlsOutgoing
    }
}

function Get-NspODataReportData {
    param(
        [Parameter(Mandatory = $true)][string] $BaseUrl,
        [Parameter(Mandatory = $true)][string] $ApiKey,
        [ValidateRange(1, 2147483647)][int] $Days = 14,
        [ValidateRange(1, 2147483647)][int] $Hours,
        [ValidateRange(1, 2147483647)][int] $ComparisonDays = $Days,
        [switch] $NoComparison,
        [switch] $TlsReport
    )

    $hourly = $PSBoundParameters.ContainsKey("Hours")
    if ($hourly -and $PSBoundParameters.ContainsKey("Days")) {
        throw "-Hours cannot be combined with -Days."
    }
    if ($NoComparison -and $PSBoundParameters.ContainsKey("ComparisonDays")) {
        throw "-NoComparison cannot be combined with -ComparisonDays."
    }
    $null = Get-NspReportTimeZone
    if ($hourly) {
        $nowUtc = [DateTime]::UtcNow
        $currentEnd = $nowUtc.AddTicks(-($nowUtc.Ticks % [TimeSpan]::TicksPerSecond))
        $comparisonHours = if ($PSBoundParameters.ContainsKey("ComparisonDays")) { [long]$ComparisonDays * 24 } else { [long]$Hours }
        $requiredHours = [long]$Hours + $(if ($NoComparison) { 0 } else { $comparisonHours })
        $availableHours = [long][Math]::Floor(($currentEnd - [DateTime]::MinValue).TotalHours)
        if ($requiredHours -gt $availableHours) { throw "The requested hours are too large to calculate valid UTC periods." }
        $currentStart = $currentEnd.AddHours(-$Hours)
        $comparisonStart = if (-not $NoComparison) { $currentStart.AddHours(-$comparisonHours) }
    }
    else {
        $bounds = Get-NspDayPeriodBounds -NowUtc ([DateTime]::UtcNow) -Days $Days -ComparisonDays $ComparisonDays -NoComparison:$NoComparison
        $currentEnd = $bounds.EndUtc
        $currentStart = $bounds.StartUtc
        $comparisonStart = $bounds.ComparisonStartUtc
    }
    Write-NspODataProgress "Verbindung vorbereiten"
    Initialize-NspOData -BaseUrl $BaseUrl -ApiKey $ApiKey
    $script:NspODataProgressPeriod = "Aktueller Zeitraum"
    $current = Get-NspODataPeriodReportData -StartUtc $currentStart -EndUtc $currentEnd -TlsReport:$TlsReport
    $comparison = $null
    if (-not $NoComparison) {
        $script:NspODataProgressPeriod = "Vergleichszeitraum"
        $comparison = Get-NspODataPeriodReportData -StartUtc $comparisonStart -EndUtc $currentStart -TlsReport:$TlsReport
    }
    $script:NspODataProgressPeriod = "Aktueller Zeitraum"
    Write-NspODataProgress "Empfänger-Rangliste"
    $topSpammers = @(Get-NspTopSpammers -StartUtc $currentStart -EndUtc $currentEnd)

    return [pscustomobject]@{
        GeneratedAtUtc = [DateTime]::UtcNow
        Current = $current
        Comparison = $comparison
        TopSpammers = $topSpammers
    }
}
