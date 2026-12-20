#Requires -Version 5.1
<#
.SYNOPSIS
    Discovers and verifies the latest official AMD Software: Adrenalin Edition WHQL
    Windows 11 RDNA 1/2/3/4 installer for Steam Deck OLED CI release automation.
.DESCRIPTION
    Pure Windows PowerShell 5.1 script using built-in curl.exe (zero external dependencies).
    - When -Version is 'auto', probes recent official AMD Adrenalin YY.M.N releases in
      reverse-chronological order via HTTP HEAD (with Referer: https://www.amd.com/), falling
      back to AMD's RN-RAD-WIN release-notes HTML pages if AMD alters its installer suffix.
    - When -Version is explicit (e.g. '26.12.1'), checks recipes\<Version>.json if present,
      then probes drivers.amd.com and verifies HTTP 200 + Content-Length > 500 MB.
    - Optionally checks GitHub Releases API (-Repo owner/repo) to report AlreadyReleased,
      and writes GitHub Actions step outputs when -WriteGitHubOutput is specified.
.PARAMETER Version
    'auto' (default) to discover the latest release, or an explicit version such as '26.12.1'.
.PARAMETER Repo
    Optional GitHub repository slug (e.g. 'owner/repo') to check whether tag v<version>
    is already published via the GitHub Releases API (uses $env:GITHUB_TOKEN if present).
.PARAMETER OutJsonPath
    Optional file path to write the UTF-8 JSON discovery result.
.PARAMETER WriteGitHubOutput
    Writes version, tag, installer_url, content_length, already_released, and recipe_path
    key=value pairs to $env:GITHUB_OUTPUT when set.
.EXAMPLE
    .\src\Check-AmdRelease.ps1 -Version auto
.EXAMPLE
    .\src\Check-AmdRelease.ps1 -Version 26.12.1 -Repo owner/deck-amd-adrenalin -WriteGitHubOutput
#>
[CmdletBinding()]
param(
    [string]$Version = 'auto',

    [string]$Repo = '',

    [string]$OutJsonPath = '',

    [switch]$WriteGitHubOutput,

    [int64]$MinContentLength = 524288000
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
$AmdReferer = 'https://www.amd.com/'
$RepoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))

function Get-CurlPath {
    $cmd = Get-Command curl.exe -ErrorAction SilentlyContinue
    if (-not $cmd) {
        throw 'curl.exe was not found on PATH. Windows 10/11 includes curl.exe in System32.'
    }
    return $cmd.Source
}

$script:CurlExe = Get-CurlPath

function Test-AmdInstallerHead {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Url
    )
    $raw = & $script:CurlExe -sI --http1.1 --max-time 15 --retry 1 -A $UserAgent -H "Referer: $AmdReferer" $Url 2>$null
    $status = 0
    $contentLength = [int64]0
    $lastModified = ''
    foreach ($line in $raw) {
        if ($line -match '^HTTP/\S+\s+(\d{3})') {
            $status = [int]$Matches[1]
        } elseif ($line -match '^(?i)Content-Length:\s*(\d+)') {
            $contentLength = [int64]$Matches[1]
        } elseif ($line -match '^(?i)Last-Modified:\s*(.+)$') {
            $lastModified = $Matches[1].Trim()
        }
    }
    return [pscustomobject]@{
        Url           = $Url
        StatusCode    = $status
        ContentLength = $contentLength
        LastModified  = $lastModified
        Valid         = ($status -eq 200 -and $contentLength -ge $MinContentLength)
    }
}

function Find-InstallerUrlFromReleaseNotes {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ReleaseVersion
    )
    $slug = $ReleaseVersion -replace '\.', '-'
    $rnUrl = "https://www.amd.com/en/resources/support-articles/release-notes/RN-RAD-WIN-$slug.html"
    $html = (& $script:CurlExe -sL --http1.1 --max-time 20 -A $UserAgent $rnUrl 2>$null) -join "`n"
    if ([string]::IsNullOrWhiteSpace($html)) {
        return $null
    }
    $matches = [regex]::Matches($html, 'https://drivers\.amd\.com/drivers/whql-amd-software-adrenalin-edition-[^"''\s<>]+\.exe', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $candidates = @()
    foreach ($m in $matches) {
        $u = $m.Value
        if ($u -match 'vega-polaris|polaris-vega|pro-edition') { continue }
        if ($candidates -notcontains $u) { $candidates += $u }
    }
    # Prefer -win11-c.exe (combined RDNA 1/2/3/4), then -win11-a.exe (RDNA 1/2), then any non-b match
    $ordered = @()
    $ordered += @($candidates | Where-Object { $_ -match '-win11-c\.exe$' })
    $ordered += @($candidates | Where-Object { $_ -match '-win11-a\.exe$' })
    $ordered += @($candidates | Where-Object { $_ -notmatch '-win11-[abc]\.exe$' })
    foreach ($u in $ordered) {
        $probe = Test-AmdInstallerHead -Url $u
        if ($probe.Valid) {
            return [pscustomobject]@{
                Probe           = $probe
                ReleaseNotesUrl = $rnUrl
                Source          = 'release-notes-html'
            }
        }
    }
    return $null
}

