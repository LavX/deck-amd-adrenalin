#requires -Version 5.1
<#
.SYNOPSIS
    Automated repository hygiene gate for LavX/deck-amd-adrenalin.
.DESCRIPTION
    Verifies:
      1. Required top-level & documentation files exist (and LICENSE is full GPL-3.0).
      2. Zero proprietary binaries or key/certificate files exist in the repository tree.
      3. Every PowerShell script (.ps1/.psm1/.psd1) parses with 0 errors under PS 5.1 AST.
      4. Every JSON file parses cleanly via ConvertFrom-Json.
      5. Zero personal paths, local machine identifiers, or hardcoded signing secrets appear
         in tracked text files.
#>
[CmdletBinding()]
param(
    [Parameter()]
    [string]$RepoRoot = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $scriptDir = if (-not [string]::IsNullOrWhiteSpace($PSScriptRoot)) {
        $PSScriptRoot
    } elseif ($MyInvocation.MyCommand.Path) {
        Split-Path -Parent $MyInvocation.MyCommand.Path
    } else {
        (Get-Location).Path
    }
    $RepoRoot = Split-Path -Parent $scriptDir
}

$resolvedRoot = (Resolve-Path -LiteralPath $RepoRoot).Path
$failures = New-Object System.Collections.Generic.List[string]

function Add-Failure {
    param([string]$Message)
    $script:failures.Add($Message) | Out-Null
    Write-Host "[FAIL] $Message" -ForegroundColor Red
}

function Write-Pass {
    param([string]$Message)
    Write-Host "[PASS] $Message" -ForegroundColor Green
}

