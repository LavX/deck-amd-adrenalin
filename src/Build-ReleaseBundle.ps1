#Requires -Version 5.1
<#
.SYNOPSIS
    Builds a self-contained GitHub Release ZIP bundle (prepatched unsigned by default, or
    pre-signed when -PfxPath is supplied) plus SHA256SUMS.txt, patch-receipt.json,
    build-manifest.json, and release-notes.md.
#>
[CmdletBinding()]
param(
    [string]$InstallerPath,
    [string]$ExtractedDir,
    [string]$RecipePath,
    [string]$Version = '',
    [Alias('Mode')]
    [ValidateSet('Auto', 'Recipe', 'Pattern')]
    [string]$PatchMode = 'Auto',
    [string]$WorkDir,
    [string]$OutDir,
    [string]$PfxPath,
    [string]$PfxPassword = '',
    [switch]$SkipSigning,
    [switch]$IncludeUiInstaller,
    [switch]$AutoBootstrap,
    [switch]$ForceRebuild
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Common.ps1')

$repoRoot = Get-DeckRepoRoot
if ([string]::IsNullOrWhiteSpace($WorkDir)) {
    $WorkDir = Join-Path $repoRoot '.work\release-work'
}
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Join-Path $repoRoot '.work\release-out'
}

# Default to unsigned prepatched bundle unless -PfxPath is explicitly supplied (and -SkipSigning is not set)
$doSkipSigning = if ($SkipSigning) { $true } elseif (-not [string]::IsNullOrWhiteSpace($PfxPath)) { $false } else { $true }

$buildScript = Join-Path $PSScriptRoot 'Build-Package.ps1'
Assert-FileLeaf $buildScript 'Build-Package.ps1'

# 1. Build the patched (and optionally signed) Display package
$buildArgs = @{
    WorkDir      = $WorkDir
    PatchMode    = $PatchMode
    Display2Only = (-not [bool]$IncludeUiInstaller)
    SkipSigning  = $doSkipSigning
    AutoBootstrap = [bool]$AutoBootstrap
    ForceRebuild = [bool]$ForceRebuild
}
if (-not [string]::IsNullOrWhiteSpace($RecipePath)) { $buildArgs['RecipePath'] = $RecipePath }
if (-not [string]::IsNullOrWhiteSpace($InstallerPath)) { $buildArgs['InstallerPath'] = $InstallerPath }
if (-not [string]::IsNullOrWhiteSpace($ExtractedDir)) { $buildArgs['ExtractedDir'] = $ExtractedDir }
if (-not [string]::IsNullOrWhiteSpace($PfxPath) -and -not $doSkipSigning) {
    $buildArgs['PfxPath'] = $PfxPath
    $buildArgs['PfxPassword'] = $PfxPassword
}

& $buildScript @buildArgs
if ($LASTEXITCODE -ne 0) { throw "Build-Package.ps1 failed (exit $LASTEXITCODE)." }

$displaySrc = Join-Path $WorkDir $(if ($doSkipSigning) { 'unsigned\Display' } else { 'signed\Display' })
$manifestSrc = Join-Path $displaySrc 'build-manifest.json'
$receiptSrc = Join-Path $displaySrc 'patch-receipt.json'
Assert-FileLeaf $manifestSrc 'Built build-manifest.json'
Assert-FileLeaf $receiptSrc 'Built patch-receipt.json'

$manifestRaw = [IO.File]::ReadAllText($manifestSrc)
$receiptRaw = [IO.File]::ReadAllText($receiptSrc)
$manifest = $manifestRaw | ConvertFrom-Json
$patchReceipt = $receiptRaw | ConvertFrom-Json

# Produce host-agnostic copies of build-manifest.json and patch-receipt.json (zero local drive/user paths)
$pubManifest = $manifestRaw | ConvertFrom-Json
$pubManifest.SignedDisplayRoot = 'Display'
$pubManifest.ExtractedRoot = "Packages\Drivers\Display2\WT6A_INF\$($manifest.PayloadDirName)"

$pubReceipt = $receiptRaw | ConvertFrom-Json
if ($pubReceipt.PSObject.Properties.Name -contains 'recipe_path' -and -not [string]::IsNullOrWhiteSpace([string]$pubReceipt.recipe_path)) {
    $pubReceipt.recipe_path = 'recipes\' + [IO.Path]::GetFileName([string]$pubReceipt.recipe_path)
}
if ($pubReceipt.PSObject.Properties.Name -contains 'source' -and $pubReceipt.source -and ($pubReceipt.source.PSObject.Properties.Name -contains 'path')) {
    $pubReceipt.source.path = "Packages\Drivers\Display2\WT6A_INF\$($manifest.PayloadDirName)\amdkmdag.sys"
}
if ($pubReceipt.PSObject.Properties.Name -contains 'output' -and $pubReceipt.output -and ($pubReceipt.output.PSObject.Properties.Name -contains 'path')) {
    $pubReceipt.output.path = "Display\$($manifest.PayloadDirName)\amdkmdag.sys"
}
$pubManifestJson = $pubManifest | ConvertTo-Json -Depth 6
$pubReceiptJson = $pubReceipt | ConvertTo-Json -Depth 8

