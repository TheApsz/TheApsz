[CmdletBinding()]
param(
    [string]$User = 'TheApsz',
    [string]$Token = $env:CONTRIB_TOKEN,
    [int]$Days = 365,
    [string]$OutDir = 'assets',
    [string]$TimeZone = 'UTC',
    [switch]$IncludeForks,
    [switch]$PublicOnly
)

$ErrorActionPreference = 'Stop'
$Inv = [System.Globalization.CultureInfo]::InvariantCulture

$headers = @{
    'Accept'               = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
    'User-Agent'           = 'contrib-graph/1.0'
}
$authenticated = -not [string]::IsNullOrWhiteSpace($Token)
if ($authenticated) {
    $Token = $Token.Trim().Trim('"', "'")
    $authenticated = -not [string]::IsNullOrWhiteSpace($Token)
}
if ($authenticated) {
    $headers['Authorization'] = "Bearer $Token"
} else {
    Write-Warning 'No CONTRIB_TOKEN set. Public repos only, low rate limit.'
}

function Invoke-GitHub {
    param([Parameter(Mandatory)][string]$Uri)
    $attempt = 0
    while ($true) {
        try {
            return Invoke-RestMethod -Uri $Uri -Headers $headers -Method Get -TimeoutSec 60
        } catch {
            $response = $_.Exception.Response
            $status = if ($response) { [int]$response.StatusCode } else { 0 }
            if ($status -eq 401) {
                throw "GitHub rejected CONTRIB_TOKEN with 401 Bad credentials. The PAT is expired, revoked, or was pasted wrong (token length $($Token.Length)). Make a new classic PAT with the 'repo' scope at https://github.com/settings/tokens and update the CONTRIB_TOKEN secret."
            }
            $retryable = $status -eq 403 -or $status -eq 429 -or $status -ge 500
            if ($retryable -and $attempt -lt 3) {
                $attempt++
                $delay = 5 * $attempt
                if ($response -and $response.Headers) {
                    try {
                        $retryAfter = $response.Headers.RetryAfter
                        if ($retryAfter -and $retryAfter.Delta) {
                            $delay = [Math]::Ceiling($retryAfter.Delta.TotalSeconds)
                        }
                    } catch {}
                }
                Write-Warning "GitHub API returned $status, retrying in $delay s"
                Start-Sleep -Seconds $delay
                continue
            }
            throw
        }
    }
}

function Get-Paged {
    param([Parameter(Mandatory)][string]$Uri)
    $results = [System.Collections.Generic.List[object]]::new()
    for ($page = 1; $page -le 100; $page++) {
        $separator = if ($Uri.Contains('?')) { '&' } else { '?' }
        $response = Invoke-GitHub -Uri "$Uri${separator}per_page=100&page=$page"
        if ($null -eq $response) { break }
        $items = @($response)
        if ($items.Count -eq 0) { break }
        foreach ($item in $items) { $results.Add($item) }
        if ($items.Count -lt 100) { break }
    }
    return $results
}

try {
    $tz = [TimeZoneInfo]::FindSystemTimeZoneById($TimeZone)
} catch {
    throw "Unknown time zone '$TimeZone'."
}

if ($authenticated) {
    try {
        $me = Invoke-GitHub -Uri 'https://api.github.com/user'
    } catch {
        if ($env:GITHUB_ACTIONS) { Write-Host "::error::$($_.Exception.Message)" }
        throw
    }
    Write-Host "Authenticated as $($me.login)."
    if ($me.login -ne $User) {
        Write-Warning "Token belongs to '$($me.login)', not '$User'."
    }
}

if ($authenticated) {
    $repoUri = 'https://api.github.com/user/repos?affiliation=owner,collaborator,organization_member&sort=pushed&direction=desc'
} else {
    $repoUri = "https://api.github.com/users/$User/repos?type=owner&sort=pushed&direction=desc"
}

Write-Host 'Fetching repositories...'
$repos = @(Get-Paged -Uri $repoUri | Where-Object {
    -not $_.disabled -and
    ($IncludeForks -or -not $_.fork) -and
    (-not $PublicOnly -or -not $_.private)
})