function Get-RelativePath {
    param(
        [string]$BasePath,
        [string]$TargetPath
    )
    $base = $BasePath.TrimEnd('\', '/') + '\'
    if ($TargetPath.StartsWith($base, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $TargetPath.Substring($base.Length).Replace('\', '/')
    }
    return $TargetPath.Replace('\', '/')
}

function Test-IsExcludedDir {
    param([string]$RelativePath)
    $parts = $RelativePath.Split('/')
    foreach ($part in $parts) {
        if ($part -in @('.git', '.work', '.tools')) {
            return $true
        }
    }
    return $false
}

Write-Host "=== deck-amd-adrenalin Repository Hygiene Check ===" -ForegroundColor Cyan
Write-Host "RepoRoot: $resolvedRoot"

# Collect all non-excluded files once
$allFiles = @(Get-ChildItem -LiteralPath $resolvedRoot -Recurse -File -Force | Where-Object {
    $rel = Get-RelativePath -BasePath $resolvedRoot -TargetPath $_.FullName
    -not (Test-IsExcludedDir -RelativePath $rel)
})

# ---------------------------------------------------------------------------
# 1. Required files check (+ full GPL-3.0 verification)
# ---------------------------------------------------------------------------
$requiredFiles = @(
    'LICENSE',
    '.gitignore',
    'README.md',
    'CHANGELOG.md',
    'CONTRIBUTING.md',
    'SECURITY.md',
    'Invoke-DeckAmd.ps1',
    'src/Patch-VanGoghCompute.ps1',
    'src/Sync-Sidecars.ps1',
    'src/Set-WuDriverLock.ps1',
    'src/Set-PerformanceProfile.ps1',
    'src/Install-GameBoost.ps1',
    'recipes/26.12.1.json',
    'docs/ARCHITECTURE.md',
    'docs/FEATURES.md',
    'docs/TROUBLESHOOTING.md',
    '.github/workflows/ci.yml',
    '.github/workflows/release-driver.yml',
    'tests/Test-RepoHygiene.ps1',
    'tests/Test-PatcherUnit.ps1'
)

$missingCount = 0
foreach ($relReq in $requiredFiles) {
    $fullReq = Join-Path $resolvedRoot ($relReq.Replace('/', '\'))
    if (-not (Test-Path -LiteralPath $fullReq -PathType Leaf)) {
        Add-Failure "Required file missing: $relReq"
        $missingCount++
    }
}

$licensePath = Join-Path $resolvedRoot 'LICENSE'
if (Test-Path -LiteralPath $licensePath -PathType Leaf) {
    $licenseInfo = Get-Item -LiteralPath $licensePath
    $licenseText = [System.IO.File]::ReadAllText($licensePath)
    if ($licenseInfo.Length -lt 30000 -or $licenseText -notmatch 'GNU GENERAL PUBLIC LICENSE' -or $licenseText -notmatch 'Version 3, 29 June 2007') {
        Add-Failure "LICENSE does not appear to be the complete verbatim GPL-3.0 text (Length=$($licenseInfo.Length))."
        $missingCount++
    }
}

if ($missingCount -eq 0) {
    Write-Pass "All $($requiredFiles.Count) required repository files present and LICENSE is full GPL-3.0."
}

# ---------------------------------------------------------------------------
# 2. Zero proprietary binaries / key material check
# ---------------------------------------------------------------------------
$forbiddenExtensions = @(
    '.exe', '.msi', '.cab', '.sys', '.dll', '.cat',
    '.pfx', '.p12', '.cer', '.crt', '.pvk', '.snk', '.key',
    '.nupkg', '.zip', '.7z', '.etl', '.dmp'
)

$binaryHits = 0
foreach ($file in $allFiles) {
    $ext = $file.Extension.ToLowerInvariant()
    if ($forbiddenExtensions -contains $ext) {
        $rel = Get-RelativePath -BasePath $resolvedRoot -TargetPath $file.FullName
        Add-Failure "Forbidden binary/key artifact present in repo: $rel"
        $binaryHits++
    }
}
if ($binaryHits -eq 0) {
    Write-Pass "Zero proprietary binaries, catalogs, or key/certificate files in repository tree."
}

# ---------------------------------------------------------------------------
# 3. PowerShell 5.1 AST parse check for all .ps1 / .psm1 / .psd1 files
# ---------------------------------------------------------------------------
$psFiles = @($allFiles | Where-Object { $_.Extension.ToLowerInvariant() -in @('.ps1', '.psm1', '.psd1') })
$astErrors = 0
foreach ($psFile in $psFiles) {
    $rel = Get-RelativePath -BasePath $resolvedRoot -TargetPath $psFile.FullName
    $tokens = $null
    $parseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($psFile.FullName, [ref]$tokens, [ref]$parseErrors)
    if ($null -ne $parseErrors -and $parseErrors.Count -gt 0) {
        foreach ($err in $parseErrors) {
            Add-Failure "PS5.1 AST parse error in ${rel}:$($err.Extent.StartLineNumber): $($err.Message)"
        }
        $astErrors += $parseErrors.Count
    }
}
if ($astErrors -eq 0) {
    Write-Pass "PowerShell 5.1 AST parse succeeded with 0 errors across $($psFiles.Count) script(s)."
}

# ---------------------------------------------------------------------------
# 4. JSON syntax validation for all .json files
# ---------------------------------------------------------------------------
$jsonFiles = @($allFiles | Where-Object { $_.Extension.ToLowerInvariant() -eq '.json' })
$jsonErrors = 0
foreach ($jf in $jsonFiles) {
    $rel = Get-RelativePath -BasePath $resolvedRoot -TargetPath $jf.FullName
    try {
        $raw = [System.IO.File]::ReadAllText($jf.FullName)
        if ([string]::IsNullOrWhiteSpace($raw)) {
            throw 'File is empty.'
        }
        $null = $raw | ConvertFrom-Json
    } catch {
        Add-Failure "Invalid JSON in ${rel}: $($_.Exception.Message)"
        $jsonErrors++
    }
}
if ($jsonErrors -eq 0) {
    Write-Pass "JSON validation succeeded across $($jsonFiles.Count) file(s)."
}

# ---------------------------------------------------------------------------
# 5. Personal path / machine-specific identifier / secret leak scan
# ---------------------------------------------------------------------------
# Constructed dynamically so this script does not contain raw sensitive literals.
$forbiddenPatterns = @(
    @{ Name = 'Personal Documents path'; Pattern = ('lavx' + '\Documents'); AllowIn = @() },
    @{ Name = 'Personal Windows profile'; Pattern = ('C:\Users\' + 'lavx'); AllowIn = @() },
    @{ Name = 'Local staging drive path'; Pattern = ('F:\' + 'DeckAmd'); AllowIn = @() },
    @{ Name = 'Local test cert thumbprint'; Pattern = ('ABFD' + 'F2CB'); AllowIn = @() },
    @{ Name = 'Local PFX filename'; Pattern = ('Driver' + 'Cert.pfx'); AllowIn = @() },
    @{ Name = 'Local password file'; Pattern = ('pass' + 'word.txt'); AllowIn = @('.gitignore') },
    @{ Name = 'Legacy experimental INF'; Pattern = ('steamdeck' + '21043'); AllowIn = @() },
    @{ Name = 'OEM ASUS INF reference'; Pattern = ('u020' + '2038'); AllowIn = @() }
)

$textExtensions = @('.ps1', '.psm1', '.psd1', '.md', '.txt', '.json', '.yml', '.yaml', '.inf', '.cmd', '.bat', '.sh', '')
$leakHits = 0

foreach ($file in $allFiles) {
    $rel = Get-RelativePath -BasePath $resolvedRoot -TargetPath $file.FullName
    $ext = $file.Extension.ToLowerInvariant()
    if ($textExtensions -notcontains $ext) {
        continue
    }
    $content = [System.IO.File]::ReadAllText($file.FullName)
    foreach ($rule in $forbiddenPatterns) {
        if ($rule.AllowIn -contains $rel) {
            continue
        }
        if ($content.IndexOf($rule.Pattern, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
            Add-Failure "Forbidden identifier ($($rule.Name)) found in $rel"
            $leakHits++
        }
    }
}

if ($leakHits -eq 0) {
    Write-Pass "Zero personal paths, local identifiers, or signing secrets detected across $($allFiles.Count) file(s)."
}

# ---------------------------------------------------------------------------
# Final verdict
# ---------------------------------------------------------------------------
Write-Host ""
if ($failures.Count -gt 0) {
    Write-Host "RESULT: FAILED ($($failures.Count) issue(s) found)." -ForegroundColor Red
    exit 1
}

Write-Host "RESULT: PASSED (all repository hygiene checks clean)." -ForegroundColor Green
exit 0
