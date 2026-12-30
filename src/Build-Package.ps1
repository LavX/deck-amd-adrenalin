#Requires -Version 5.1
<#
.SYNOPSIS
    End-to-end offline builder & optional local/CI test-signer for Steam Deck OLED AMD Adrenalin packages.
.DESCRIPTION
    1. Downloads official AMD Adrenalin installer from drivers.amd.com (or uses -InstallerPath / -ExtractedDir).
    2. Extracts Display2 payload + sidecars via 7z.exe (-Display2Only slashes extraction to ~1.2 GB).
    3. Patches Display2 amdkmdag.sys via src\Patch-VanGoghKmd.ps1 (Auto/Recipe/Pattern mode).
    4. Generates self-contained amddeckoled.inf via src\New-DeckOledInf.ps1 (zero OEM INF dependency).
    5. Assembles <WorkDir>\signed\Display\ (or <WorkDir>\unsigned\Display\ when -SkipSigning) with patched KMD,
       untouched AMD-signed UMDs, 5 Microsoft-signed sidecars, and patch-receipt.json.
    6. Unless -SkipSigning is passed: creates amddeckoled.cat via Inf2Cat.exe, signs KMD + .cat with a
       per-machine local cert (or temporary -PfxPath / -PfxPassword for CI), verifies 133/133 members via
       WinTrust CryptCAT, and writes build-manifest.json.
#>
[CmdletBinding()]
param(
    [string]$RecipePath,
    [string]$InstallerPath,
    [string]$ExtractedDir,
    [string]$WorkDir,
    [string]$CertificateThumbprint,
    [string]$PfxPath,
    [string]$PfxPassword = '',
    [ValidateSet('Auto', 'Oled', 'Lcd')]
    [string]$Sku = 'Auto',
    [Alias('Mode')]
    [ValidateSet('Auto', 'Recipe', 'Pattern')]
    [string]$PatchMode = 'Auto',
    [int]$DriverDateOffsetDays = 1,
    [switch]$EnableExperimentalVsrKmd,
    [switch]$DisableComputeUnlock,
    [switch]$Display2Only,
    [switch]$SkipSigning,
    [switch]$AutoBootstrap,
    [switch]$ForceRebuild
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Common.ps1')

$resolvedSku = $Sku
if ($resolvedSku -eq 'Auto') {
    $det = Get-DeckGpuSku
    $resolvedSku = if ($det.Detected) { $det.Sku } else { 'Oled' }
}

$repoRoot = Get-DeckRepoRoot
if ([string]::IsNullOrWhiteSpace($WorkDir)) {
    $WorkDir = Join-Path $repoRoot '.work'
}
if ([string]::IsNullOrWhiteSpace($RecipePath)) {
    $defaultRecipe = Join-Path $repoRoot 'recipes\26.12.1.json'
    if (Test-Path -LiteralPath $defaultRecipe -PathType Leaf) {
        $RecipePath = $defaultRecipe
    }
}

$patcherScript = Join-Path $PSScriptRoot 'Patch-VanGoghKmd.ps1'
$infGenerator = Join-Path $PSScriptRoot 'New-DeckOledInf.ps1'
Assert-FileLeaf $patcherScript 'KMD patcher script'
Assert-FileLeaf $infGenerator 'INF generator script'

$recipe = $null
if (-not [string]::IsNullOrWhiteSpace($RecipePath) -and (Test-Path -LiteralPath $RecipePath -PathType Leaf)) {
    $recipe = [IO.File]::ReadAllText($RecipePath) | ConvertFrom-Json
}

function Copy-OrHardLink {
    param([string]$Src, [string]$Dst, [switch]$AlwaysCopy)
    $parent = Split-Path -Parent $Dst
    if (-not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
    if (Test-Path -LiteralPath $Dst) { Remove-Item -LiteralPath $Dst -Force }
    if ($AlwaysCopy) {
        Copy-Item -LiteralPath $Src -Destination $Dst -Force
        return
    }
    $srcVol = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Src))
    $dstVol = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Dst))
    if ($srcVol -ieq $dstVol) {
        $null = New-Item -ItemType HardLink -Path $Dst -Target $Src
    } else {
        Copy-Item -LiteralPath $Src -Destination $Dst -Force
    }
}

