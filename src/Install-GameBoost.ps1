#Requires -Version 5.1
<#
.SYNOPSIS
    Reversible per-game single-player DXVK-GPLAsync, DXVK, and OptiScaler installer
    for Steam Deck OLED & LCD running Windows 11 AMD Adrenalin 26.12.1.
.DESCRIPTION
    Pure Windows PowerShell 5.1 helper with zero proprietary binaries bundled in the repo.
    Downloads official upstream releases on demand into a local cache, auto-detects game
    architecture (PE32+ x64 vs PE32 x86), enforces a fail-closed anti-cheat safety guard,
    backs up any pre-existing files, writes Steam Deck OLED-tuned configs, and supports
    clean 1-command rollback via -Action Uninstall.

    SINGLE-PLAYER / OFFLINE TITLES ONLY: never deploy DLL wrappers into online games
    protected by kernel or user-mode anti-cheat.
.EXAMPLE
    .\src\Install-GameBoost.ps1 -GameDir "C:\Games\MySinglePlayerGame" -Action Status
.EXAMPLE
    .\src\Install-GameBoost.ps1 -GameDir "C:\Games\MySinglePlayerGame" -Tool dxvk-gplasync -Api d3d11
.EXAMPLE
    .\src\Install-GameBoost.ps1 -GameDir "C:\Games\MySinglePlayerGame" -Tool optiscaler -ProxyDll dxgi.dll
.EXAMPLE
    .\src\Install-GameBoost.ps1 -GameDir "C:\Games\MySinglePlayerGame" -Action Uninstall
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$GameDir,

    [ValidateSet('dxvk-gplasync', 'dxvk', 'optiscaler')]
    [string]$Tool = 'dxvk-gplasync',

    [ValidateSet('Install', 'Uninstall', 'Status')]
    [string]$Action = 'Install',

    [ValidateSet('Auto', 'x64', 'x86')]
    [string]$Arch = 'Auto',

    [ValidateSet('d3d11', 'd3d9', 'all')]
    [string]$Api = 'd3d11',

    [ValidateSet('dxgi.dll', 'winmm.dll', 'version.dll')]
    [string]$ProxyDll = 'dxgi.dll',

    [string]$CacheDir,

    [string]$LocalArchivePath,

    [switch]$Force,

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ManifestFileName = '.deck-amd-boost-manifest.json'
$script:BackupDirName    = '.deck-amd-boost-backup'
$script:UserAgent        = 'deck-amd-adrenalin/1.2.0'

$script:AntiCheatPatterns = @(
    'EasyAntiCheat*',
    'BattlEye*',
    'BEClient*',
    'BEService*',
    'vgk*',
    'FACEIT*',
    'GameGuard*',
    'XignCode*',
    'Ricochet*',
    'nProtect*',
    'vanguard*',
    'eaanticheat*',
    'EAAntiCheat*',
    'AntiCheatExpert*',
    'ACE-Guard*',
    'BlackCipher*',
    'mhyprot*',
    'HoYoKProtect*',
    'DenuvoAntiCheat*'
)

$script:StopParentNames = @(
    'common',
    'steamapps',
    'epic games',
    'gog games',
    'games',
    'xboxgames',
    'program files',
    'program files (x86)',
    'users',
    'temp',
    'tmp',
    'windows'
)

function Get-BoostRepoRoot {
    $here = $PSScriptRoot
    if ([IO.Path]::GetFileName($here) -ieq 'src') {
        return Split-Path -Parent $here
    }
    return $here
}

function Get-BoostFileSha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToUpperInvariant()
}

function Write-BoostUtf8NoBom {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content
    )
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        $null = New-Item -ItemType Directory -Path $parent -Force
    }
    [IO.File]::WriteAllText($Path, $Content, [Text.UTF8Encoding]::new($false))
}

function Get-PeArchitecture {
    param([Parameter(Mandatory = $true)][string]$ExePath)
    $fs = [IO.File]::OpenRead($ExePath)
    try {
        if ($fs.Length -lt 0x40) { return $null }
        $hdr = New-Object byte[] 0x40
        $null = $fs.Read($hdr, 0, 0x40)
        if ($hdr[0] -ne 0x4D -or $hdr[1] -ne 0x5A) { return $null } # 'MZ'
        $peOff = [BitConverter]::ToInt32($hdr, 0x3C)
        if ($peOff -lt 0 -or ($peOff + 26) -gt $fs.Length) { return $null }
        $null = $fs.Seek($peOff, [IO.SeekOrigin]::Begin)
        $pe = New-Object byte[] 26
        $null = $fs.Read($pe, 0, 26)
        if ($pe[0] -ne 0x50 -or $pe[1] -ne 0x45 -or $pe[2] -ne 0 -or $pe[3] -ne 0) { return $null } # 'PE\0\0'
        $machine = [BitConverter]::ToUInt16($pe, 4)
        $optMagic = [BitConverter]::ToUInt16($pe, 24)
        if ($machine -eq 0x8664 -or $optMagic -eq 0x020B) { return 'x64' }
        if ($machine -eq 0x014C -or $optMagic -eq 0x010B) { return 'x86' }
        return $null
    } finally {
        $fs.Dispose()
    }
}

