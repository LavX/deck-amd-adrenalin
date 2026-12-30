#Requires -Version 5.1
<#
.SYNOPSIS
    Unified CLI for LavX/deck-amd-adrenalin - Steam Deck OLED & LCD Windows AMD Adrenalin Driver Toolkit.
.EXAMPLE
    .\Invoke-DeckAmd.ps1 doctor
    .\Invoke-DeckAmd.ps1 build -AutoBootstrap
    .\Invoke-DeckAmd.ps1 install
    .\Invoke-DeckAmd.ps1 bind-sidecars
    .\Invoke-DeckAmd.ps1 wu-lock
    .\Invoke-DeckAmd.ps1 ui -FetchUi -DisablePowerSaverCap
    .\Invoke-DeckAmd.ps1 perf-profile -Action Status
    .\Invoke-DeckAmd.ps1 game-boost -GameDir "C:\Games\MySinglePlayerGame" -Tool dxvk-gplasync -Action Status
    .\Invoke-DeckAmd.ps1 verify
    .\Invoke-DeckAmd.ps1 rollback
    .\Invoke-DeckAmd.ps1 clean
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('', 'help', 'doctor', 'check-updates', 'build', 'release', 'install', 'bind-sidecars', 'wu-lock', 'wu-unlock', 'ui', 'perf-profile', 'game-boost', 'verify', 'rollback', 'clean')]
    [string]$Command = '',

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$ForwardArgs
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = $PSScriptRoot
$srcDir = Join-Path $repoRoot 'src'
. (Join-Path $srcDir 'Common.ps1')

function Show-Usage {
    Write-Host ''
    Write-Host 'deck-amd-adrenalin - Steam Deck OLED (DEV_1435) & LCD (DEV_163F) AMD Adrenalin Toolkit' -ForegroundColor Cyan
    Write-Host ''
    Write-Host 'Usage:' -ForegroundColor Yellow
    Write-Host '  .\Invoke-DeckAmd.ps1 <command> [options]'
    Write-Host ''
    Write-Host 'Commands:' -ForegroundColor Yellow
    Write-Host '  doctor         Check SKU (OLED/LCD), OS, Test-Signing, Secure Boot, WU lock, sidecars, BT advisory, tools'
    Write-Host '  check-updates  Query official AMD Adrenalin WHQL releases (and optionally check GitHub Releases)'
    Write-Host '  build          Download/extract AMD installer, patch KMD (-Sku Auto|Oled|Lcd), build INF & sign catalog'
    Write-Host '  release        Build self-contained OLED/LCD prepatched ZIPs + optional -BuildUiBundle UI ZIP + checksums'
    Write-Host '  install        [Admin] Trust cert, stage sidecars, install via DIIRFLAG_INSTALL_AS_SET (disarms wu-lock for boot)'
    Write-Host '  bind-sidecars  [Admin] Bind patched AMDOCL (OpenCL 2.1 + HIP 6) & WHQL AMDFDANS (AI Noise Suppression)'
    Write-Host '  wu-lock        [Admin] Block Windows Update from downgrading the Steam Deck GPU driver (run post-boot)'
    Write-Host '  wu-unlock      [Admin] Remove the Steam Deck GPU Windows Update DenyDeviceIDs lock'
    Write-Host '  ui             [Admin] Install official Adrenalin UI (-FetchUi, -DisablePowerSaverCap)'
    Write-Host '  perf-profile   [Admin*] Reversible AMD Max-FPS & Win11 gaming profile (-Action Status|Apply|Reset; *Status non-admin)'
    Write-Host '  game-boost     Reversible per-game single-player DXVK-GPLAsync / DXVK / OptiScaler helper (anti-cheat guarded)'
    Write-Host '  verify         Read-only post-boot check: 10/10 3D APIs, ADL2/OpenCL/HIP 6, brightness/ABM, VCN3, Event Log'
    Write-Host '  rollback       [Admin] Manual rollback to stock Valve display driver (or -TargetInf oemXX.inf)'
    Write-Host '  clean          Remove temporary .work\ build artifacts (leaves installed driver & cert intact)'
    Write-Host ''
}

function Get-DoctorSidecarSummary {
    $out = @()
    $devs = @(Get-PnpDevice -Class SoftwareComponent -PresentOnly -ErrorAction SilentlyContinue)
    foreach ($prefix in @('SWC\AMDOCL', 'SWC\AMDFDANS')) {
        $label = $prefix.Substring(4)
        $found = $null
        foreach ($d in $devs) {
            $hwids = @()
            try { $hwids = @((Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName 'DEVPKEY_Device_HardwareIds' -ErrorAction Stop).Data) } catch {}
            if (@($hwids | Where-Object { $_ -like "$prefix*" }).Count -gt 0) {
                $inf = $null; $ver = $null
                try { $inf = [string](Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName 'DEVPKEY_Device_DriverInfPath' -ErrorAction Stop).Data } catch {}
                try { $ver = [string](Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName 'DEVPKEY_Device_DriverVersion' -ErrorAction Stop).Data } catch {}
                $found = "$label=$inf ($ver)"
                break
            }
        }
        $out += if ($found) { $found } else { "$label=not present" }
    }
    return ($out -join '; ')
}