# 1. Resolve tools (Inf2Cat is only required when signing)
$inf2CatPath = $null
$signToolPath = $null
if (-not $SkipSigning) {
    $inf2CatPath = Find-Inf2Cat -AutoBootstrap:$AutoBootstrap
    if (-not $inf2CatPath) {
        throw 'Inf2Cat.exe not found. Re-run with -AutoBootstrap to download Microsoft.Windows.WDK.x64 from NuGet automatically, or install the Windows WDK.'
    }
    $signToolPath = Find-SignTool
}

# 2. Obtain extracted AMD Display2 tree
$extractedRoot = $null
if (-not [string]::IsNullOrWhiteSpace($ExtractedDir)) {
    if (-not (Test-Path -LiteralPath $ExtractedDir -PathType Container)) {
        throw "ExtractedDir not found: $ExtractedDir"
    }
    $extractedRoot = [IO.Path]::GetFullPath($ExtractedDir)
} else {
    $sevenZip = Find-SevenZip -AutoBootstrap:$AutoBootstrap
    if (-not $sevenZip) {
        throw '7z.exe not found. Re-run with -AutoBootstrap to install 7-Zip via winget, or install 7-Zip manually.'
    }

    if ([string]::IsNullOrWhiteSpace($InstallerPath)) {
        if ($null -eq $recipe -or -not $recipe.installer -or -not $recipe.installer.url) {
            throw 'No -InstallerPath or -ExtractedDir provided, and no recipe installer URL found.'
        }
        $dlDir = Join-Path $WorkDir 'downloads'
        $dlFile = Join-Path $dlDir ([string]$recipe.installer.filename)
        $InstallerPath = Invoke-DownloadAmdInstaller -Url ([string]$recipe.installer.url) -OutFile $dlFile -ExpectedSha256 ([string]$recipe.installer.sha256)
    } else {
        Assert-FileLeaf $InstallerPath 'AMD Adrenalin installer'
        $sig = Get-AuthenticodeSignature -FilePath $InstallerPath
        if ([string]$sig.Status -ne 'Valid' -or [string]$sig.SignerCertificate.Subject -notmatch 'Advanced Micro Devices') {
            throw "Installer failed AMD Authenticode check: Status=$($sig.Status), Subject=$($sig.SignerCertificate.Subject)"
        }
    }

    $extractedRoot = Join-Path $WorkDir 'extracted'
    $alreadyExtracted = $false
    if ((Test-Path -LiteralPath $extractedRoot -PathType Container) -and -not $ForceRebuild) {
        try {
            $probeInfo = Find-Display2SourceInfo -ExtractedRoot $extractedRoot
            if (Test-Path -LiteralPath $probeInfo.KmdPath -PathType Leaf) {
                $alreadyExtracted = $true
                Write-Host "Reusing extracted Display2 payload in $extractedRoot ($($probeInfo.DriverVersion))" -ForegroundColor Green
            }
        } catch { $alreadyExtracted = $false }
    }

    if (-not $alreadyExtracted) {
        if (Test-Path -LiteralPath $extractedRoot) { Remove-Item -LiteralPath $extractedRoot -Recurse -Force }
        Write-Host "Extracting AMD Display2 payload from $InstallerPath (Display2Only=$([bool]$Display2Only))..." -ForegroundColor Cyan
        Expand-AmdInstaller -InstallerPath $InstallerPath -OutDir $extractedRoot -SevenZipPath $sevenZip -Display2Only:$Display2Only -ExcludeUiInstallers:$Display2Only
    }
}

$src = Find-Display2SourceInfo -ExtractedRoot $extractedRoot
Write-Host "Source Display package: Adrenalin $($src.RadeonSoftwareVersion) | $($src.DriverVersion) ($($src.PayloadDirName))" -ForegroundColor Cyan

# 3. Patch amdkmdag.sys (clean unsigned PE with recomputed checksum)
$patchedDir = Join-Path $WorkDir 'patched-kmd'
$null = New-Item -ItemType Directory -Path $patchedDir -Force
$patchedKmdPath = Join-Path $patchedDir 'amdkmdag.sys'
$patchReceiptPath = Join-Path $patchedDir 'patch-receipt.json'

