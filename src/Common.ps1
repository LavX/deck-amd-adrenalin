#Requires -Version 5.1
# Shared helpers for LavX/deck-amd-adrenalin (pure Windows PowerShell 5.1, zero external runtime dependencies).

Set-StrictMode -Version Latest

$script:DeckOledHardwareIdExact = 'PCI\VEN_1002&DEV_1435&SUBSYS_01231002&REV_AE'
$script:DeckOledHardwareIdShort = 'PCI\VEN_1002&DEV_1435'
$script:DeckLcdHardwareIdExact  = 'PCI\VEN_1002&DEV_163F&SUBSYS_01231002&REV_AE'
$script:DeckLcdHardwareIdShort  = 'PCI\VEN_1002&DEV_163F'
$script:LocalCertSubject = 'CN=Deck AMD Adrenalin Local Test Signing'
$script:WuRestrictionsKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeviceInstall\Restrictions'
$script:WuDenyIdsKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeviceInstall\Restrictions\DenyDeviceIDs'

function Get-DeckRepoRoot {
    $here = $PSScriptRoot
    if ([IO.Path]::GetFileName($here) -ieq 'src') {
        return Split-Path -Parent $here
    }
    return $here
}

function Get-FileSha256 {
    param([Parameter(Mandatory)][string]$Path)
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToUpperInvariant()
}

function Assert-FileLeaf {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Label
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "$Label not found: $Path"
    }
}

function Test-IsAdministrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-DeckHardwareIdsForSku {
    param(
        [ValidateSet('Oled', 'Lcd', 'All')]
        [string]$Sku = 'All'
    )
    switch ($Sku) {
        'Oled' { return @($script:DeckOledHardwareIdExact, $script:DeckOledHardwareIdShort) }
        'Lcd'  { return @($script:DeckLcdHardwareIdExact, $script:DeckLcdHardwareIdShort) }
        'All'  {
            return @(
                $script:DeckOledHardwareIdExact,
                $script:DeckOledHardwareIdShort,
                $script:DeckLcdHardwareIdExact,
                $script:DeckLcdHardwareIdShort
            )
        }
    }
}

function Get-DeckGpuSku {
    $dev = Get-CimInstance Win32_PnPEntity -Filter "PNPClass='Display'" -ErrorAction SilentlyContinue |
        Where-Object {
            $_.PNPDeviceID -like 'PCI\VEN_1002&DEV_1435*' -or
            $_.PNPDeviceID -like 'PCI\VEN_1002&DEV_163F*'
        } |
        Select-Object -First 1
    if (-not $dev) {
        return [ordered]@{
            Detected = $false
            Sku = $null
            DeviceId = $null
            HardwareIdExact = $null
            HardwareIdShort = $null
            InstanceId = $null
            Name = $null
        }
    }
    $instId = [string]$dev.PNPDeviceID
    if ($instId -like 'PCI\VEN_1002&DEV_1435*') {
        return [ordered]@{
            Detected = $true
            Sku = 'Oled'
            DeviceId = '1435'
            HardwareIdExact = $script:DeckOledHardwareIdExact
            HardwareIdShort = $script:DeckOledHardwareIdShort
            InstanceId = $instId
            Name = [string]$dev.Name
        }
    }
    return [ordered]@{
        Detected = $true
        Sku = 'Lcd'
        DeviceId = '163F'
        HardwareIdExact = $script:DeckLcdHardwareIdExact
        HardwareIdShort = $script:DeckLcdHardwareIdShort
        InstanceId = $instId
        Name = [string]$dev.Name
    }
}

function Get-DeckGpuSnapshot {
    $skuInfo = Get-DeckGpuSku
    if (-not $skuInfo.Detected) { return $null }
    $instId = [string]$skuInfo.InstanceId
    $infName = $null; $drvVer = $null; $svcName = $null; $probCode = $null; $drvKey = $null
    try { $infName = [string](Get-PnpDeviceProperty -InstanceId $instId -KeyName 'DEVPKEY_Device_DriverInfPath' -ErrorAction Stop).Data } catch {}
    try { $drvVer = [string](Get-PnpDeviceProperty -InstanceId $instId -KeyName 'DEVPKEY_Device_DriverVersion' -ErrorAction Stop).Data } catch {}
    try { $svcName = [string](Get-PnpDeviceProperty -InstanceId $instId -KeyName 'DEVPKEY_Device_Service' -ErrorAction Stop).Data } catch {}
    try { $probCode = [int](Get-PnpDeviceProperty -InstanceId $instId -KeyName 'DEVPKEY_Device_ProblemCode' -ErrorAction Stop).Data } catch {}
    try { $drvKey = [string](Get-PnpDeviceProperty -InstanceId $instId -KeyName 'DEVPKEY_Device_Driver' -ErrorAction Stop).Data } catch {}
    return [ordered]@{
        Sku = $skuInfo.Sku
        DeviceId = $skuInfo.DeviceId
        HardwareIdExact = $skuInfo.HardwareIdExact
        HardwareIdShort = $skuInfo.HardwareIdShort
        InstanceId = $instId
        Name = $skuInfo.Name
        Status = $(if ($null -ne $probCode -and $probCode -eq 0) { 'OK' } else { 'Degraded' })
        ProblemCode = $probCode
        DriverInf = $infName
        DriverVersion = $drvVer
        Service = $svcName
        DriverKey = $drvKey
    }
}

function Get-SystemPreflight {
    $startOpts = ''
    try {
        $startOpts = [string](Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name 'SystemStartOptions' -ErrorAction Stop)
    } catch {}
    $secureBoot = -1
    try {
        $secureBoot = [int](Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -Name 'UEFISecureBootEnabled' -ErrorAction Stop)
    } catch {}
    $freeC = [Int64](Get-PSDrive -Name C).Free
    $gpu = Get-DeckGpuSnapshot
    return [ordered]@{
        Is64Bit = [Environment]::Is64BitProcess
        IsAdministrator = Test-IsAdministrator
        OsVersion = [Environment]::OSVersion.Version.ToString()
        SystemStartOptions = $startOpts.Trim()
        TestSigningOn = ($startOpts -match '(?i)\bTESTSIGNING\b')
        UEFISecureBootEnabled = $secureBoot
        SecureBootOff = ($secureBoot -eq 0)
        FreeSpaceCBytes = $freeC
        FreeSpaceCGB = [Math]::Round($freeC / 1GB, 2)
        Gpu = $gpu
        DeckSku = if ($null -ne $gpu) { $gpu.Sku } else { $null }
        DeckGpuDetected = ($null -ne $gpu)
        DeckOledDetected = ($null -ne $gpu -and $gpu.Sku -eq 'Oled')
    }
}