function Get-GameDirArchitecture {
    param([Parameter(Mandatory = $true)][string]$Directory)
    $allExes = @(Get-ChildItem -LiteralPath $Directory -Filter '*.exe' -File -ErrorAction SilentlyContinue |
        Sort-Object Length -Descending)
    $helperRegex = '(?i)^(unins|uninstall|setup|redist|vc_redist|dxsetup|crashreport|crashhandler|unitycrashhandler|ue4prereq|ueprereq|dotNetFx|cleanup|touchup)'
    $primaryCandidates = @($allExes | Where-Object { $_.Name -notmatch $helperRegex })
    if ($primaryCandidates.Count -eq 0) {
        $primaryCandidates = $allExes
    }
    foreach ($exe in $primaryCandidates) {
        $archFound = Get-PeArchitecture -ExePath $exe.FullName
        if ($archFound) {
            return [ordered]@{
                Arch       = $archFound
                PrimaryExe = $exe.Name
                ExeCount   = $allExes.Count
            }
        }
    }
    return [ordered]@{
        Arch       = $null
        PrimaryExe = $null
        ExeCount   = $allExes.Count
    }
}

function Test-IsSharedRootDirectory {
    param([Parameter(Mandatory = $true)][string]$Path)
    $trimmed = $Path.TrimEnd('\', '/')
    if ($trimmed.Length -le 2 -or $trimmed -match '^[A-Za-z]:$') { return $true }
    $leaf = ([IO.Path]::GetFileName($trimmed)).ToLowerInvariant()
    if ($script:StopParentNames -contains $leaf) { return $true }
    $tempNorm = ([IO.Path]::GetFullPath($env:TEMP)).TrimEnd('\', '/')
    if ([string]::Equals($trimmed, $tempNorm, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $false
}

function Get-ItemsUpToDepth {
    param(
        [Parameter(Mandatory = $true)][string]$RootPath,
        [int]$MaxDepth = 2
    )
    $results = [Collections.Generic.List[IO.FileSystemInfo]]::new()
    $queue = [Collections.Generic.Queue[object]]::new()
    $queue.Enqueue(@{ Path = $RootPath; Depth = 0 })
    while ($queue.Count -gt 0) {
        $cur = $queue.Dequeue()
        $entries = @(Get-ChildItem -LiteralPath $cur.Path -Force -ErrorAction SilentlyContinue)
        foreach ($e in $entries) {
            if ($e.Name -eq $script:BackupDirName) { continue }
            $results.Add($e)
            if ($e.PSIsContainer -and $cur.Depth -lt $MaxDepth) {
                $queue.Enqueue(@{ Path = $e.FullName; Depth = ($cur.Depth + 1) })
            }
        }
    }
    return $results
}

function Find-AntiCheatArtifacts {
    param([Parameter(Mandatory = $true)][string]$Directory)
    $matches = [Collections.Generic.List[string]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

    $scanRoots = [Collections.Generic.List[object]]::new()
    $scanRoots.Add(@{ Path = $Directory; Depth = 2 })

    # Walk up to 3 parent folders unless we hit a shared library / drive root.
    # Scan Depth = 0 only (direct children of each parent) so parent-level anti-cheat
    # folders (e.g. GameRoot\EasyAntiCheat when GameDir is GameRoot\Project\Binaries\Win64)
    # are caught without false-positiving on sibling game directories.
    $curParent = Split-Path -Parent $Directory
    for ($up = 1; $up -le 3; $up++) {
        if (-not $curParent -or (Test-IsSharedRootDirectory -Path $curParent)) { break }
        if (Test-Path -LiteralPath $curParent -PathType Container) {
            $scanRoots.Add(@{ Path = $curParent; Depth = 0 })
        }
        $curParent = Split-Path -Parent $curParent
    }

    foreach ($sr in $scanRoots) {
        $items = Get-ItemsUpToDepth -RootPath $sr.Path -MaxDepth $sr.Depth
        foreach ($item in $items) {
            foreach ($pat in $script:AntiCheatPatterns) {
                if ($item.Name -like $pat) {
                    if ($seen.Add($item.FullName)) {
                        $matches.Add($item.FullName)
                    }
                    break
                }
            }
        }
    }
    return @($matches | Sort-Object)
}

function Parse-SemVerTuple {
    param([Parameter(Mandatory = $true)][string]$Text)
    if ($Text -match 'v?(\d+)\.(\d+)(?:\.(\d+))?(?:-(\d+))?') {
        $maj = [int]$Matches[1]
        $min = [int]$Matches[2]
        $pat = if ($Matches[3]) { [int]$Matches[3] } else { 0 }
        $rev = if ($Matches[4]) { [int]$Matches[4] } else { 0 }
        return ([Int64]$maj * 1000000000L + [Int64]$min * 1000000L + [Int64]$pat * 1000L + [Int64]$rev)
    }
    return [Int64]0
}

function Resolve-UpstreamRelease {
    param([Parameter(Mandatory = $true)][string]$ToolName)
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $headers = @{ 'User-Agent' = $script:UserAgent }

    switch ($ToolName) {
        'dxvk' {
            $apiUrl = 'https://api.github.com/repos/doitsujin/dxvk/releases/latest'
            $rel = Invoke-RestMethod -Uri $apiUrl -Headers $headers -TimeoutSec 30
            $asset = @($rel.assets | Where-Object { $_.name -like '*.tar.gz' } | Select-Object -First 1)
            if (-not $asset) { throw "No .tar.gz asset found in latest doitsujin/dxvk release ($($rel.tag_name))." }
            return [ordered]@{
                Tool        = 'dxvk'
                Version     = [string]$rel.tag_name
                AssetName   = [string]$asset[0].name
                DownloadUrl = [string]$asset[0].browser_download_url
                SourceApi   = $apiUrl
            }
        }
        'dxvk-gplasync' {
            $apiUrl = 'https://gitlab.com/api/v4/projects/Ph42oN%2Fdxvk-gplasync/repository/tree?path=releases&per_page=100'
            $tree = Invoke-RestMethod -Uri $apiUrl -Headers $headers -TimeoutSec 30
            $latest = $null
            $bestScore = [Int64]-1
            foreach ($node in @($tree)) {
                if ($null -eq $node) { continue }
                $nodeName = [string]$node.name
                if ([string]$node.type -eq 'blob' -and $nodeName -like 'dxvk-gplasync-*.tar.gz') {
                    $sc = Parse-SemVerTuple -Text $nodeName
                    if ($sc -gt $bestScore) {
                        $bestScore = $sc
                        $latest = $node
                    }
                }
            }
            if ($null -eq $latest) { throw 'No dxvk-gplasync-*.tar.gz archives found in Ph42oN/dxvk-gplasync releases.' }
            $latestName = [string]$latest.name
            $ver = if ($latestName -match 'dxvk-gplasync-(.+)\.tar\.gz$') { $Matches[1] } else { $latestName }
            return [ordered]@{
                Tool        = 'dxvk-gplasync'
                Version     = [string]$ver
                AssetName   = $latestName
                DownloadUrl = ('https://gitlab.com/Ph42oN/dxvk-gplasync/-/raw/main/releases/{0}' -f $latestName)
                SourceApi   = $apiUrl
            }
        }
        'optiscaler' {
            $apiUrl = 'https://api.github.com/repos/optiscaler/OptiScaler/releases/latest'
            $rel = Invoke-RestMethod -Uri $apiUrl -Headers $headers -TimeoutSec 30
            $candidates = @($rel.assets | Where-Object {
                ($_.name -like '*.zip' -or $_.name -like '*.7z') -and
                $_.name -notlike '*.sha256*' -and $_.name -notlike '*.sig*'
            })
            if ($candidates.Count -eq 0) { throw "No .zip or .7z asset found in latest optiscaler/OptiScaler release ($($rel.tag_name))." }
            # Prefer .zip if available, otherwise .7z
            $chosen = @($candidates | Where-Object { $_.name -like '*.zip' } | Select-Object -First 1)
            if (-not $chosen) { $chosen = @($candidates | Select-Object -First 1) }
            return [ordered]@{
                Tool        = 'optiscaler'
                Version     = [string]$rel.tag_name
                AssetName   = [string]$chosen[0].name
                DownloadUrl = [string]$chosen[0].browser_download_url
                SourceApi   = $apiUrl
            }
        }
        default { throw "Unsupported tool: $ToolName" }
    }
}

function Find-7ZipExecutable {
    $cmd = Get-Command '7z.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($p in @(
        (Join-Path $env:ProgramFiles '7-Zip\7z.exe'),
        (Join-Path ${env:ProgramFiles(x86)} '7-Zip\7z.exe')
    )) {
        if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) { return $p }
    }
    return $null
}

function Invoke-DownloadFile {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Destination
    )
    $parent = Split-Path -Parent $Destination
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        $null = New-Item -ItemType Directory -Path $parent -Force
    }
    $tmp = $Destination + '.part'
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
    try {
        $curl = Get-Command 'curl.exe' -ErrorAction SilentlyContinue
        if ($curl) {
            & $curl.Source '-fL' '--retry' '3' '--connect-timeout' '20' '-A' $script:UserAgent '-o' $tmp $Url
            if ($LASTEXITCODE -ne 0) {
                throw "curl.exe failed with exit code $LASTEXITCODE downloading $Url"
            }
        } else {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest -Uri $Url -OutFile $tmp -Headers @{ 'User-Agent' = $script:UserAgent } -UseBasicParsing -TimeoutSec 120
        }
        if (-not (Test-Path -LiteralPath $tmp -PathType Leaf) -or (Get-Item -LiteralPath $tmp).Length -eq 0) {
            throw "Downloaded archive is empty: $Url"
        }
        if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Force }
        Move-Item -LiteralPath $tmp -Destination $Destination -Force
    } finally {
        if (Test-Path -LiteralPath $tmp) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }
}

