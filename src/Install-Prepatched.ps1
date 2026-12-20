#Requires -Version 5.1
<#
.SYNOPSIS
    Self-contained 1-command installer for a prepatched (unsigned or pre-signed) GitHub Release
    bundle of Steam Deck OLED AMD Adrenalin drivers.
.DESCRIPTION
    Designed to run directly from the root of an extracted Release ZIP:
      - Display\  (patched amdkmdag.sys, untouched AMD UMDs, amddeckoled.inf, 5 sidecars, manifests)
      - tools\    (Common.ps1, Rollback-Driver.ps1, Verify-PostBoot.ps1, probes\*)

    Behavior based on Display\build-manifest.json -> Signed:
      - Signed == false (unsigned prepatched release — safest default):
        Auto-bootstraps Inf2Cat.exe (official NuGet Microsoft.Windows.WDK.x64 if needed),
        creates/reuses a per-machine local test-signing cert (CN=Deck AMD Adrenalin Local Test Signing),
        builds amddeckoled.cat, signs amdkmdag.sys + amddeckoled.cat, verifies 133/133 members via
        WinTrust CryptCAT, trusts the user's own cert, stages sidecars, and runs DIIRFLAG_INSTALL_AS_SET.
      - Signed == true (pre-signed release):
        Verifies 133/133 WinTrust CryptCAT + .cer thumbprint, trusts .cer, stages sidecars, and runs
        DIIRFLAG_INSTALL_AS_SET with zero extra tool downloads.

    Supports -DryRun (bundle integrity + preflight check; safe on CI runners without Deck hardware)
    and -SignOnly (performs local cert + Inf2Cat + catalog verification without touching OS state).
    CRITICAL: ZERO automatic rollback / dead-man switch!