function Get-RegValueSafe {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name
    )
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        return Get-ItemPropertyValue -LiteralPath $Path -Name $Name -ErrorAction Stop
    } catch {
        return $null
    }
}

function Get-WuDriverLockState {
    $policyEnabled = $false
    $retro = $false
    $allIds = @()
    if (Test-Path -LiteralPath $script:WuRestrictionsKey) {
        $val = Get-RegValueSafe -Path $script:WuRestrictionsKey -Name 'DenyDeviceIDs'
        if ($null -ne $val -and [int]$val -eq 1) { $policyEnabled = $true }
        $rVal = Get-RegValueSafe -Path $script:WuRestrictionsKey -Name 'DenyDeviceIDsRetroactive'
        if ($null -ne $rVal -and [int]$rVal -eq 1) { $retro = $true }
    }
    if (Test-Path -LiteralPath $script:WuDenyIdsKey) {
        $props = Get-ItemProperty -LiteralPath $script:WuDenyIdsKey -ErrorAction SilentlyContinue
        if ($null -ne $props) {
            foreach ($p in $props.PSObject.Properties) {
                if ($p.Name -match '^PS(Path|ParentPath|ChildName|Drive|Provider)$') { continue }
                $v = [string]$p.Value
                if (-not [string]::IsNullOrWhiteSpace($v)) { $allIds += $v }
            }
        }
    }
    $deckKnown = Get-DeckHardwareIdsForSku -Sku 'All'
    $deckLocked = @($allIds | Where-Object { $deckKnown -contains $_ })
    $otherLocked = @($allIds | Where-Object { $deckKnown -notcontains $_ })
    return [ordered]@{
        PolicyEnabled = $policyEnabled
        DenyRetroactive = $retro
        LockedIds = $allIds
        DeckLockedIds = $deckLocked
        OtherLockedIds = $otherLocked
        IsDeckLocked = ($policyEnabled -and $deckLocked.Count -gt 0)
    }
}

function Set-WuDenyIdsList {
    param(
        [string[]]$Ids,
        [bool]$EnablePolicy
    )
    if ($EnablePolicy -and $null -ne $Ids -and $Ids.Count -gt 0) {
        if (-not (Test-Path -LiteralPath $script:WuRestrictionsKey)) {
            $null = New-Item -Path $script:WuRestrictionsKey -Force
        }
        Set-ItemProperty -LiteralPath $script:WuRestrictionsKey -Name 'DenyDeviceIDs' -Value 1 -Type DWord
        Set-ItemProperty -LiteralPath $script:WuRestrictionsKey -Name 'DenyDeviceIDsRetroactive' -Value 0 -Type DWord
        if (Test-Path -LiteralPath $script:WuDenyIdsKey) {
            Remove-Item -LiteralPath $script:WuDenyIdsKey -Recurse -Force
        }
        $null = New-Item -Path $script:WuDenyIdsKey -Force
        $idx = 1
        foreach ($id in @($Ids | Select-Object -Unique)) {
            Set-ItemProperty -LiteralPath $script:WuDenyIdsKey -Name ([string]$idx) -Value $id -Type String
            $idx++
        }
    } else {
        if (Test-Path -LiteralPath $script:WuDenyIdsKey) {
            Remove-Item -LiteralPath $script:WuDenyIdsKey -Recurse -Force
        }
        if (Test-Path -LiteralPath $script:WuRestrictionsKey) {
            Set-ItemProperty -LiteralPath $script:WuRestrictionsKey -Name 'DenyDeviceIDs' -Value 0 -Type DWord
        }
    }
}

function Suspend-WuDriverLock {
    $state = Get-WuDriverLockState
    if (-not $state.IsDeckLocked) {
        return [ordered]@{ WasLocked = $false; RemovedIds = @() }
    }
    if (-not (Test-IsAdministrator)) {
        throw 'Windows Update GPU driver lock (DenyDeviceIDs) is active and requires Administrator elevation to pause during installation.'
    }
    Write-Host 'Pausing Windows Update GPU driver lock (DenyDeviceIDs) for driver operation...' -ForegroundColor DarkCyan
    $remaining = @($state.OtherLockedIds)
    Set-WuDenyIdsList -Ids $remaining -EnablePolicy:($remaining.Count -gt 0)
    return [ordered]@{
        WasLocked = $true
        RemovedIds = @($state.DeckLockedIds)
    }
}

function Resume-WuDriverLock {
    param([hashtable]$Token)
    if ($null -eq $Token -or -not $Token.WasLocked -or @($Token.RemovedIds).Count -eq 0) { return }
    if (-not (Test-IsAdministrator)) { return }
    $state = Get-WuDriverLockState
    $merged = @($state.OtherLockedIds) + @($Token.RemovedIds)
    Set-WuDenyIdsList -Ids $merged -EnablePolicy $true
    Write-Host "Re-armed Windows Update GPU driver lock ($(@($Token.RemovedIds).Count) Steam Deck PCI ID(s))." -ForegroundColor DarkCyan
}

function Find-SevenZip {
    param([switch]$AutoBootstrap)
    $cmd = Get-Command '7z.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        'C:\Program Files\7-Zip\7z.exe',
        'C:\Program Files (x86)\7-Zip\7z.exe',
        (Join-Path (Get-DeckRepoRoot) '.tools\7zip\7z.exe')
    )
    foreach ($p in $candidates) {
        if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
    }
    if ($AutoBootstrap) {
        $winget = Get-Command 'winget.exe' -ErrorAction SilentlyContinue
        if (-not $winget) {
            throw '7z.exe not found and winget.exe is unavailable. Install 7-Zip manually from https://7-zip.org/.'
        }
        Write-Host 'Bootstrapping 7-Zip via winget (7zip.7zip)...' -ForegroundColor Cyan
        & $winget.Source install -e --id 7zip.7zip --accept-source-agreements --accept-package-agreements
        foreach ($p in @('C:\Program Files\7-Zip\7z.exe', 'C:\Program Files (x86)\7-Zip\7z.exe')) {
            if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
        }
    }
    return $null
}

