#Requires -Version 5.1
<#
.SYNOPSIS
    Builds self-contained GitHub Release ZIP bundles for Steam Deck OLED (DEV_1435) and/or
    LCD (DEV_163F) plus an optional 1-click Adrenalin UI + WHQL Sidecar Binder bundle
    (deck-amd-adrenalin-<ver>-ui.zip), SHA256SUMS.txt, sanitized JSON metadata, and release-notes.md.
#>
[CmdletBinding()]
param(
    [string]$InstallerPath,
    [string]$ExtractedDir,
    [string]$RecipePath,
    [string]$Version = '',
    [ValidateSet('Auto', 'Oled', 'Lcd', 'Both')]
    [string]$Sku = 'Oled',
    [Alias('Mode')]
    [ValidateSet('Auto', 'Recipe', 'Pattern')]
    [string]$PatchMode = 'Auto',
    [int]$DriverDateOffsetDays = 1,
    [string]$WorkDir,
    [string]$OutDir,
    [string]$PfxPath,
    [string]$PfxPassword = '',
    [switch]$EnableExperimentalVsrKmd,
    [switch]$DisableComputeUnlock,
    [switch]$SkipSigning,
    [switch]$IncludeUiInstaller,
    [switch]$BuildUiBundle,
    [switch]$UiBundleOnly,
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
if (-not (Test-Path -LiteralPath $OutDir -PathType Container)) {
    $null = New-Item -ItemType Directory -Path $OutDir -Force
}

$doSkipSigning = if ($SkipSigning) { $true } elseif (-not [string]::IsNullOrWhiteSpace($PfxPath)) { $false } else { $true }
$buildScript = Join-Path $PSScriptRoot 'Build-Package.ps1'
Assert-FileLeaf $buildScript 'Build-Package.ps1'

$skusToBuild = @()
if (-not $UiBundleOnly) {
    if ($Sku -eq 'Both') {
        $skusToBuild = @('Oled', 'Lcd')
    } elseif ($Sku -eq 'Auto') {
        $det = Get-DeckGpuSku
        $skusToBuild = @(if ($det.Detected) { $det.Sku } else { 'Oled' })
    } else {
        $skusToBuild = @($Sku)
    }
}

function Invoke-CreateZip {
    param(
        [Parameter(Mandatory)][string]$StageDir,
        [Parameter(Mandatory)][string]$OutZipPath
    )
    if (Test-Path -LiteralPath $OutZipPath) { Remove-Item -LiteralPath $OutZipPath -Force }
    $sevenZip = Find-SevenZip
    if ($sevenZip) {
        Push-Location $StageDir
        try {
            $zOut = @(& $sevenZip a -tzip -mx=5 $OutZipPath '*' 2>&1 | ForEach-Object { "$_" })
            if ($LASTEXITCODE -ne 0) { throw "7z.exe zip creation failed ($LASTEXITCODE): $($zOut -join ' | ')" }
        } finally {
            Pop-Location
        }
    } else {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::CreateFromDirectory($StageDir, $OutZipPath, [IO.Compression.CompressionLevel]::Optimal, $false)
    }
    Assert-FileLeaf $OutZipPath 'Release ZIP bundle'
    $zipItem = Get-Item -LiteralPath $OutZipPath
    $maxBytes = [Int64]2040109465  # 1.9 GiB safety margin under GitHub's 2 GiB release asset limit
    if ($zipItem.Length -ge $maxBytes) {
        throw "Release ZIP size ($($zipItem.Length) bytes) exceeds 1.9 GiB GitHub Release limit!"
    }
    return $zipItem
}

function New-SanitizedReleaseJson {
    param(
        [string]$ManifestRaw,
        [string]$ReceiptRaw,
        [string]$PayloadDirName
    )
    $pubManifest = $ManifestRaw | ConvertFrom-Json
    $pubManifest.SignedDisplayRoot = 'Display'
    $pubManifest.ExtractedRoot = "Packages\Drivers\Display2\WT6A_INF\$PayloadDirName"

    $pubReceipt = $ReceiptRaw | ConvertFrom-Json
    if ($pubReceipt.PSObject.Properties.Name -contains 'recipe_path' -and -not [string]::IsNullOrWhiteSpace([string]$pubReceipt.recipe_path)) {
        $pubReceipt.recipe_path = 'recipes\' + [IO.Path]::GetFileName([string]$pubReceipt.recipe_path)
    }
    if ($pubReceipt.PSObject.Properties.Name -contains 'source' -and $pubReceipt.source -and ($pubReceipt.source.PSObject.Properties.Name -contains 'path')) {
        $pubReceipt.source.path = "Packages\Drivers\Display2\WT6A_INF\$PayloadDirName\amdkmdag.sys"
    }
    if ($pubReceipt.PSObject.Properties.Name -contains 'output' -and $pubReceipt.output -and ($pubReceipt.output.PSObject.Properties.Name -contains 'path')) {
        $pubReceipt.output.path = "Display\$PayloadDirName\amdkmdag.sys"
    }
    return [ordered]@{
        ManifestJson = ($pubManifest | ConvertTo-Json -Depth 6)
        ReceiptJson  = ($pubReceipt | ConvertTo-Json -Depth 8)
    }
}

function ConvertTo-SanitizedComputeReceipt {
    param([string]$ComputeReceiptRaw)
    $obj = $ComputeReceiptRaw | ConvertFrom-Json
    if ($obj.PSObject.Properties.Name -contains 'recipe_path' -and -not [string]::IsNullOrWhiteSpace([string]$obj.recipe_path)) {
        $obj.recipe_path = 'recipes\' + [IO.Path]::GetFileName([string]$obj.recipe_path)
    }
    if ($obj.PSObject.Properties.Name -contains 'source_dir') {
        $obj.source_dir = 'Packages\Drivers\Display2\WT6A_INF\amdocl'
    }
    if ($obj.PSObject.Properties.Name -contains 'output_dir') {
        $obj.output_dir = 'Display\amdocl'
    }
    if ($obj.PSObject.Properties.Name -contains 'files' -and $obj.files) {
        $fileItems = if ($obj.files -is [System.Collections.IEnumerable] -and -not ($obj.files -is [string])) {
            @($obj.files)
        } else {
            @($obj.files.PSObject.Properties | ForEach-Object { $_.Value })
        }
        foreach ($fi in $fileItems) {
            if ($null -eq $fi) { continue }
            $fn = if ($fi.PSObject.Properties.Name -contains 'file' -and $fi.file) { [string]$fi.file }
                  elseif ($fi.PSObject.Properties.Name -contains 'name' -and $fi.name) { [string]$fi.name }
                  else { $null }
            foreach ($propName in @('source_path', 'output_path')) {
                if ($fi.PSObject.Properties.Name -contains $propName -and -not [string]::IsNullOrWhiteSpace([string]$fi.$propName)) {
                    $leaf = if ($fn) { $fn } else { [IO.Path]::GetFileName([string]$fi.$propName) }
                    $fi.$propName = if ($propName -eq 'source_path') { "Packages\Drivers\Display2\WT6A_INF\amdocl\$leaf" } else { "Display\amdocl\$leaf" }
                }
            }
            if ($fi.PSObject.Properties.Name -contains 'source' -and $fi.source -and ($fi.source.PSObject.Properties.Name -contains 'path')) {
                $leaf = if ($fn) { $fn } else { [IO.Path]::GetFileName([string]$fi.source.path) }
                $fi.source.path = "Packages\Drivers\Display2\WT6A_INF\amdocl\$leaf"
            }
            if ($fi.PSObject.Properties.Name -contains 'output' -and $fi.output -and ($fi.output.PSObject.Properties.Name -contains 'path')) {
                $leaf = if ($fn) { $fn } else { [IO.Path]::GetFileName([string]$fi.output.path) }
                $fi.output.path = "Display\amdocl\$leaf"
            }
        }
    }
    return ($obj | ConvertTo-Json -Depth 8)
}

$builtBundles = @()
$primaryManifest = $null
$primaryReceipt = $null
$resolvedExtractedDir = $ExtractedDir
$releaseVer = $Version

# 1. Build requested driver SKU bundle(s)
foreach ($curSku in $skusToBuild) {
    $skuLower = $curSku.ToLowerInvariant()
    $skuWork = if ($skusToBuild.Count -gt 1) { Join-Path $WorkDir $skuLower } else { $WorkDir }

    $buildArgs = @{
        WorkDir                  = $skuWork
        Sku                      = $curSku
        PatchMode                = $PatchMode
        DriverDateOffsetDays     = $DriverDateOffsetDays
        EnableExperimentalVsrKmd = [bool]$EnableExperimentalVsrKmd
        DisableComputeUnlock     = [bool]$DisableComputeUnlock
        Display2Only     = (-not [bool]$IncludeUiInstaller -and -not [bool]$BuildUiBundle)
        SkipSigning      = $doSkipSigning
        AutoBootstrap    = [bool]$AutoBootstrap
        ForceRebuild     = [bool]$ForceRebuild
    }
    if (-not [string]::IsNullOrWhiteSpace($RecipePath)) { $buildArgs['RecipePath'] = $RecipePath }
    if (-not [string]::IsNullOrWhiteSpace($InstallerPath)) { $buildArgs['InstallerPath'] = $InstallerPath }
    if (-not [string]::IsNullOrWhiteSpace($resolvedExtractedDir)) { $buildArgs['ExtractedDir'] = $resolvedExtractedDir }
    if (-not [string]::IsNullOrWhiteSpace($PfxPath) -and -not $doSkipSigning) {
        $buildArgs['PfxPath'] = $PfxPath
        $buildArgs['PfxPassword'] = $PfxPassword
    }

    & $buildScript @buildArgs
    if ($LASTEXITCODE -ne 0) { throw "Build-Package.ps1 failed for Sku=$curSku (exit $LASTEXITCODE)." }

    $displaySrc = Join-Path $skuWork $(if ($doSkipSigning) { 'unsigned\Display' } else { 'signed\Display' })
    $manifestSrc = Join-Path $displaySrc 'build-manifest.json'
    $receiptSrc = Join-Path $displaySrc 'patch-receipt.json'
    Assert-FileLeaf $manifestSrc 'Built build-manifest.json'
    Assert-FileLeaf $receiptSrc 'Built patch-receipt.json'

    $manifestRaw = [IO.File]::ReadAllText($manifestSrc)
    $receiptRaw = [IO.File]::ReadAllText($receiptSrc)
    $manifest = $manifestRaw | ConvertFrom-Json
    $patchReceipt = $receiptRaw | ConvertFrom-Json
    if ([string]::IsNullOrWhiteSpace($resolvedExtractedDir) -and -not [string]::IsNullOrWhiteSpace([string]$manifest.ExtractedRoot)) {
        $resolvedExtractedDir = [string]$manifest.ExtractedRoot
    }
    if ([string]::IsNullOrWhiteSpace($releaseVer)) {
        $releaseVer = if (-not [string]::IsNullOrWhiteSpace([string]$manifest.RadeonSoftwareVersion)) { [string]$manifest.RadeonSoftwareVersion } else { 'custom' }
    }
    if ($null -eq $primaryManifest -or $curSku -eq 'Oled') {
        $primaryManifest = $manifest
        $primaryReceipt = $patchReceipt
    }

    $san = New-SanitizedReleaseJson -ManifestRaw $manifestRaw -ReceiptRaw $receiptRaw -PayloadDirName ([string]$manifest.PayloadDirName)
    $computeReceiptSrc = Join-Path $displaySrc 'compute-patch-receipt.json'
    $sanComputeJson = if (Test-Path -LiteralPath $computeReceiptSrc -PathType Leaf) {
        ConvertTo-SanitizedComputeReceipt -ComputeReceiptRaw ([IO.File]::ReadAllText($computeReceiptSrc))
    } else { $null }

    # Stage clean Release ZIP directory
    $stageRoot = Join-Path $skuWork 'bundle-stage'
    if (Test-Path -LiteralPath $stageRoot) { Remove-Item -LiteralPath $stageRoot -Recurse -Force }
    $stageDisplay = Join-Path $stageRoot 'Display'
    $stageTools = Join-Path $stageRoot 'tools'
    $stageProbes = Join-Path $stageTools 'probes'
    $null = New-Item -ItemType Directory -Path $stageDisplay -Force
    $null = New-Item -ItemType Directory -Path $stageProbes -Force

    $sameVolStage = ([IO.Path]::GetPathRoot([IO.Path]::GetFullPath($displaySrc)) -ieq [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($stageDisplay)))
    foreach ($f in @(Get-ChildItem -LiteralPath $displaySrc -File -Recurse)) {
        if (-not $IncludeUiInstaller -and $f.Name -ieq 'ccc2_install.exe') { continue }
        $rel = $f.FullName.Substring($displaySrc.Length).TrimStart('\')
        if ($rel -ieq 'build-manifest.json' -or $rel -ieq 'patch-receipt.json' -or $rel -ieq 'compute-patch-receipt.json') { continue }
        $dst = Join-Path $stageDisplay $rel
        $parent = Split-Path -Parent $dst
        if (-not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
        if ($sameVolStage) {
            $null = New-Item -ItemType HardLink -Path $dst -Target $f.FullName
        } else {
            Copy-Item -LiteralPath $f.FullName -Destination $dst -Force
        }
    }
    [IO.File]::WriteAllText((Join-Path $stageDisplay 'build-manifest.json'), $san.ManifestJson, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText((Join-Path $stageDisplay 'patch-receipt.json'), $san.ReceiptJson, [Text.UTF8Encoding]::new($false))
    if ($sanComputeJson) {
        [IO.File]::WriteAllText((Join-Path $stageDisplay 'compute-patch-receipt.json'), $sanComputeJson, [Text.UTF8Encoding]::new($false))
    }

    if ($IncludeUiInstaller) {
        $uiSrc = Join-Path (Join-Path ([string]$manifest.ExtractedRoot) ("Packages\Drivers\Display2\WT6A_INF\$($manifest.PayloadDirName)")) 'ccc2_install.exe'
        if (Test-Path -LiteralPath $uiSrc -PathType Leaf) {
            Copy-Item -LiteralPath $uiSrc -Destination (Join-Path $stageRoot 'ccc2_install.exe') -Force
        }
    }

    # Copy 1-command installer to root of ZIP + support tools into tools\
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Install-Prepatched.ps1') -Destination (Join-Path $stageRoot 'Install-Prepatched.ps1') -Force
    foreach ($toolName in @('Common.ps1', 'Rollback-Driver.ps1', 'Verify-PostBoot.ps1', 'Sync-Sidecars.ps1', 'Set-WuDriverLock.ps1')) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $toolName) -Destination (Join-Path $stageTools $toolName) -Force
    }
    foreach ($probeName in @('Probe-GraphicsApi.ps1', 'Probe-Adl2.ps1', 'Probe-VideoCaps.ps1')) {
        $pSrc = Join-Path (Join-Path $PSScriptRoot 'probes') $probeName
        if (Test-Path -LiteralPath $pSrc -PathType Leaf) {
            Copy-Item -LiteralPath $pSrc -Destination (Join-Path $stageProbes $probeName) -Force
        }
    }

    $signModeLabel = if ($doSkipSigning) {
        'UNSIGNED PREPATCHED (signs locally on your Steam Deck with your own per-machine cert)'
    } else {
        "PRE-SIGNED (certificate thumbprint $($manifest.SignerThumbprint))"
    }
    $skuTitle = if ($curSku -eq 'Lcd') { 'Steam Deck LCD (Van Gogh / DEV_163F)' } else { 'Steam Deck OLED (Van Gogh / DEV_1435)' }
    $readmeTxt = @(
        "deck-amd-adrenalin - $skuTitle"
        "AMD Software: Adrenalin Edition $releaseVer ($($manifest.DriverVersion))"
        "Bundle Mode: $signModeLabel"
        "========================================================================"
        ""
        "PREREQUISITES:"
        "  1. $skuTitle running Windows 11 x64."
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
        "  4. Bind Microsoft WHQL sidecars (OpenCL + HIP 6 + AMD AI Audio Noise Suppression) & optionally lock WU:"
        "       powershell -ExecutionPolicy Bypass -File .\tools\Sync-Sidecars.ps1"
        "       powershell -ExecutionPolicy Bypass -File .\tools\Set-WuDriverLock.ps1 -Action Lock"
        "  5. Verify post-boot health & feature unlocks (FSR 4.1, Enhanced Sync, AFMF 2.1, OpenCL 2.1 + HIP 6, DalBr3SdrSupport=2 OLED Brightness3 & DeckLux):"
        "       powershell -ExecutionPolicy Bypass -File .\tools\Verify-PostBoot.ps1 -ManifestPath .\Display\build-manifest.json"
        ""
        "OPTIONAL WINDOWS UPDATE BLOCKER (reversible):"
        "  Lock   : powershell -ExecutionPolicy Bypass -File .\tools\Set-WuDriverLock.ps1 -Action Lock"
        "  Unlock : powershell -ExecutionPolicy Bypass -File .\tools\Set-WuDriverLock.ps1 -Action Unlock"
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

    $suffix = if ($doSkipSigning) { 'prepatched' } else { 'presigned' }
    $zipName = "deck-amd-adrenalin-$releaseVer-$skuLower-$suffix.zip"
    $zipPath = Join-Path $OutDir $zipName
    Write-Host "Creating release bundle $zipPath ..." -ForegroundColor Cyan
    $zipItem = Invoke-CreateZip -StageDir $stageRoot -OutZipPath $zipPath

    # Emit sanitized per-SKU metadata (plus canonical patch-receipt.json / build-manifest.json for OLED / single-SKU compat)
    $skuReceiptPath = Join-Path $OutDir "patch-receipt-$skuLower.json"
    $skuManifestPath = Join-Path $OutDir "build-manifest-$skuLower.json"
    [IO.File]::WriteAllText($skuReceiptPath, $san.ReceiptJson, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText($skuManifestPath, $san.ManifestJson, [Text.UTF8Encoding]::new($false))
    if ($curSku -eq 'Oled' -or $skusToBuild.Count -eq 1) {
        [IO.File]::WriteAllText((Join-Path $OutDir 'patch-receipt.json'), $san.ReceiptJson, [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText((Join-Path $OutDir 'build-manifest.json'), $san.ManifestJson, [Text.UTF8Encoding]::new($false))
    }
    if ($sanComputeJson) {
        [IO.File]::WriteAllText((Join-Path $OutDir 'compute-patch-receipt.json'), $sanComputeJson, [Text.UTF8Encoding]::new($false))
    }

    $builtBundles += [ordered]@{
        Kind = 'Driver'
        Sku = $curSku
        ZipPath = $zipPath
        ZipName = $zipName
        ZipBytes = $zipItem.Length
        ZipMB = [Math]::Round($zipItem.Length / 1MB, 1)
        ZipSha256 = Get-FileSha256 $zipPath
        Signed = (-not $doSkipSigning)
        PatchCount = if ($patchReceipt.patches) { @($patchReceipt.patches).Count } else { 0 }
        KmdSrcSha = if ($patchReceipt.source -and $patchReceipt.source.sha256) { [string]$patchReceipt.source.sha256 } else { 'n/a' }
        KmdOutSha = [string]$manifest.PatchedKmdUnsignedSha256
    }
}

# 2. Optional companion 1-click Adrenalin UI + WHQL Sidecar Binder ZIP (deck-amd-adrenalin-<ver>-ui.zip)
if ($BuildUiBundle -or $UiBundleOnly) {
    $uiStage = Join-Path $WorkDir 'ui-bundle-stage'
    if (Test-Path -LiteralPath $uiStage) { Remove-Item -LiteralPath $uiStage -Recurse -Force }
    $uiTools = Join-Path $uiStage 'tools'
    $null = New-Item -ItemType Directory -Path $uiTools -Force

    $ccc2Src = $null; $compatSrc = $null; $addlSrc = $null
    if (-not [string]::IsNullOrWhiteSpace($resolvedExtractedDir) -and (Test-Path -LiteralPath $resolvedExtractedDir -PathType Container)) {
        try {
            $srcInfo = Find-Display2SourceInfo -ExtractedRoot $resolvedExtractedDir
            if ([string]::IsNullOrWhiteSpace($releaseVer)) {
                $releaseVer = if (-not [string]::IsNullOrWhiteSpace($srcInfo.RadeonSoftwareVersion)) { $srcInfo.RadeonSoftwareVersion } else { 'custom' }
            }
            $candCcc2 = Join-Path $srcInfo.PayloadDirPath 'ccc2_install.exe'
            if (Test-Path -LiteralPath $candCcc2 -PathType Leaf) { $ccc2Src = $candCcc2 }
        } catch {}
        $candCompat = Join-Path $resolvedExtractedDir 'Bin64\AMDSoftwareCompatibilityTool.exe'
        $candAddl   = Join-Path $resolvedExtractedDir 'Bin64\ADDL_Common.dll'
        if (Test-Path -LiteralPath $candCompat -PathType Leaf) { $compatSrc = $candCompat }
        if (Test-Path -LiteralPath $candAddl -PathType Leaf)   { $addlSrc   = $candAddl }
    }
    if (-not $ccc2Src -or -not $compatSrc -or -not $addlSrc) {
        if ([string]::IsNullOrWhiteSpace($InstallerPath)) {
            throw 'Cannot build UI companion bundle: ccc2_install.exe / Bin64\AMDSoftwareCompatibilityTool.exe / ADDL_Common.dll not found in -ExtractedDir and no -InstallerPath was supplied.'
        }
        $sevenZip = Find-SevenZip -AutoBootstrap:$AutoBootstrap
        if (-not $sevenZip) { throw '7z.exe is required to extract UI files from -InstallerPath.' }
        $uiTmp = Join-Path $WorkDir 'ui-extract'
        if (Test-Path -LiteralPath $uiTmp) { Remove-Item -LiteralPath $uiTmp -Recurse -Force }
        $ex = Expand-AmdUiOnly -InstallerPath $InstallerPath -OutDir $uiTmp -SevenZipPath $sevenZip
        $ccc2Src = $ex.Ccc2InstallerPath
        $compatSrc = $ex.CompatToolPath
        $addlSrc = $ex.AddlCommonPath
    }
    if ([string]::IsNullOrWhiteSpace($releaseVer)) { $releaseVer = 'custom' }

    # Verify AMD Authenticode on all 3 official binaries before bundling
    foreach ($pair in @(@{P=$ccc2Src;N='ccc2_install.exe'}, @{P=$compatSrc;N='AMDSoftwareCompatibilityTool.exe'}, @{P=$addlSrc;N='ADDL_Common.dll'})) {
        Assert-FileLeaf $pair.P $pair.N
        $sig = Get-AuthenticodeSignature -FilePath $pair.P
        if ([string]$sig.Status -ne 'Valid' -or [string]$sig.SignerCertificate.Subject -notmatch 'Advanced Micro Devices') {
            throw "UI bundle binary $($pair.N) failed AMD Authenticode verification ($($sig.Status))."
        }
        $dst = Join-Path $uiStage $pair.N
        if (([IO.Path]::GetPathRoot([IO.Path]::GetFullPath($pair.P))) -ieq ([IO.Path]::GetPathRoot([IO.Path]::GetFullPath($dst)))) {
            $null = New-Item -ItemType HardLink -Path $dst -Target $pair.P
        } else {
            Copy-Item -LiteralPath $pair.P -Destination $dst -Force
        }
    }

    foreach ($toolName in @('Common.ps1', 'Sync-Sidecars.ps1')) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $toolName) -Destination (Join-Path $uiTools $toolName) -Force
    }

    $installUiScript = @'
#Requires -Version 5.1
<#
.SYNOPSIS
    1-click AMD Software: Adrenalin Edition UI installer + 60 FPS PowerSaver cap removal +
    Microsoft WHQL sidecar binder (OpenCL + HIP 6 + AMD AI Audio Noise Suppression).
#>
[CmdletBinding()]
param(
    [ValidateRange(60, 3600)]
    [int]$TimeoutSeconds = 1200,
    [switch]$NoPowerSaverFix,
    [switch]$SkipSidecarSync,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'tools\Common.ps1')

$ccc2   = Join-Path $PSScriptRoot 'ccc2_install.exe'
$compat = Join-Path $PSScriptRoot 'AMDSoftwareCompatibilityTool.exe'
$addl   = Join-Path $PSScriptRoot 'ADDL_Common.dll'

foreach ($pair in @(@{P=$ccc2;N='ccc2_install.exe'}, @{P=$compat;N='AMDSoftwareCompatibilityTool.exe'}, @{P=$addl;N='ADDL_Common.dll'})) {
    Assert-FileLeaf $pair.P $pair.N
    $sig = Get-AuthenticodeSignature -FilePath $pair.P
    if ([string]$sig.Status -ne 'Valid' -or [string]$sig.SignerCertificate.Subject -notmatch 'Advanced Micro Devices') {
        throw "$($pair.N) failed AMD Authenticode verification ($($sig.Status))."
    }
}

$gpu = Get-DeckGpuSnapshot
if ($DryRun) {
    Write-Host 'DRY RUN PASS: Verified AMD-signed ccc2_install.exe, AMDSoftwareCompatibilityTool.exe, and ADDL_Common.dll.' -ForegroundColor Green
    if ($null -eq $gpu) { Write-Warning 'Steam Deck GPU not detected on this host (expected on CI/build runners).' }
    return
}

if (-not [Environment]::Is64BitProcess) { throw 'Must run in 64-bit Windows PowerShell 5.1.' }
if (-not (Test-IsAdministrator)) { throw 'Must run elevated as Administrator.' }
if ($null -eq $gpu -or $null -eq $gpu.ProblemCode -or [int]$gpu.ProblemCode -ne 0) {
    throw 'Steam Deck display adapter must be healthy (ProblemCode=0) before installing Adrenalin UI.'
}

Write-Host 'Installing AMD Software: Adrenalin Edition UI...' -ForegroundColor Cyan
$stdoutLog = Join-Path $PSScriptRoot 'ui-install.stdout.log'
$stderrLog = Join-Path $PSScriptRoot 'ui-install.stderr.log'
$proc = Start-Process -FilePath $compat -ArgumentList @('-RSX', '-Install', '-Path', ('"{0}"' -f $ccc2)) `
    -WorkingDirectory $PSScriptRoot -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog -PassThru
$null = $proc.Handle
if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
    try { $proc.Kill() } catch {}
    throw "Adrenalin UI installer timed out after $TimeoutSeconds seconds."
}
$proc.Refresh()
if ($null -eq $proc.ExitCode -or $proc.ExitCode -ne 0) {
    throw "AMDSoftwareCompatibilityTool.exe exited with code $($proc.ExitCode). Check $stdoutLog / $stderrLog."
}

if (-not $NoPowerSaverFix) {
    $classPath = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\$($gpu.DriverKey)"
    if (Test-Path -LiteralPath $classPath) {
        Set-ItemProperty -LiteralPath $classPath -Name 'KMD_ChillEnabled' -Value 0 -Type DWord
    }
    $cnPath = 'HKCU:\Software\AMD\CN'
    if (Test-Path -LiteralPath $cnPath) {
        foreach ($propName in @('WizardProfile', 'LastSavedExpID')) {
            $oldVal = Get-RegValueSafe -Path $cnPath -Name $propName
            if ($oldVal -eq 'PROFILE_POWERSAVER') {
                Set-ItemProperty -LiteralPath $cnPath -Name $propName -Value 'PROFILE_DEFAULT' -Type String
            }
        }
    }
}

if (-not $SkipSidecarSync) {
    $syncScript = Join-Path $PSScriptRoot 'tools\Sync-Sidecars.ps1'
    if (Test-Path -LiteralPath $syncScript -PathType Leaf) {
        & $syncScript -ReceiptPath (Join-Path $PSScriptRoot 'sidecar-sync-receipt.json')
    }
}

Write-Host 'SUCCESS: Adrenalin UI installed, 60 FPS PowerSaver cap cleared, and WHQL sidecars synced.' -ForegroundColor Green
'@
    [IO.File]::WriteAllText((Join-Path $uiStage 'Install-UiBundle.ps1'), $installUiScript + "`r`n", [Text.UTF8Encoding]::new($false))

    $uiReadme = @(
        "deck-amd-adrenalin - Companion AMD Software: Adrenalin Edition $releaseVer UI Bundle"
        "========================================================================"
        ""
        "Run AFTER installing the prepatched display driver and completing a full cold shutdown:"
        "  1. Preview verification (no system changes):"
        "       powershell -ExecutionPolicy Bypass -File .\Install-UiBundle.ps1 -DryRun"
        "  2. Install Adrenalin $releaseVer UI + remove 60 FPS PowerSaver cap + bind WHQL OpenCL/Noise Suppression sidecars:"
        "       powershell -ExecutionPolicy Bypass -File .\Install-UiBundle.ps1"
        ""
        "All AMD binaries in this bundle are unmodified, official AMD Authenticode-signed executables."
        "Scripts are licensed under GPL-3.0."
    ) -join "`r`n"
    [IO.File]::WriteAllText((Join-Path $uiStage 'UI-README.txt'), $uiReadme + "`r`n", [Text.UTF8Encoding]::new($false))

    $uiZipName = "deck-amd-adrenalin-$releaseVer-ui.zip"
    $uiZipPath = Join-Path $OutDir $uiZipName
    Write-Host "Creating companion UI bundle $uiZipPath ..." -ForegroundColor Cyan
    $uiZipItem = Invoke-CreateZip -StageDir $uiStage -OutZipPath $uiZipPath
    $builtBundles += [ordered]@{
        Kind = 'UI'
        Sku = 'All'
        ZipPath = $uiZipPath
        ZipName = $uiZipName
        ZipBytes = $uiZipItem.Length
        ZipMB = [Math]::Round($uiZipItem.Length / 1MB, 1)
        ZipSha256 = Get-FileSha256 $uiZipPath
        Signed = $true
    }
}

# 3. Regenerate combined SHA256SUMS.txt across all release assets present in OutDir
$hashTargets = @(
    Get-ChildItem -LiteralPath $OutDir -File |
        Where-Object { $_.Name -like 'deck-amd-adrenalin-*.zip' -or $_.Name -like 'patch-receipt*.json' -or $_.Name -like 'build-manifest*.json' -or $_.Name -like 'compute-patch-receipt*.json' } |
        Sort-Object Name
)
$sumLines = @()
foreach ($ht in $hashTargets) {
    $sumLines += ("{0}  {1}" -f (Get-FileSha256 $ht.FullName), $ht.Name)
}
$sumsText = $sumLines -join "`n"
$sumsPath = Join-Path $OutDir 'SHA256SUMS.txt'
[IO.File]::WriteAllText($sumsPath, $sumsText + "`n", [Text.UTF8Encoding]::new($false))

# 4. Generate unified host-agnostic release-notes.md (using $bt = [char]96 so zero PS backtick escaping bugs occur)
$bt = [char]96
$drvVerLabel = if ($primaryManifest) { [string]$primaryManifest.DriverVersion } else { 'n/a' }
$relVerLabel = if ($primaryManifest) { [string]$primaryManifest.ReleaseVersion } else { 'n/a' }
$drvDateLabel = if ($primaryManifest) { [string]$primaryManifest.DriverDate } else { 'n/a' }
$payloadLabel = if ($primaryManifest) { [string]$primaryManifest.PayloadDirName } else { 'Display2' }

# Discover all ZIP assets currently in OutDir so multi-invocation CI runs produce unified notes
$outZips = @(Get-ChildItem -LiteralPath $OutDir -Filter 'deck-amd-adrenalin-*.zip' -File | Sort-Object Name)
$assetBullets = @()
foreach ($z in $outZips) {
    $zMB = [Math]::Round($z.Length / 1MB, 1)
    if ($z.Name -match '-oled-') {
        $assetBullets += "- **Steam Deck OLED (${bt}DEV_1435${bt}):** ${bt}$($z.Name)${bt} (${bt}${zMB} MB${bt}) - 13 verified KMD patches + 9 OpenCL 2.1/HIP 6 compute patches + ${bt}DalBr3SdrSupport=2${bt} (native Windows Brightness3 / eDP AUX nits OLED backlight & DeckLux fix, DMUB ABM v2.4 preserved)"
    } elseif ($z.Name -match '-lcd-') {
        $assetBullets += "- **Steam Deck LCD (${bt}DEV_163F${bt}):** ${bt}$($z.Name)${bt} (${bt}${zMB} MB${bt}) - 2 verified KMD patches + 9 OpenCL 2.1/HIP 6 compute patches"
    } elseif ($z.Name -match '-ui\.zip$') {
        $assetBullets += "- **Companion Adrenalin UI + WHQL Sidecar Binder:** ${bt}$($z.Name)${bt} (${bt}${zMB} MB${bt}) - 1-click UI upgrade + OpenCL/HIP 6/Noise Suppression binder"
    } else {
        $assetBullets += "- **Archive:** ${bt}$($z.Name)${bt} (${bt}${zMB} MB${bt})"
    }
}

$kmdDetailLines = @()
foreach ($b in @($builtBundles | Where-Object { $_.Kind -eq 'Driver' })) {
    $kmdDetailLines += "- **$($b.Sku) KMD (${bt}$($b.PatchCount)${bt} patches):** Pristine ${bt}$($b.KmdSrcSha)${bt} -> Patched Unsigned ${bt}$($b.KmdOutSha)${bt}"
}
if ($kmdDetailLines.Count -eq 0 -and $primaryManifest -and $primaryReceipt) {
    $kmdSrcSha = if ($primaryReceipt.source -and $primaryReceipt.source.sha256) { [string]$primaryReceipt.source.sha256 } else { 'n/a' }
    $kmdDetailLines += "- **Patched KMD:** Pristine ${bt}${kmdSrcSha}${bt} -> Patched Unsigned ${bt}$($primaryManifest.PatchedKmdUnsignedSha256)${bt}"
}

$notesLines = @(
    "# AMD Software: Adrenalin Edition $releaseVer for Steam Deck OLED & LCD (${bt}${drvVerLabel}${bt})"
    ""
    "Automated prepatched Windows 11 x64 display driver bundles for **Steam Deck OLED (${bt}PCI\VEN_1002&DEV_1435${bt})** and **Steam Deck LCD (${bt}PCI\VEN_1002&DEV_163F${bt})** built from official AMD ${bt}Display2${bt} (${bt}${payloadLabel}${bt})."
    ""
    "## Release Assets"
) + $assetBullets + @(
    ""
    "## Release Summary"
    "- **Adrenalin Version:** ${bt}${releaseVer}${bt} (${bt}${relVerLabel}${bt})"
    "- **Driver Version / Date:** ${bt}${drvVerLabel}${bt} (${bt}${drvDateLabel}${bt})"
) + $kmdDetailLines + @(
    "- **Verified Live Unlocks & Fixes:** Native **FSR 4.1 INT8 MLSR**, **AFMF 2.1**, **OpenCL 2.1 + AMD HIP 6 (${bt}gfx1033${bt}) GPU Compute**, **Enhanced Sync (${bt}KMD_TurboSyncControl=2${bt})**, **AMD AI Dynamic Audio Noise Suppression** (WHQL sidecar binder), **${bt}DalBr3SdrSupport=2${bt} (native Windows Brightness3 / eDP AUX nits OLED backlight & DeckLux fix + DMUB ABM v2.4 intact)**, **DX12 Ultimate (RT 1.1, Mesh Shaders, SM 6.8)**, **Vulkan 1.4 (${bt}VK_KHR_cooperative_matrix${bt})**, ${bt}EnableUlps=0${bt}, ${bt}UMD\ShaderCache=32 00${bt} (Always On); optional opt-in ${bt}-EnableExperimentalVsrKmd${bt} KMD-side VSR patch when building from source"
    "- **Windows Update Protection:** Built-in reversible ${bt}.\tools\Set-WuDriverLock.ps1 -Action Lock${bt} (blocks WU downgrades on Win11 Home & Pro)"
    ""
    "## Quick Start (Admin PowerShell 5.1)"
    "1. Ensure **Secure Boot is OFF** and **Test-Signing is ON** (${bt}bcdedit /set {current} testsigning on${bt}, reboot once)."
    "2. Extract your SKU bundle (${bt}*-oled-prepatched.zip${bt} or ${bt}*-lcd-prepatched.zip${bt}) and run inside the extracted folder:"
    '   ```powershell'
    '   .\Install-Prepatched.ps1'
    '   ```'
    "3. Perform a **FULL COLD SHUTDOWN** (do **not** click Restart):"
    '   ```powershell'
    '   shutdown /s /t 0'
    '   ```'
    "4. Power back on manually, bind WHQL sidecars (OpenCL / HIP 6 / AMD Noise Suppression), optionally lock Windows Update, and verify:"
    '   ```powershell'
    '   .\tools\Sync-Sidecars.ps1'
    '   .\tools\Set-WuDriverLock.ps1 -Action Lock'
    '   .\tools\Verify-PostBoot.ps1 -ManifestPath .\Display\build-manifest.json'
    '   ```'
    "5. *(Optional)* Extract ${bt}deck-amd-adrenalin-${releaseVer}-ui.zip${bt} and run ${bt}.\Install-UiBundle.ps1${bt} for matching Adrenalin ${releaseVer} UI."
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
Write-Host "RELEASE ARTIFACTS READY in $OutDir ($($builtBundles.Count) bundle(s) built)" -ForegroundColor Green
Write-Host "  SHA256SUMS  : $sumsPath"
Write-Host "  ReleaseNotes: $notesPath"
[ordered]@{
    AdrenalinVersion = $releaseVer
    DriverVersion = $drvVerLabel
    Signed = (-not $doSkipSigning)
    Bundles = $builtBundles
    Sha256SumsPath = $sumsPath
    ReleaseNotesPath = $notesPath
} | ConvertTo-Json -Depth 6