function Resolve-ExplicitVersion {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Ver
    )
    if ($Ver -notmatch '^\d{2}\.\d{1,2}\.\d{1,2}$') {
        throw "Invalid Adrenalin version format '$Ver'. Expected YY.M.N (e.g. 26.12.1) or 'auto'."
    }
    $slug = $Ver -replace '\.', '-'
    $rnUrl = "https://www.amd.com/en/resources/support-articles/release-notes/RN-RAD-WIN-$slug.html"

    # 1. Check pinned recipe URL first if a matching recipe exists
    $recipeFile = Join-Path $RepoRoot ("recipes\$Ver.json")
    if (Test-Path -LiteralPath $recipeFile -PathType Leaf) {
        $recipeObj = [IO.File]::ReadAllText($recipeFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($recipeObj.installer -and $recipeObj.installer.url) {
            $probe = Test-AmdInstallerHead -Url ([string]$recipeObj.installer.url)
            if ($probe.Valid) {
                return [pscustomobject]@{
                    Version         = $Ver
                    Probe           = $probe
                    ReleaseNotesUrl = if ($recipeObj.release -and $recipeObj.release.release_notes_url) { [string]$recipeObj.release.release_notes_url } else { $rnUrl }
                    DiscoverySource = 'recipe'
                }
            }
        }
    }

    # 2. Direct drivers.amd.com HEAD probes (-win11-c.exe primary, -win11-a.exe fallback)
    $directUrls = @(
        "https://drivers.amd.com/drivers/whql-amd-software-adrenalin-edition-$Ver-win11-c.exe",
        "https://drivers.amd.com/drivers/whql-amd-software-adrenalin-edition-$Ver-win11-a.exe"
    )
    foreach ($u in $directUrls) {
        $probe = Test-AmdInstallerHead -Url $u
        if ($probe.Valid) {
            return [pscustomobject]@{
                Version         = $Ver
                Probe           = $probe
                ReleaseNotesUrl = $rnUrl
                DiscoverySource = 'direct-head'
            }
        }
    }

    # 3. Fallback: scrape official RN-RAD-WIN release-notes page for updated installer filename
    $fromRn = Find-InstallerUrlFromReleaseNotes -ReleaseVersion $Ver
    if ($fromRn) {
        return [pscustomobject]@{
            Version         = $Ver
            Probe           = $fromRn.Probe
            ReleaseNotesUrl = $fromRn.ReleaseNotesUrl
            DiscoverySource = $fromRn.Source
        }
    }

    throw "Could not verify an official AMD Adrenalin $Ver RDNA 1/2 installer on drivers.amd.com (HTTP 200 with Content-Length >= $MinContentLength bytes)."
}

function Resolve-AutoLatestVersion {
    $nowUtc = (Get-Date).ToUniversalTime()
    $candidates = [Collections.Generic.List[string]]::new()

    # Look ahead +1 month (minor .1 only) in case AMD publishes an early next-month release
    $nextMonth = $nowUtc.AddMonths(1)
    $candidates.Add(('{0}.{1}.1' -f ($nextMonth.Year % 100), $nextMonth.Month))

    # Walk backwards 6 months from current UTC month, testing minors 4..1 newest-first
    for ($m = 0; $m -lt 6; $m++) {
        $dt = $nowUtc.AddMonths(-$m)
        $yy = $dt.Year % 100
        $mm = $dt.Month
        foreach ($minor in @(4, 3, 2, 1)) {
            $candidates.Add(('{0}.{1}.{2}' -f $yy, $mm, $minor))
        }
    }

    # Pass 1 (fast): direct HEAD probe on combined -win11-c.exe
    foreach ($ver in $candidates) {
        $u = "https://drivers.amd.com/drivers/whql-amd-software-adrenalin-edition-$ver-win11-c.exe"
        $probe = Test-AmdInstallerHead -Url $u
        if ($probe.Valid) {
            $slug = $ver -replace '\.', '-'
            return [pscustomobject]@{
                Version         = $ver
                Probe           = $probe
                ReleaseNotesUrl = "https://www.amd.com/en/resources/support-articles/release-notes/RN-RAD-WIN-$slug.html"
                DiscoverySource = 'auto-head-combined'
            }
        }
    }

    # Pass 2 (fallback): RDNA 1/2 split -win11-a.exe or RN-RAD-WIN page scraping
    foreach ($ver in $candidates) {
        $u = "https://drivers.amd.com/drivers/whql-amd-software-adrenalin-edition-$ver-win11-a.exe"
        $probe = Test-AmdInstallerHead -Url $u
        if ($probe.Valid) {
            $slug = $ver -replace '\.', '-'
            return [pscustomobject]@{
                Version         = $ver
                Probe           = $probe
                ReleaseNotesUrl = "https://www.amd.com/en/resources/support-articles/release-notes/RN-RAD-WIN-$slug.html"
                DiscoverySource = 'auto-head-rdna12'
            }
        }
        $fromRn = Find-InstallerUrlFromReleaseNotes -ReleaseVersion $ver
        if ($fromRn) {
            return [pscustomobject]@{
                Version         = $ver
                Probe           = $fromRn.Probe
                ReleaseNotesUrl = $fromRn.ReleaseNotesUrl
                DiscoverySource = 'auto-release-notes-html'
            }
        }
    }

    throw "Auto-discovery could not find any verified AMD Adrenalin RDNA 1/2 release across the last 6 months."
}