#>
[CmdletBinding()]
param(
    [string]$DisplayRoot,
    [string]$ReceiptPath,
    [switch]$LockWindowsUpdate,
    [switch]$NoAutoBootstrap,
    [switch]$SignOnly,
    [switch]$DryRun,
    [switch]$NoShutdownPrompt
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Locate Common.ps1 whether running from an extracted Release ZIP (.\tools\) or directly from repo (.\src\)
$toolsDir = Join-Path $PSScriptRoot 'tools'
$commonPath = Join-Path $toolsDir 'Common.ps1'
if (-not (Test-Path -LiteralPath $commonPath -PathType Leaf)) {
    $commonPath = Join-Path $PSScriptRoot 'Common.ps1'
}
if (-not (Test-Path -LiteralPath $commonPath -PathType Leaf)) {
    throw "Required helper Common.ps1 not found next to $PSCommandPath."
}
. $commonPath

if ([string]::IsNullOrWhiteSpace($DisplayRoot)) {
    $candidate = Join-Path $PSScriptRoot 'Display'
    if (Test-Path -LiteralPath $candidate -PathType Container) {
        $DisplayRoot = $candidate
    } else {
        throw "Display directory not found next to $PSCommandPath. Pass -DisplayRoot explicitly."
    }
}
if ([string]::IsNullOrWhiteSpace($ReceiptPath)) {
    $ReceiptPath = Join-Path $PSScriptRoot 'install-receipt.json'
}

$InstallAsSetFlag = [uint32]0x40  # DIIRFLAG_INSTALL_AS_SET
$MinFreeBytesC = 4GB
$SidecarDirs = @('amdfdans', 'amdfendr', 'amdocl', 'amdwin', 'amdxe')

$receipt = [ordered]@{
    Schema = 'deck-amd-adrenalin-prepatched-install/v1'
    StartedAt = (Get-Date).ToUniversalTime().ToString('o')
    DryRun = [bool]$DryRun
    SignOnly = [bool]$SignOnly
    DisplayRoot = [IO.Path]::GetFullPath($DisplayRoot)
    AutomaticRollbackArmed = $false
    BundleIntegrity = [ordered]@{}
    LocalSigning = $null
    Preflight = $null
    SidecarStaging = @()
    DiInstallDriver = $null
    ShutdownRequestedByUser = $false
    Error = $null
    CompletedAt = $null
}

function Save-Receipt {
    $receipt.CompletedAt = (Get-Date).ToUniversalTime().ToString('o')
    $parent = Split-Path -Parent $ReceiptPath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        $null = New-Item -ItemType Directory -Path $parent -Force
    }
    [IO.File]::WriteAllText($ReceiptPath, ($receipt | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
}

try {
    if (-not [Environment]::Is64BitProcess) {
        throw 'Must run in 64-bit Windows PowerShell 5.1.'
    }

    # 1. Verify bundle structure, manifest, INF, patched KMD, and sidecars
    $manifestPath = Join-Path $DisplayRoot 'build-manifest.json'
    Assert-FileLeaf $manifestPath 'Bundle build-manifest.json'
    $manifest = [IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json

    $infName = [string]$manifest.Inf.Name
    $payloadDirName = [string]$manifest.PayloadDirName
    $infPath = Join-Path $DisplayRoot $infName
    $payloadDir = Join-Path $DisplayRoot $payloadDirName
    $kmdPath = Join-Path $payloadDir 'amdkmdag.sys'
    Assert-FileLeaf $infPath 'Display INF'
    Assert-FileLeaf $kmdPath 'Patched amdkmdag.sys'

    $actualInfSha = Get-FileSha256 $infPath
    if ($actualInfSha -ne ([string]$manifest.Inf.Sha256).ToUpperInvariant()) {
        throw "Display INF SHA256 mismatch: expected $($manifest.Inf.Sha256), got $actualInfSha"
    }

    $isSigned = [bool]$manifest.Signed
    $actualKmdSha = Get-FileSha256 $kmdPath
    if ($isSigned) {
        if ($actualKmdSha -ne ([string]$manifest.PatchedKmdSignedSha256).ToUpperInvariant()) {
            throw "Signed KMD SHA256 mismatch: expected $($manifest.PatchedKmdSignedSha256), got $actualKmdSha"
        }
    } else {
        if ($actualKmdSha -ne ([string]$manifest.PatchedKmdUnsignedSha256).ToUpperInvariant()) {
            throw "Unsigned patched KMD SHA256 mismatch: expected $($manifest.PatchedKmdUnsignedSha256), got $actualKmdSha"
        }
    }

    # Verify all declared payload files exist and match manifest hashes
    $payloadCount = 0
    foreach ($prop in $manifest.PayloadFiles.PSObject.Properties) {
        $fp = Join-Path $payloadDir $prop.Name
        Assert-FileLeaf $fp "Payload file $($prop.Name)"
        $sha = Get-FileSha256 $fp
        if ($sha -ne ([string]$prop.Value.Sha256).ToUpperInvariant()) {
            throw "Payload file hash mismatch for $($prop.Name): expected $($prop.Value.Sha256), got $sha"
        }
        $payloadCount++
    }

    # Verify all 5 Microsoft-signed sidecars exist and carry valid Authenticode catalogs
    foreach ($sc in $SidecarDirs) {
        $scDir = Join-Path $DisplayRoot $sc
        $scCat = @(Get-ChildItem -LiteralPath $scDir -Filter '*.cat' -File -ErrorAction SilentlyContinue | Select-Object -First 1)
        if ($scCat.Count -ne 1) { throw "Sidecar catalog missing under $scDir" }
        $scSig = Get-AuthenticodeSignature -FilePath $scCat[0].FullName
        if ([string]$scSig.Status -ne 'Valid') {
            throw "Sidecar $sc catalog failed Authenticode check: $($scSig.Status)"
        }
    }

    $receipt.BundleIntegrity = [ordered]@{
        DriverVersion = [string]$manifest.DriverVersion
        RadeonSoftwareVersion = [string]$manifest.RadeonSoftwareVersion
        InitiallySigned = $isSigned
        InfSha256 = $actualInfSha
        KmdSha256 = $actualKmdSha
        VerifiedPayloadFiles = $payloadCount
        VerifiedSidecars = $SidecarDirs.Count
    }

    # 2. Check host preflight
    $pre = Get-SystemPreflight
    $receipt.Preflight = $pre

    $manifestSku = if ($manifest.PSObject.Properties.Name -contains 'Sku' -and -not [string]::IsNullOrWhiteSpace([string]$manifest.Sku)) { [string]$manifest.Sku } else { 'Oled' }

    # 3. Handle -DryRun cleanly (safe on CI runners without Deck hardware or TestSigning!)
    $catalogMemberFiles = @($infPath) + @(Get-ChildItem -LiteralPath $payloadDir -File | Select-Object -ExpandProperty FullName)
    if ($DryRun) {
        if ($isSigned) {
            $catPath = Join-Path $DisplayRoot ([string]$manifest.Catalog.Name)
            $cerPath = Join-Path $DisplayRoot ([string]$manifest.CertificateCer)
            Assert-FileLeaf $catPath 'Signed catalog'
            Assert-FileLeaf $cerPath 'Signing public .cer'
            $catCheck = Test-CatalogIntegrity -CatalogPath $catPath -PackageDirectory $DisplayRoot -FilePaths $catalogMemberFiles -ExpectedThumbprint ([string]$manifest.SignerThumbprint) -SignToolPath (Find-SignTool)
            $receipt.BundleIntegrity.PreSignedCatalogCheck = $catCheck
        }
        Write-Host "DRY RUN PASS: Bundle verified ($($manifest.RadeonSoftwareVersion) / $($manifest.DriverVersion), Sku=$manifestSku, Signed=$isSigned, $payloadCount payload files + 5 sidecars)." -ForegroundColor Green
        if (-not $pre.DeckGpuDetected) { Write-Warning 'Steam Deck GPU (DEV_1435 OLED / DEV_163F LCD) not detected on this host (expected on CI/build machines).' }
        elseif ($pre.DeckSku -ine $manifestSku) { Write-Warning "Host SKU ($($pre.DeckSku)) differs from bundle SKU ($manifestSku)." }
        if (-not $pre.TestSigningOn) { Write-Warning 'Windows TESTSIGNING is OFF on this host (must be ON before actual install).' }
        if (-not $pre.SecureBootOff) { Write-Warning 'UEFI Secure Boot is not confirmed OFF on this host (must be OFF before actual install).' }
        Save-Receipt
        return
    }

    # 4. If bundle is unsigned, locally sign with a per-machine certificate now
    $catName = if ($manifestSku -eq 'Lcd') { 'amddecklcd.cat' } else { 'amddeckoled.cat' }
    if (-not $isSigned) {
        Write-Host 'Unsigned prepatched bundle detected — generating per-machine test-signing cert & catalog locally...' -ForegroundColor Cyan
        $toolsRoot = Join-Path $PSScriptRoot '.tools'
        $doBootstrap = (-not [bool]$NoAutoBootstrap)
        $inf2CatPath = Find-Inf2Cat -ToolsRoot $toolsRoot -AutoBootstrap:$doBootstrap
        if (-not $inf2CatPath) {
            throw 'Inf2Cat.exe not found and -NoAutoBootstrap was set. Install Windows WDK or omit -NoAutoBootstrap.'
        }
        $signToolPath = Find-SignTool
        $cert = Get-OrCreateLocalSigningCert
        $signRes = Invoke-SignDisplayPackage `
            -DisplayRoot $DisplayRoot `
            -InfName $infName `
            -CatalogName $catName `
            -PayloadDirName $payloadDirName `
            -Certificate $cert `
            -Inf2CatPath $inf2CatPath `
            -SignToolPath $signToolPath

        # Update build-manifest.json in place so subsequent verify/install runs see Signed=true
        $manifest.Signed = $true
        $manifest.SignerSubject = $signRes.SignerSubject
        $manifest.SignerThumbprint = $signRes.SignerThumbprint
        $manifest.CertificateCer = $signRes.CerFileName
        $manifest.CatalogVerification = $signRes.CatalogVerification
        $manifest.Catalog = [ordered]@{ Name = $catName; Bytes = $signRes.CatalogBytes; Sha256 = $signRes.CatalogSha256; MemberCount = $payloadCount + 1 }
        $manifest.PatchedKmdSignedSha256 = $signRes.SignedKmdSha256
        $manifest.PayloadFiles.'amdkmdag.sys'.Bytes = $signRes.SignedKmdBytes
        $manifest.PayloadFiles.'amdkmdag.sys'.Sha256 = $signRes.SignedKmdSha256
        [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))

        $receipt.LocalSigning = $signRes
        $isSigned = $true
        Write-Host "Local signing PASS: cert $($signRes.SignerThumbprint), catalog $($signRes.CatalogSha256) ($($signRes.CatalogVerification.Method))." -ForegroundColor Green
    } else {
        $catPath = Join-Path $DisplayRoot ([string]$manifest.Catalog.Name)
        $cerPath = Join-Path $DisplayRoot ([string]$manifest.CertificateCer)
        Assert-FileLeaf $catPath 'Signed catalog'
        Assert-FileLeaf $cerPath 'Public .cer'
        $catCheck = Test-CatalogIntegrity -CatalogPath $catPath -PackageDirectory $DisplayRoot -FilePaths $catalogMemberFiles -ExpectedThumbprint ([string]$manifest.SignerThumbprint) -SignToolPath (Find-SignTool)
        $receipt.BundleIntegrity.PreSignedCatalogCheck = $catCheck
    }

    if ($SignOnly) {
        Write-Host 'SIGN-ONLY PASS: Package is locally signed and verified. No OS state was modified.' -ForegroundColor Green
        Save-Receipt
        return
    }

    # 5. Strict live-installation gates (Admin, TestSigning ON, Secure Boot OFF, Deck OLED healthy, disk space)
    if (-not $pre.IsAdministrator) { throw 'Must run elevated as Administrator.' }
    if (-not $pre.TestSigningOn) {
        throw 'Windows TESTSIGNING is OFF. Run "bcdedit /set {current} testsigning on" as Admin and reboot first.'
    }
    if (-not $pre.SecureBootOff) {
        throw "UEFI Secure Boot must be OFF (UEFISecureBootEnabled=$($pre.UEFISecureBootEnabled))."
    }
    if (-not $pre.DeckGpuDetected) {
        throw 'Steam Deck GPU (DEV_1435 OLED or DEV_163F LCD) was not detected.'
    }
    if ($pre.DeckSku -ine $manifestSku) {
        throw "SKU mismatch: this Release bundle is for Steam Deck $manifestSku, but this host is Steam Deck $($pre.DeckSku)."
    }
    if ($null -eq $pre.Gpu.ProblemCode -or [int]$pre.Gpu.ProblemCode -ne 0) {
        throw "Display GPU is not healthy before install (ProblemCode=$($pre.Gpu.ProblemCode))."
    }
    if ($pre.FreeSpaceCBytes -lt $MinFreeBytesC) {
        throw "Insufficient free space on C: ($($pre.FreeSpaceCGB) GB free; require >= 4.0 GB)."
    }

    # 6. Trust the signing certificate's public .cer in LocalMachine\Root + TrustedPublisher
    $expectedThumbprint = ([string]$manifest.SignerThumbprint).Replace(' ', '').ToUpperInvariant()
    $cerPath = Join-Path $DisplayRoot ([string]$manifest.CertificateCer)
    $cerObj = New-Object Security.Cryptography.X509Certificates.X509Certificate2($cerPath)
    if ($cerObj.Thumbprint -ne $expectedThumbprint) {
        throw "Certificate .cer thumbprint mismatch ($($cerObj.Thumbprint) != $expectedThumbprint)."
    }
    foreach ($storeName in @('Root', 'TrustedPublisher')) {
        $rw = New-Object Security.Cryptography.X509Certificates.X509Store($storeName, 'LocalMachine')
        $rw.Open('ReadWrite')
        $already = (@($rw.Certificates | Where-Object { $_.Thumbprint -eq $expectedThumbprint }).Count -gt 0)
        if (-not $already) { $rw.Add($cerObj) }
        $rw.Close()
    }

    # Verify KMD & CAT Authenticode now that cert is trusted
    foreach ($chk in @($kmdPath, (Join-Path $DisplayRoot ([string]$manifest.Catalog.Name)))) {
        $sig = Get-AuthenticodeSignature -FilePath $chk
        if ([string]$sig.Status -ne 'Valid') {
            throw "Post-trust Authenticode check failed for $chk`: $($sig.Status)"
        }
    }

    # 7-9. Pause WU GPU lock (if armed), stage 5 Microsoft-signed sidecars, and run DIIRFLAG_INSTALL_AS_SET
    $wuToken = Suspend-WuDriverLock
    try {
        foreach ($sc in $SidecarDirs) {
            $scDir = Join-Path $DisplayRoot $sc
            $scInf = @(Get-ChildItem -LiteralPath $scDir -Filter '*.inf' -File | Select-Object -First 1)
            if ($scInf.Count -ne 1) { throw "Sidecar INF missing under $scDir" }
            $scOut = @(& "$env:SystemRoot\System32\pnputil.exe" /add-driver $scInf[0].FullName 2>&1 | ForEach-Object { "$_" })
            $scCode = $LASTEXITCODE
            $receipt.SidecarStaging += [ordered]@{ Sidecar = $sc; Inf = $scInf[0].FullName; ExitCode = $scCode }
            if ($scCode -ne 0 -and $scCode -ne 259) {
                throw "Failed to stage sidecar $sc (pnputil exit $scCode): $($scOut -join ' | ')"
            }
        }

        # CRITICAL INVARIANT: ZERO automatic rollback / dead-man switch.
        $receipt.AutomaticRollbackArmed = $false

        if (-not ('DeckPrepatchedNewDev' -as [type])) {
            $pinvoke = @'
using System;
using System.Runtime.InteropServices;
public static class DeckPrepatchedNewDev {
    [DllImport("newdev.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool DiInstallDriverW(IntPtr hwndParent, string infPath, uint flags, out bool needReboot);
}
'@
            Add-Type -TypeDefinition $pinvoke -ErrorAction Stop
        }
        $needReboot = $false
        $ok = [DeckPrepatchedNewDev]::DiInstallDriverW([IntPtr]::Zero, $infPath, $InstallAsSetFlag, [ref]$needReboot)
        $win32Err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        $receipt.DiInstallDriver = [ordered]@{
            Success = [bool]$ok
            NeedReboot = [bool]$needReboot
            Win32Error = $win32Err
            Flags = ('0x{0:X8}' -f $InstallAsSetFlag)
        }
        if (-not $ok) {
            throw "DiInstallDriverW(DIIRFLAG_INSTALL_AS_SET) failed with Win32 error $win32Err."
        }
    } finally {
        Resume-WuDriverLock -Token $wuToken
    }

    if ($LockWindowsUpdate) {
        $wuLockScript = Join-Path $toolsDir 'Set-WuDriverLock.ps1'
        if (-not (Test-Path -LiteralPath $wuLockScript -PathType Leaf)) {
            $wuLockScript = Join-Path $PSScriptRoot 'Set-WuDriverLock.ps1'
        }
        if (Test-Path -LiteralPath $wuLockScript -PathType Leaf) {
            $null = & $wuLockScript -Action Lock -Sku $manifestSku
        }
    }

    Save-Receipt
    Write-Host ''
    Write-Host "SUCCESS: AMD Adrenalin $($manifest.RadeonSoftwareVersion) ($($manifest.DriverVersion), $manifestSku) is staged for next cold boot." -ForegroundColor Green
    Write-Host "Receipt: $ReceiptPath" -ForegroundColor Cyan
    Write-Host 'IMPORTANT: Perform a FULL COLD SHUTDOWN (power completely off, then power on manually).' -ForegroundColor Yellow
    Write-Host '           Do NOT use warm Restart - AMD 25.10 KMDs require a cold power cycle.' -ForegroundColor Yellow
    Write-Host '           After cold boot, bind WHQL sidecars & verify:' -ForegroundColor Cyan
    Write-Host '             .\tools\Sync-Sidecars.ps1' -ForegroundColor Cyan
    Write-Host '             .\tools\Verify-PostBoot.ps1 -ManifestPath .\Display\build-manifest.json' -ForegroundColor Cyan

    if (-not $NoShutdownPrompt) {
        Write-Host ''
        $ans = Read-Host 'Type SHUTDOWN to run "shutdown.exe /s /t 0" now, or press Enter to shut down manually later'
        if ($ans -ceq 'SHUTDOWN') {
            $receipt.ShutdownRequestedByUser = $true
            Save-Receipt
            & "$env:SystemRoot\System32\shutdown.exe" /s /t 0 /d p:2:4 /c 'Steam Deck OLED AMD Adrenalin cold-boot activation'
        }
    }
}
catch {
    $receipt.Error = $_.Exception.Message
    Save-Receipt
    throw
}