$patchArgs = @{
    SourcePath               = $src.KmdPath
    OutputPath               = $patchedKmdPath
    ReceiptPath              = $patchReceiptPath
    Mode                     = $PatchMode
    Sku                      = $resolvedSku
    EnableExperimentalVsrKmd = [bool]$EnableExperimentalVsrKmd
}
if (-not [string]::IsNullOrWhiteSpace($RecipePath) -and (Test-Path -LiteralPath $RecipePath -PathType Leaf)) {
    $patchArgs['RecipePath'] = $RecipePath
}

Write-Host "Patching amdkmdag.sys for Steam Deck $resolvedSku (ExperimentalVsrKmd=$([bool]$EnableExperimentalVsrKmd))..." -ForegroundColor Cyan
& $patcherScript @patchArgs
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $patchedKmdPath -PathType Leaf)) {
    throw "Patch-VanGoghKmd.ps1 failed (exit $LASTEXITCODE)."
}
$patchedKmdUnsignedSha = Get-FileSha256 $patchedKmdPath

# 4. Assemble Display\ package directory
$outSubdir = if ($SkipSigning) { 'unsigned\Display' } else { 'signed\Display' }
$displayRoot = Join-Path $WorkDir $outSubdir
if (Test-Path -LiteralPath $displayRoot) {
    Remove-Item -LiteralPath $displayRoot -Recurse -Force
}
$destPayloadDir = Join-Path $displayRoot $src.PayloadDirName
$null = New-Item -ItemType Directory -Path $destPayloadDir -Force

$infName = if ($resolvedSku -eq 'Lcd') { 'amddecklcd.inf' } else { 'amddeckoled.inf' }
$catName = if ($resolvedSku -eq 'Lcd') { 'amddecklcd.cat' } else { 'amddeckoled.cat' }
$destInfPath = Join-Path $displayRoot $infName
$infJson = (& $infGenerator -ExtractedRoot $extractedRoot -OutputPath $destInfPath -Sku $resolvedSku -DriverDateOffsetDays $DriverDateOffsetDays -CatalogFileName $catName) -join "`n"
$infInfo = $infJson | ConvertFrom-Json
Write-Host "Generated $infName ($($infInfo.Bytes) B, Sku=$resolvedSku, DriverVer=$($infInfo.DriverDate), $($infInfo.DriverVersion), SHA256 $($infInfo.Sha256))" -ForegroundColor Green

# Copy patch-receipt.json into Display\ for transparency & downstream verification
if (Test-Path -LiteralPath $patchReceiptPath -PathType Leaf) {
    Copy-Item -LiteralPath $patchReceiptPath -Destination (Join-Path $displayRoot 'patch-receipt.json') -Force
}

# Copy exact [SourceDisksFiles] payload closure (excludes archive-only ccc2_install.exe)
$expectedMembers = @(Get-InfSourceDisksFiles -InfPath $destInfPath)
foreach ($member in $expectedMembers) {
    $dst = Join-Path $destPayloadDir $member
    if ($member -ieq 'amdkmdag.sys') {
        Copy-OrHardLink -Src $patchedKmdPath -Dst $dst -AlwaysCopy
    } else {
        $srcFile = Join-Path $src.PayloadDirPath $member
        Assert-FileLeaf $srcFile "Display payload member $member"
        Copy-OrHardLink -Src $srcFile -Dst $dst
    }
}

# Copy the 5 reachable sidecars (4 untouched Microsoft-signed + amdocl with optional OpenCL 2.1 / HIP 6 unlock)
$computePatcher = Join-Path $PSScriptRoot 'Patch-VanGoghCompute.ps1'
$doComputeUnlock = (-not [bool]$DisableComputeUnlock)
if ($doComputeUnlock) {
    Assert-FileLeaf $computePatcher 'Compute patcher script (Patch-VanGoghCompute.ps1)'
}
$amdoclPatchedDllNames = @('amdocl64.dll', 'amdocl32.dll', 'amdhip64_6.dll')
$amdoclUnsignedHashes = [ordered]@{}
$computeReceiptPath = Join-Path $WorkDir 'patched-compute\compute-patch-receipt.json'