Write-Host "Found $($repos.Count) repositories."

$now = [DateTimeOffset]::UtcNow
$endDate = [TimeZoneInfo]::ConvertTime($now, $tz).Date
$startDate = $endDate.AddDays(-($Days - 1))
$sinceIso = $now.AddDays(-($Days + 2)).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv)
$untilIso = $now.AddDays(2).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv)

$seen = [System.Collections.Generic.HashSet[string]]::new()
$counts = @{}
$branchCount = 0

foreach ($repo in $repos) {
    Write-Host "  $($repo.full_name)"

    try {
        $branches = @(Get-Paged -Uri "https://api.github.com/repos/$($repo.full_name)/branches")
    } catch {
        $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        if ($status -eq 409) {
            Write-Warning '    empty repository, skipping'
            continue
        }
        throw
    }

    foreach ($branch in $branches) {
        $branchCount++
        $branchQuery = [uri]::EscapeDataString($branch.name)
        $commitUri = "https://api.github.com/repos/$($repo.full_name)/commits?sha=$branchQuery&author=$([uri]::EscapeDataString($User))&since=$sinceIso&until=$untilIso"
        $commits = @(Get-Paged -Uri $commitUri)

        foreach ($commit in $commits) {
            if (-not $commit.sha) { continue }
            if (-not $seen.Add($commit.sha)) { continue }
            $dateText = $commit.commit.author.date
            if (-not $dateText) { continue }

            $date = [DateTimeOffset]::Parse($dateText, $Inv)
            $localDate = [TimeZoneInfo]::ConvertTime($date, $tz).Date
            if ($localDate -lt $startDate -or $localDate -gt $endDate) { continue }

            $key = $localDate.ToString('yyyy-MM-dd', $Inv)
            if ($counts.ContainsKey($key)) {
                $counts[$key]++
            } else {
                $counts[$key] = 1
            }
        }
    }
}

$total = 0
if ($counts.Count -gt 0) {
    $total = [int](($counts.Values | Measure-Object -Sum).Sum)
}
Write-Host "Processed $branchCount branches. Unique commits in range: $total"

$maxCount = 0
if ($counts.Count -gt 0) {
    $maxCount = [int](($counts.Values | Measure-Object -Maximum).Maximum)
}
$stride = [Math]::Max(1, [Math]::Ceiling($maxCount / 4))

function Get-Level {
    param([int]$Count)
    if ($Count -le 0) { return 0 }
    return [int][Math]::Min(4, [Math]::Ceiling($Count / $stride))
}

$cell = 11
$gap = 3
$step = 14
$left = 30
$top = 36
$gridStart = $startDate.AddDays(-([int]$startDate.DayOfWeek))
$totalDays = ($endDate - $gridStart).Days + 1
$weeks = [int][Math]::Ceiling($totalDays / 7)
$width = $left + $weeks * $step + 4
$height = $top + 7 * $step + 24

$palettes = @(
    @{
        File   = 'contrib-graph-light.svg'
        Text   = '#57606a'
        Empty  = '#ebedf0'
        Levels = @('#9be9a8', '#40c463', '#30a14e', '#216e39')
    },
    @{
        File   = 'contrib-graph-dark.svg'
        Text   = '#8b949e'
        Empty  = '#161b22'
        Levels = @('#0e4429', '#006d32', '#26a641', '#39d353')
    }
)

