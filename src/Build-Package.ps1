#Requires -Version 5.1
<#
.SYNOPSIS
    End-to-end offline builder & local test-signer for Steam Deck OLED AMD Adrenalin packages.
.DESCRIPTION
    1. Downloads official AMD Adrenalin installer from drivers.amd.com (or uses -InstallerPath / -ExtractedDir).
    2. Extracts Display2 payload + sidecars + Bin64 UI helper via 7z.exe.
    3. Patches Display2 amdkmdag.sys via src\Patch-VanGoghKmd.ps1 (Recipe mode or Auto 25.10.45.xx pattern mode).
    4. Generates self-contained amddeckoled.inf via src\New-DeckOledInf.ps1 (zero OEM INF dependency).
    5. Assembles .work\signed\Display\ with patched KMD, untouched AMD-signed UMDs, and 5 Microsoft-signed sidecars.
    6. Creates amddeckoled.cat via Inf2Cat.exe (using a short temp directory to stay under Inf2Cat's 99-char limit).
    7. Test-signs amdkmdag.sys and amddeckoled.cat with a per-machine local cert, verifies catalog closure,
       exports the public .cer, and writes build-manifest.json.
#>
[CmdletBinding()]
param(
    [string]$RecipePath,
    [string]$InstallerPath,
    [string]$ExtractedDir,
    [string]$WorkDir,
    [string]$CertificateThumbprint,
    [Alias('Mode')]
    [ValidateSet('Auto', 'Recipe', 'Pattern')]
    [string]$PatchMode = 'Auto',
    [switch]$AutoBootstrap,
    [switch]$ForceRebuild
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Common.ps1')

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

# 1. Resolve / acquire tools (7z only needed if we have to extract; Inf2Cat always needed)
$inf2CatPath = Find-Inf2Cat -AutoBootstrap:$AutoBootstrap
if (-not $inf2CatPath) {
    throw 'Inf2Cat.exe not found. Re-run with -AutoBootstrap to download Microsoft.Windows.WDK.x64 from NuGet automatically, or install the Windows WDK.'
}
$signToolPath = Find-SignTool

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
        $null = New-Item -ItemType Directory -Path $extractedRoot -Force
        Write-Host "Extracting Display2 driver & Bin64 UI helper from $InstallerPath ..." -ForegroundColor Cyan
        # Extract Display2 (or Display for RDNA1/2-only installer) + Bin64 compatibility tool
        & $sevenZip x -y -aoa "-o$extractedRoot" ([IO.Path]::GetFullPath($InstallerPath)) `
            'Packages\Drivers\Display2\WT6A_INF\*' `
            'Bin64\AMDSoftwareCompatibilityTool.exe' `
            'Bin64\ADDL_Common.dll'
        if ($LASTEXITCODE -ne 0) {
            throw "7z.exe extraction failed with exit code $LASTEXITCODE."
        }
        # Fallback if installer was RDNA1/2-only (-a.exe) without Display2
        if (-not (Test-Path -LiteralPath (Join-Path $extractedRoot 'Packages\Drivers\Display2\WT6A_INF') -PathType Container)) {
            & $sevenZip x -y -aoa "-o$extractedRoot" ([IO.Path]::GetFullPath($InstallerPath)) 'Packages\Drivers\Display\WT6A_INF\*'
            if ($LASTEXITCODE -ne 0) { throw "7z.exe fallback extraction of Display\WT6A_INF failed ($LASTEXITCODE)." }
        }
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
    SourcePath  = $src.KmdPath
    OutputPath  = $patchedKmdPath
    ReceiptPath = $patchReceiptPath
    Mode        = $PatchMode
}
if (-not [string]::IsNullOrWhiteSpace($RecipePath) -and (Test-Path -LiteralPath $RecipePath -PathType Leaf)) {
    $patchArgs['RecipePath'] = $RecipePath
}

Write-Host 'Patching amdkmdag.sys for Steam Deck OLED (Van Gogh / DEV_1435)...' -ForegroundColor Cyan
& $patcherScript @patchArgs
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $patchedKmdPath -PathType Leaf)) {
    throw "Patch-VanGoghKmd.ps1 failed (exit $LASTEXITCODE)."
}
$patchedKmdUnsignedSha = Get-FileSha256 $patchedKmdPath

# 4. Assemble signed\Display\ package directory
$signedRoot = Join-Path $WorkDir 'signed\Display'
if (Test-Path -LiteralPath $signedRoot) {
    Remove-Item -LiteralPath $signedRoot -Recurse -Force
}
$destPayloadDir = Join-Path $signedRoot $src.PayloadDirName
$null = New-Item -ItemType Directory -Path $destPayloadDir -Force

$infName = 'amddeckoled.inf'
$catName = 'amddeckoled.cat'
$destInfPath = Join-Path $signedRoot $infName
$infJson = (& $infGenerator -ExtractedRoot $extractedRoot -OutputPath $destInfPath -CatalogFileName $catName) -join "`n"
$infInfo = $infJson | ConvertFrom-Json
Write-Host "Generated $infName ($($infInfo.Bytes) B, SHA256 $($infInfo.Sha256))" -ForegroundColor Green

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

# Copy the 5 reachable Microsoft-signed sidecars with exact INF/CAT closure (excludes undeclared archive extras like resource.h)
$sidecars = @('amdfdans', 'amdfendr', 'amdocl', 'amdwin', 'amdxe')
$sidecarSummary = [ordered]@{}
foreach ($sc in $sidecars) {
    $scSrcDir = Join-Path $src.Wt6aRoot $sc
    $scDstDir = Join-Path $signedRoot $sc
    $null = New-Item -ItemType Directory -Path $scDstDir -Force
    $scInf = @(Get-ChildItem -LiteralPath $scSrcDir -Filter '*.inf' -File)
    $scCat = @(Get-ChildItem -LiteralPath $scSrcDir -Filter '*.cat' -File)
    if ($scInf.Count -ne 1 -or $scCat.Count -ne 1) {
        throw "Sidecar $sc must contain exactly 1 INF and 1 CAT."
    }
    $scExpected = @(Get-InfSourceDisksFiles -InfPath $scInf[0].FullName) + @($scInf[0].Name, $scCat[0].Name)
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
        FileCount = $scExpected.Count
        CatalogSha256 = Get-FileSha256 $catFile
    }
}

# 5. Per-machine local code-signing cert & sign patched amdkmdag.sys
$cert = Get-OrCreateLocalSigningCert -Thumbprint $CertificateThumbprint
$cerName = 'deck-amd-local-test.cer'
$cerPath = Join-Path $signedRoot $cerName
Export-LocalCertPublicCer -Certificate $cert -OutCerPath $cerPath

$destKmdPath = Join-Path $destPayloadDir 'amdkmdag.sys'
Write-Host "Test-signing patched amdkmdag.sys with local cert $($cert.Thumbprint)..." -ForegroundColor Cyan
Invoke-SignDriverFile -FilePath $destKmdPath -Certificate $cert -SignToolPath $signToolPath

# 6. Build amddeckoled.cat in a short isolated temp dir (avoids Inf2Cat's 99-char path limit)
$shortTempBase = Join-Path $env:TEMP ('dka-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$destCatPath = Join-Path $signedRoot $catName
try {
    $catPayload = Join-Path $shortTempBase $src.PayloadDirName
    if ($catPayload.Length -gt 99) {
        # Ultra-short fallback if user's %TEMP% path is unusually long
        $shortTempBase = Join-Path ([IO.Path]::GetPathRoot($signedRoot)) ('dka-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        $catPayload = Join-Path $shortTempBase $src.PayloadDirName
    }
    $null = New-Item -ItemType Directory -Path $catPayload -Force
    Copy-OrHardLink -Src $destInfPath -Dst (Join-Path $shortTempBase $infName)
    foreach ($f in @(Get-ChildItem -LiteralPath $destPayloadDir -File)) {
        Copy-OrHardLink -Src $f.FullName -Dst (Join-Path $catPayload $f.Name)
    }

    Write-Host "Generating $catName via Inf2Cat.exe..." -ForegroundColor Cyan
    $saved = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $inf2CatOut = @(& $inf2CatPath ("/driver:{0}" -f $shortTempBase) /os:10_X64 /uselocaltime 2>&1 | ForEach-Object { "$_" })
        $inf2CatCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $saved
    }
    $workCat = Join-Path $shortTempBase $catName
    if ($inf2CatCode -ne 0 -or -not (Test-Path -LiteralPath $workCat -PathType Leaf)) {
        throw "Inf2Cat.exe failed ($inf2CatCode): $($inf2CatOut -join ' | ')"
    }

    Write-Host "Test-signing $catName..." -ForegroundColor Cyan
    Invoke-SignDriverFile -FilePath $workCat -Certificate $cert -SignToolPath $signToolPath
    $catVerify = Test-CatalogIntegrity -CatalogPath $workCat -PackageDirectory $shortTempBase -ExpectedThumbprint $cert.Thumbprint -SignToolPath $signToolPath
    Copy-Item -LiteralPath $workCat -Destination $destCatPath -Force
} finally {
    if (Test-Path -LiteralPath $shortTempBase) {
        Remove-Item -LiteralPath $shortTempBase -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 7. Write build-manifest.json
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
    SignedDisplayRoot = $signedRoot
    ExtractedRoot = $extractedRoot
    DriverVersion = $src.DriverVersion
    DriverDate = $src.DriverDate
    RadeonSoftwareVersion = $src.RadeonSoftwareVersion
    ReleaseVersion = $src.ReleaseVersion
    ServiceName = $src.ServiceName
    PayloadDirName = $src.PayloadDirName
    SignerSubject = $cert.Subject
    SignerThumbprint = $cert.Thumbprint
    CertificateCer = $cerName
    CatalogVerification = $catVerify
    Inf = [ordered]@{ Name = $infName; Bytes = (Get-Item $destInfPath).Length; Sha256 = Get-FileSha256 $destInfPath }
    Catalog = [ordered]@{ Name = $catName; Bytes = (Get-Item $destCatPath).Length; Sha256 = Get-FileSha256 $destCatPath; MemberCount = $payloadHashes.Count + 1 }
    PatchedKmdUnsignedSha256 = $patchedKmdUnsignedSha
    PatchedKmdSignedSha256 = Get-FileSha256 $destKmdPath
    PayloadCount = $payloadHashes.Count
    Sidecars = $sidecarSummary
    PayloadFiles = $payloadHashes
}

$manifestPath = Join-Path $signedRoot 'build-manifest.json'
[IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))

Write-Host ''
Write-Host "BUILD & SIGN PASS: $signedRoot" -ForegroundColor Green
Write-Host "  Adrenalin : $($manifest.RadeonSoftwareVersion) ($($manifest.DriverVersion))"
Write-Host "  INF SHA256: $($manifest.Inf.Sha256)"
Write-Host "  CAT SHA256: $($manifest.Catalog.Sha256) ($($manifest.Catalog.MemberCount) members verified via $($catVerify.Method))"
Write-Host "  KMD SHA256: $($manifest.PatchedKmdSignedSha256)"
Write-Host "  Local Cert: $($manifest.SignerThumbprint) ($cerName)"
Write-Host "Next step (as Admin): .\Invoke-DeckAmd.ps1 install" -ForegroundColor Cyan
