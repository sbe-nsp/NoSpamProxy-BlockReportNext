# SPDX-License-Identifier: GPL-3.0-only

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
Add-Type -AssemblyName System.Web
. (Join-Path $root "ReportOData.ps1")
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $root "Get-PermanentlyBlocked.ps1"), [ref]$null, [ref]$errors)
if ($errors.Count -gt 0) { throw "Report script contains parser errors." }
foreach ($definition in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    . ([scriptblock]::Create($definition.Extent.Text))
}

function Assert-True {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw $Message }
}

$templateParameter = @($ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq "Template" })[0]
Assert-True ($templateParameter.DefaultValue.SafeGetValue() -eq "NSP-dark") "NSP-dark must be the default template."
$invalidTemplateRejected = $false
try { & (Join-Path $root "Get-PermanentlyBlocked.ps1") -Help -Template "unknown" | Out-Null }
catch [System.Management.Automation.ParameterBindingException] { $invalidTemplateRejected = $true }
Assert-True $invalidTemplateRejected "An unknown template must be rejected before the report runs."
foreach ($testCase in @(
        @{ Name = "SMTPHosts"; Value = @("192.0.2.1", "192.0.2.2") },
        @{ Name = "ReportSender"; Value = "admin@example.invalid" },
        @{ Name = "ReportRecipients"; Value = @("admin@example.invalid") },
        @{ Name = "ReportSubject"; Value = "NoSpamProxy: Permanently blocked report" }
    )) {
    $arguments = @{ NoSend = $true; Help = $true }
    $arguments[$testCase.Name] = $testCase.Value
    $rejected = $false
    try { & (Join-Path $root "Get-PermanentlyBlocked.ps1") @arguments | Out-Null }
    catch {
        if ($_.Exception.Message -like "*-NoSend cannot be combined with*-$($testCase.Name)*") { $rejected = $true }
        else { throw }
    }
    Assert-True $rejected "-NoSend must reject an explicitly specified $($testCase.Name), even when it matches the default."
}
$rejected = $false
try {
    & (Join-Path $root "Get-PermanentlyBlocked.ps1") -NoSend -SMTPHosts "smtp.example.invalid" `
        -ReportSubject "fixture" | Out-Null
}
catch {
    if ($_.Exception.Message -like "*-NoSend cannot be combined with -SMTPHosts, -ReportSubject*") { $rejected = $true }
    else { throw }
}
Assert-True $rejected "Multiple conflicting parameters must be reported before output path or API validation."
& (Join-Path $root "Get-PermanentlyBlocked.ps1") -Help -NoSend:$false -SMTPHosts "smtp.example.invalid" `
    -ReportSender "sender@example.invalid" -ReportRecipients "recipient@example.invalid" -ReportSubject "fixture" | Out-Null
foreach ($design in @("NSP-dark", "NSP-light", "NSP-Classic")) {
    $templateFile = if ($design -eq "NSP-Classic") { "template.html" } else { "template-" + $design.ToLowerInvariant() + ".html" }
    $templatePath = Join-Path $root $templateFile
    $templateHtml = [IO.File]::ReadAllText($templatePath, [Text.Encoding]::UTF8)
    foreach ($placeholder in @("{{CURRENT_RANGE}}", "{{PREVIOUS_RANGE}}", "{{KPI_CARDS}}", "{{REPORT_CONTENT}}", "{{GENERATED_AT}}", "{{REPORT_VERSION}}", "{{REPORT_NAME}}")) {
        Assert-True ($templateHtml.Contains($placeholder)) "$design is missing $placeholder."
    }
    if ($design -ne "NSP-Classic") { Assert-True ($templateHtml.Contains("{{OVERVIEW}}")) "$design is missing the overview." }
    Assert-True ($null -ne (Get-NspEmbeddedLogo $templateHtml)) "$design must contain the embedded logo."
}

$mailFixtureRoot = Join-Path $env:TEMP ("nsp-mail-test-" + [guid]::NewGuid().ToString("N"))
try {
    New-Item -ItemType Directory -Path $mailFixtureRoot | Out-Null
    $htmlPath = Join-Path $mailFixtureRoot "report.html"
    $pdfPath = Join-Path $mailFixtureRoot "report.pdf"
    [IO.File]::WriteAllText($htmlPath, "<html>fixture</html>")
    [IO.File]::WriteAllText($pdfPath, "PDF fixture")
    $range = "2026-11-13 bis einschließlich 2026-11-26 (UTC)"
    foreach ($case in @(
            @{ Type = "HTML"; Ready = $false; Expected = @("NoSpamProxy-Report.html") },
            @{ Type = "PDF"; Ready = $true; Expected = @("NoSpamProxy-Report.pdf") },
            @{ Type = "Both"; Ready = $true; Expected = @("NoSpamProxy-Report.html", "NoSpamProxy-Report.pdf") },
            @{ Type = "PDF"; Ready = $false; Expected = @("NoSpamProxy-Report.html") },
            @{ Type = "Both"; Ready = $false; Expected = @("NoSpamProxy-Report.html") }
        )) {
        $message = New-NspReportMailMessage -Sender "sender@example.invalid" -Recipients @("recipient@example.invalid") `
            -Subject "Fixture" -CurrentRange $range -HtmlPath $htmlPath -PdfPath $pdfPath `
            -ReportType $case.Type -PdfReady $case.Ready
        try {
            Assert-True (-not $message.IsBodyHtml -and $message.AlternateViews.Count -eq 0) "Every report email must use only a plain-text body."
            Assert-True ($message.Body -eq "NoSpamProxy Analysebericht im Anhang für den Zeitraum $range.") "The email body must show the requested current period."
            $names = @($message.Attachments | ForEach-Object { $_.Name })
            Assert-True (($names -join ",") -eq ($case.Expected -join ",")) "Report attachments must remain correct for $($case.Type)."
            if ($case.Type -eq "Both" -and $case.Ready) {
                $client = [Net.Mail.SmtpClient]::new()
                try {
                    $client.DeliveryMethod = [Net.Mail.SmtpDeliveryMethod]::SpecifiedPickupDirectory
                    $client.PickupDirectoryLocation = $mailFixtureRoot
                    $client.Send($message)
                }
                finally { $client.Dispose() }
                $eml = @(Get-ChildItem -LiteralPath $mailFixtureRoot -Filter "*.eml")
                Assert-True ($eml.Count -eq 1) "MIME test message must be created."
                $mime = [IO.File]::ReadAllText($eml[0].FullName)
                Assert-True (([regex]::Matches($mime, '(?im)^Content-Type:\s*text/plain\b')).Count -eq 1) "MIME output must have one plain-text body."
                Assert-True (([regex]::Matches($mime, '(?im)^Content-Type:\s*text/html\b')).Count -eq 1) "MIME output must not have an HTML body in addition to the HTML attachment."
                Assert-True ($mime -notmatch '(?im)^Content-Type:\s*multipart/(alternative|related)\b') "MIME output must not contain HTML or inline-logo alternatives."
            }
        }
        finally { $message.Dispose() }
    }
}
finally {
    if (Test-Path -LiteralPath $mailFixtureRoot -PathType Container) {
        Remove-Item -LiteralPath $mailFixtureRoot -Recurse -Force
    }
}

function New-TestPeriod {
    $analysis = [pscustomobject]@{
        OperationCount = 0; ConfirmedTrackCount = 0; ConfirmedOperationCount = 0
        ConfirmedFileCount = 0; InconclusiveOperationCount = 0; StatusCounts = @{}; FileStatusCounts = @{}
    }
    return [pscustomobject]@{
        MessageTotal = 0; StatusCounts = @{}; RejectReasonCounts = @{}
        ActionCounts = @{}; ActionUniqueMessages = @{}; ActionUnattributedEvents = @{}
        FilterCounts = @{}; QuarantineCounts = @{ True = 0; False = 0; Null = 0 }; OperationCounts = @{}
        MalwareRejectEvidence = [pscustomobject]@{
            RejectActionEventCount = 0; RejectedMessageCount = 0; RejectedTrackCount = 0
            InfectedPartCount = 0; MatchingOperationCount = 0; EvidenceComplete = $true
        }
        SandboxEvidence = $analysis; DeepFileEvidence = $analysis
        UrlVisitCounts = @{ True = 0 }; ObservedUrls = @{ Total = 0; Malicious = 0 }; RecalledMessages = 0
        AttachmentCounts = @{}; TotalAttachments = 0
        TlsIncoming = @{}; TlsOutgoing = @{}
    }
}

$current = New-TestPeriod
$previous = New-TestPeriod
$current.StatusCounts = @{
    DeliveryPending = 1; DispatcherError = 2; PartialSuccess = 3; PermanentlyBlocked = 20
    PutOnHold = 4; Success = 50; Suppressed = 5; TemporarilyBlocked = 10; FutureStatus = 6; DuplicateDrop = 7
}
$previous.StatusCounts = @{ PermanentlyBlocked = 10; TemporarilyBlocked = 10 }
$current.RejectReasonCounts = @{ Policy = 10; SpamOrVirus = 9; FutureReason = 1 }
$previous.RejectReasonCounts = @{ Policy = 2; SpamOrVirus = 8 }
$current.ActionCounts = @{
    "OutbreakDetection|RejectPermanent" = 7; "OutbreakDetection|RejectTemporarily" = 8
    "validateSignatureAndDecrypt|RejectPermanent" = 9; "malwareScan|RejectPermanent" = 10
    "fraudDetection|RejectPermanent" = 11; "greylisting|RejectTemporarily" = 12
    "ContentFiltering|RejectTemporarily" = 13; "ContentFiltering|RejectPermanent" = 14
    "FutureAction|RejectPermanent" = 15
}
foreach ($name in @("OutbreakDetectionFilter", "realtimeBlocklist", "reputation", "surblFilter", "bitdefenderFilter")) {
    $current.FilterCounts[$name] = @{ PositiveScl = 2 }
}
$current.QuarantineCounts = @{ True = 3; False = 4; Null = 5 }
$current.MalwareRejectEvidence.RejectActionEventCount = 12
$current.MalwareRejectEvidence.RejectedMessageCount = 12
$current.MalwareRejectEvidence.RejectedTrackCount = 12
$current.MalwareRejectEvidence.InfectedPartCount = 12
$previous.MalwareRejectEvidence.RejectActionEventCount = 4
$previous.MalwareRejectEvidence.RejectedMessageCount = 4
$previous.MalwareRejectEvidence.RejectedTrackCount = 4
$previous.MalwareRejectEvidence.InfectedPartCount = 4
$current.DeepFileEvidence.OperationCount = 6
$current.DeepFileEvidence.ConfirmedTrackCount = 2
$current.DeepFileEvidence.InconclusiveOperationCount = 3
$current.DeepFileEvidence.StatusCounts = @{ FilesSkipped = 3; Infected = 2 }
$previous.DeepFileEvidence.StatusCounts = @{ FilesSkipped = 1; NoMalwareFound = 4 }
$current.ActionUniqueMessages = @{ "ContentFiltering|RejectPermanent" = 8; "FutureAction|RejectPermanent" = 9 }
$current.ActionUnattributedEvents = @{ "ContentFiltering|RejectPermanent" = 2; "FutureAction|RejectPermanent" = 3 }
$current.AttachmentCounts = @{
    "application/pdf" = @{ Total = 3; Status = @{ Success = 2; PermanentlyBlocked = 1 }; Quarantined = 1 }
    "text/<script>" = @{ Total = 1; Status = @{ TemporarilyBlocked = 1 }; Quarantined = 0 }
}
$current.TotalAttachments = 4
$previous.AttachmentCounts = @{ "application/pdf" = @{ Total = 2; Status = @{ Success = 2 }; Quarantined = 0 } }
$previous.TotalAttachments = 2
$current.TlsIncoming = @{
    Tls12 = @{ Total = 3; Ciphers = @{ TLS_A = 2; "TLS_<test>" = 1 } }
    Tls13 = @{ Total = 1; Ciphers = @{ TLS_C = 1 } }
}
$previous.TlsIncoming = @{
    Tls12 = @{ Total = 4; Ciphers = @{ TLS_A = 4 } }
    Tls11 = @{ Total = 1; Ciphers = @{ TLS_OLD = 1 } }
}
$current.TlsOutgoing = @{ Tls13 = @{ Total = 2; Ciphers = @{ TLS_C = 2 } } }

$data = [pscustomobject]@{ Current = $current; Comparison = $previous; TopSpammers = @() }
$current.MessageTotal = 150
$previous.MessageTotal = 100
foreach ($design in @("NSP-dark", "NSP-light")) {
    $cards = New-NspKpiCards $data -Design $design
    $metrics = @([regex]::Matches($cards, "(?s)<article class='metric'>.*?</article>") | ForEach-Object { $_.Value })
    Assert-True ($metrics.Count -eq 3 -and -not $cards.Contains("Blockierungen gesamt")) "$design must show three metrics without a duplicate block total."
    Assert-True ($metrics[0].Contains("Nachrichtentracks") -and $metrics[0].Contains("+50 (+50,00%)")) "Message KPI must show its comparison change."
    Assert-True ($metrics[1].Contains("Dauerhaft blockiert") -and $metrics[1].Contains("+10 (+100,00%)")) "Permanent KPI must compare permanent counts."
    Assert-True ($metrics[2].Contains("Temporär blockiert") -and $metrics[2].Contains("0 (0,00%)")) "Temporary KPI must show unchanged counts."
    $overview = New-NspOverview $data -Design $design
    Assert-True ($overview.Contains("50,00%") -and $overview.Contains("10 aktuell") -and $overview.Contains("2 im Vergleichszeitraum")) "$design must show permanent-only reason shares and counts."
    $zeroData = [pscustomobject]@{ Current = (New-TestPeriod); Comparison = (New-TestPeriod) }
    $zeroOverview = New-NspOverview $zeroData -Design $design
    Assert-True ($zeroOverview.Contains("width:0%") -and -not $zeroOverview.Contains("NaN")) "$design must handle a zero denominator."
    if ($design -eq "NSP-dark") {
        Assert-True ($overview.Contains("13,33%") -and $overview.Contains(">130</strong>")) "Dark distribution must count temporary blocks among remaining tracks."
    }
}
$classicCards = New-NspKpiCards $data -Design "NSP-Classic"
$classicMetrics = @([regex]::Matches($classicCards, "(?s)<td class='metric'>.*?</td>") | ForEach-Object { $_.Value })
Assert-True ($classicCards.Contains('<table class="metrics" role="presentation">') -and $classicMetrics.Count -eq 3 -and -not $classicCards.Contains("Blockierungen gesamt")) "Classic must retain its table layout with three metrics and no duplicate block total."
Assert-True ($classicMetrics[0].Contains("Nachrichtentracks aktuell") -and $classicMetrics[0].Contains("Vergleichszeitraum: 100<br>Veränderung: +50 (+50,00%)")) "Classic must show message KPI and its comparison."
Assert-True ($classicMetrics[1].Contains("Dauerhaft blockiert") -and $classicMetrics[1].Contains("Veränderung: +10 (+100,00%)")) "Classic must retain permanent block comparisons."
Assert-True ($classicMetrics[2].Contains("Temporär blockiert") -and $classicMetrics[2].Contains("Veränderung: 0 (0,00%)")) "Classic must retain unchanged comparisons."
$temporaryOnly = New-TestPeriod
$temporaryOnly.MessageTotal = 10
$temporaryOnly.StatusCounts = @{ TemporarilyBlocked = 10 }
Assert-True ((Get-NspPeriodBlockTotal $temporaryOnly) -eq 0 -and $null -eq (Get-NspPeriodRejectReasonShare $temporaryOnly "Policy")) "Temporary-only periods must have zero total blocks and no reason percentage."
foreach ($design in @("NSP-dark", "NSP-light", "NSP-Classic")) {
    $currentOnlyCards = New-NspKpiCards ([pscustomobject]@{ Current = $temporaryOnly; Comparison = $null }) -Design $design
    $pattern = if ($design -eq "NSP-Classic") { "(?s)<td class='metric'>.*?</td>" } else { "(?s)<article class='metric'>.*?</article>" }
    $currentOnlyMetrics = @([regex]::Matches($currentOnlyCards, $pattern) | ForEach-Object { $_.Value })
    Assert-True ($currentOnlyMetrics.Count -eq 3 -and $currentOnlyMetrics[1].Contains(">0<") -and
        $currentOnlyMetrics[2].Contains(">10<") -and -not $currentOnlyCards.Contains("Blockierungen gesamt")) "$design must show permanent and temporary blocks separately without a duplicate total."
}
Assert-True ((Format-NspKpiChange 20 30) -eq '-10 (-33,33%)') "Decreases must have a minus sign."
Assert-True ((Format-NspKpiChange 5 0) -eq '+5 (-)') "A zero baseline must not produce a percentage."
Assert-True ((Format-NspKpiChange $null 5) -eq '-') "An unavailable value must not produce a change."

$current | Add-Member -NotePropertyName StartUtc -NotePropertyValue ([DateTime]::Parse("2026-11-13T00:00:00Z").ToUniversalTime())
$current | Add-Member -NotePropertyName EndUtc -NotePropertyValue ([DateTime]::Parse("2026-11-27T00:00:00Z").ToUniversalTime())
$previous | Add-Member -NotePropertyName StartUtc -NotePropertyValue ([DateTime]::Parse("2026-10-30T00:00:00Z").ToUniversalTime())
$previous | Add-Member -NotePropertyName EndUtc -NotePropertyValue ([DateTime]::Parse("2026-11-13T00:00:00Z").ToUniversalTime())
$data | Add-Member -NotePropertyName GeneratedAtUtc -NotePropertyValue ([DateTime]::Parse("2026-11-27T01:00:00Z").ToUniversalTime())
Assert-True ((Format-NspReportTime ([DateTime]::Parse("2026-03-29T00:30:00Z").ToUniversalTime())) -eq "2026-03-29 01:30:00 MEZ" -and
    (Format-NspReportTime ([DateTime]::Parse("2026-03-29T01:30:00Z").ToUniversalTime())) -eq "2026-03-29 03:30:00 MESZ") "Spring time change must use the correct local times and labels."
Assert-True ((Format-NspReportTime ([DateTime]::Parse("2026-10-25T00:30:00Z").ToUniversalTime())) -eq "2026-10-25 02:30:00 MESZ" -and
    (Format-NspReportTime ([DateTime]::Parse("2026-10-25T01:30:00Z").ToUniversalTime())) -eq "2026-10-25 02:30:00 MEZ") "Repeated autumn times must have distinct timezone labels."
$entryFixtureRoot = Join-Path $env:TEMP ("nsp-entry-test-" + [guid]::NewGuid().ToString("N"))
$savedKey = $env:NSP_API_KEY
try {
    New-Item -ItemType Directory -Path $entryFixtureRoot | Out-Null
    foreach ($file in @("Get-PermanentlyBlocked.ps1", "template.html", "template-nsp-dark.html", "template-nsp-light.html")) {
        Copy-Item -LiteralPath (Join-Path $root $file) -Destination (Join-Path $entryFixtureRoot $file)
    }
    $global:NspFixtureODataPath = Join-Path $root "ReportOData.ps1"
    $stub = @'
. $global:NspFixtureODataPath
function Get-NspODataReportDataWithProgress {
    param($BaseUrl, $ApiKey, $Days, $Hours, $ComparisonDays, [switch] $NoComparison, [switch] $TlsReport, $ODataScriptPath, $Stopwatch)
    if ($global:NspFixtureFail) { throw "fixture request failed" }
    $global:NspFixtureArguments = @{ Days = $Days; Hours = $Hours; HasDays = $PSBoundParameters.ContainsKey("Days"); HasComparisonDays = $PSBoundParameters.ContainsKey("ComparisonDays"); ComparisonDays = $ComparisonDays; NoComparison = [bool]$NoComparison; TlsReport = [bool]$TlsReport }
    if ($NoComparison) {
        return [pscustomobject]@{
            Current = $global:NspFixtureReport.Current; Comparison = $null
            TopSpammers = $global:NspFixtureReport.TopSpammers; GeneratedAtUtc = $global:NspFixtureReport.GeneratedAtUtc
        }
    }
    return $global:NspFixtureReport
}
function Write-NspReportProgress { param($Status, $Stopwatch) }
'@
    [IO.File]::WriteAllText((Join-Path $entryFixtureRoot "ReportOData.ps1"), $stub, [Text.UTF8Encoding]::new($true))
    function Write-Progress {
        param($Id, $Activity, [switch] $Completed)
        if ($Id -eq 42 -and $Completed) { $global:NspFixtureCompleted++ }
    }
    $global:NspFixtureReport = $data
    $global:NspFixtureFail = $false
    $env:NSP_API_KEY = "fixture"
    Add-Type -AssemblyName System.Drawing
    $logoFiles = @()
    foreach ($extension in @("png", "jpg", "jpeg")) {
        $logoPath = Join-Path $entryFixtureRoot "custom.$extension"
        $bitmap = [Drawing.Bitmap]::new(40, 400)
        try {
            $format = if ($extension -eq "png") { [Drawing.Imaging.ImageFormat]::Png } else { [Drawing.Imaging.ImageFormat]::Jpeg }
            $bitmap.Save($logoPath, $format)
        }
        finally { $bitmap.Dispose() }
        $logoFiles += $logoPath
    }
    $svgPath = Join-Path $entryFixtureRoot "custom.svg"
    [IO.File]::WriteAllText($svgPath, '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 400 40"><rect width="400" height="40" fill="blue"/></svg>')
    $logoFiles += $svgPath
    foreach ($invalid in @(
        @{ Name = "missing.png"; Content = $null },
        @{ Name = "invalid.png"; Content = "not an image" },
        @{ Name = "invalid.svg"; Content = "<html/>" },
        @{ Name = "invalid.gif"; Content = "not supported" },
        @{ Name = "dtd.svg"; Content = '<!DOCTYPE svg [<!ENTITY x "test">]><svg xmlns="http://www.w3.org/2000/svg">&x;</svg>' }
    )) {
        $invalidPath = Join-Path $entryFixtureRoot $invalid.Name
        if ($null -ne $invalid.Content) { [IO.File]::WriteAllText($invalidPath, $invalid.Content) }
        $failed = $false
        try { Get-NspCustomLogo $invalidPath | Out-Null }
        catch { $failed = $true }
        Assert-True $failed "Invalid or missing logo $($invalid.Name) must fail explicitly."
    }
    foreach ($design in @("NSP-dark", "NSP-light", "NSP-Classic")) {
        $global:NspFixtureCompleted = 0
        $output = Join-Path $entryFixtureRoot "$design.html"
        $arguments = @{ ODataBaseUrl = "https://example.invalid"; NoSend = $true; ReportType = "HTML"; OutputPath = $output }
        if ($design -ne "NSP-dark") { $arguments.Template = $design }
        & (Join-Path $entryFixtureRoot "Get-PermanentlyBlocked.ps1") @arguments
        $html = [IO.File]::ReadAllText($output)
        Assert-True ($global:NspFixtureCompleted -eq 1) "$design must complete the progress indicator after NoSend."
        Assert-True (-not $html.Contains("{{") -and $html.Contains("Sandbox-Analyse")) "$design must render a complete report."
        Assert-True ($html.Contains("WasReceivedFromRelayServer = false")) "$design must describe the inbound-only report scope."
        Assert-True ([Net.WebUtility]::HtmlDecode($html).Contains("2026-11-13 bis einschließlich 2026-11-26 (deutsche Ortszeit)") -and
            [Net.WebUtility]::HtmlDecode($html).Contains("2026-11-27 02:00:00 MEZ")) "$design must render German calendar days and local generation time."
        Assert-True ($html.Contains("<title>NoSpamProxy Inbound Analyse</title>") -and $html.Contains("<h1>NoSpamProxy Inbound Analyse</h1>")) "$design must use the default report name in the page title and heading."
        Assert-True (-not $html.Contains("Blockierungen gesamt")) "$design must not show the removed block total."
        Assert-True (-not $global:NspFixtureArguments.TlsReport -and -not ($html -match 'tls-incoming|tls-outgoing|BEGIN_TLS_REPORT|END_TLS_REPORT')) "$design must omit TLS panels and navigation by default."
        if ($design -eq "NSP-Classic") {
            Assert-True ($html.Contains('<table class="metrics" role="presentation">')) "Classic selection must use the original layout."
        }
        else {
            Assert-True ($html.Contains($design)) "$design selection must use the matching template."
        }
        $defaultLogo = Get-NspEmbeddedLogo $html
        foreach ($logoPath in $logoFiles) {
            $arguments.Logo = $logoPath
            & (Join-Path $entryFixtureRoot "Get-PermanentlyBlocked.ps1") @arguments
            $customHtml = [IO.File]::ReadAllText($output)
            $uri = Get-NspCustomLogo $logoPath
            Assert-True ($customHtml.Contains($uri) -and -not $customHtml.Contains($defaultLogo.DataUri) -and
                $customHtml.Contains("object-fit:contain") -and $customHtml.Contains("nsp-custom-logo")) "$design must replace and embed the custom logo within a constrained image box."
        }
        $arguments.Remove("Logo")
        $arguments.Days = 7
        $arguments.ComparisonDays = 30
        $arguments.tlsReport = $true
        $arguments.ReportName = "Sonderbericht <intern> {{REPORT_CONTENT}}"
        & (Join-Path $entryFixtureRoot "Get-PermanentlyBlocked.ps1") @arguments
        $html = [IO.File]::ReadAllText($output)
        $safeName = "Sonderbericht &lt;intern&gt; &#123;&#123;REPORT_CONTENT&#125;&#125;"
        Assert-True ($html.Contains("<title>$safeName</title>") -and $html.Contains("<h1>$safeName</h1>")) "$design must preserve and HTML-encode custom names, including template placeholders."
        Assert-True ($global:NspFixtureArguments.Days -eq 7 -and $global:NspFixtureArguments.ComparisonDays -eq 30 -and -not $global:NspFixtureArguments.NoComparison -and $global:NspFixtureArguments.TlsReport) "$design must pass the selected comparison length and TLS option."
        Assert-True ($html.Contains("TLS beim Empfang") -and $html.Contains("TLS bei erfolgreicher Zustellung") -and $html.Contains("TLS_OLD") -and -not ($html -match 'BEGIN_TLS_REPORT|END_TLS_REPORT')) "$design must show TLS data from both periods."
        if ($design -eq "NSP-dark") {
            Assert-True ($html.Contains('href="#tls-incoming"') -and $html.Contains('href="#tls-outgoing"')) "Dark navigation must link to the enabled TLS panels."
        }
        $arguments.Remove("ReportName")
        $arguments.Remove("ComparisonDays")
        $arguments.NoComparison = $true
        & (Join-Path $entryFixtureRoot "Get-PermanentlyBlocked.ps1") @arguments
        $html = [IO.File]::ReadAllText($output)
        $decodedHtml = [Net.WebUtility]::HtmlDecode($html)
        Assert-True ($global:NspFixtureArguments.NoComparison) "$design must disable comparison data retrieval."
        Assert-True (-not ($decodedHtml -match 'Vergleich|Differenz|Änderung|Veränderung|\{\{|BEGIN_COMPARISON|END_COMPARISON')) "$design must not show comparison content or unresolved markers."
        Assert-True ($html.Contains("Nachrichtentracks") -and $html.Contains(">150<") -and $html.Contains("application/pdf") -and $html.Contains("Sandbox-Analyse") -and $html.Contains("TLS beim Empfang") -and $html.Contains("TLS bei erfolgreicher Zustellung")) "$design must retain current KPIs, TLS, MIME details and report sections."
        Assert-True ($decodedHtml.Contains("TLS 1.2") -and -not $decodedHtml.Contains("TLS_OLD")) "$design must show only current TLS groups without comparison."
        Assert-True ($decodedHtml -match "<td>Alle Anhänge</td><td class='num'>4</td></tr>" -and
            $decodedHtml -match "<td>Anteil an allen Anhängen</td><td class='num'>75,00%</td></tr>") "$design must render current-only counts and percentages."
        $arguments.tlsReport = $false
        & (Join-Path $entryFixtureRoot "Get-PermanentlyBlocked.ps1") @arguments
        $html = [IO.File]::ReadAllText($output)
        Assert-True (-not $global:NspFixtureArguments.TlsReport -and -not ($html -match 'tls-incoming|tls-outgoing|BEGIN_TLS_REPORT|END_TLS_REPORT')) "$design must omit TLS when explicitly disabled without comparison."
        $arguments.Remove("Days")
        $arguments.Remove("NoComparison")
        $arguments.Hours = 6
        $current.StartUtc = [DateTime]::Parse("2026-11-27T06:30:45Z").ToUniversalTime()
        $current.EndUtc = [DateTime]::Parse("2026-11-27T12:30:45Z").ToUniversalTime()
        $previous.StartUtc = [DateTime]::Parse("2026-11-27T00:30:45Z").ToUniversalTime()
        $previous.EndUtc = $current.StartUtc
        & (Join-Path $entryFixtureRoot "Get-PermanentlyBlocked.ps1") @arguments
        $decodedHtml = [Net.WebUtility]::HtmlDecode([IO.File]::ReadAllText($output))
        Assert-True ($global:NspFixtureArguments.Hours -eq 6 -and -not $global:NspFixtureArguments.HasDays -and -not $global:NspFixtureArguments.HasComparisonDays) "$design must forward the hourly mode without implicit day options."
        Assert-True ($decodedHtml.Contains("2026-11-27 07:30:45 MEZ bis vor 2026-11-27 13:30:45 MEZ") -and
            $decodedHtml.Contains("2026-11-27 01:30:45 MEZ bis vor 2026-11-27 07:30:45 MEZ")) "$design must show exact exclusive hourly boundaries in German time for both periods."
        Assert-True (-not ($decodedHtml -match 'Aktuell · UTC|Vergleichszeitraum · UTC|vollständig in UTC')) "$design must not label report times as UTC."
        $current.StartUtc = [DateTime]::Parse("2026-11-13T00:00:00Z").ToUniversalTime()
        $current.EndUtc = [DateTime]::Parse("2026-11-27T00:00:00Z").ToUniversalTime()
        $previous.StartUtc = [DateTime]::Parse("2026-10-30T00:00:00Z").ToUniversalTime()
        $previous.EndUtc = [DateTime]::Parse("2026-11-13T00:00:00Z").ToUniversalTime()
    }
    $global:NspFixtureFail = $true
    $global:NspFixtureCompleted = 0
    $failed = $false
    try {
        & (Join-Path $entryFixtureRoot "Get-PermanentlyBlocked.ps1") -ODataBaseUrl "https://example.invalid" `
            -NoSend -ReportType HTML -OutputPath (Join-Path $entryFixtureRoot "failure.html")
    }
    catch {
        if ($_.Exception.Message -like "*fixture request failed*") { $failed = $true }
        else { throw }
    }
    Assert-True ($failed -and $global:NspFixtureCompleted -eq 1) "Failed report generation must complete the progress indicator and surface the error."
    $failed = $false
    try {
        & (Join-Path $entryFixtureRoot "Get-PermanentlyBlocked.ps1") -ODataBaseUrl "https://example.invalid" `
            -NoSend:$false -SMTPHosts "smtp.example.invalid" -ReportSender "sender@example.invalid" `
            -ReportRecipients "recipient@example.invalid" -ReportSubject "fixture" -ReportType HTML
    }
    catch {
        if ($_.Exception.Message -like "*fixture request failed*") { $failed = $true }
        else { throw }
    }
    Assert-True $failed "Sending with explicit SMTP settings and -NoSend:`$false must reach report data retrieval."
}
finally {
    Remove-Item Function:\Write-Progress -ErrorAction SilentlyContinue
    Remove-Variable NspFixtureReport, NspFixtureFail, NspFixtureCompleted, NspFixtureArguments, NspFixtureODataPath -Scope Global -ErrorAction SilentlyContinue
    if ($null -eq $savedKey) { Remove-Item Env:\NSP_API_KEY -ErrorAction SilentlyContinue }
    else { $env:NSP_API_KEY = $savedKey }
    if (Test-Path -LiteralPath $entryFixtureRoot -PathType Container) {
        Remove-Item -LiteralPath $entryFixtureRoot -Recurse -Force
    }
}

$raw = New-NspReportContent $data -TlsReport
$content = [Net.WebUtility]::HtmlDecode($raw)
foreach ($label in @(
        "Zustellfehler", "Teilweise zugestellt", "Permanent abgewiesen",
        "Zurückgestellt", "Erfolgreich zugestellt", "Zustellung unterdrückt (Duplikate, etc)", "Temporär abgewiesen",
        "Richtlinien / Vorgaben (Policy)", "Spam- oder Malware-Verdacht (SpamOrVirus)",
        "32Guards / RejectPermanent – Ereignisse", "32Guards / RejectTemporarily – Ereignisse",
        "Signatur / Entschlüsselungsfehler", "Malware Prüfung", "CxO Prüfung", "Greylisting",
        "Temporär abgewiesen wegen Inhaltsfilterung", "Inhaltsfilter - Permanent abgewiesen",
        "Inhaltsfilter - Temporär abgewiesen", "Anhänge in Quarantäne",
        "32Guards", "Realtime Blocklist", "Reputationsfilter", "SURBL Filter", "CSA / AV Engine",
        "E-Mails abgewiesen wegen Malware", "Zurückgerufene Nachrichten durch 32Guards Recall",
        "DeepFile-Analysevorgänge", "Nachrichtentracks mit einem Befund", "FutureStatus", "FutureReason"
    )) {
    Assert-True ($content.Contains("<td>$label</td>")) "Expected row missing: $label"
}
foreach ($label in @(
        "Gesamt verarbeitete Nachrichtentracks", "Anhänge: IsQuarantined=false",
        "Anhänge: IsQuarantined=null", "Unklare Analysevorgänge", "<td>DuplicateDrop</td>",
        "Zustellung ausstehend", "<td>DeliveryPending</td>"
    )) {
    Assert-True (-not $content.Contains($label)) "Unexpected row: $label"
}
Assert-True ($content.Contains("<td>FutureAction / RejectPermanent – Ereignisse</td>")) "Unknown action labels must remain visible."
foreach ($comparison in @($previous, $null)) {
    $sectionData = [pscustomobject]@{ Current = $current; Comparison = $comparison; TopSpammers = @() }
    $sections = [Net.WebUtility]::HtmlDecode((New-NspReportContent $sectionData))
    $engine = [regex]::Match($sections, "(?s)<section class='panel' id='engine'>.*?</section>").Value
    $deep = [regex]::Match($sections, "(?s)<section class='panel' id='deepfile'>.*?</section>").Value
    Assert-True ($engine.Contains("<td>ContentFiltering / RejectPermanent – Ereignisse</td><td class='num'>14</td>") -and
        -not $engine.Contains("ContentFiltering / RejectPermanent – eindeutige MailIds") -and
        -not $engine.Contains("ContentFiltering / RejectPermanent – Ereignisse ohne MailId")) "Only the two specified ContentFiltering detail rows must be removed."
    Assert-True ($engine.Contains("FutureAction / RejectPermanent – eindeutige MailIds") -and
        $engine.Contains("FutureAction / RejectPermanent – Ereignisse ohne MailId")) "Other action details must remain visible."
    Assert-True (-not $deep.Contains("Unvollständige / nicht eindeutige Ergebnisse") -and
        -not $deep.Contains("DeepFile-Status: FilesSkipped") -and $deep.Contains("DeepFile-Status: Infected")) "Only the specified DeepFile rows must be removed."
    if ($null -ne $comparison) {
        Assert-True ($deep.Contains("DeepFile-Status: NoMalwareFound")) "Other comparison-only DeepFile statuses must remain visible."
    }
}
Assert-True ($content -match "32Guards / RejectPermanent – Ereignisse</td><td class='num'>7</td><td class='num'>0</td>") "Translated actions must retain their counts."
Assert-True ($content -match "E-Mails abgewiesen wegen Malware</td><td class='num'>12</td><td class='num'>4</td>") "Grouped malware message counts must retain their values."
Assert-True ($content -match "DeepFile-Analysevorgänge</td><td class='num'>6</td>") "DeepFile operations must not be relabeled as file counts."
Assert-True ($content -match "Nachrichtentracks mit einem Befund</td><td class='num'>2</td>") "DeepFile findings must remain track counts."
Assert-True ($content -match "Richtlinien / Vorgaben \(Policy\) – Anteil an blockierten Nachrichten</td><td class='num'>50,00%</td><td class='num'>20,00%</td><td class='num'>150,00%</td><td class='num'>150,00%</td>") "Permanent block reason shares must show relative percent change."
Assert-True ($content.Contains("Häufigste Empfänger dauerhaft blockierter Nachrichten") -and
    -not $content.Contains("dauerhaft oder temporär blockierter Nachrichten")) "Recipient ranking must describe permanent blocks only."
Assert-True (-not $content.Contains("n/a")) "Missing values must be displayed as a dash throughout the report."
Assert-True (-not ($content -match "<h2>[1-9]\. ")) "Report panel headings must not be numbered."
foreach ($id in @("status", "reasons", "filter", "malware", "sandbox", "urls", "recall", "deepfile", "mime")) {
    Assert-True ($raw.Contains("id='$id'")) "Missing navigation target: $id"
}
$tls = [regex]::Match($content, "(?s)<section class='panel' id='tls-incoming'>.*?</section>").Value
Assert-True ($tls -match "TLS 1\.2.*?Aktuell: 3 · Vergleich: 4" -and
    $tls -match "<td>TLS_A</td><td class='num'>2</td><td class='num'>4</td>" -and
    $tls -match "TLS 1\.1.*?Aktuell: 0 · Vergleich: 1") "TLS panels must group both periods by protocol and cipher, including comparison-only groups."
Assert-True ($raw.Contains("TLS_&lt;test&gt;") -and -not $raw.Contains("TLS_<test>")) "TLS labels must be HTML encoded."
Assert-True ($content.Contains("Zustellversuche mit Status Success") -and $content.Contains("keine eindeutig gezählte SMTP-Verbindung")) "TLS sections must explain the actual counting units."
Assert-True (([regex]::Matches($content, "Quell-IP 127\.0\.0\.1")).Count -eq 2 -and
    ([regex]::Matches($content, "ohne angegebene Quell-IP bleiben enthalten")).Count -eq 2) "Both TLS sections must explain the localhost exclusion and missing source addresses."
Assert-True ($tls.Contains("<details class='tls-details'>") -and -not ($tls -match "<details[^>]*\sopen")) "TLS groups must be initially collapsed in HTML."
$emptyTls = New-NspTlsPanel -Title "TLS" -Id "tls" -Current @{} -Previous @{} -ShowComparison $false -Footnote "Test"
Assert-True ($emptyTls.Contains("Keine TLS-Daten im aktuellen Zeitraum.") -and -not $emptyTls.Contains("<details")) "Empty TLS data must be explained without comparison content."

$protocolCurrent = @{
    None = @{ Total = 1; Ciphers = @{ None = 1 } }
    Tls12 = @{ Total = 2; Ciphers = @{ TLS_A = 2 } }
    Tls = @{ Total = 3; Ciphers = @{ TLS_A = 3 } }
    Ssl2 = @{ Total = 4; Ciphers = @{ TLS_A = 4 } }
    "FutureProtocol" = @{ Total = 5; Ciphers = @{ TLS_A = 5 } }
    "(nicht angegeben)" = @{ Total = 6; Ciphers = @{ TLS_A = 6 } }
}
$protocolPrevious = @{
    Tls13 = @{ Total = 7; Ciphers = @{ TLS_A = 7 } }
    Tls11 = @{ Total = 8; Ciphers = @{ TLS_A = 8 } }
    Ssl3 = @{ Total = 9; Ciphers = @{ TLS_A = 9 } }
}
foreach ($panelId in @("tls-incoming", "tls-outgoing")) {
    $panel = New-NspTlsPanel -Title "TLS" -Id $panelId -Current $protocolCurrent -Previous $protocolPrevious -ShowComparison $true -Footnote "Test"
    $groups = @([regex]::Matches($panel, "<summary>([^<]+) <span class='tls-counts'>") | ForEach-Object { $_.Groups[1].Value })
    Assert-True (($groups -join ',') -eq 'TLS 1.3,TLS 1.2,TLS 1.1,TLS 1.0,Ssl3,Ssl2,None,(nicht angegeben),FutureProtocol') "$panelId must order known protocols newest first and retain unknown values after None."
    Assert-True ($panel -match 'TLS 1\.3 <span class=''tls-counts''>Aktuell: 0 · Vergleich: 7' -and
        $panel -match 'TLS 1\.2 <span class=''tls-counts''>Aktuell: 2 · Vergleich: 0') "$panelId must retain counts for current-only and comparison-only protocols."
    $panel = New-NspTlsPanel -Title "TLS" -Id $panelId -Current $protocolCurrent -Previous @{} -ShowComparison $false -Footnote "Test"
    $groups = @([regex]::Matches($panel, "<summary>([^<]+) <span class='tls-counts'>") | ForEach-Object { $_.Groups[1].Value })
    Assert-True (($groups -join ',') -eq 'TLS 1.2,TLS 1.0,Ssl2,None,(nicht angegeben),FutureProtocol') "$panelId must keep protocol ordering without comparison."
}

$sortCurrent = @{ Tls12 = @{ Total = 14; Ciphers = @{
    "TLS_RSA_WITH_AES_256_CBC_SHA" = 8
    "TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384" = 3
    "TLS_RSA_WITH_NULL_SHA" = 2
    "TLS_UNKNOWN" = 1
} } }
$sortPrevious = @{ Tls12 = @{ Total = 5; Ciphers = @{ "TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256" = 5 } } }
$sortPanel = New-NspTlsPanel -Title "TLS" -Id "tls" -Current $sortCurrent -Previous $sortPrevious -ShowComparison $true -Footnote "Test"
$sortRows = @([regex]::Matches($sortPanel, "<tr data-strength='(\d+)' data-count='(\d+)'><td>([^<]+)</td>"))
$sortNames = @($sortRows | ForEach-Object { $_.Groups[3].Value })
Assert-True (($sortNames -join ',') -eq 'TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256,TLS_RSA_WITH_AES_256_CBC_SHA,TLS_RSA_WITH_NULL_SHA,TLS_UNKNOWN') "TLS ciphers must default to strongest first and keep unknown suites last."
Assert-True ($sortRows[1].Groups[2].Value -eq '0' -and $sortRows[2].Groups[2].Value -eq '8') "TLS sort metadata must use the current period, including comparison-only ciphers."
Assert-True ((Get-NspTlsStrengthRank 'TLS_NULL_WITH_NULL_NULL') -lt (Get-NspTlsStrengthRank 'TLS_RSA_WITH_3DES_EDE_CBC_SHA') -and
    (Get-NspTlsStrengthRank 'TLS_DH_anon_WITH_AES_256_GCM_SHA384') -lt (Get-NspTlsStrengthRank 'TLS_RSA_WITH_AES_128_CBC_SHA') -and
    (Get-NspTlsStrengthRank 'TLS_FUTURE_CIPHER') -eq 0) "Null, anonymous and unknown suites must not be ranked as modern authenticated ciphers."
Assert-True ($sortPanel.Contains("value='strength-asc'") -and $sortPanel.Contains("value='count-desc'") -and
    $sortPanel.Contains("value='count-asc'") -and $sortPanel.Contains("hidden")) "Each TLS group must provide optional sorting with a static fallback."

$rows = [System.Text.StringBuilder]::new()
Add-NspPercentTableRow $rows "Other percentage" 30 20
Assert-True ($rows.ToString() -match "<td class='num'>10,00 PP</td><td class='num'>50,00%</td>") "Other percentage differences must remain in percentage points."
$rows.Clear() | Out-Null
Add-NspPercentTableRow $rows "Zero comparison" 30 0 -RelativeDifference
Assert-True ($rows.ToString() -match "<td class='num'>30,00%</td><td class='num'>0,00%</td><td class='num'>-</td><td class='num'>-</td>") "A relative difference from zero must be unavailable."
$rows.Clear() | Out-Null
Add-NspCountTableRow $rows "Missing count" $null 0
Assert-True ($rows.ToString() -match "<td class='num'>-</td><td class='num'>0</td><td class='num'>-</td><td class='num'>-</td>") "Missing counts must not be confused with zero."

$sandbox = [regex]::Match($content, "(?s)<h2>Sandbox-Analyse</h2>.*?</section>").Value
Assert-True ([regex]::Matches($sandbox, "<tr><td>").Count -eq 2) "Sandbox must show two metrics."
Assert-True ($sandbox.Contains("Sind Tracking-Details gelöscht")) "Sandbox results must explain the effect of deleted tracking details."
$mime = [regex]::Match($raw, "(?s)<h2>Häufigste MIME-Typen.*?</section>").Value
Assert-True ([regex]::Matches($mime, "<details class='mime-details'>").Count -eq 2) "MIME types must have independent collapsed details."
Assert-True (-not ($mime -match "<details[^>]*\sopen")) "MIME details must initially be closed."
Assert-True ($mime.Contains("text/&lt;script&gt;") -and -not $mime.Contains("text/<script>")) "MIME labels must be HTML encoded."
Assert-True ($mime.Contains("Aktuell: 3") -and $mime.Contains("Vergleich: 2")) "Collapsed MIME summaries must show both counts."
Assert-True ($mime.Contains("Status der Nachricht: Erfolgreich zugestellt")) "MIME details must use translated status labels."

$mimeCurrent = New-TestPeriod
$mimePrevious = New-TestPeriod
foreach ($i in 1..16) {
    $name = "application/x-test-{0:D2}" -f $i
    $mimeCurrent.AttachmentCounts[$name] = @{ Total = 17 - $i; Status = @{}; Quarantined = 0 }
    $mimePrevious.AttachmentCounts[$name] = @{ Total = 17 - $i; Status = @{}; Quarantined = 0 }
}
$mimePrevious.AttachmentCounts["application/previous-only"] = @{ Total = 100; Status = @{}; Quarantined = 0 }
foreach ($mimeData in @(
        [pscustomobject]@{ Current = $mimeCurrent; Comparison = $mimePrevious; TopSpammers = @() },
        [pscustomobject]@{ Current = $mimeCurrent; Comparison = $null; TopSpammers = @() }
    )) {
    $ranking = [regex]::Match((New-NspReportContent $mimeData), "(?s)<section class='panel' id='mime'>.*?</section>").Value
    Assert-True (([regex]::Matches($ranking, "<details class='mime-details'>")).Count -eq 15 -and
        $ranking.Contains("application/x-test-15") -and -not $ranking.Contains("application/x-test-16") -and
        -not $ranking.Contains("application/previous-only") -and $ranking.Contains("Die 15 häufigsten MIME-Typen")) "MIME ranking must show the top 15 current types, with or without comparison."
}
$fallbackData = [pscustomobject]@{ Current = (New-TestPeriod); Comparison = $mimePrevious; TopSpammers = @() }
$fallback = [regex]::Match((New-NspReportContent $fallbackData), "(?s)<section class='panel' id='mime'>.*?</section>").Value
Assert-True (([regex]::Matches($fallback, "<details class='mime-details'>")).Count -eq 15 -and
    $fallback.Contains("application/previous-only") -and $fallback.Contains("application/x-test-14") -and
    -not $fallback.Contains("application/x-test-15")) "An empty current period must rank the top 15 comparison types."

$previous.MalwareRejectEvidence.InfectedPartCount = 2
$different = [Net.WebUtility]::HtmlDecode((New-NspReportContent $data))
Assert-True ($different.Contains("<td>infizierte Mailteile</td>")) "Different malware measures must not be hidden."
$current.MalwareRejectEvidence.EvidenceComplete = $false
$incomplete = [Net.WebUtility]::HtmlDecode((New-NspReportContent $data))
Assert-True ($incomplete -match "infizierte Mailteile</td><td class='num'>-</td>") "Incomplete malware evidence must be displayed as a dash."

$current.AttachmentCounts = @{}
$previous.AttachmentCounts = @{}
$empty = New-NspReportContent $data
Assert-True ($empty.Contains("Keine Anhangsdaten in diesem Zeitraum.")) "An empty MIME list must be explained."
Assert-True (-not $empty.Contains("<details class='mime-details'>")) "An empty MIME list must not contain details."
$current.FilterCounts = @{}
$noComparisonData = [pscustomobject]@{ Current = $current; Comparison = $null; TopSpammers = @() }
$emptyCurrent = New-NspReportContent $noComparisonData
Assert-True ($emptyCurrent.Contains("<td colspan='2'>Keine Filtertreffer im aktuellen Zeitraum.</td>") -and
    $emptyCurrent.Contains("<td colspan='2'>Keine Anhangsdaten in diesem Zeitraum.</td>")) "Empty current-only tables must use two columns and current-only wording."
Write-Host "Report presentation tests passed."