$releaseVer = if (-not [string]::IsNullOrWhiteSpace($Version)) { $Version }
              elseif (-not [string]::IsNullOrWhiteSpace([string]$manifest.RadeonSoftwareVersion)) { [string]$manifest.RadeonSoftwareVersion }
              else { 'custom' }

# 2. Stage clean Release ZIP directory
$stageRoot = Join-Path $WorkDir 'bundle-stage'
if (Test-Path -LiteralPath $stageRoot) { Remove-Item -LiteralPath $stageRoot -Recurse -Force }
$stageDisplay = Join-Path $stageRoot 'Display'
$stageTools = Join-Path $stageRoot 'tools'
$stageProbes = Join-Path $stageTools 'probes'
$null = New-Item -ItemType Directory -Path $stageDisplay -Force
$null = New-Item -ItemType Directory -Path $stageProbes -Force

# Stage Display\ contents via same-volume hardlinks (avoids duplicating ~1.2 GB on disk).
# Exclude only ccc2_install.exe (archive-only UI installer); keep all [SourceDisksFiles] members required by Inf2Cat.
# Skip raw root build-manifest.json / patch-receipt.json so we write sanitized portable copies below.
$sameVolStage = ([IO.Path]::GetPathRoot([IO.Path]::GetFullPath($displaySrc)) -ieq [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($stageDisplay)))
$allDisplayFiles = @(Get-ChildItem -LiteralPath $displaySrc -File -Recurse)
foreach ($f in $allDisplayFiles) {
    if (-not $IncludeUiInstaller -and $f.Name -ieq 'ccc2_install.exe') { continue }
    $rel = $f.FullName.Substring($displaySrc.Length).TrimStart('\')
    if ($rel -ieq 'build-manifest.json' -or $rel -ieq 'patch-receipt.json') { continue }
    $dst = Join-Path $stageDisplay $rel
    $parent = Split-Path -Parent $dst
    if (-not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
    if ($sameVolStage) {
        $null = New-Item -ItemType HardLink -Path $dst -Target $f.FullName
    } else {
        Copy-Item -LiteralPath $f.FullName -Destination $dst -Force
    }
}
[IO.File]::WriteAllText((Join-Path $stageDisplay 'build-manifest.json'), $pubManifestJson, [Text.UTF8Encoding]::new($false))
[IO.File]::WriteAllText((Join-Path $stageDisplay 'patch-receipt.json'), $pubReceiptJson, [Text.UTF8Encoding]::new($false))

if ($IncludeUiInstaller) {
    $uiSrc = Join-Path (Join-Path ([string]$manifest.ExtractedRoot) ("Packages\Drivers\Display2\WT6A_INF\$($manifest.PayloadDirName)")) 'ccc2_install.exe'
    if (Test-Path -LiteralPath $uiSrc -PathType Leaf) {
        Copy-Item -LiteralPath $uiSrc -Destination (Join-Path $stageRoot 'ccc2_install.exe') -Force
    }
}

# Copy 1-command installer to root of ZIP + support tools into tools\
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Install-Prepatched.ps1') -Destination (Join-Path $stageRoot 'Install-Prepatched.ps1') -Force
foreach ($toolName in @('Common.ps1', 'Rollback-Driver.ps1', 'Verify-PostBoot.ps1')) {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $toolName) -Destination (Join-Path $stageTools $toolName) -Force
}
foreach ($probeName in @('Probe-GraphicsApi.ps1', 'Probe-Adl2.ps1', 'Probe-VideoCaps.ps1')) {
    $pSrc = Join-Path (Join-Path $PSScriptRoot 'probes') $probeName
    if (Test-Path -LiteralPath $pSrc -PathType Leaf) {
        Copy-Item -LiteralPath $pSrc -Destination (Join-Path $stageProbes $probeName) -Force
    }
}

# Write concise RELEASE-README.txt into root of ZIP
$signModeLabel = if ($doSkipSigning) {
    'UNSIGNED PREPATCHED (signs locally on your Steam Deck with your own per-machine cert)'
} else {
    "PRE-SIGNED (certificate thumbprint $($manifest.SignerThumbprint))"
}
$readmeTxt = @(
    "deck-amd-adrenalin - Steam Deck OLED (Van Gogh / DEV_1435)"
    "AMD Software: Adrenalin Edition $releaseVer ($($manifest.DriverVersion))"
    "Bundle Mode: $signModeLabel"
    "========================================================================"
    ""
    "PREREQUISITES:"
    "  1. Steam Deck OLED running Windows 11 x64."
    "  2. Secure Boot OFF (BIOS) and Test-Signing ON:"
    "       bcdedit /set {current} testsigning on   (then reboot once)"
    "  3. Note: Kernel anti-cheat software that rejects Windows Test-Signing"
    "     (Vanguard, EAC, BattlEye) will not run with Test-Signing enabled."
    ""
    "QUICK INSTALL (Admin PowerShell 5.1 inside this extracted folder):"
    "  1. Preview checks (no system changes):"
    "       powershell -ExecutionPolicy Bypass -File .\Install-Prepatched.ps1 -DryRun"
    "  2. Stage & install driver (auto-signs locally if unsigned):"
    "       powershell -ExecutionPolicy Bypass -File .\Install-Prepatched.ps1"
    "  3. Perform a FULL COLD SHUTDOWN (do NOT click Restart):"
    "       shutdown /s /t 0"
    "     Wait ~10 seconds after power-off, then press Power to boot Windows."
    "  4. Verify post-boot health & feature unlocks (FSR 4.1, Enhanced Sync, AFMF 2.1):"
    "       powershell -ExecutionPolicy Bypass -File .\tools\Verify-PostBoot.ps1 -ManifestPath .\Display\build-manifest.json"
    ""
    "MANUAL ROLLBACK (normal Windows or Windows Safe Mode):"
    "  powershell -ExecutionPolicy Bypass -File .\tools\Rollback-Driver.ps1"
    "  (Zero automatic rollback timers are armed - recovery is always manual.)"
    ""
    "LICENSE & REDISTRIBUTION NOTICE:"
    "  Scripts/tools in this bundle are licensed under GPL-3.0."
    "  AMD driver binaries inside Display\ remain proprietary to Advanced Micro Devices, Inc."
) -join "`r`n"
[IO.File]::WriteAllText((Join-Path $stageRoot 'RELEASE-README.txt'), $readmeTxt + "`r`n", [Text.UTF8Encoding]::new($false))

# 3. Create release ZIP and verify < 1.9 GiB GitHub Release limit
if (-not (Test-Path -LiteralPath $OutDir -PathType Container)) {
    $null = New-Item -ItemType Directory -Path $OutDir -Force
}
$suffix = if ($doSkipSigning) { 'prepatched' } else { 'presigned' }
$zipName = "deck-amd-adrenalin-$releaseVer-oled-$suffix.zip"
$zipPath = Join-Path $OutDir $zipName
if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }

Write-Host "Creating release bundle $zipPath ..." -ForegroundColor Cyan
$sevenZip = Find-SevenZip
if ($sevenZip) {
    Push-Location $stageRoot
    try {
        & $sevenZip a -tzip -mx=5 $zipPath '*'
        if ($LASTEXITCODE -ne 0) { throw "7z.exe zip creation failed ($LASTEXITCODE)." }
    } finally {
        Pop-Location
    }
} else {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::CreateFromDirectory($stageRoot, $zipPath, [IO.Compression.CompressionLevel]::Optimal, $false)
}

Assert-FileLeaf $zipPath 'Release ZIP bundle'
$zipItem = Get-Item -LiteralPath $zipPath
$maxBytes = [Int64]2040109465  # 1.9 GiB safety margin under GitHub's 2 GiB release asset limit
if ($zipItem.Length -ge $maxBytes) {
    throw "Release ZIP size ($($zipItem.Length) bytes) exceeds 1.9 GiB GitHub Release limit!"
}

# 4. Emit sanitized sidecar release metadata: patch-receipt.json, build-manifest.json, SHA256SUMS.txt, release-notes.md
$outReceipt = Join-Path $OutDir 'patch-receipt.json'
$outManifest = Join-Path $OutDir 'build-manifest.json'
[IO.File]::WriteAllText($outReceipt, $pubReceiptJson, [Text.UTF8Encoding]::new($false))
[IO.File]::WriteAllText($outManifest, $pubManifestJson, [Text.UTF8Encoding]::new($false))

$zipSha = Get-FileSha256 $zipPath
$receiptSha = Get-FileSha256 $outReceipt
$manifestSha = Get-FileSha256 $outManifest
$sumsText = @(
    "$zipSha  $zipName"
    "$receiptSha  patch-receipt.json"
    "$manifestSha  build-manifest.json"
) -join "`n"
$sumsPath = Join-Path $OutDir 'SHA256SUMS.txt'
[IO.File]::WriteAllText($sumsPath, $sumsText + "`n", [Text.UTF8Encoding]::new($false))