function Expand-BoostArchive {
    param(
        [Parameter(Mandatory = $true)][string]$ArchivePath,
        [Parameter(Mandatory = $true)][string]$ExtractDir
    )
    if (Test-Path -LiteralPath $ExtractDir) {
        Remove-Item -LiteralPath $ExtractDir -Recurse -Force
    }
    $null = New-Item -ItemType Directory -Path $ExtractDir -Force

    $lower = $ArchivePath.ToLowerInvariant()
    if ($lower.EndsWith('.tar.gz') -or $lower.EndsWith('.tgz')) {
        $tar = Get-Command 'tar.exe' -ErrorAction SilentlyContinue
        if (-not $tar) { throw 'Built-in tar.exe not found on PATH; cannot extract .tar.gz archive.' }
        & $tar.Source '-xzf' $ArchivePath '-C' $ExtractDir
        if ($LASTEXITCODE -ne 0) { throw "tar.exe failed extracting $ArchivePath (exit $LASTEXITCODE)." }
    } elseif ($lower.EndsWith('.zip')) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory($ArchivePath, $ExtractDir)
    } elseif ($lower.EndsWith('.7z')) {
        $sevenZip = Find-7ZipExecutable
        if ($sevenZip) {
            $null = & $sevenZip 'x' '-y' ("-o{0}" -f $ExtractDir) $ArchivePath
            if ($LASTEXITCODE -ne 0) { throw "7z.exe failed extracting $ArchivePath (exit $LASTEXITCODE)." }
        } else {
            # Windows 11 libarchive tar.exe supports .7z natively
            $tar = Get-Command 'tar.exe' -ErrorAction SilentlyContinue
            if (-not $tar) { throw 'Neither 7z.exe nor tar.exe found; install 7-Zip to extract .7z archives.' }
            & $tar.Source '-xf' $ArchivePath '-C' $ExtractDir
            if ($LASTEXITCODE -ne 0) { throw "tar.exe failed extracting .7z archive $ArchivePath (exit $LASTEXITCODE). Install 7-Zip and retry." }
        }
    } else {
        throw "Unsupported archive format: $ArchivePath"
    }
}