function Find-SignTool {
    $cmd = Get-Command 'signtool.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $kitsBin = 'C:\Program Files (x86)\Windows Kits\10\bin'
    if (Test-Path -LiteralPath $kitsBin -PathType Container) {
        $found = Get-ChildItem -LiteralPath $kitsBin -Filter 'signtool.exe' -File -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match '\\x64\\signtool\.exe$' } |
            Sort-Object FullName -Descending |
            Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    $localTools = Join-Path (Get-DeckRepoRoot) '.tools'
    if (Test-Path -LiteralPath $localTools -PathType Container) {
        $found = Get-ChildItem -LiteralPath $localTools -Filter 'signtool.exe' -File -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match '\\x64\\signtool\.exe$' } |
            Sort-Object FullName -Descending |
            Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    return $null
}

function Find-Inf2Cat {
    param(
        [string]$ToolsRoot,
        [switch]$AutoBootstrap
    )
    if ([string]::IsNullOrWhiteSpace($ToolsRoot)) {
        $ToolsRoot = Join-Path (Get-DeckRepoRoot) '.tools'
    }
    $cmd = Get-Command 'Inf2Cat.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    # 1. Check installed Windows WDK
    $kitsBin = 'C:\Program Files (x86)\Windows Kits\10\bin'
    if (Test-Path -LiteralPath $kitsBin -PathType Container) {
        $found = Get-ChildItem -LiteralPath $kitsBin -Filter 'Inf2Cat.exe' -File -Recurse -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending |
            Select-Object -First 1
        if ($found) { return $found.FullName }
    }

    # 2. Check repo-local .tools\wdk
    $wdkDir = Join-Path $ToolsRoot 'wdk'
    if (Test-Path -LiteralPath $wdkDir -PathType Container) {
        $found = Get-ChildItem -LiteralPath $wdkDir -Filter 'Inf2Cat.exe' -File -Recurse -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending |
            Select-Object -First 1
        if ($found) { return $found.FullName }
    }

    if (-not $AutoBootstrap) { return $null }

    # 3. Auto-bootstrap Inf2Cat.exe + companion DLLs from official Microsoft NuGet Microsoft.Windows.WDK.x64
    Write-Host 'Bootstrapping Inf2Cat.exe from official Microsoft NuGet (Microsoft.Windows.WDK.x64)...' -ForegroundColor Cyan
    $null = New-Item -ItemType Directory -Path $wdkDir -Force
    $indexUrl = 'https://api.nuget.org/v3-flatcontainer/microsoft.windows.wdk.x64/index.json'
    $indexJson = Invoke-RestMethod -Uri $indexUrl -UseBasicParsing
    $versions = @($indexJson.versions)
    if ($versions.Count -eq 0) { throw 'Could not resolve Microsoft.Windows.WDK.x64 versions from NuGet.' }
    $preferred = @($versions | Where-Object { $_ -like '10.0.26100.*' })
    $ver = if ($preferred.Count -gt 0) { $preferred[$preferred.Count - 1] } else { $versions[$versions.Count - 1] }
    $nupkgUrl = "https://api.nuget.org/v3-flatcontainer/microsoft.windows.wdk.x64/$ver/microsoft.windows.wdk.x64.$ver.nupkg"
    $nupkgPath = Join-Path $wdkDir "wdk-$ver.nupkg"

    Write-Host "  Downloading Microsoft.Windows.WDK.x64 $ver..." -ForegroundColor Gray
    & "$env:SystemRoot\System32\curl.exe" -L --fail --http1.1 -o $nupkgPath $nupkgUrl
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $nupkgPath -PathType Leaf)) {
        throw "Failed to download WDK NuGet package from $nupkgUrl"
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($nupkgPath)
    try {
        foreach ($entry in $zip.Entries) {
            if ([string]::IsNullOrEmpty($entry.Name)) { continue }
            $norm = $entry.FullName.Replace('/', '\')
            if ($norm -match '(?i)^c\\bin\\[^\\]+\\x86\\(Inf2Cat\.exe|Microsoft\.UniversalStore\.HardwareWorkflow\..+\.dll|WindowsProtectedFiles\.xml|Inf2Cat\.exe\.config)$') {
                $dest = Join-Path $wdkDir $norm
                $parent = Split-Path -Parent $dest
                if (-not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $dest, $true)
            }
        }
    } finally {
        $zip.Dispose()
        Remove-Item -LiteralPath $nupkgPath -Force -ErrorAction SilentlyContinue
    }

    $extracted = Get-ChildItem -LiteralPath $wdkDir -Filter 'Inf2Cat.exe' -File -Recurse -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $extracted) {
        throw 'Inf2Cat.exe was not found inside the downloaded Microsoft.Windows.WDK.x64 NuGet package.'
    }
    return $extracted.FullName
}