function New-GraphSvg {
    param([hashtable]$Palette)

    $continuous = if ($total -eq 1) { 'commit' } else { 'commits' }
    $summary = "$total $continuous on all branches in the last year"

    $builder = [System.Text.StringBuilder]::new()
    [void]$builder.AppendLine("<svg xmlns=`"http://www.w3.org/2000/svg`" width=`"$width`" height=`"$height`" viewBox=`"0 0 $width $height`" role=`"img`" aria-label=`"$([System.Security.SecurityElement]::Escape($summary))`">")
    [void]$builder.AppendLine("<g font-family=`"-apple-system,BlinkMacSystemFont,Segoe UI,Helvetica,Arial,sans-serif`">")
    [void]$builder.AppendLine("<text x=`"$left`" y=`"14`" font-size=`"12`" fill=`"$($Palette.Text)`">$([System.Security.SecurityElement]::Escape($summary))</text>")

    $lastLabelColumn = -10
    for ($i = 0; $i -lt $totalDays; $i++) {
        $date = $gridStart.AddDays($i)
        if ($date.Day -ne 1) { continue }
        $column = [int][Math]::Floor($i / 7)
        if ($column - $lastLabelColumn -lt 3) { continue }
        $x = [Math]::Min($left + $column * $step, $width - 30)
        [void]$builder.AppendLine("<text x=`"$x`" y=`"30`" font-size=`"10`" fill=`"$($Palette.Text)`">$($date.ToString('MMM', $Inv))</text>")
        $lastLabelColumn = $column
    }

    for ($row = 0; $row -lt 7; $row++) {
        $label = switch ($row) {
            1 { 'Mon' }
            3 { 'Wed' }
            5 { 'Fri' }
            default { $null }
        }
        if (-not $label) { continue }
        $y = $top + $row * $step + 9
        [void]$builder.AppendLine("<text x=`"$($left - 5)`" y=`"$y`" font-size=`"9`" fill=`"$($Palette.Text)`" text-anchor=`"end`">$label</text>")
    }

    for ($i = 0; $i -lt $totalDays; $i++) {
        $date = $gridStart.AddDays($i)
        if ($date -gt $endDate) { break }

        $column = [int][Math]::Floor($i / 7)
        $row = [int]$date.DayOfWeek
        $x = $left + $column * $step
        $y = $top + $row * $step
        $key = $date.ToString('yyyy-MM-dd', $Inv)
        $count = if ($counts.ContainsKey($key)) { [int]$counts[$key] } else { 0 }
        $level = Get-Level -Count $count
        $fill = if ($level -eq 0) { $Palette.Empty } else { $Palette.Levels[$level - 1] }

        $tooltip = if ($count -eq 0) { 'No commits on ' } elseif ($count -eq 1) { '1 commit on ' } else { "$count commits on " }
        $tooltip += $date.ToString('ddd, MMM d, yyyy', $Inv)

        [void]$builder.AppendLine("<rect x=`"$x`" y=`"$y`" width=`"$cell`" height=`"$cell`" rx=`"2`" fill=`"$fill`"><title>$([System.Security.SecurityElement]::Escape($tooltip))</title></rect>")
    }

    $legendY = $top + 7 * $step + 4
    $squaresWidth = 5 * $cell + 4 * $gap
    $moreX = $width - 4
    $squaresX = $moreX - 24 - 6 - $squaresWidth
    $lessX = $squaresX - 6

    [void]$builder.AppendLine("<text x=`"$lessX`" y=`"$($legendY + 10)`" font-size=`"10`" fill=`"$($Palette.Text)`" text-anchor=`"end`">Less</text>")
    for ($level = 0; $level -le 4; $level++) {
        $fill = if ($level -eq 0) { $Palette.Empty } else { $Palette.Levels[$level - 1] }
        $x = $squaresX + $level * $step
        [void]$builder.AppendLine("<rect x=`"$x`" y=`"$legendY`" width=`"$cell`" height=`"$cell`" rx=`"2`" fill=`"$fill`"/>")
    }
    [void]$builder.AppendLine("<text x=`"$moreX`" y=`"$($legendY + 10)`" font-size=`"10`" fill=`"$($Palette.Text)`" text-anchor=`"end`">More</text>")
    [void]$builder.AppendLine('</g>')
    [void]$builder.AppendLine('</svg>')
    return $builder.ToString()
}

if (-not (Test-Path -LiteralPath $OutDir)) {
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
}

foreach ($palette in $palettes) {
    $path = Join-Path $OutDir $palette.File
    Set-Content -LiteralPath $path -Value (New-GraphSvg -Palette $palette) -Encoding utf8NoBOM
    Write-Host "Wrote $path"
}