function Get-DxvkDllList {
    param([Parameter(Mandatory = $true)][string]$ApiMode)
    switch ($ApiMode) {
        'd3d11' { return @('d3d11.dll', 'dxgi.dll') }
        'd3d9'  { return @('d3d9.dll') }
        'all'   { return @('d3d9.dll', 'd3d10core.dll', 'd3d11.dll', 'dxgi.dll') }
    }
}

function New-DxvkConfigContent {
    param([Parameter(Mandatory = $true)][string]$ToolName)
    if ($ToolName -eq 'dxvk-gplasync') {
        return @(
            '# Generated by deck-amd-adrenalin Install-GameBoost.ps1 (Steam Deck OLED / Van Gogh RDNA 2)'
            'dxvk.enableAsync = true'
            'dxvk.gplAsyncCache = true'
            'dxvk.enableGraphicsPipelineLibrary = true'
            ''
        ) -join "`n"
    }
    return @(
        '# Generated by deck-amd-adrenalin Install-GameBoost.ps1 (Steam Deck OLED / Van Gogh RDNA 2)'
        'dxvk.enableGraphicsPipelineLibrary = true'
        ''
    ) -join "`n"
}

function New-OptiScalerConfigContent {
    param([string]$TemplateIniPath)
    if ($TemplateIniPath -and (Test-Path -LiteralPath $TemplateIniPath -PathType Leaf)) {
        $text = [IO.File]::ReadAllText($TemplateIniPath, [Text.Encoding]::UTF8)
        # Apply Steam Deck OLED RDNA 2 INT8 defaults cleanly without clobbering upstream sections
        $text = [Regex]::Replace($text, '(?m)^\s*Dx12Upscaler\s*=.*$', 'Dx12Upscaler = auto')
        $text = [Regex]::Replace($text, '(?m)^\s*Fsr4Update\s*=.*$', 'Fsr4Update = true')
        return $text
    }
    return @(
        '; Generated by deck-amd-adrenalin Install-GameBoost.ps1 (Steam Deck OLED / Van Gogh RDNA 2)'
        '[Upscalers]'
        'Dx12Upscaler = auto'
        'Dx11Upscaler = auto'
        'VulkanUpscaler = auto'
        ''
        '[FSR]'
        'Fsr4Update = true'
        'Fsr4ForceEnableInt8 = true'
        ''
        '[Menu]'
        'ShortcutKey = auto'
        ''
    ) -join "`n"
}