function Get-OrCreateLocalSigningCert {
    param(
        [string]$Subject = $script:LocalCertSubject,
        [string]$Thumbprint
    )
    if (-not [string]::IsNullOrWhiteSpace($Thumbprint)) {
        $tp = $Thumbprint.Replace(' ', '').ToUpperInvariant()
        $certPath = "Cert:\CurrentUser\My\$tp"
        if (-not (Test-Path -LiteralPath $certPath)) {
            throw "Requested signing certificate not found in Cert:\CurrentUser\My: $tp"
        }
        $cert = Get-Item -LiteralPath $certPath
        if (-not $cert.HasPrivateKey) { throw "Certificate $tp has no accessible private key." }
        if ($cert.NotAfter -le (Get-Date)) { throw "Certificate $tp has expired." }
        return $cert
    }

    # Reuse an existing valid local test-signing cert created by this tool
    $existing = @(
        Get-ChildItem -LiteralPath 'Cert:\CurrentUser\My' -ErrorAction SilentlyContinue |
            Where-Object {
                $_.Subject -eq $Subject -and
                $_.HasPrivateKey -and
                $_.NotAfter -gt (Get-Date).AddDays(30) -and
                (@($_.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.37' -and $_.Format($false).Contains('Code Signing') }).Count -gt 0)
            } |
            Sort-Object NotAfter -Descending
    )
    if ($existing.Count -gt 0) {
        return $existing[0]
    }

    Write-Host "Generating per-machine local test-signing certificate ($Subject) in Cert:\CurrentUser\My..." -ForegroundColor Cyan
    $created = New-SelfSignedCertificate `
        -Type CodeSigningCert `
        -Subject $Subject `
        -CertStoreLocation 'Cert:\CurrentUser\My' `
        -HashAlgorithm SHA256 `
        -KeyLength 2048 `
        -KeyExportPolicy NonExportable `
        -NotAfter (Get-Date).AddYears(5)
    return $created
}

function Export-LocalCertPublicCer {
    param(
        [Parameter(Mandatory)][Security.Cryptography.X509Certificates.X509Certificate2]$Certificate,
        [Parameter(Mandatory)][string]$OutCerPath
    )
    $parent = Split-Path -Parent $OutCerPath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        $null = New-Item -ItemType Directory -Path $parent -Force
    }
    $bytes = $Certificate.Export([Security.Cryptography.X509Certificates.X509ContentType]::Cert)
    [IO.File]::WriteAllBytes($OutCerPath, $bytes)
}

function Invoke-SignDriverFile {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][Security.Cryptography.X509Certificates.X509Certificate2]$Certificate,
        [string]$SignToolPath
    )
    Assert-FileLeaf $FilePath 'File to sign'
    if (-not [string]::IsNullOrWhiteSpace($SignToolPath) -and (Test-Path -LiteralPath $SignToolPath -PathType Leaf)) {
        $saved = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $lines = @(& $SignToolPath sign /fd SHA256 /s My /sha1 $Certificate.Thumbprint $FilePath 2>&1 | ForEach-Object { "$_" })
            $code = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $saved
        }
        if ($code -ne 0) {
            throw "signtool sign failed for $FilePath (exit $code): $($lines -join ' | ')"
        }
    } else {
        $sig = Set-AuthenticodeSignature -FilePath $FilePath -Certificate $Certificate -HashAlgorithm SHA256
        if ($null -eq $sig -or $null -eq $sig.SignerCertificate -or $sig.SignerCertificate.Thumbprint -ne $Certificate.Thumbprint) {
            throw "Set-AuthenticodeSignature failed for $FilePath (Status=$($sig.Status), Message=$($sig.StatusMessage))"
        }
        # Note: UnknownError is expected when signing before Install-Driver.ps1 trusts the local cert in LocalMachine\Root.
        if ([string]$sig.Status -notin @('Valid', 'UnknownError')) {
            throw "Unexpected signature status after signing $FilePath`: $($sig.Status) ($($sig.StatusMessage))"
        }
    }
}

