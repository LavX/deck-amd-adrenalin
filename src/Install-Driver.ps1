#Requires -Version 5.1
<#
.SYNOPSIS
    Installs a locally built and test-signed Steam Deck OLED AMD Adrenalin package via
    deferred DiInstallDriverW(DIIRFLAG_INSTALL_AS_SET).
.DESCRIPTION
    - Reads the per-machine certificate thumbprint and public .cer path from build-manifest.json
      and trusts it in LocalMachine\Root and LocalMachine\TrustedPublisher automatically.
    - Verifies 64-bit Admin, TestSigning ON, Secure Boot OFF, package hashes, and free space.
    - Pre-stages the 5 Microsoft-signed sidecars and installs amddeckoled.inf via
      DIIRFLAG_INSTALL_AS_SET (0x40) so the live GPU is never warm-restarted.
    - ZERO automatic rollback / dead-man switch / scheduled recovery tasks.
    - Requires a FULL COLD SHUTDOWN (power off completely, then power on manually) to activate.
#>
[CmdletBinding()]
param(
    [string]$WorkDir,
    [string]$PackageRoot,
    [string]$ReceiptPath,
    [switch]$LockWindowsUpdate,
    [switch]$NoShutdownPrompt,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Common.ps1')

$repoRoot = Get-DeckRepoRoot
$baseWork = if (-not [string]::IsNullOrWhiteSpace($WorkDir)) { $WorkDir } else { Join-Path $repoRoot '.work' }
if ([string]::IsNullOrWhiteSpace($PackageRoot)) {
    $PackageRoot = Join-Path $baseWork 'signed\Display'
}
if ([string]::IsNullOrWhiteSpace($ReceiptPath)) {
    $ReceiptPath = Join-Path $baseWork 'install-receipt.json'
}

$InstallAsSetFlag = [uint32]0x40  # DIIRFLAG_INSTALL_AS_SET
$MinFreeBytesC = 4GB
$SidecarDirs = @('amdfdans', 'amdfendr', 'amdocl', 'amdwin', 'amdxe')

$receipt = [ordered]@{
    Schema = 'deck-amd-adrenalin-install/v1'
    StartedAt = (Get-Date).ToUniversalTime().ToString('o')
    DryRun = [bool]$DryRun
    PackageRoot = $PackageRoot
    Method = 'DiInstallDriverW(DIIRFLAG_INSTALL_AS_SET) then manual full cold shutdown'
    AutomaticRollbackArmed = $false
    WuLockDisarmedForBoot = $false
    Preflight = [ordered]@{}
    Before = $null
    SidecarStaging = @()
    DiInstallDriver = $null
    AfterStage = $null
    PreShutdownDriverStoreTarget = @()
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
    $pre = Get-SystemPreflight
    $receipt.Preflight = $pre
    if (-not $pre.Is64Bit) { throw 'Must run in 64-bit Windows PowerShell 5.1.' }
    if (-not $DryRun -and -not $pre.IsAdministrator) {
        throw 'Must run elevated as Administrator.'
    }
    if (-not $pre.TestSigningOn) {
        throw 'Windows TESTSIGNING is OFF. Run "bcdedit /set {current} testsigning on" as Admin and reboot before installing.'
    }
    if (-not $pre.SecureBootOff) {
        throw "UEFI Secure Boot must be OFF (current UEFISecureBootEnabled=$($pre.UEFISecureBootEnabled))."
    }
    if (-not $pre.DeckGpuDetected) {
        throw "Steam Deck GPU (DEV_1435 OLED or DEV_163F LCD) was not detected."
    }
    $receipt.Before = $pre.Gpu
    if ($null -eq $pre.Gpu.ProblemCode -or [int]$pre.Gpu.ProblemCode -ne 0) {
        throw "Display GPU is not healthy before install (ProblemCode=$($pre.Gpu.ProblemCode))."
    }
    if ($pre.FreeSpaceCBytes -lt $MinFreeBytesC) {
        throw "Insufficient free space on C: ($($pre.FreeSpaceCGB) GB free; require at least 4.0 GB)."
    }

    # 1. Verify build-manifest.json and package integrity
    $manifestPath = Join-Path $PackageRoot 'build-manifest.json'
    Assert-FileLeaf $manifestPath 'Package build manifest (run Build-Package.ps1 first)'
    $manifest = [IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json

    $manifestSku = if ($manifest.PSObject.Properties.Name -contains 'Sku' -and -not [string]::IsNullOrWhiteSpace([string]$manifest.Sku)) { [string]$manifest.Sku } else { 'Oled' }
    if ($pre.DeckSku -and $manifestSku -ine $pre.DeckSku) {
        throw "SKU mismatch: package was built for Steam Deck $manifestSku, but this host is Steam Deck $($pre.DeckSku)."
    }

    $infName = [string]$manifest.Inf.Name
    $catName = [string]$manifest.Catalog.Name
    $payloadDirName = [string]$manifest.PayloadDirName
    $expectedThumbprint = ([string]$manifest.SignerThumbprint).Replace(' ', '').ToUpperInvariant()

    $infPath = Join-Path $PackageRoot $infName
    $catPath = Join-Path $PackageRoot $catName
    $kmdPath = Join-Path (Join-Path $PackageRoot $payloadDirName) 'amdkmdag.sys'
    $cerPath = Join-Path $PackageRoot ([string]$manifest.CertificateCer)
    foreach ($f in @($infPath, $catPath, $kmdPath, $cerPath)) {
        Assert-FileLeaf $f 'Signed package artifact'
    }

    $actualInfSha = Get-FileSha256 $infPath
    $actualCatSha = Get-FileSha256 $catPath
    $actualKmdSha = Get-FileSha256 $kmdPath
    if ($actualInfSha -ne ([string]$manifest.Inf.Sha256).ToUpperInvariant()) { throw "INF SHA256 mismatch: $actualInfSha" }
    if ($actualCatSha -ne ([string]$manifest.Catalog.Sha256).ToUpperInvariant()) { throw "CAT SHA256 mismatch: $actualCatSha" }
    if ($actualKmdSha -ne ([string]$manifest.PatchedKmdSignedSha256).ToUpperInvariant()) { throw "KMD SHA256 mismatch: $actualKmdSha" }

    foreach ($signedItem in @(@{Label='KMD';Path=$kmdPath}, @{Label='CAT';Path=$catPath})) {
        $sig = Get-AuthenticodeSignature -FilePath $signedItem.Path
        if ($null -eq $sig.SignerCertificate -or $sig.SignerCertificate.Thumbprint -ne $expectedThumbprint) {
            throw "$($signedItem.Label) signer thumbprint mismatch."
        }
        if ([string]$sig.Status -notin @('Valid', 'UnknownError')) {
            throw "$($signedItem.Label) signature is invalid: $($sig.Status) ($($sig.StatusMessage))"
        }
    }

    # 2. Trust the per-machine public .cer in LocalMachine\Root and LocalMachine\TrustedPublisher
    $cerObj = New-Object Security.Cryptography.X509Certificates.X509Certificate2($cerPath)
    if ($cerObj.Thumbprint -ne $expectedThumbprint) {
        throw "Public .cer thumbprint ($($cerObj.Thumbprint)) does not match manifest ($expectedThumbprint)."
    }
    $certTrust = @()
    foreach ($storeName in @('Root', 'TrustedPublisher')) {
        $ro = New-Object Security.Cryptography.X509Certificates.X509Store($storeName, 'LocalMachine')
        $ro.Open('ReadOnly')
        $already = (@($ro.Certificates | Where-Object { $_.Thumbprint -eq $expectedThumbprint }).Count -gt 0)
        $ro.Close()
        if ($already) {
            $certTrust += "LocalMachine\$storeName : trusted"
        } elseif ($DryRun) {
            $certTrust += "LocalMachine\$storeName : would import $cerPath"
        } else {
            $rw = New-Object Security.Cryptography.X509Certificates.X509Store($storeName, 'LocalMachine')
            $rw.Open('ReadWrite')
            $rw.Add($cerObj)
            $rw.Close()
            $certTrust += "LocalMachine\$storeName : imported"
        }
    }
    $receipt.Preflight.CertificateTrust = $certTrust
    $receipt.Preflight.SignerThumbprint = $expectedThumbprint
    $receipt.Preflight.DriverVersion = [string]$manifest.DriverVersion

    if ($DryRun) {
        Write-Host 'DRY RUN PASS: Preflight and package integrity succeeded. No system state was modified.' -ForegroundColor Green
        Save-Receipt
        $receipt | ConvertTo-Json -Depth 6
        return
    }

    # Re-verify KMD, CAT, and patched amdocl.cat (if present) now that the local cert is trusted in LocalMachine\Root
    $postTrustChecks = @(@{Label='KMD';Path=$kmdPath}, @{Label='CAT';Path=$catPath})
    $amdoclPatched = ($manifest.PSObject.Properties.Name -contains 'AmdoclPatched' -and [bool]$manifest.AmdoclPatched)
    if ($amdoclPatched) {
        $oclCatPath = Join-Path $PackageRoot 'amdocl\amdocl.cat'
        Assert-FileLeaf $oclCatPath 'Signed patched amdocl.cat'
        $postTrustChecks += @{Label='AMDOCL CAT';Path=$oclCatPath}
    }
    foreach ($signedItem in $postTrustChecks) {
        $sig = Get-AuthenticodeSignature -FilePath $signedItem.Path
        if ([string]$sig.Status -ne 'Valid') {
            throw "$($signedItem.Label) failed post-trust Authenticode check: $($sig.Status)"
        }
    }

    # 3-5. Disarm Windows Update GPU lock across the pending cold boot so PnP can activate
    #      the new driver cleanly (re-arm only if staging fails; user re-arms via wu-lock post-boot).
    $wuToken = Suspend-WuDriverLock
    $receipt.WuLockDisarmedForBoot = [bool]$wuToken.WasLocked
    $stagedOk = $false
    try {
        foreach ($sc in $SidecarDirs) {
            $scDir = Join-Path $PackageRoot $sc
            $scInf = @(Get-ChildItem -LiteralPath $scDir -Filter '*.inf' -File -ErrorAction SilentlyContinue | Select-Object -First 1)
            if ($scInf.Count -ne 1) { throw "Sidecar INF missing under $scDir" }
            $scOut = @(& "$env:SystemRoot\System32\pnputil.exe" /add-driver $scInf[0].FullName 2>&1 | ForEach-Object { "$_" })
            $scCode = $LASTEXITCODE
            $receipt.SidecarStaging += [ordered]@{
                Sidecar = $sc
                Inf = $scInf[0].FullName
                ExitCode = $scCode
                Output = ($scOut -join ' | ')
            }
            if ($scCode -ne 0 -and $scCode -ne 259) {
                throw "Failed to stage sidecar $sc (pnputil exit $scCode): $($scOut -join ' | ')"
            }
        }

        # CRITICAL INVARIANT: ZERO automatic rollback / dead-man switch.
        # Recovery is always manual and user-initiated via Rollback-Driver.ps1.
        $receipt.AutomaticRollbackArmed = $false

        if (-not ('DeckNewDevInstaller' -as [type])) {
            $pinvoke = @'
using System;
using System.Runtime.InteropServices;
public static class DeckNewDevInstaller {
    [DllImport("newdev.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool DiInstallDriverW(IntPtr hwndParent, string infPath, uint flags, out bool needReboot);
}
'@
            Add-Type -TypeDefinition $pinvoke -ErrorAction Stop
        }
        $needReboot = $false
        $ok = [DeckNewDevInstaller]::DiInstallDriverW([IntPtr]::Zero, $infPath, $InstallAsSetFlag, [ref]$needReboot)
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
        $stagedOk = $true
    } finally {
        if (-not $stagedOk) {
            Resume-WuDriverLock -Token $wuToken
        }
    }

    $receipt.AfterStage = Get-DeckGpuSnapshot
    $infPrefix = ([IO.Path]::GetFileNameWithoutExtension($infName)) + '.inf_amd64_*'
    $receipt.PreShutdownDriverStoreTarget = @(
        Get-ChildItem -LiteralPath "$env:SystemRoot\System32\DriverStore\FileRepository" -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like $infPrefix } |
            Select-Object -ExpandProperty FullName
    )
    Save-Receipt

    Write-Host ''
    Write-Host "SUCCESS: AMD Adrenalin $($manifest.RadeonSoftwareVersion) ($($manifest.DriverVersion), $manifestSku) is staged for next cold boot." -ForegroundColor Green
    Write-Host "Receipt: $ReceiptPath" -ForegroundColor Cyan
    Write-Host 'IMPORTANT: Perform a FULL COLD SHUTDOWN (power completely off, then power on manually).' -ForegroundColor Yellow
    Write-Host '           Do NOT use warm Restart - AMD 25.10 KMDs require a cold power cycle.' -ForegroundColor Yellow
    if ($receipt.WuLockDisarmedForBoot -or $LockWindowsUpdate) {
        Write-Host '           NOTE: Windows Update GPU lock (DenyDeviceIDs) is left DISARMED across the cold boot so PnP can activate the new driver.' -ForegroundColor Yellow
        Write-Host '           Re-arm it AFTER cold boot via: .\Invoke-DeckAmd.ps1 wu-lock' -ForegroundColor Yellow
    }
    Write-Host '           After cold boot, run ".\Invoke-DeckAmd.ps1 bind-sidecars", ".\Invoke-DeckAmd.ps1 wu-lock", and ".\Invoke-DeckAmd.ps1 verify".' -ForegroundColor Cyan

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