# =============================================================================
# Main Execution
# =============================================================================
$resolvedGameDir = [IO.Path]::GetFullPath($GameDir)
if (-not (Test-Path -LiteralPath $resolvedGameDir -PathType Container)) {
    throw "GameDir not found: $resolvedGameDir"
}

if (-not $CacheDir) {
    $CacheDir = Join-Path (Get-BoostRepoRoot) '.work\game-boost-cache'
}
$resolvedCacheDir = [IO.Path]::GetFullPath($CacheDir)

$manifestPath = Join-Path $resolvedGameDir $script:ManifestFileName
$backupDir    = Join-Path $resolvedGameDir $script:BackupDirName

$archInfo = Get-GameDirArchitecture -Directory $resolvedGameDir
$effectiveArch = if ($Arch -eq 'Auto') { $archInfo.Arch } else { $Arch }
$antiCheatHits = @(Find-AntiCheatArtifacts -Directory $resolvedGameDir)
$existingManifest = $null
if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
    $existingManifest = [IO.File]::ReadAllText($manifestPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
}

# -----------------------------------------------------------------------------
# Action: Status
# -----------------------------------------------------------------------------
if ($Action -eq 'Status') {
    Write-Host ''
    Write-Host '=== deck-amd-adrenalin Game Boost Status ===' -ForegroundColor Cyan
    Write-Host ("GameDir       : {0}" -f $resolvedGameDir)
    Write-Host ("Detected Arch : {0} (Primary EXE: {1})" -f $(if ($archInfo.Arch) { $archInfo.Arch } else { 'unknown' }), $(if ($archInfo.PrimaryExe) { $archInfo.PrimaryExe } else { 'none' }))
    if ($antiCheatHits.Count -gt 0) {
        Write-Host ("Anti-Cheat    : DETECTED ({0} artifact(s)) - DO NOT use DLL wrappers!" -f $antiCheatHits.Count) -ForegroundColor Red
        foreach ($h in $antiCheatHits) { Write-Host ("  [!] {0}" -f $h) -ForegroundColor Red }
    } else {
        Write-Host 'Anti-Cheat    : None detected (safe for single-player / offline use)' -ForegroundColor Green
    }
    if ($existingManifest) {
        Write-Host ("Active Boost  : {0} ({1}, {2}) - {3} file(s) deployed" -f $existingManifest.tool, $existingManifest.version, $existingManifest.arch, @($existingManifest.deployed_files).Count) -ForegroundColor Green
    } else {
        Write-Host 'Active Boost  : None'
    }
    Write-Host ''

    return [PSCustomObject][ordered]@{
        action            = 'Status'
        game_dir          = $resolvedGameDir
        detected_arch     = $archInfo.Arch
        primary_exe       = $archInfo.PrimaryExe
        anticheat_blocked = ($antiCheatHits.Count -gt 0)
        anticheat_hits    = $antiCheatHits
        boost_active      = ($null -ne $existingManifest)
        active_manifest   = $existingManifest
    }
}