function Test-CatalogIntegrity {
    param(
        [Parameter(Mandatory)][string]$CatalogPath,
        [Parameter(Mandatory)][string]$PackageDirectory,
        [Parameter(Mandatory)][string]$ExpectedThumbprint,
        [string[]]$FilePaths,
        [string]$SignToolPath
    )
    Assert-FileLeaf $CatalogPath 'Catalog file'
    $catSig = Get-AuthenticodeSignature -FilePath $CatalogPath
    if ($null -eq $catSig.SignerCertificate -or $catSig.SignerCertificate.Thumbprint -ne $ExpectedThumbprint) {
        throw "Catalog signer thumbprint mismatch for $CatalogPath"
    }
    if ([string]$catSig.Status -notin @('Valid', 'UnknownError')) {
        throw "Catalog signature invalid: $($catSig.Status) ($($catSig.StatusMessage))"
    }

    $targetFiles = if ($null -ne $FilePaths -and $FilePaths.Count -gt 0) {
        @($FilePaths | ForEach-Object { [IO.Path]::GetFullPath($_) })
    } else {
        @(Get-ChildItem -LiteralPath $PackageDirectory -File -Recurse |
            Where-Object { $_.FullName -ne [IO.Path]::GetFullPath($CatalogPath) } |
            Select-Object -ExpandProperty FullName)
    }

    if (-not [string]::IsNullOrWhiteSpace($SignToolPath) -and (Test-Path -LiteralPath $SignToolPath -PathType Leaf)) {
        # If cert is already trusted in LocalMachine\Root, verify full /pa /c membership via signtool
        $rootStore = New-Object Security.Cryptography.X509Certificates.X509Store('Root', 'LocalMachine')
        $rootStore.Open('ReadOnly')
        $isTrusted = (@($rootStore.Certificates | Where-Object { $_.Thumbprint -eq $ExpectedThumbprint }).Count -gt 0)
        $rootStore.Close()
        if ($isTrusted) {
            $saved = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                foreach ($fp in $targetFiles) {
                    $out = @(& $SignToolPath verify /pa /c $CatalogPath $fp 2>&1 | ForEach-Object { "$_" })
                    if ($LASTEXITCODE -ne 0) {
                        throw "signtool catalog verification failed for $([IO.Path]::GetFileName($fp)): $($out -join ' | ')"
                    }
                }
            } finally {
                $ErrorActionPreference = $saved
            }
            return [ordered]@{ Method = 'signtool /pa /c'; CertTrustedLocally = $true; CheckedMembers = $targetFiles.Count; Verified = $true }
        }
    }

    # Native Win32 WinTrust CryptCAT fallback (zero Windows SDK required; works before LocalMachine\Root trust)
    if (-not ('DeckWinTrustCatalog' -as [type])) {
        $catCs = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;

public static class DeckWinTrustCatalog {
    [DllImport("wintrust.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CryptCATOpen(string pwszFileName, uint fdwOpenFlags, IntPtr hProv, uint dwPublicVersion, uint dwEncodingType);
    [DllImport("wintrust.dll", SetLastError = true)]
    private static extern bool CryptCATClose(IntPtr hCatalog);
    [DllImport("wintrust.dll", SetLastError = true)]
    private static extern IntPtr CryptCATEnumerateMember(IntPtr hCatalog, IntPtr pPrevMember);
    [DllImport("wintrust.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CryptCATAdminAcquireContext2(out IntPtr phCatAdmin, ref Guid pgSubsystem, string pwszHashAlgorithm, IntPtr pStrongHashPolicy, uint dwFlags);
    [DllImport("wintrust.dll", SetLastError = true)]
    private static extern bool CryptCATAdminReleaseContext(IntPtr hCatAdmin, uint dwFlags);
    [DllImport("wintrust.dll", SetLastError = true)]
    private static extern bool CryptCATAdminCalcHashFromFileHandle2(IntPtr hCatAdmin, IntPtr hFile, ref uint pcbHash, byte[] pbHash, uint dwFlags);

    public static int VerifyMembers(string catPath, string[] filePaths) {
        var catHashes = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        IntPtr hCat = CryptCATOpen(catPath, 0, IntPtr.Zero, 0, 0);
        if (hCat == IntPtr.Zero || hCat == new IntPtr(-1))
            throw new InvalidOperationException("CryptCATOpen failed with Win32 error " + Marshal.GetLastWin32Error());
        try {
            IntPtr prev = IntPtr.Zero;
            while (true) {
                IntPtr mem = CryptCATEnumerateMember(hCat, prev);
                if (mem == IntPtr.Zero) break;
                IntPtr tagPtr = Marshal.ReadIntPtr(mem, IntPtr.Size);
                if (tagPtr != IntPtr.Zero) {
                    string tag = Marshal.PtrToStringUni(tagPtr);
                    if (!string.IsNullOrEmpty(tag)) catHashes.Add(tag);
                }
                IntPtr indPtr = Marshal.ReadIntPtr(mem, IntPtr.Size == 8 ? 48 : 32);
                if (indPtr != IntPtr.Zero) {
                    int digOff = IntPtr.Size == 8 ? 48 : 24;
                    int cb = Marshal.ReadInt32(indPtr, digOff);
                    IntPtr pb = Marshal.ReadIntPtr(indPtr, digOff + IntPtr.Size);
                    if (cb > 0 && cb <= 64 && pb != IntPtr.Zero) {
                        byte[] d = new byte[cb];
                        Marshal.Copy(pb, d, 0, cb);
                        catHashes.Add(BitConverter.ToString(d).Replace("-", ""));
                    }
                }
                prev = mem;
            }
        } finally {
            CryptCATClose(hCat);
        }

        Guid driverActionVerify = new Guid("F750E6C3-38EE-11D1-85E5-00C04FC295EE");
        IntPtr hAdmin;
        if (!CryptCATAdminAcquireContext2(out hAdmin, ref driverActionVerify, "SHA256", IntPtr.Zero, 0))
            throw new InvalidOperationException("CryptCATAdminAcquireContext2 failed with Win32 error " + Marshal.GetLastWin32Error());
        var missing = new List<string>();
        try {
            foreach (string fp in filePaths) {
                using (var fs = new FileStream(fp, FileMode.Open, FileAccess.Read, FileShare.ReadWrite)) {
                    uint cb = 0;
                    CryptCATAdminCalcHashFromFileHandle2(hAdmin, fs.SafeFileHandle.DangerousGetHandle(), ref cb, null, 0);
                    if (cb == 0) throw new InvalidOperationException("Zero hash size for " + fp);
                    byte[] hash = new byte[cb];
                    if (!CryptCATAdminCalcHashFromFileHandle2(hAdmin, fs.SafeFileHandle.DangerousGetHandle(), ref cb, hash, 0))
                        throw new InvalidOperationException("CryptCATAdminCalcHashFromFileHandle2 failed for " + fp + ": " + Marshal.GetLastWin32Error());
                    string hex = BitConverter.ToString(hash).Replace("-", "");
                    if (!catHashes.Contains(hex)) missing.Add(Path.GetFileName(fp));
                }
            }
        } finally {
            CryptCATAdminReleaseContext(hAdmin, 0);
        }
        if (missing.Count > 0)
            throw new InvalidOperationException("Catalog missing " + missing.Count + " member(s): " + string.Join(", ", missing.ToArray()));
        return filePaths.Length;
    }
}
'@
        Add-Type -TypeDefinition $catCs -ErrorAction Stop
    }
    $checkedCount = [DeckWinTrustCatalog]::VerifyMembers([IO.Path]::GetFullPath($CatalogPath), [string[]]$targetFiles)
    return [ordered]@{ Method = 'WinTrust CryptCAT (SHA256)'; CertTrustedLocally = ([string]$catSig.Status -eq 'Valid'); CheckedMembers = $checkedCount; Verified = $true }
}

function Invoke-DownloadAmdInstaller {
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$OutFile,
        [string]$ExpectedSha256
    )
    $parent = Split-Path -Parent $OutFile
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        $null = New-Item -ItemType Directory -Path $parent -Force
    }
    if (Test-Path -LiteralPath $OutFile -PathType Leaf) {
        if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
            $have = Get-FileSha256 $OutFile
            if ($have -eq $ExpectedSha256.ToUpperInvariant()) {
                Write-Host "Using existing verified installer: $OutFile" -ForegroundColor Green
                return $OutFile
            }
            Write-Warning "Existing file hash ($have) does not match expected ($ExpectedSha256); re-downloading..."
        } else {
            $sig = Get-AuthenticodeSignature -FilePath $OutFile
            if ([string]$sig.Status -eq 'Valid' -and [string]$sig.SignerCertificate.Subject -match 'Advanced Micro Devices') {
                Write-Host "Using existing AMD-signed installer: $OutFile" -ForegroundColor Green
                return $OutFile
            }
        }
    }

    Write-Host "Downloading official AMD installer from $Url ..." -ForegroundColor Cyan
    & "$env:SystemRoot\System32\curl.exe" -L --fail --http1.1 --speed-time 30 --speed-limit 1024 `
        -H 'Referer: https://www.amd.com/' `
        -A 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36' `
        -o $OutFile $Url
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $OutFile -PathType Leaf)) {
        throw "Download failed from $Url (curl exit $LASTEXITCODE). If AMD changed CDN paths, download manually from https://www.amd.com/ and pass -InstallerPath."
    }

    $sig = Get-AuthenticodeSignature -FilePath $OutFile
    if ([string]$sig.Status -ne 'Valid' -or [string]$sig.SignerCertificate.Subject -notmatch 'Advanced Micro Devices') {
        throw "Downloaded file failed AMD Authenticode verification (Status=$($sig.Status), Subject=$($sig.SignerCertificate.Subject))."
    }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
        $actual = Get-FileSha256 $OutFile
        if ($actual -ne $ExpectedSha256.ToUpperInvariant()) {
            throw "Downloaded installer SHA256 mismatch: expected $ExpectedSha256, got $actual"
        }
    }
    return $OutFile
}