$sidecars = @('amdfdans', 'amdfendr', 'amdocl', 'amdwin', 'amdxe')
$sidecarSummary = [ordered]@{}
foreach ($sc in $sidecars) {
    $scSrcDir = Join-Path $src.Wt6aRoot $sc
    $scDstDir = Join-Path $displayRoot $sc
    $null = New-Item -ItemType Directory -Path $scDstDir -Force
    $scInf = @(Get-ChildItem -LiteralPath $scSrcDir -Filter '*.inf' -File)
    $scCat = @(Get-ChildItem -LiteralPath $scSrcDir -Filter '*.cat' -File)
    if ($scInf.Count -ne 1 -or $scCat.Count -ne 1) {
        throw "Sidecar $sc must contain exactly 1 INF and 1 CAT."
    }
    $scDiskFiles = @(Get-InfSourceDisksFiles -InfPath $scInf[0].FullName)

    if ($sc -eq 'amdocl' -and $doComputeUnlock) {
        # Copy untouched amdocl members (excluding stale Microsoft .cat and the 3 DLLs to be patched)
        foreach ($fn in $scDiskFiles) {
            if ($amdoclPatchedDllNames -contains $fn.ToLowerInvariant()) { continue }
            $sf = Join-Path $scSrcDir $fn
            Assert-FileLeaf $sf "Sidecar amdocl member $fn"
            Copy-OrHardLink -Src $sf -Dst (Join-Path $scDstDir $fn)
        }

        # Copy & date-bump amdocl.inf (+DriverDateOffsetDays) as a fresh file so extracted source stays pristine.
        # Also clear COPYFLG_NO_OVERWRITE (0x40) on amdhip64_6.dll (0x00004040 -> 0x00004000) so SetupAPI replaces
        # any pre-existing stock unpatched System32\amdhip64_6.dll on upgrade.
        $oclInfText = [IO.File]::ReadAllText($scInf[0].FullName, [Text.Encoding]::ASCII)
        $oclVerMatch = [regex]::Match($oclInfText, '(?im)^DriverVer\s*=\s*(?<date>[^,\r\n]+)\s*,\s*(?<ver>[^\r\n;\s]+)')
        $oclEffectiveDate = if ($oclVerMatch.Success) { $oclVerMatch.Groups['date'].Value.Trim() } else { '' }
        if ($oclVerMatch.Success -and $DriverDateOffsetDays -ne 0) {
            $oclDateObj = [DateTime]::ParseExact($oclEffectiveDate, 'MM/dd/yyyy', [Globalization.CultureInfo]::InvariantCulture)
            $oclEffectiveDate = $oclDateObj.AddDays($DriverDateOffsetDays).ToString('MM/dd/yyyy', [Globalization.CultureInfo]::InvariantCulture)
            $oclVerStr = $oclVerMatch.Groups['ver'].Value.Trim()
            $oclRx = '(?im)^DriverVer\s*=\s*' + [regex]::Escape($oclVerMatch.Groups['date'].Value.Trim()) + '\s*,\s*' + [regex]::Escape($oclVerStr) + '\b'
            $oclInfText = [regex]::Replace($oclInfText, $oclRx, ("DriverVer={0}, {1}" -f $oclEffectiveDate, $oclVerStr), 1)
        }
        $oclInfText = [regex]::Replace($oclInfText, '(?im)^(amdhip64_6\.dll,,,)0x00004040\b', '${1}0x00004000')
        [IO.File]::WriteAllText((Join-Path $scDstDir $scInf[0].Name), $oclInfText, [Text.Encoding]::ASCII)

        # Patch amdocl64.dll, amdocl32.dll, and amdhip64_6.dll for Van Gogh (gfx1033) OpenCL 2.1 + HIP 6
        $computeArgs = @{
            SourceDir   = $scSrcDir
            OutputDir   = $scDstDir
            Mode        = $PatchMode
            ReceiptPath = $computeReceiptPath
        }
        if (-not [string]::IsNullOrWhiteSpace($RecipePath) -and (Test-Path -LiteralPath $RecipePath -PathType Leaf)) {
            $computeArgs['RecipePath'] = $RecipePath
        }
        Write-Host 'Patching amdocl compute DLLs (amdocl64.dll, amdocl32.dll, amdhip64_6.dll) for Van Gogh (gfx1033) OpenCL 2.1 + HIP 6...' -ForegroundColor Cyan
        & $computePatcher @computeArgs
        if ($LASTEXITCODE -ne 0) {
            throw "Patch-VanGoghCompute.ps1 failed (exit $LASTEXITCODE)."
        }
        if (Test-Path -LiteralPath $computeReceiptPath -PathType Leaf) {
            Copy-Item -LiteralPath $computeReceiptPath -Destination (Join-Path $displayRoot 'compute-patch-receipt.json') -Force
        }
        foreach ($dllName in $amdoclPatchedDllNames) {
            $dp = Join-Path $scDstDir $dllName
            Assert-FileLeaf $dp "Patched compute DLL $dllName"
            $amdoclUnsignedHashes[$dllName] = [ordered]@{
                Bytes  = (Get-Item -LiteralPath $dp).Length
                Sha256 = Get-FileSha256 $dp
            }
        }
        $sidecarSummary[$sc] = [ordered]@{
            Inf = $scInf[0].Name
            Catalog = $scCat[0].Name
            Patched = $true
            DriverDate = $oclEffectiveDate
            FileCount = $scDiskFiles.Count + 1
            CatalogSha256 = $null
            UnsignedDllHashes = $amdoclUnsignedHashes
            SignedDllHashes = $null
            CatalogVerification = $null
        }
    } else {
        $scExpected = $scDiskFiles + @($scInf[0].Name, $scCat[0].Name)
        foreach ($fn in $scExpected) {
            $sf = Join-Path $scSrcDir $fn
            Assert-FileLeaf $sf "Sidecar $sc member $fn"
            Copy-OrHardLink -Src $sf -Dst (Join-Path $scDstDir $fn)
        }
        $catFile = Join-Path $scDstDir $scCat[0].Name
        $catSig = Get-AuthenticodeSignature -FilePath $catFile
        if ([string]$catSig.Status -ne 'Valid') {
            throw "Sidecar $sc catalog failed Authenticode check: $($catSig.Status)"
        }
        $sidecarSummary[$sc] = [ordered]@{
            Inf = $scInf[0].Name
            Catalog = $scCat[0].Name
            Patched = $false
            FileCount = $scExpected.Count
            CatalogSha256 = Get-FileSha256 $catFile
        }
    }
}