# -----------------------------------------------------------------------------
# Action: Uninstall
# -----------------------------------------------------------------------------
if ($Action -eq 'Uninstall') {
    if (-not $existingManifest) {
        Write-Host ("No active game-boost manifest found in {0} - nothing to uninstall." -f $resolvedGameDir) -ForegroundColor Yellow
        return [PSCustomObject][ordered]@{
            action         = 'Uninstall'
            game_dir       = $resolvedGameDir
            uninstalled    = $false
            removed_files  = @()
            restored_files = @()
            dry_run        = $DryRun.IsPresent
        }
    }

    $removed = [Collections.Generic.List[string]]::new()
    $restored = [Collections.Generic.List[string]]::new()

    foreach ($df in @($existingManifest.deployed_files)) {
        $fname = [string]$df.name
        $target = Join-Path $resolvedGameDir $fname
        if (Test-Path -LiteralPath $target -PathType Leaf) {
            if (-not $DryRun) {
                Remove-Item -LiteralPath $target -Force
            }
            $removed.Add($fname)
        }
    }

    foreach ($bf in @($existingManifest.backed_up_files)) {
        $fname = [string]$bf.name
        $bakSrc = Join-Path $backupDir $fname
        $dst = Join-Path $resolvedGameDir $fname
        if (Test-Path -LiteralPath $bakSrc -PathType Leaf) {
            if (-not $DryRun) {
                Copy-Item -LiteralPath $bakSrc -Destination $dst -Force
                $restoredSha = Get-BoostFileSha256 -Path $dst
                if ($bf.original_sha256 -and -not [string]::Equals($restoredSha, [string]$bf.original_sha256, [StringComparison]::OrdinalIgnoreCase)) {
                    throw "Restored backup SHA256 mismatch for ${fname}: expected $($bf.original_sha256), got $restoredSha."
                }
            }
            $restored.Add($fname)
        }
    }

    if (-not $DryRun) {
        if (Test-Path -LiteralPath $backupDir) {
            Remove-Item -LiteralPath $backupDir -Recurse -Force
        }
        if (Test-Path -LiteralPath $manifestPath) {
            Remove-Item -LiteralPath $manifestPath -Force
        }
    }

    Write-Host ("{0}Uninstalled {1} ({2}) from {3}: removed {4} file(s), restored {5} original(s)." -f $(if ($DryRun) { '[DryRun] ' } else { '' }), $existingManifest.tool, $existingManifest.version, $resolvedGameDir, $removed.Count, $restored.Count) -ForegroundColor Green

    return [PSCustomObject][ordered]@{
        action         = 'Uninstall'
        game_dir       = $resolvedGameDir
        tool           = [string]$existingManifest.tool
        version        = [string]$existingManifest.version
        uninstalled    = $true
        removed_files  = @($removed)
        restored_files = @($restored)
        dry_run        = $DryRun.IsPresent
    }
}

# -----------------------------------------------------------------------------
# Action: Install
# -----------------------------------------------------------------------------
if ($antiCheatHits.Count -gt 0 -and -not $Force) {
    Write-Host ''
    Write-Host '========================================================================' -ForegroundColor Red
    Write-Host '  BLOCKED BY ANTI-CHEAT SAFETY GUARD (SINGLE-PLAYER / OFFLINE ONLY!)    ' -ForegroundColor Red
    Write-Host '========================================================================' -ForegroundColor Red
    Write-Host 'Detected anti-cheat artifact(s) near GameDir:' -ForegroundColor Red
    foreach ($h in $antiCheatHits) {
        Write-Host ("  [!] {0}" -f $h) -ForegroundColor Red
    }
    Write-Host 'DLL wrappers (DXVK / DXVK-GPLAsync / OptiScaler) MUST ONLY be used in' -ForegroundColor Yellow
    Write-Host 'single-player / offline titles to avoid multiplayer bans or launch blocks.' -ForegroundColor Yellow
    Write-Host 'Pass -Force ONLY if you are certain this title is offline/single-player.' -ForegroundColor Yellow
    Write-Host ''
    throw ("Anti-cheat safety guard blocked installation into '$resolvedGameDir' ($($antiCheatHits.Count) artifact(s) detected). Re-run with -Force only for confirmed offline/single-player use.")
}

if ($existingManifest) {
    throw ("A game-boost installation ($($existingManifest.tool) $($existingManifest.version)) is already active in '$resolvedGameDir'. Run -Action Uninstall first before installing a new boost.")
}

if (-not $effectiveArch) {
    throw "Could not auto-detect PE32/PE32+ architecture in '$resolvedGameDir' (no valid .exe found). Specify -Arch x64 or -Arch x86 explicitly."
}

if ($Tool -eq 'optiscaler' -and $effectiveArch -ne 'x64') {
    throw "OptiScaler only supports 64-bit (x64) games; '$resolvedGameDir' resolved to '$effectiveArch'."
}