function Find-Display2SourceInfo {
    param([Parameter(Mandatory)][string]$ExtractedRoot)
    $wt6a = Join-Path $ExtractedRoot 'Packages\Drivers\Display2\WT6A_INF'
    if (-not (Test-Path -LiteralPath $wt6a -PathType Container)) {
        # Fallback for RDNA 1/2-only single-branch installers (-a.exe)
        $alt = Join-Path $ExtractedRoot 'Packages\Drivers\Display\WT6A_INF'
        if (Test-Path -LiteralPath $alt -PathType Container) {
            $wt6a = $alt
        } else {
            throw "Could not find Packages\Drivers\Display2\WT6A_INF (or Display\WT6A_INF) under $ExtractedRoot"
        }
    }
    $infs = @(Get-ChildItem -LiteralPath $wt6a -Filter 'u*.inf' -File)
    if ($infs.Count -ne 1) {
        throw "Expected exactly one official u*.inf under $wt6a, found $($infs.Count)."
    }
    $infPath = $infs[0].FullName
    $text = [IO.File]::ReadAllText($infPath, [Text.Encoding]::ASCII)

    $drvVerMatch = [regex]::Match($text, '(?im)^DriverVer\s*=\s*(?<date>[^,\r\n]+)\s*,\s*(?<ver>[^\r\n]+)')
    if (-not $drvVerMatch.Success) { throw "DriverVer not found in $infPath" }
    $catMatch = [regex]::Match($text, '(?im)^CatalogFile\s*=\s*(?<cat>[^\r\n]+)')
    if (-not $catMatch.Success) { throw "CatalogFile not found in $infPath" }
    $svcBinMatch = [regex]::Match($text, '(?im)^ServiceBinary\s*=\s*%13%\\(?<dir>B\d+)\\amdkmdag\.sys')
    if (-not $svcBinMatch.Success) { throw "ServiceBinary B0xxxxx payload directory not found in $infPath" }
    $addSvcMatch = [regex]::Match($text, '(?im)^AddService\s*=\s*(?<svc>amduw[^\s,]+)\s*,')
    if (-not $addSvcMatch.Success) { throw "KMD AddService name not found in $infPath" }
    $relVerMatch = [regex]::Match($text, '(?im)ReleaseVersion,,\s*"(?<val>[^"]+)"')
    $swVerMatch = [regex]::Match($text, '(?im)RadeonSoftwareVersion,,\s*"(?<val>[^"]+)"')
    $amdWinMatch = [regex]::Match($text, '(?im)^\s*CopyINF\s*=\s*(?<path>\.\\amdwin\\amdwin-[^\r\n]+\.inf)')
    if (-not $amdWinMatch.Success) { throw "amdwin CopyINF not found in $infPath" }

    $payloadDirName = $svcBinMatch.Groups['dir'].Value.Trim()
    $payloadFull = Join-Path $wt6a $payloadDirName
    if (-not (Test-Path -LiteralPath $payloadFull -PathType Container)) {
        throw "Payload directory $payloadFull missing."
    }

    return [ordered]@{
        Wt6aRoot = $wt6a
        OfficialInfPath = $infPath
        OfficialInfName = $infs[0].Name
        OfficialCatalogName = $catMatch.Groups['cat'].Value.Trim()
        DriverDate = $drvVerMatch.Groups['date'].Value.Trim()
        DriverVersion = $drvVerMatch.Groups['ver'].Value.Trim()
        PayloadDirName = $payloadDirName
        PayloadDirPath = $payloadFull
        KmdPath = Join-Path $payloadFull 'amdkmdag.sys'
        ServiceName = $addSvcMatch.Groups['svc'].Value.Trim()
        ReleaseVersion = if ($relVerMatch.Success) { $relVerMatch.Groups['val'].Value.Trim() } else { '' }
        RadeonSoftwareVersion = if ($swVerMatch.Success) { $swVerMatch.Groups['val'].Value.Trim() } else { '' }
        AmdWinCopyInf = $amdWinMatch.Groups['path'].Value.Trim()
    }
}

function Get-InfSourceDisksFiles {
    param([Parameter(Mandatory)][string]$InfPath)
    $text = [IO.File]::ReadAllText($InfPath, [Text.Encoding]::ASCII)
    $match = [regex]::Match($text, '(?ms)^\[SourceDisksFiles\]\s*\r?\n(?<body>.*?)(?=^\[|\z)')
    if (-not $match.Success) { throw "[SourceDisksFiles] missing in $InfPath" }
    $names = @()
    foreach ($rawLine in ($match.Groups['body'].Value -split '\r?\n')) {
        $line = ($rawLine -split ';', 2)[0].Trim()
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $parts = $line -split '=', 2
        if ($parts.Count -ne 2) { throw "Malformed SourceDisksFiles line in $InfPath`: $rawLine" }
        $names += $parts[0].Trim()
    }
    return @($names)
}