function Test-GitHubReleaseExists {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoSlug,
        [Parameter(Mandatory = $true)]
        [string]$TagName
    )
    if ($RepoSlug -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') {
        throw "Invalid -Repo format '$RepoSlug'. Expected 'owner/repo'."
    }
    $apiUrl = "https://api.github.com/repos/$RepoSlug/releases/tags/$TagName"
    $curlArgs = @(
        '-sS', '--http1.1', '--max-time', '15',
        '-o', 'NUL',
        '-w', '%{http_code}',
        '-H', 'Accept: application/vnd.github+json',
        '-H', 'X-GitHub-Api-Version: 2022-11-28',
        '-H', 'User-Agent: deck-amd-adrenalin-release-check'
    )
    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_TOKEN)) {
        $curlArgs += @('-H', "Authorization: Bearer $($env:GITHUB_TOKEN)")
    }
    $curlArgs += $apiUrl
    $codeStr = ((& $script:CurlExe @curlArgs) -join '').Trim()
    if ($codeStr -eq '200') { return $true }
    if ($codeStr -eq '404') { return $false }
    throw "GitHub Releases API check failed for $RepoSlug tag $TagName (HTTP $codeStr)."
}

$resolved = if ([string]::Equals($Version.Trim(), 'auto', [StringComparison]::OrdinalIgnoreCase)) {
    Resolve-AutoLatestVersion
} else {
    Resolve-ExplicitVersion -Ver $Version.Trim()
}

$ver = [string]$resolved.Version
$tag = "v$ver"
$recipeCandidate = Join-Path $RepoRoot ("recipes\$ver.json")
$hasRecipe = Test-Path -LiteralPath $recipeCandidate -PathType Leaf
$recipeRelPath = if ($hasRecipe) { "recipes/$ver.json" } else { '' }

$alreadyReleased = $false
if (-not [string]::IsNullOrWhiteSpace($Repo)) {
    $alreadyReleased = Test-GitHubReleaseExists -RepoSlug $Repo.Trim() -TagName $tag
}

$installerUrl = [string]$resolved.Probe.Url
$installerFilename = [IO.Path]::GetFileName(([Uri]$installerUrl).AbsolutePath)

$output = [ordered]@{
    schema             = 'deck-amd-adrenalin-release-check/v1'
    checked_at_utc     = (Get-Date).ToUniversalTime().ToString('o')
    version            = $ver
    tag                = $tag
    installer_filename = $installerFilename
    installer_url      = $installerUrl
    referer            = $AmdReferer
    http_status        = [int]$resolved.Probe.StatusCode
    content_length     = [int64]$resolved.Probe.ContentLength
    last_modified      = [string]$resolved.Probe.LastModified
    release_notes_url  = [string]$resolved.ReleaseNotesUrl
    discovery_source   = [string]$resolved.DiscoverySource
    recipe_exists      = [bool]$hasRecipe
    recipe_path        = $recipeRelPath
    repo               = $Repo.Trim()
    already_released   = [bool]$alreadyReleased
}

if (-not [string]::IsNullOrWhiteSpace($OutJsonPath)) {
    $resolvedOut = [IO.Path]::GetFullPath($OutJsonPath)
    $parent = Split-Path -Parent $resolvedOut
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        $null = New-Item -ItemType Directory -Path $parent -Force
    }
    [IO.File]::WriteAllText($resolvedOut, (($output | ConvertTo-Json -Depth 5) + "`n"), [Text.UTF8Encoding]::new($false))
}

if ($WriteGitHubOutput) {
    if ([string]::IsNullOrWhiteSpace($env:GITHUB_OUTPUT)) {
        throw '-WriteGitHubOutput was specified, but $env:GITHUB_OUTPUT is not set.'
    }
    $ghLines = @(
        "version=$ver",
        "tag=$tag",
        "installer_url=$installerUrl",
        "content_length=$($resolved.Probe.ContentLength)",
        "already_released=$(if ($alreadyReleased) { 'true' } else { 'false' })",
        "recipe_path=$recipeRelPath"
    )
    [IO.File]::AppendAllLines($env:GITHUB_OUTPUT, [string[]]$ghLines, [Text.UTF8Encoding]::new($false))
}

$global:LASTEXITCODE = 0
[PSCustomObject]$output