function Get-OledBluetoothAdvisory {
    $candidates = @("$env:SystemRoot\System32\drivers\qcbtuart.sys")
    $storeDirs = @(Get-ChildItem -LiteralPath "$env:SystemRoot\System32\DriverStore\FileRepository" -Directory -Filter 'qcbtuart*' -ErrorAction SilentlyContinue)
    foreach ($sd in $storeDirs) {
        $candidates += (Join-Path $sd.FullName 'qcbtuart.sys')
    }
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c -PathType Leaf) {
            $item = Get-Item -LiteralPath $c
            $ver = [string]$item.VersionInfo.FileVersion
            $sig = Get-AuthenticodeSignature -FilePath $c
            if ($ver -like '1.0.0.14*' -and [string]$sig.Status -eq 'Valid') {
                return [ordered]@{
                    Status = 'ADVISORY'
                    Detail = "Stock qcbtuart.sys $ver detected - known Win11 OLED sleep BSOD (0x9F); see docs/TROUBLESHOOTING.md (wzpyh/steamdeck-windows-drivers)"
                }
            }
            return [ordered]@{ Status = 'OK'; Detail = "qcbtuart.sys $ver ($($sig.Status))" }
        }
    }
    return [ordered]@{ Status = 'OK'; Detail = 'No vulnerable stock qcbtuart.sys 1.0.0.14 detected' }
}