function Expand-AmdInstaller {
    param(
        [Parameter(Mandatory)][string]$InstallerPath,
        [Parameter(Mandatory)][string]$OutDir,
        [Parameter(Mandatory)][string]$SevenZipPath,
        [switch]$Display2Only,
        [switch]$ExcludeUiInstallers
    )
    Assert-FileLeaf $InstallerPath 'AMD Adrenalin installer'
    Assert-FileLeaf $SevenZipPath '7-Zip executable'
    if (-not (Test-Path -LiteralPath $OutDir -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $OutDir -Force
    }

    $selectors = if ($Display2Only) {
        @('Packages\Drivers\Display2\*', 'Config\InstallManifest.json')
    } else {
        @('Packages\Drivers\Display2\WT6A_INF\*', 'Bin64\AMDSoftwareCompatibilityTool.exe', 'Bin64\ADDL_Common.dll', 'Config\InstallManifest.json')
    }
    $exclusions = @()
    if ($ExcludeUiInstallers) {
        # Exclude only ccc2_install.exe (archive-only UI installer, NOT in SourceDisksFiles).
        # Keep amdinstallmanager.msi because u*.inf declares it in [SourceDisksFiles] and Inf2Cat requires it.
        $exclusions += @('-x!*ccc2_install.exe')
    }

    $argsList = @('x', '-y', '-aoa', ("-o{0}" -f $OutDir), [IO.Path]::GetFullPath($InstallerPath)) + $selectors + $exclusions
    & $SevenZipPath @argsList
    if ($LASTEXITCODE -ne 0) {
        throw "7z.exe extraction failed with exit code $LASTEXITCODE."
    }

    # Fallback for RDNA 1/2-only single-branch installers (-a.exe) without Display2
    if (-not (Test-Path -LiteralPath (Join-Path $OutDir 'Packages\Drivers\Display2\WT6A_INF') -PathType Container)) {
        $fbArgs = @('x', '-y', '-aoa', ("-o{0}" -f $OutDir), [IO.Path]::GetFullPath($InstallerPath), 'Packages\Drivers\Display\*') + $exclusions
        & $SevenZipPath @fbArgs
        if ($LASTEXITCODE -ne 0) {
            throw "7z.exe fallback extraction of Packages\Drivers\Display\* failed ($LASTEXITCODE)."
        }
    }
}

function Expand-AmdUiOnly {
    param(
        [Parameter(Mandatory)][string]$InstallerPath,
        [Parameter(Mandatory)][string]$OutDir,
        [Parameter(Mandatory)][string]$SevenZipPath
    )
    Assert-FileLeaf $InstallerPath 'AMD Adrenalin installer'
    Assert-FileLeaf $SevenZipPath '7-Zip executable'
    if (-not (Test-Path -LiteralPath $OutDir -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $OutDir -Force
    }
    $selectors = @(
        'Packages\Drivers\Display2\WT6A_INF\*\ccc2_install.exe',
        'Bin64\AMDSoftwareCompatibilityTool.exe',
        'Bin64\ADDL_Common.dll'
    )
    $argsList = @('x', '-y', '-aoa', ("-o{0}" -f $OutDir), [IO.Path]::GetFullPath($InstallerPath)) + $selectors
    & $SevenZipPath @argsList
    if ($LASTEXITCODE -ne 0) {
        throw "7z.exe UI-only extraction failed with exit code $LASTEXITCODE."
    }
    $ccc2 = @(Get-ChildItem -LiteralPath $OutDir -Filter 'ccc2_install.exe' -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1)
    if ($ccc2.Count -eq 0) {
        $fbArgs = @('x', '-y', '-aoa', ("-o{0}" -f $OutDir), [IO.Path]::GetFullPath($InstallerPath), 'Packages\Drivers\Display\WT6A_INF\*\ccc2_install.exe')
        & $SevenZipPath @fbArgs
        if ($LASTEXITCODE -ne 0) {
            throw "7z.exe fallback UI extraction failed ($LASTEXITCODE)."
        }
        $ccc2 = @(Get-ChildItem -LiteralPath $OutDir -Filter 'ccc2_install.exe' -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1)
    }
    if ($ccc2.Count -eq 0) {
        throw "ccc2_install.exe was not found inside $InstallerPath."
    }
    $compat = Join-Path $OutDir 'Bin64\AMDSoftwareCompatibilityTool.exe'
    $addl = Join-Path $OutDir 'Bin64\ADDL_Common.dll'
    Assert-FileLeaf $compat 'AMDSoftwareCompatibilityTool.exe'
    Assert-FileLeaf $addl 'ADDL_Common.dll'
    return [ordered]@{
        Ccc2InstallerPath = $ccc2[0].FullName
        CompatToolPath = $compat
        AddlCommonPath = $addl
    }
}

function Import-TemporaryPfxCert {
    param(
        [Parameter(Mandatory)][string]$PfxPath,
        [string]$PfxPassword = ''
    )
    Assert-FileLeaf $PfxPath 'Signing PFX file'
    $flags = [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::UserKeySet -bor
             [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::PersistKeySet
    $cert = New-Object Security.Cryptography.X509Certificates.X509Certificate2($PfxPath, $PfxPassword, $flags)
    if (-not $cert.HasPrivateKey) { throw 'Imported PFX certificate has no private key.' }
    if ($cert.NotAfter -le (Get-Date)) { throw 'Imported PFX certificate has expired.' }
    $store = New-Object Security.Cryptography.X509Certificates.X509Store('My', 'CurrentUser')
    $store.Open('ReadWrite')
    $existed = (@($store.Certificates | Where-Object { $_.Thumbprint -eq $cert.Thumbprint }).Count -gt 0)
    if (-not $existed) {
        $store.Add($cert)
    }
    $store.Close()
    $storeCert = Get-Item -LiteralPath ("Cert:\CurrentUser\My\$($cert.Thumbprint)")
    return [ordered]@{
        Certificate = $storeCert
        Thumbprint = $storeCert.Thumbprint
        AddedTemporarily = (-not $existed)
    }
}

function Remove-TemporaryPfxCert {
    param([string]$Thumbprint)
    if ([string]::IsNullOrWhiteSpace($Thumbprint)) { return }
    $store = New-Object Security.Cryptography.X509Certificates.X509Store('My', 'CurrentUser')
    $store.Open('ReadWrite')
    try {
        foreach ($c in @($store.Certificates | Where-Object { $_.Thumbprint -eq $Thumbprint })) {
            $store.Remove($c)
        }
    } finally {
        $store.Close()
    }
}

function Invoke-SignDisplayPackage {
    param(
        [Parameter(Mandatory)][string]$DisplayRoot,
        [Parameter(Mandatory)][string]$InfName,
        [Parameter(Mandatory)][string]$CatalogName,
        [Parameter(Mandatory)][string]$PayloadDirName,
        [Parameter(Mandatory)][Security.Cryptography.X509Certificates.X509Certificate2]$Certificate,
        [Parameter(Mandatory)][string]$Inf2CatPath,
        [string]$SignToolPath,
        [string]$CerFileName = 'deck-amd-local-test.cer'
    )
    $destInfPath = Join-Path $DisplayRoot $InfName
    $destPayloadDir = Join-Path $DisplayRoot $PayloadDirName
    $destKmdPath = Join-Path $destPayloadDir 'amdkmdag.sys'
    $destCatPath = Join-Path $DisplayRoot $CatalogName
    $cerPath = Join-Path $DisplayRoot $CerFileName

    Assert-FileLeaf $destInfPath 'Display INF'
    Assert-FileLeaf $destKmdPath 'Patched KMD'
    Assert-FileLeaf $Inf2CatPath 'Inf2Cat.exe'

    Export-LocalCertPublicCer -Certificate $Certificate -OutCerPath $cerPath
    Invoke-SignDriverFile -FilePath $destKmdPath -Certificate $Certificate -SignToolPath $SignToolPath

    # Build .cat in a short isolated temp dir to stay under Inf2Cat's 99-char path limit
    $shortTempBase = Join-Path $env:TEMP ('dka-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    try {
        $catPayload = Join-Path $shortTempBase $PayloadDirName
        if ($catPayload.Length -gt 99) {
            $shortTempBase = Join-Path ([IO.Path]::GetPathRoot($DisplayRoot)) ('dka-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            $catPayload = Join-Path $shortTempBase $PayloadDirName
        }
        $null = New-Item -ItemType Directory -Path $catPayload -Force

        $srcVol = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($destInfPath))
        $tmpVol = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($shortTempBase))
        $sameVol = ($srcVol -ieq $tmpVol)
        if ($sameVol) {
            $null = New-Item -ItemType HardLink -Path (Join-Path $shortTempBase $InfName) -Target $destInfPath
        } else {
            Copy-Item -LiteralPath $destInfPath -Destination (Join-Path $shortTempBase $InfName) -Force
        }
        foreach ($f in @(Get-ChildItem -LiteralPath $destPayloadDir -File)) {
            $dst = Join-Path $catPayload $f.Name
            if ($sameVol) {
                $null = New-Item -ItemType HardLink -Path $dst -Target $f.FullName
            } else {
                Copy-Item -LiteralPath $f.FullName -Destination $dst -Force
            }
        }

        $saved = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $inf2CatOut = @(& $Inf2CatPath ("/driver:{0}" -f $shortTempBase) /os:10_X64 /uselocaltime 2>&1 | ForEach-Object { "$_" })
            $inf2CatCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $saved
        }
        $workCat = Join-Path $shortTempBase $CatalogName
        if ($inf2CatCode -ne 0 -or -not (Test-Path -LiteralPath $workCat -PathType Leaf)) {
            throw "Inf2Cat.exe failed ($inf2CatCode): $($inf2CatOut -join ' | ')"
        }

        Invoke-SignDriverFile -FilePath $workCat -Certificate $Certificate -SignToolPath $SignToolPath
        $catVerify = Test-CatalogIntegrity -CatalogPath $workCat -PackageDirectory $shortTempBase -ExpectedThumbprint $Certificate.Thumbprint -SignToolPath $SignToolPath
        Copy-Item -LiteralPath $workCat -Destination $destCatPath -Force
    } finally {
        if (Test-Path -LiteralPath $shortTempBase) {
            Remove-Item -LiteralPath $shortTempBase -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    return [ordered]@{
        CatalogPath = $destCatPath
        CatalogSha256 = Get-FileSha256 $destCatPath
        CatalogBytes = (Get-Item -LiteralPath $destCatPath).Length
        SignedKmdSha256 = Get-FileSha256 $destKmdPath
        SignedKmdBytes = (Get-Item -LiteralPath $destKmdPath).Length
        CerFileName = $CerFileName
        SignerSubject = $Certificate.Subject
        SignerThumbprint = $Certificate.Thumbprint
        CatalogVerification = $catVerify
    }
}

function Invoke-SignAmdoclSidecar {
    param(
        [Parameter(Mandatory)][string]$AmdoclDir,
        [Parameter(Mandatory)][Security.Cryptography.X509Certificates.X509Certificate2]$Certificate,
        [Parameter(Mandatory)][string]$Inf2CatPath,
        [string]$SignToolPath,
        [string]$InfName = 'amdocl.inf',
        [string]$CatalogName = 'amdocl.cat',
        [string[]]$PatchedDllNames = @('amdocl64.dll', 'amdocl32.dll', 'amdhip64_6.dll')
    )
    $infPath = Join-Path $AmdoclDir $InfName
    $catPath = Join-Path $AmdoclDir $CatalogName
    Assert-FileLeaf $infPath 'amdocl sidecar INF'
    Assert-FileLeaf $Inf2CatPath 'Inf2Cat.exe'

    # Sign patched compute DLLs first so Inf2Cat hashes the final signed binaries
    $signedDlls = [ordered]@{}
    foreach ($dllName in $PatchedDllNames) {
        $dllPath = Join-Path $AmdoclDir $dllName
        if (Test-Path -LiteralPath $dllPath -PathType Leaf) {
            Invoke-SignDriverFile -FilePath $dllPath -Certificate $Certificate -SignToolPath $SignToolPath
            $signedDlls[$dllName] = [ordered]@{
                Bytes  = (Get-Item -LiteralPath $dllPath).Length
                Sha256 = Get-FileSha256 $dllPath
            }
        }
    }

    $expectedMembers = @(Get-InfSourceDisksFiles -InfPath $infPath)
    $shortTempBase = Join-Path $env:TEMP ('dka-ocl-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    try {
        if ($shortTempBase.Length -gt 80) {
            $shortTempBase = Join-Path ([IO.Path]::GetPathRoot($AmdoclDir)) ('dka-ocl-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        }
        $null = New-Item -ItemType Directory -Path $shortTempBase -Force

        $srcVol = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($infPath))
        $tmpVol = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($shortTempBase))
        $sameVol = ($srcVol -ieq $tmpVol)

        foreach ($fn in (@($InfName) + $expectedMembers)) {
            $sf = Join-Path $AmdoclDir $fn
            Assert-FileLeaf $sf "amdocl catalog member $fn"
            $df = Join-Path $shortTempBase $fn
            if ($sameVol) {
                $null = New-Item -ItemType HardLink -Path $df -Target $sf
            } else {
                Copy-Item -LiteralPath $sf -Destination $df -Force
            }
        }

        $saved = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $inf2CatOut = @(& $Inf2CatPath ("/driver:{0}" -f $shortTempBase) /os:10_X64 /uselocaltime 2>&1 | ForEach-Object { "$_" })
            $inf2CatCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $saved
        }
        $workCat = Join-Path $shortTempBase $CatalogName
        if ($inf2CatCode -ne 0 -or -not (Test-Path -LiteralPath $workCat -PathType Leaf)) {
            throw "Inf2Cat.exe failed for amdocl sidecar ($inf2CatCode): $($inf2CatOut -join ' | ')"
        }

        Invoke-SignDriverFile -FilePath $workCat -Certificate $Certificate -SignToolPath $SignToolPath
        $catVerify = Test-CatalogIntegrity -CatalogPath $workCat -PackageDirectory $shortTempBase -ExpectedThumbprint $Certificate.Thumbprint -SignToolPath $SignToolPath
        Copy-Item -LiteralPath $workCat -Destination $catPath -Force
    } finally {
        if (Test-Path -LiteralPath $shortTempBase) {
            Remove-Item -LiteralPath $shortTempBase -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    return [ordered]@{
        CatalogPath = $catPath
        CatalogSha256 = Get-FileSha256 $catPath
        CatalogBytes = (Get-Item -LiteralPath $catPath).Length
        MemberCount = $expectedMembers.Count + 1
        SignedDlls = $signedDlls
        SignerSubject = $Certificate.Subject
        SignerThumbprint = $Certificate.Thumbprint
        CatalogVerification = $catVerify
    }
}