$kmdSrcSha = if ($patchReceipt.source -and $patchReceipt.source.sha256) { [string]$patchReceipt.source.sha256 } else { 'n/a' }
$kmdOutSha = [string]$manifest.PatchedKmdUnsignedSha256
$patchCount = if ($patchReceipt.patches) { @($patchReceipt.patches).Count } else { 0 }
$zipMB = [Math]::Round($zipItem.Length / 1MB, 1)

$bt = [char]96
$notesLines = @(
    "# AMD Software: Adrenalin Edition $releaseVer for Steam Deck OLED (${bt}$($manifest.DriverVersion)${bt})"
    ""
    "Automated prepatched Windows 11 x64 display driver bundle for the **Steam Deck OLED (${bt}PCI\VEN_1002&DEV_1435${bt}, Van Gogh / Sephiroth)** built from official AMD ${bt}Display2${bt} (${bt}$($manifest.PayloadDirName)${bt})."
    ""
    "## Release Summary"
    "- **Adrenalin Version:** ${bt}${releaseVer}${bt} (${bt}$($manifest.ReleaseVersion)${bt})"
    "- **Driver Version / Date:** ${bt}$($manifest.DriverVersion)${bt} (${bt}$($manifest.DriverDate)${bt})"
    "- **Bundle Mode:** $signModeLabel"
    "- **Archive Size:** ${bt}${zipMB} MB${bt} (${bt}${zipName}${bt})"
    "- **KMD Patches Applied:** ${bt}${patchCount}${bt} surgical sites (AMDGCF bypass, VCE SWIP-12 skip, C6-A Scatter-Gather fix, C6-B Enhanced Sync unlock, Van Gogh identity/TTL/ASIC tables; 0 code caves, 7 false-positive sites untouched)"
    "- **Pristine KMD SHA-256:** ${bt}${kmdSrcSha}${bt}"
    "- **Patched Unsigned KMD SHA-256:** ${bt}${kmdOutSha}${bt}"
    "- **INF Policy Unlocks:** ${bt}KMD_ForceScatterGather=0${bt}, ${bt}KMD_TurboSyncControl=2${bt}, ${bt}EnableUlps=0${bt}, ${bt}UMD\ShaderCache=32 00${bt} (Always On), ${bt}UMD\DXC\AllowDelag=1${bt}, native **FSR 4.1 INT8 MLSR** & **AFMF 2.1**"
    ""
    "## Quick Start (Admin PowerShell 5.1)"
    "1. Ensure **Secure Boot is OFF** and **Test-Signing is ON** (${bt}bcdedit /set {current} testsigning on${bt}, reboot once)."
    "2. Extract ${bt}${zipName}${bt} and run inside the extracted folder:"
    '   ```powershell'
    '   .\Install-Prepatched.ps1'
    '   ```'
    "3. Perform a **FULL COLD SHUTDOWN** (do **not** click Restart):"
    '   ```powershell'
    '   shutdown /s /t 0'
    '   ```'
    "4. Power back on manually and verify:"
    '   ```powershell'
    '   .\tools\Verify-PostBoot.ps1 -ManifestPath .\Display\build-manifest.json'
    '   ```'
    ""
    "## SHA-256 Checksums"
    '```text'
    $sumsText
    '```'
    ""
    "> **Notice:** Test-Signing disables kernel-level anti-cheats that reject test-signed drivers. Scripts are licensed under **GPL-3.0**; AMD driver binaries remain proprietary to Advanced Micro Devices, Inc. Rollback is always manual via ${bt}.\tools\Rollback-Driver.ps1${bt} (works in Safe Mode)."
) -join "`n"
$notesPath = Join-Path $OutDir 'release-notes.md'
[IO.File]::WriteAllText($notesPath, $notesLines + "`n", [Text.UTF8Encoding]::new($false))

Write-Host ''
Write-Host "RELEASE BUNDLE READY: $zipPath ($zipMB MB)" -ForegroundColor Green
Write-Host "  SHA256SUMS  : $sumsPath"
Write-Host "  ReleaseNotes: $notesPath"
[ordered]@{
    ZipPath = $zipPath
    ZipName = $zipName
    ZipBytes = $zipItem.Length
    ZipSha256 = $zipSha
    Signed = (-not $doSkipSigning)
    DriverVersion = [string]$manifest.DriverVersion
    AdrenalinVersion = $releaseVer
    Sha256SumsPath = $sumsPath
    ReleaseNotesPath = $notesPath
    PatchReceiptPath = $outReceipt
    BuildManifestPath = $outManifest
} | ConvertTo-Json -Depth 4