function Get-DoctorComputeSummary {
    $oclDll = Join-Path "$env:SystemRoot\System32" 'OpenCL.dll'
    $hipDll = Join-Path "$env:SystemRoot\System32" 'amdhip64_6.dll'
    $oclText = 'OpenCL.dll missing'
    $hipText = 'amdhip64_6.dll not installed'
    $ok = $false
    if ((Test-Path -LiteralPath $oclDll -PathType Leaf) -or (Test-Path -LiteralPath $hipDll -PathType Leaf)) {
        if (-not ('DeckDoctorComputeProbe' -as [type])) {
            $cs = @'
using System;
using System.Runtime.InteropServices;
public static class DeckDoctorComputeProbe {
    [DllImport("OpenCL.dll", CallingConvention = CallingConvention.StdCall)]
    public static extern int clGetPlatformIDs(uint n, [Out] IntPtr[] p, out uint cnt);
    [DllImport("OpenCL.dll", CallingConvention = CallingConvention.StdCall)]
    public static extern int clGetDeviceIDs(IntPtr plat, ulong dt, uint n, IntPtr devs, out uint cnt);
    [DllImport("amdhip64_6.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern int hipGetDeviceCount(out int count);
}
'@
            try { Add-Type -TypeDefinition $cs -ErrorAction Stop } catch {}
        }
        if ('DeckDoctorComputeProbe' -as [type]) {
            if (Test-Path -LiteralPath $oclDll -PathType Leaf) {
                try {
                    [uint32]$np = 0
                    $rc = [DeckDoctorComputeProbe]::clGetPlatformIDs(0, $null, [ref]$np)
                    if ($rc -eq 0 -and $np -gt 0) {
                        $plats = New-Object IntPtr[] $np
                        $null = [DeckDoctorComputeProbe]::clGetPlatformIDs($np, $plats, [ref]$np)
                        [uint32]$nd = 0
                        $drc = [DeckDoctorComputeProbe]::clGetDeviceIDs($plats[0], [uint64]4, 0, [IntPtr]::Zero, [ref]$nd)
                        $oclText = if ($drc -eq 0 -and $nd -gt 0) { "OpenCL=$nd GPU(s)" } else { "OpenCL=0 GPU (rc=$drc)" }
                        if ($drc -eq 0 -and $nd -gt 0) { $ok = $true }
                    } else {
                        $oclText = "OpenCL=0 platforms (rc=$rc)"
                    }
                } catch { $oclText = 'OpenCL=probe error' }
            }
            if (Test-Path -LiteralPath $hipDll -PathType Leaf) {
                try {
                    [int]$hc = 0
                    $hrc = [DeckDoctorComputeProbe]::hipGetDeviceCount([ref]$hc)
                    $hipText = if ($hrc -eq 0 -and $hc -gt 0) { "HIP6=$hc GPU(s)" } else { "HIP6=0 GPU (rc=$hrc)" }
                } catch { $hipText = 'HIP6=probe error' }
            }
        }
    }
    return [ordered]@{
        Status = if ($ok) { 'OK' } else { 'INFO' }
        Detail = "$oclText; $hipText"
    }
}

function Invoke-Doctor {
    $pre = Get-SystemPreflight
    $sevenZip = Find-SevenZip
    $inf2Cat = Find-Inf2Cat
    $signTool = Find-SignTool
    $wuLock = Get-WuDriverLockState
    $sidecarSummary = Get-DoctorSidecarSummary
    $btAdv = Get-OledBluetoothAdvisory
    $computeAdv = Get-DoctorComputeSummary

    $oclReg = $null
    if ($pre.Gpu -and $pre.Gpu.DriverKey) {
        $oclReg = Get-RegValueSafe -Path ("HKLM:\SYSTEM\CurrentControlSet\Control\Class\$($pre.Gpu.DriverKey)") -Name 'OpenCLDriverName'
    }
    $sidecarStatus = if ($sidecarSummary -match 'c_swcomponent\.inf|32\.0\.11002\.' -or [string]::IsNullOrWhiteSpace([string]$oclReg)) { 'ACTION' } else { 'OK' }
    $sidecarDetail = "$sidecarSummary | OpenCLReg=$(if (-not [string]::IsNullOrWhiteSpace([string]$oclReg)) { 'OK' } else { 'EMPTY (run: bind-sidecars)' })"

    $skuLabel = if ($pre.DeckGpuDetected) {
        "Steam Deck $($pre.DeckSku.ToUpperInvariant()) (DEV_$($pre.Gpu.DeviceId))"
    } else {
        'Steam Deck GPU'
    }

    Write-Host ''
    Write-Host '=== Steam Deck AMD Adrenalin Preflight (doctor) ===' -ForegroundColor Cyan
    $rows = @(
        [pscustomobject]@{ Check = '64-bit PowerShell'; Status = $(if ($pre.Is64Bit) { 'OK' } else { 'FAIL' }); Detail = "OS $($pre.OsVersion)" }
        [pscustomobject]@{ Check = 'Administrator';     Status = $(if ($pre.IsAdministrator) { 'OK' } else { 'INFO' }); Detail = $(if ($pre.IsAdministrator) { 'Elevated' } else { 'Non-elevated (required for install/ui/bind-sidecars/wu-lock/rollback)' }) }
        [pscustomobject]@{ Check = $skuLabel;           Status = $(if ($pre.DeckGpuDetected) { 'OK' } else { 'WARN' }); Detail = $(if ($pre.Gpu) { "$($pre.Gpu.Name) | $($pre.Gpu.DriverVersion) ($($pre.Gpu.DriverInf), Code $($pre.Gpu.ProblemCode))" } else { 'Neither DEV_1435 (OLED) nor DEV_163F (LCD) detected' }) }
        [pscustomobject]@{ Check = 'Test-Signing';      Status = $(if ($pre.TestSigningOn) { 'OK' } else { 'ACTION' }); Detail = $(if ($pre.TestSigningOn) { 'ON' } else { 'OFF - run: bcdedit /set {current} testsigning on' }) }
        [pscustomobject]@{ Check = 'Secure Boot';       Status = $(if ($pre.SecureBootOff) { 'OK' } else { 'ACTION' }); Detail = $(if ($pre.SecureBootOff) { 'OFF' } else { "UEFISecureBootEnabled=$($pre.UEFISecureBootEnabled) - disable in BIOS" }) }
        [pscustomobject]@{ Check = 'WU Driver Lock';    Status = $(if ($wuLock.IsDeckLocked) { 'LOCKED' } else { 'INFO' }); Detail = $(if ($wuLock.IsDeckLocked) { "Protected ($($wuLock.DeckLockedIds.Count) PCI IDs); run wu-unlock to disable" } else { 'Not locked - run wu-lock to block Windows Update downgrades' }) }
        [pscustomobject]@{ Check = 'WHQL Sidecars/OCL'; Status = $sidecarStatus; Detail = $sidecarDetail }
        [pscustomobject]@{ Check = 'OpenCL / HIP 6';    Status = $computeAdv.Status; Detail = $computeAdv.Detail }
        [pscustomobject]@{ Check = 'OLED BT Advisory';  Status = $btAdv.Status; Detail = $btAdv.Detail }
        [pscustomobject]@{ Check = 'C: Free Space';     Status = $(if ($pre.FreeSpaceCBytes -ge 4GB) { 'OK' } else { 'FAIL' }); Detail = "$($pre.FreeSpaceCGB) GB free (min 4.0 GB)" }
        [pscustomobject]@{ Check = '7-Zip (7z.exe)';    Status = $(if ($sevenZip) { 'OK' } else { 'MISSING' }); Detail = $(if ($sevenZip) { $sevenZip } else { 'Pass -AutoBootstrap to build (uses winget)' }) }
        [pscustomobject]@{ Check = 'Inf2Cat.exe';       Status = $(if ($inf2Cat) { 'OK' } else { 'MISSING' }); Detail = $(if ($inf2Cat) { $inf2Cat } else { 'Pass -AutoBootstrap to build (fetches official NuGet WDK)' }) }
        [pscustomobject]@{ Check = 'signtool.exe';      Status = $(if ($signTool) { 'OK' } else { 'OPTIONAL' }); Detail = $(if ($signTool) { $signTool } else { 'Not installed - native Set-AuthenticodeSignature + WinTrust CryptCAT will be used' }) }
    )
    $rows | Format-Table -AutoSize
}

function Invoke-Clean {
    param([switch]$IncludeDownloads)
    $workDir = Join-Path $repoRoot '.work'
    if (-not (Test-Path -LiteralPath $workDir -PathType Container)) {
        Write-Host 'Nothing to clean (.work directory does not exist).' -ForegroundColor Gray
        return
    }
    if ($IncludeDownloads) {
        Remove-Item -LiteralPath $workDir -Recurse -Force
        Write-Host "Removed $workDir (including cached downloads)." -ForegroundColor Green
    } else {
        foreach ($sub in @('extracted', 'patched-kmd', 'signed', 'unsigned', 'verify-probes', 'ui-extract')) {
            $p = Join-Path $workDir $sub
            if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force }
        }
        Write-Host "Cleaned staging artifacts under $workDir (cached downloads preserved; pass -IncludeDownloads to remove)." -ForegroundColor Green
    }
}

function Invoke-ForwardedScript {
    param([string]$ScriptPath, [string[]]$ArgsToForward)
    Assert-FileLeaf $ScriptPath 'Target subcommand script'
    $psExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $cmdArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath)
    if ($null -ne $ArgsToForward -and $ArgsToForward.Count -gt 0) {
        $cmdArgs += $ArgsToForward
    }
    & $psExe @cmdArgs
    exit $LASTEXITCODE
}