# 5. Optional signing (local per-machine cert OR temporary PFX in CI)
$signInfo = $null
$amdoclSignInfo = $null
$tempPfxThumbprint = $null
if (-not $SkipSigning) {
    try {
        $cert = $null
        if (-not [string]::IsNullOrWhiteSpace($PfxPath)) {
            Write-Host "Importing temporary signing PFX from $PfxPath..." -ForegroundColor Cyan
            $pfxRes = Import-TemporaryPfxCert -PfxPath $PfxPath -PfxPassword $PfxPassword
            $cert = $pfxRes.Certificate
            if ($pfxRes.AddedTemporarily) { $tempPfxThumbprint = $pfxRes.Thumbprint }
        } else {
            $cert = Get-OrCreateLocalSigningCert -Thumbprint $CertificateThumbprint
        }
        Write-Host "Building catalog and signing Display package with cert $($cert.Thumbprint)..." -ForegroundColor Cyan
        $signInfo = Invoke-SignDisplayPackage `
            -DisplayRoot $displayRoot `
            -InfName $infName `
            -CatalogName $catName `
            -PayloadDirName $src.PayloadDirName `
            -Certificate $cert `
            -Inf2CatPath $inf2CatPath `
            -SignToolPath $signToolPath

        if ($doComputeUnlock) {
            Write-Host "Building catalog and signing patched amdocl compute sidecar with cert $($cert.Thumbprint)..." -ForegroundColor Cyan
            $amdoclSignInfo = Invoke-SignAmdoclSidecar `
                -AmdoclDir (Join-Path $displayRoot 'amdocl') `
                -Certificate $cert `
                -Inf2CatPath $inf2CatPath `
                -SignToolPath $signToolPath
            $sidecarSummary['amdocl'].CatalogSha256 = $amdoclSignInfo.CatalogSha256
            $sidecarSummary['amdocl'].SignedDllHashes = $amdoclSignInfo.SignedDlls
            $sidecarSummary['amdocl'].CatalogVerification = $amdoclSignInfo.CatalogVerification
            $sidecarSummary['amdocl'].FileCount = $amdoclSignInfo.MemberCount + 1
        }
    } finally {
        if ($tempPfxThumbprint) {
            Remove-TemporaryPfxCert -Thumbprint $tempPfxThumbprint
        }
    }
}

# 6. Write build-manifest.json
$payloadHashes = [ordered]@{}
foreach ($f in @(Get-ChildItem -LiteralPath $destPayloadDir -File | Sort-Object Name)) {
    $payloadHashes[$f.Name] = [ordered]@{
        Bytes = $f.Length
        Sha256 = Get-FileSha256 $f.FullName
    }
}

$manifest = [ordered]@{
    Schema = 'deck-amd-adrenalin-manifest/v1'
    BuiltAt = (Get-Date).ToUniversalTime().ToString('o')
    Sku = $resolvedSku
    ExperimentalVsrKmdEnabled = [bool]$EnableExperimentalVsrKmd
    VsrUnlockEnabled = [bool]$EnableExperimentalVsrKmd
    ComputeUnlockEnabled = $doComputeUnlock
    AmdoclPatched = $doComputeUnlock
    Signed = (-not [bool]$SkipSigning)
    SignedDisplayRoot = $displayRoot
    ExtractedRoot = $extractedRoot
    DriverVersion = $src.DriverVersion
    DriverDate = [string]$infInfo.DriverDate
    DriverDateOffsetDays = $DriverDateOffsetDays
    RadeonSoftwareVersion = $src.RadeonSoftwareVersion
    ReleaseVersion = $src.ReleaseVersion
    ServiceName = $src.ServiceName
    PayloadDirName = $src.PayloadDirName
    SignerSubject = if ($signInfo) { $signInfo.SignerSubject } else { $null }
    SignerThumbprint = if ($signInfo) { $signInfo.SignerThumbprint } else { $null }
    CertificateCer = if ($signInfo) { $signInfo.CerFileName } else { $null }
    CatalogVerification = if ($signInfo) { $signInfo.CatalogVerification } else { $null }
    Inf = [ordered]@{ Name = $infName; Bytes = (Get-Item $destInfPath).Length; Sha256 = Get-FileSha256 $destInfPath }
    Catalog = if ($signInfo) {
        [ordered]@{ Name = $catName; Bytes = $signInfo.CatalogBytes; Sha256 = $signInfo.CatalogSha256; MemberCount = $payloadHashes.Count + 1 }
    } else { $null }
    PatchedKmdUnsignedSha256 = $patchedKmdUnsignedSha
    PatchedKmdSignedSha256 = if ($signInfo) { $signInfo.SignedKmdSha256 } else { $null }
    PayloadCount = $payloadHashes.Count
    Sidecars = $sidecarSummary
    PayloadFiles = $payloadHashes
}

$manifestPath = Join-Path $displayRoot 'build-manifest.json'
[IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))

Write-Host ''
if ($SkipSigning) {
    Write-Host "BUILD PASS (UNSIGNED PREPATCHED): $displayRoot" -ForegroundColor Green
    Write-Host "  Adrenalin : $($manifest.RadeonSoftwareVersion) ($($manifest.DriverVersion))"
    Write-Host "  INF SHA256: $($manifest.Inf.Sha256)"
    Write-Host "  KMD SHA256: $($manifest.PatchedKmdUnsignedSha256) (unsigned clean PE)"
} else {
    Write-Host "BUILD & SIGN PASS: $displayRoot" -ForegroundColor Green
    Write-Host "  Adrenalin : $($manifest.RadeonSoftwareVersion) ($($manifest.DriverVersion))"
    Write-Host "  INF SHA256: $($manifest.Inf.Sha256)"
    Write-Host "  CAT SHA256: $($manifest.Catalog.Sha256) ($($manifest.Catalog.MemberCount) members verified via $($signInfo.CatalogVerification.Method))"
    Write-Host "  KMD SHA256: $($manifest.PatchedKmdSignedSha256)"
    Write-Host "  Local Cert: $($manifest.SignerThumbprint) ($($manifest.CertificateCer))"
    Write-Host 'Next step (as Admin): .\Invoke-DeckAmd.ps1 install' -ForegroundColor Cyan
}