$releaseInfo = $null
$archivePath = $null
if ($LocalArchivePath) {
    $archivePath = [IO.Path]::GetFullPath($LocalArchivePath)
    if (-not (Test-Path -LiteralPath $archivePath -PathType Leaf)) {
        throw "LocalArchivePath not found: $archivePath"
    }
    $releaseInfo = [ordered]@{
        Tool        = $Tool
        Version     = 'local'
        AssetName   = [IO.Path]::GetFileName($archivePath)
        DownloadUrl = $null
        SourceApi   = 'local'
    }
} else {
    $releaseInfo = Resolve-UpstreamRelease -ToolName $Tool
    $archivePath = Join-Path $resolvedCacheDir $releaseInfo.AssetName
}

$plannedFiles = @()
if ($Tool -eq 'optiscaler') {
    $plannedFiles = @($ProxyDll, 'OptiScaler.ini', '(+ bundled FidelityFX/XeSS support DLLs from archive)')
} else {
    $plannedFiles = @(Get-DxvkDllList -ApiMode $Api) + @('dxvk.conf')
}

if ($DryRun) {
    Write-Host ''
    Write-Host '=== [DryRun] deck-amd-adrenalin Game Boost Plan ===' -ForegroundColor Cyan
    Write-Host ("GameDir       : {0}" -f $resolvedGameDir)
    Write-Host ("Tool          : {0} ({1})" -f $releaseInfo.Tool, $releaseInfo.Version)
    Write-Host ("Architecture  : {0} (Primary EXE: {1})" -f $effectiveArch, $(if ($archInfo.PrimaryExe) { $archInfo.PrimaryExe } else { 'manual' }))
    Write-Host ("Archive       : {0}" -f $releaseInfo.AssetName)
    if ($releaseInfo.DownloadUrl) { Write-Host ("Download URL  : {0}" -f $releaseInfo.DownloadUrl) }
    Write-Host ("Cache Path    : {0} (cached={1})" -f $archivePath, (Test-Path -LiteralPath $archivePath -PathType Leaf))
    Write-Host ("Anti-Cheat    : {0}" -f $(if ($antiCheatHits.Count -eq 0) { 'Clean (0 hits)' } else { "BYPASSED via -Force ($($antiCheatHits.Count) hits)" }))
    Write-Host ("Planned Files : {0}" -f ($plannedFiles -join ', '))
    Write-Host ''

    return [PSCustomObject][ordered]@{
        action            = 'Install'
        dry_run           = $true
        game_dir          = $resolvedGameDir
        tool              = $releaseInfo.Tool
        version           = $releaseInfo.Version
        arch              = $effectiveArch
        primary_exe       = $archInfo.PrimaryExe
        asset_name        = $releaseInfo.AssetName
        download_url      = $releaseInfo.DownloadUrl
        archive_path      = $archivePath
        anticheat_hits    = $antiCheatHits
        planned_files     = $plannedFiles
    }
}

if (-not (Test-Path -LiteralPath $archivePath -PathType Leaf)) {
    Write-Host ("Downloading {0} ({1})..." -f $releaseInfo.AssetName, $releaseInfo.Version) -ForegroundColor Cyan
    Invoke-DownloadFile -Url $releaseInfo.DownloadUrl -Destination $archivePath
} else {
    Write-Host ("Using cached archive: {0}" -f $archivePath) -ForegroundColor DarkGray
}