switch ($Command) {
    ''              { Show-Usage; exit 0 }
    'help'          { Show-Usage; exit 0 }
    'doctor'        { Invoke-Doctor; exit 0 }
    'clean'         {
        $incDl = ($null -ne $ForwardArgs -and ($ForwardArgs -contains '-IncludeDownloads'))
        Invoke-Clean -IncludeDownloads:$incDl
        exit 0
    }
    'check-updates' { Invoke-ForwardedScript (Join-Path $srcDir 'Check-AmdRelease.ps1') $ForwardArgs }
    'build'         { Invoke-ForwardedScript (Join-Path $srcDir 'Build-Package.ps1') $ForwardArgs }
    'release'       { Invoke-ForwardedScript (Join-Path $srcDir 'Build-ReleaseBundle.ps1') $ForwardArgs }
    'install'       { Invoke-ForwardedScript (Join-Path $srcDir 'Install-Driver.ps1') $ForwardArgs }
    'bind-sidecars' { Invoke-ForwardedScript (Join-Path $srcDir 'Sync-Sidecars.ps1') $ForwardArgs }
    'wu-lock'       {
        $wuArgs = @('-Action', 'Lock')
        if ($null -ne $ForwardArgs -and $ForwardArgs.Count -gt 0) { $wuArgs += $ForwardArgs }
        Invoke-ForwardedScript (Join-Path $srcDir 'Set-WuDriverLock.ps1') $wuArgs
    }
    'wu-unlock'     {
        $wuArgs = @('-Action', 'Unlock')
        if ($null -ne $ForwardArgs -and $ForwardArgs.Count -gt 0) { $wuArgs += $ForwardArgs }
        Invoke-ForwardedScript (Join-Path $srcDir 'Set-WuDriverLock.ps1') $wuArgs
    }
    'ui'            { Invoke-ForwardedScript (Join-Path $srcDir 'Install-AdrenalinUI.ps1') $ForwardArgs }
    'perf-profile'  { Invoke-ForwardedScript (Join-Path $srcDir 'Set-PerformanceProfile.ps1') $ForwardArgs }
    'game-boost'    { Invoke-ForwardedScript (Join-Path $srcDir 'Install-GameBoost.ps1') $ForwardArgs }
    'verify'        { Invoke-ForwardedScript (Join-Path $srcDir 'Verify-PostBoot.ps1') $ForwardArgs }
    'rollback'      { Invoke-ForwardedScript (Join-Path $srcDir 'Rollback-Driver.ps1') $ForwardArgs }
}
