#Requires -Version 5.1
<#
.SYNOPSIS
    Post-boot Microsoft WHQL sidecar binder for Steam Deck OLED/LCD AMD Adrenalin installs.
.DESCRIPTION
    Fixes unbound or stale AMD SoftwareComponents after DIIRFLAG_INSTALL_AS_SET installs:
      - Binds Microsoft WHQL-signed amdocl.inf (OpenCL + HIP 6 + HIP-RT) to SWC\AMDOCL-25.10
      - Binds Microsoft WHQL-signed amdfdans.inf (AMD AI Audio Noise Suppression) to SWC\AMDFDANS-1.0.0
      - Binds Microsoft WHQL-signed amdwin-*.inf, amdfendr.inf, and amdxe.inf
      - Runs regamdcomp.exe and ensures OpenCLDriverName / OpenCLDriverNameWow are registered on the
        active display class key so OpenCL.dll discovers the AMD OpenCL platform immediately.
    Supports -DryRun for strictly read-only diagnostics.
#>
[CmdletBinding()]
param(
    [string]$PackageRoot,
    [string]$WorkDir,
    [string]$ReceiptPath,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Common.ps1')

$repoRoot = Get-DeckRepoRoot
$baseWork = if (-not [string]::IsNullOrWhiteSpace($WorkDir)) { $WorkDir } else { Join-Path $repoRoot '.work' }
if ([string]::IsNullOrWhiteSpace($ReceiptPath)) {
    $ReceiptPath = Join-Path $baseWork 'sidecar-sync-receipt.json'
}

function Parse-InfDriverVer {
    param([string]$InfPath)
    $text = [IO.File]::ReadAllText($InfPath, [Text.Encoding]::ASCII)
    $m = [regex]::Match($text, '(?im)^DriverVer\s*=\s*(?<date>[^,\r\n]+)\s*,\s*(?<ver>[^\r\n;\s]+)')
    if (-not $m.Success) { return $null }
    $verStr = $m.Groups['ver'].Value.Trim()
    $parsed = $null
    try { $parsed = [Version]$verStr } catch {}
    return [ordered]@{
        Date = $m.Groups['date'].Value.Trim()
        VersionString = $verStr
        Version = $parsed
    }
}

function Find-TargetSidecarInfs {
    param([string]$SearchPackageRoot)
    $defs = @(
        [ordered]@{ Name = 'amdocl';   Pattern = 'amdocl.inf';    StoreGlob = 'amdocl.inf_amd64_*';   SwcPrefix = 'SWC\AMDOCL' }
        [ordered]@{ Name = 'amdfdans'; Pattern = 'amdfdans.inf';  StoreGlob = 'amdfdans.inf_amd64_*'; SwcPrefix = 'SWC\AMDFDANS' }
        [ordered]@{ Name = 'amdwin';   Pattern = 'amdwin-*.inf';  StoreGlob = 'amdwin-*.inf_amd64_*'; SwcPrefix = 'SWC\AMDWIN' }
        [ordered]@{ Name = 'amdfendr'; Pattern = 'amdfendr.inf';  StoreGlob = 'amdfendr.inf_amd64_*'; SwcPrefix = $null }
        [ordered]@{ Name = 'amdxe';    Pattern = 'amdxe.inf';     StoreGlob = 'amdxe.inf_amd64_*';    SwcPrefix = $null }
    )
    $storeRoot = "$env:SystemRoot\System32\DriverStore\FileRepository"
    $results = @()

    foreach ($d in $defs) {
        $chosenInf = $null
        $chosenVer = $null

        # 1. Prefer explicit PackageRoot if supplied and present
        if (-not [string]::IsNullOrWhiteSpace($SearchPackageRoot)) {
            $subDir = Join-Path $SearchPackageRoot $d.Name
            if (Test-Path -LiteralPath $subDir -PathType Container) {
                $cand = @(Get-ChildItem -LiteralPath $subDir -Filter $d.Pattern -File -ErrorAction SilentlyContinue | Select-Object -First 1)
                if ($cand.Count -eq 1) {
                    $chosenInf = $cand[0].FullName
                    $chosenVer = Parse-InfDriverVer $chosenInf
                }
            }
        }

        # 2. Otherwise pick the highest-version Microsoft-signed INF staged in DriverStore
        if (-not $chosenInf -and (Test-Path -LiteralPath $storeRoot -PathType Container)) {
            $best = $null
            foreach ($dir in @(Get-ChildItem -LiteralPath $storeRoot -Directory -Filter $d.StoreGlob -ErrorAction SilentlyContinue)) {
                $infs = @(Get-ChildItem -LiteralPath $dir.FullName -Filter $d.Pattern -File -ErrorAction SilentlyContinue | Select-Object -First 1)
                if ($infs.Count -ne 1) { continue }
                $cats = @(Get-ChildItem -LiteralPath $dir.FullName -Filter '*.cat' -File -ErrorAction SilentlyContinue | Select-Object -First 1)
                if ($cats.Count -ne 1) { continue }
                $sig = Get-AuthenticodeSignature -FilePath $cats[0].FullName
                if ([string]$sig.Status -ne 'Valid') { continue }
                $vInfo = Parse-InfDriverVer $infs[0].FullName
                if ($null -eq $vInfo -or $null -eq $vInfo.Version) { continue }
                if ($null -eq $best -or $vInfo.Version -gt $best.Ver.Version) {
                    $best = @{ Inf = $infs[0].FullName; Ver = $vInfo }
                }
            }
            if ($null -ne $best) {
                $chosenInf = $best.Inf
                $chosenVer = $best.Ver
            }
        }

        $results += [ordered]@{
            Name = $d.Name
            SwcPrefix = $d.SwcPrefix
            TargetInfPath = $chosenInf
            TargetVersion = if ($chosenVer) { $chosenVer.VersionString } else { $null }
            TargetVersionObj = if ($chosenVer) { $chosenVer.Version } else { $null }
        }
    }
    return $results
}

function Get-LiveSidecarDeviceSnapshot {
    param([string]$SwcPrefix)
    if ([string]::IsNullOrWhiteSpace($SwcPrefix)) { return $null }
    $devs = @(Get-PnpDevice -Class SoftwareComponent -PresentOnly -ErrorAction SilentlyContinue)
    foreach ($dev in $devs) {
        $hwids = @()
        try { $hwids = @((Get-PnpDeviceProperty -InstanceId $dev.InstanceId -KeyName 'DEVPKEY_Device_HardwareIds' -ErrorAction Stop).Data) } catch {}
        $matched = @($hwids | Where-Object { $_ -like "$SwcPrefix*" })
        if ($matched.Count -gt 0) {
            $inf = $null; $ver = $null; $drvKey = $null
            try { $inf = [string](Get-PnpDeviceProperty -InstanceId $dev.InstanceId -KeyName 'DEVPKEY_Device_DriverInfPath' -ErrorAction Stop).Data } catch {}
            try { $ver = [string](Get-PnpDeviceProperty -InstanceId $dev.InstanceId -KeyName 'DEVPKEY_Device_DriverVersion' -ErrorAction Stop).Data } catch {}
            try { $drvKey = [string](Get-PnpDeviceProperty -InstanceId $dev.InstanceId -KeyName 'DEVPKEY_Device_Driver' -ErrorAction Stop).Data } catch {}
            $storePath = $null
            if ($drvKey) {
                $storePath = Get-RegValueSafe -Path ("HKLM:\SYSTEM\CurrentControlSet\Control\Class\$drvKey") -Name 'DriverStorePath'
            }
            return [ordered]@{
                InstanceId = [string]$dev.InstanceId
                Status = [string]$dev.Status
                FriendlyName = [string]$dev.FriendlyName
                HardwareId = [string]$matched[0]
                InfPath = $inf
                DriverVersion = $ver
                DriverStorePath = $storePath
            }
        }
    }
    return $null
}

function Test-OpenClPlatformCount {
    $oclDll = Join-Path "$env:SystemRoot\System32" 'OpenCL.dll'
    if (-not (Test-Path -LiteralPath $oclDll -PathType Leaf)) {
        return [ordered]@{ Available = $false; PlatformCount = 0; ErrorCode = -999; Reason = 'OpenCL.dll missing' }
    }
    if (-not ('DeckSidecarOpenClProbe' -as [type])) {
        $cs = @'
using System;
using System.Runtime.InteropServices;
public static class DeckSidecarOpenClProbe {
    [DllImport("OpenCL.dll", CallingConvention = CallingConvention.StdCall)]
    public static extern int clGetPlatformIDs(uint numEntries, IntPtr platforms, out uint numPlatforms);
}
'@
        Add-Type -TypeDefinition $cs -ErrorAction Stop
    }
    try {
        [uint32]$np = 0
        $rc = [DeckSidecarOpenClProbe]::clGetPlatformIDs(0, [IntPtr]::Zero, [ref]$np)
        return [ordered]@{
            Available = ($rc -eq 0 -and $np -gt 0)
            PlatformCount = [int]$np
            ErrorCode = [int]$rc
            Reason = if ($rc -eq 0 -and $np -gt 0) { 'OK' } else { "clGetPlatformIDs returned $rc" }
        }
    } catch {
        return [ordered]@{ Available = $false; PlatformCount = 0; ErrorCode = -998; Reason = $_.Exception.Message }
    }
}

$receipt = [ordered]@{
    Schema = 'deck-amd-adrenalin-sidecar-sync/v1'
    StartedAt = (Get-Date).ToUniversalTime().ToString('o')
    DryRun = [bool]$DryRun
    PackageRoot = $PackageRoot
    Sidecars = @()
    OpenClBefore = $null
    OpenClAfter = $null
    RegAmdComp = $null
    OpenClRegistryFix = $null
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
    if (-not [Environment]::Is64BitProcess) { throw 'Must run in 64-bit Windows PowerShell 5.1.' }
    if (-not $DryRun -and -not (Test-IsAdministrator)) {
        throw 'Must run elevated as Administrator to bind WHQL sidecar drivers (or pass -DryRun for read-only inspection).'
    }

    $targets = Find-TargetSidecarInfs -SearchPackageRoot $PackageRoot
    $receipt.OpenClBefore = Test-OpenClPlatformCount

    if (-not $DryRun -and -not ('DeckSidecarBinder' -as [type])) {
        $bindCs = @'
using System;
using System.Runtime.InteropServices;
public static class DeckSidecarBinder {
    [DllImport("newdev.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool UpdateDriverForPlugAndPlayDevicesW(IntPtr hwndParent, string hardwareId, string fullInfPath, uint installFlags, out bool rebootRequired);
}
'@
        Add-Type -TypeDefinition $bindCs -ErrorAction Stop
    }

    $rows = @()
    foreach ($t in $targets) {
        $before = Get-LiveSidecarDeviceSnapshot -SwcPrefix $t.SwcPrefix
        $needsBind = $false
        if ($null -ne $before -and $null -ne $t.TargetVersionObj) {
            if ($before.InfPath -ieq 'c_swcomponent.inf') {
                $needsBind = $true
            } else {
                $curVer = $null
                try { $curVer = [Version]$before.DriverVersion } catch {}
                if ($null -eq $curVer -or $curVer -lt $t.TargetVersionObj) {
                    $needsBind = $true
                }
            }
        }

        $entry = [ordered]@{
            Name = $t.Name
            TargetInf = $t.TargetInfPath
            TargetVersion = $t.TargetVersion
            Before = $before
            NeedsBind = $needsBind
            PnpUtilExitCode = $null
            ForceBindResult = $null
            After = $before
        }

        if (-not $DryRun -and -not [string]::IsNullOrWhiteSpace($t.TargetInfPath)) {
            $pnpOut = @(& "$env:SystemRoot\System32\pnputil.exe" /add-driver $t.TargetInfPath /install 2>&1 | ForEach-Object { "$_" })
            $entry.PnpUtilExitCode = $LASTEXITCODE

            # Re-check whether the software component bound to the newer WHQL INF
            $mid = Get-LiveSidecarDeviceSnapshot -SwcPrefix $t.SwcPrefix
            $stillNeeds = $false
            if ($null -ne $mid -and $null -ne $t.TargetVersionObj) {
                if ($mid.InfPath -ieq 'c_swcomponent.inf') {
                    $stillNeeds = $true
                } else {
                    $midVer = $null
                    try { $midVer = [Version]$mid.DriverVersion } catch {}
                    if ($null -eq $midVer -or $midVer -lt $t.TargetVersionObj) { $stillNeeds = $true }
                }
            }
            if ($stillNeeds -and $null -ne $mid -and -not [string]::IsNullOrWhiteSpace($mid.HardwareId)) {
                $rebootReq = $false
                $ok = [DeckSidecarBinder]::UpdateDriverForPlugAndPlayDevicesW([IntPtr]::Zero, $mid.HardwareId, $t.TargetInfPath, [uint32]0x1, [ref]$rebootReq)
                $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
                $entry.ForceBindResult = [ordered]@{
                    HardwareId = $mid.HardwareId
                    Success = [bool]$ok
                    RebootRequired = [bool]$rebootReq
                    Win32Error = $err
                }
            }
            $entry.After = Get-LiveSidecarDeviceSnapshot -SwcPrefix $t.SwcPrefix
        }

        $receipt.Sidecars += $entry
        $liveSnap = if ($DryRun) { $before } else { $entry.After }
        $rows += [pscustomobject]@{
            Sidecar = $t.Name
            LiveInf = if ($liveSnap) { $liveSnap.InfPath } else { '(no active SWC)' }
            LiveVer = if ($liveSnap) { $liveSnap.DriverVersion } else { '-' }
            TargetVer = if ($t.TargetVersion) { $t.TargetVersion } else { '(not staged)' }
            Status = if (-not $liveSnap) { 'N/A' } elseif ($DryRun -and $needsBind) { 'STALE (run bind-sidecars)' } elseif (-not $DryRun -and $liveSnap.InfPath -ieq 'c_swcomponent.inf') { 'WARN' } else { 'OK' }
        }
    }

    if (-not $DryRun) {
        $null = & "$env:SystemRoot\System32\pnputil.exe" /scan-devices 2>&1

        # Run regamdcomp.exe from the bound amdocl DriverStore folder and verify OpenCLDriverName registration
        $amdoclLive = Get-LiveSidecarDeviceSnapshot -SwcPrefix 'SWC\AMDOCL'
        $amdoclTarget = @($targets | Where-Object { $_.Name -eq 'amdocl' } | Select-Object -First 1)
        $amdoclDir = if ($amdoclLive -and $amdoclLive.DriverStorePath -and (Test-Path -LiteralPath $amdoclLive.DriverStorePath -PathType Container)) {
            $amdoclLive.DriverStorePath
        } elseif ($amdoclTarget.Count -eq 1 -and $amdoclTarget[0].TargetInfPath) {
            Split-Path -Parent $amdoclTarget[0].TargetInfPath
        } else { $null }

        if ($amdoclDir) {
            $eeuKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\AMD External Events Utility'
            if (Test-Path -LiteralPath $eeuKey) {
                Set-ItemProperty -LiteralPath $eeuKey -Name 'CheckRegistration' -Value $amdoclDir -Type String -ErrorAction SilentlyContinue
            }
            $regExe = Join-Path $amdoclDir 'regamdcomp.exe'
            if (Test-Path -LiteralPath $regExe -PathType Leaf) {
                $rOut = @(& $regExe x 2>&1 | ForEach-Object { "$_" })
                $receipt.RegAmdComp = [ordered]@{
                    Path = $regExe
                    ExitCode = $LASTEXITCODE
                    Output = ($rOut -join ' | ')
                }
            }

            # Ensure Display class key carries OpenCLDriverName / OpenCLDriverNameWow for DCH OpenCL.dll ICD discovery
            $gpu = Get-DeckGpuSnapshot
            if ($null -ne $gpu -and -not [string]::IsNullOrWhiteSpace($gpu.DriverKey)) {
                $clsKey = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\$($gpu.DriverKey)"
                $ocl64 = Join-Path $amdoclDir 'amdocl64.dll'
                $ocl32 = Join-Path $amdoclDir 'amdocl32.dll'
                $cur64 = Get-RegValueSafe -Path $clsKey -Name 'OpenCLDriverName'
                $applied = @()
                if ([string]::IsNullOrWhiteSpace([string]$cur64) -and (Test-Path -LiteralPath $ocl64 -PathType Leaf)) {
                    Set-ItemProperty -LiteralPath $clsKey -Name 'OpenCLDriverName' -Value ([string[]]@($ocl64)) -Type MultiString
                    $applied += "OpenCLDriverName=$ocl64"
                }
                $cur32 = Get-RegValueSafe -Path $clsKey -Name 'OpenCLDriverNameWow'
                if ([string]::IsNullOrWhiteSpace([string]$cur32) -and (Test-Path -LiteralPath $ocl32 -PathType Leaf)) {
                    Set-ItemProperty -LiteralPath $clsKey -Name 'OpenCLDriverNameWow' -Value ([string[]]@($ocl32)) -Type MultiString
                    $applied += "OpenCLDriverNameWow=$ocl32"
                }
                $receipt.OpenClRegistryFix = $applied
            }
        }
    }

    $receipt.OpenClAfter = Test-OpenClPlatformCount
    Save-Receipt

    Write-Host ''
    Write-Host "=== WHQL Sidecar Binding $(if ($DryRun) { '(DRY RUN)' } else { 'Complete' }) ===" -ForegroundColor Cyan
    $rows | Format-Table -AutoSize
    Write-Host ("  OpenCL Platforms: before=$($receipt.OpenClBefore.PlatformCount) ($($receipt.OpenClBefore.Reason)) -> after=$($receipt.OpenClAfter.PlatformCount) ($($receipt.OpenClAfter.Reason))") -ForegroundColor $(if ($receipt.OpenClAfter.Available) { 'Green' } else { 'Yellow' })
    Write-Host "  Receipt: $ReceiptPath" -ForegroundColor Gray
}
catch {
    $receipt.Error = $_.Exception.Message
    Save-Receipt
    throw
}