$tmpExtract = Join-Path $env:TEMP ('deck-amd-boost-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$deployedRecords = [Collections.Generic.List[object]]::new()
$backupRecords   = [Collections.Generic.List[object]]::new()

try {
    Expand-BoostArchive -ArchivePath $archivePath -ExtractDir $tmpExtract

    $filesToDeploy = [Collections.Generic.List[object]]::new()

    if ($Tool -eq 'dxvk' -or $Tool -eq 'dxvk-gplasync') {
        $subDirName = if ($effectiveArch -eq 'x64') { 'x64' } else { 'x32' }
        $archDir = Get-ChildItem -LiteralPath $tmpExtract -Directory -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ieq $subDirName } |
            Select-Object -First 1
        if (-not $archDir) {
            throw "Extracted $Tool archive does not contain an '$subDirName' directory."
        }
        foreach ($dllName in (Get-DxvkDllList -ApiMode $Api)) {
            $srcDll = Join-Path $archDir.FullName $dllName
            if (-not (Test-Path -LiteralPath $srcDll -PathType Leaf)) {
                throw "Expected DLL '$dllName' missing in extracted $Tool archive ($($archDir.FullName))."
            }
            $filesToDeploy.Add([ordered]@{ Name = $dllName; SourcePath = $srcDll; Content = $null })
        }
        $filesToDeploy.Add([ordered]@{ Name = 'dxvk.conf'; SourcePath = $null; Content = (New-DxvkConfigContent -ToolName $Tool) })
    } else {
        # OptiScaler
        $optiDll = Get-ChildItem -LiteralPath $tmpExtract -File -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ieq 'OptiScaler.dll' } |
            Select-Object -First 1
        if (-not $optiDll) {
            throw 'Extracted OptiScaler archive does not contain OptiScaler.dll.'
        }
        $optiRoot = $optiDll.Directory.FullName
        $filesToDeploy.Add([ordered]@{ Name = $ProxyDll; SourcePath = $optiDll.FullName; Content = $null })

        # Deploy bundled FidelityFX / XeSS / nvapi helper DLLs from the same directory if present
        $supportGlobs = @('amd_fidelityfx*.dll', 'libxess*.dll', 'fakenvapi.dll', 'dlssg_to_fsr3_amd_is_better.dll')
        $seenSupport = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        [void]$seenSupport.Add($ProxyDll)
        foreach ($glob in $supportGlobs) {
            $found = @(Get-ChildItem -LiteralPath $optiRoot -File -Filter $glob -ErrorAction SilentlyContinue)
            foreach ($f in $found) {
                if ($seenSupport.Add($f.Name)) {
                    $filesToDeploy.Add([ordered]@{ Name = $f.Name; SourcePath = $f.FullName; Content = $null })
                }
            }
        }

        $tplIni = Join-Path $optiRoot 'OptiScaler.ini'
        $iniContent = New-OptiScalerConfigContent -TemplateIniPath $tplIni
        $filesToDeploy.Add([ordered]@{ Name = 'OptiScaler.ini'; SourcePath = $null; Content = $iniContent })
    }

    foreach ($item in $filesToDeploy) {
        $dstPath = Join-Path $resolvedGameDir $item.Name
        if (Test-Path -LiteralPath $dstPath -PathType Leaf) {
            if (-not (Test-Path -LiteralPath $backupDir)) {
                $null = New-Item -ItemType Directory -Path $backupDir -Force
            }
            $origSha = Get-BoostFileSha256 -Path $dstPath
            Copy-Item -LiteralPath $dstPath -Destination (Join-Path $backupDir $item.Name) -Force
            $backupRecords.Add([ordered]@{
                name            = $item.Name
                original_sha256 = $origSha
            })
        }

        if ($null -ne $item.SourcePath) {
            Copy-Item -LiteralPath $item.SourcePath -Destination $dstPath -Force
        } else {
            Write-BoostUtf8NoBom -Path $dstPath -Content $item.Content
        }

        $deployedRecords.Add([ordered]@{
            name   = $item.Name
            sha256 = (Get-BoostFileSha256 -Path $dstPath)
        })
    }

    $manifest = [ordered]@{
        schema          = 'deck-amd-adrenalin-game-boost/v1'
        installed_utc   = [DateTime]::UtcNow.ToString('o')
        tool            = $releaseInfo.Tool
        version         = $releaseInfo.Version
        arch            = $effectiveArch
        api             = $(if ($Tool -eq 'optiscaler') { 'optiscaler' } else { $Api })
        proxy_dll       = $(if ($Tool -eq 'optiscaler') { $ProxyDll } else { $null })
        archive_name    = $releaseInfo.AssetName
        archive_sha256  = (Get-BoostFileSha256 -Path $archivePath)
        deployed_files  = @($deployedRecords)
        backed_up_files = @($backupRecords)
    }
    Write-BoostUtf8NoBom -Path $manifestPath -Content (($manifest | ConvertTo-Json -Depth 6) + "`n")

    Write-Host ("Installed {0} ({1}, {2}) into {3}: {4} file(s) deployed, {5} original(s) backed up." -f $releaseInfo.Tool, $releaseInfo.Version, $effectiveArch, $resolvedGameDir, $deployedRecords.Count, $backupRecords.Count) -ForegroundColor Green

    return [PSCustomObject][ordered]@{
        action          = 'Install'
        dry_run         = $false
        game_dir        = $resolvedGameDir
        tool            = $releaseInfo.Tool
        version         = $releaseInfo.Version
        arch            = $effectiveArch
        deployed_files  = @($deployedRecords)
        backed_up_files = @($backupRecords)
        manifest_path   = $manifestPath
    }
} finally {
    if (Test-Path -LiteralPath $tmpExtract) {
        Remove-Item -LiteralPath $tmpExtract -Recurse -Force -ErrorAction SilentlyContinue
    }
}
