#Requires -Version 5.1
<#
.SYNOPSIS
    Manual-only Safe-Mode / Administrator rollback from a locally patched AMD driver back to
    the stock Valve Steam Deck OLED display driver (u0403558.inf) or any staged oemXX.inf.
.DESCRIPTION
    - Strictly manual and user-initiated (requires typing ROLLBACK unless -DryRun).
    - Auto-discovers stock Valve u0403558.inf (32.0.11002.*) in DriverStore by default, or accepts
      -TargetInf oemXX.inf (or a full DriverStore .inf path) to roll back to any staged Display INF.
    - Never auto-reboots; instructs the user to perform a full cold shutdown manually.
#>
[CmdletBinding()]
param(
    [string]$TargetInf,
    [switch]$KeepPatchedStaged,
    [switch]$DryRun,
    [string]$ReceiptPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Common.ps1')

$repoRoot = Get-DeckRepoRoot
if ([string]::IsNullOrWhiteSpace($ReceiptPath)) {
    $ReceiptPath = Join-Path $repoRoot '.work\rollback-receipt.json'
}

$receipt = [ordered]@{
    Schema = 'deck-amd-adrenalin-rollback/v1'
    StartedAt = (Get-Date).ToUniversalTime().ToString('o')
    DryRun = [bool]$DryRun
    SafeMode = $false
    TargetInfPath = $null
    RemovedPatchedOems = @()
    BindResult = $null
    ConfiguredAfter = $null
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

function Resolve-RollbackTargetInf {
    param([string]$Requested)
    $repoBase = "$env:SystemRoot\System32\DriverStore\FileRepository"

    if (-not [string]::IsNullOrWhiteSpace($Requested)) {
        if (Test-Path -LiteralPath $Requested -PathType Leaf) {
            return (Resolve-Path -LiteralPath $Requested).Path
        }
        # Allow passing published OEM INF name (e.g. oem10.inf)
        if ($Requested -match '(?i)^oem\d+\.inf$') {
            if (Test-IsAdministrator) {
                $drv = Get-WindowsDriver -Online -All | Where-Object { $_.Driver -ieq $Requested } | Select-Object -First 1
                if ($drv -and (Test-Path -LiteralPath $drv.OriginalFileName -PathType Leaf)) {
                    return [string]$drv.OriginalFileName
                }
            }
            $infInWin = Join-Path "$env:SystemRoot\INF" $Requested
            if (Test-Path -LiteralPath $infInWin -PathType Leaf) { return $infInWin }
        }
        throw "Requested rollback target INF could not be resolved: $Requested"
    }

    # Default: auto-discover stock Valve Steam Deck OLED WHQL driver (u0403558.inf / 32.0.11002.*) in DriverStore
    $dirs = @(
        Get-ChildItem -LiteralPath $repoBase -Directory -Filter 'u0403558.inf_amd64_*' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending
    )
    foreach ($dir in $dirs) {
        $inf = Join-Path $dir.FullName 'u0403558.inf'
        if (Test-Path -LiteralPath $inf -PathType Leaf) {
            $txt = [IO.File]::ReadAllText($inf, [Text.Encoding]::ASCII)
            if ($txt -match 'PCI\\VEN_1002&DEV_1435' -and $txt -match '32\.0\.11002\.') {
                return $inf
            }
        }
    }
    throw 'Stock Valve OLED driver (u0403558.inf / 32.0.11002.*) not found in DriverStore. Pass -TargetInf oemXX.inf (or path to Valve u0403558.inf) explicitly.'
}

try {
    if (-not [Environment]::Is64BitProcess) { throw 'Must run in 64-bit Windows PowerShell 5.1.' }
    $isAdmin = Test-IsAdministrator
    if (-not $DryRun -and -not $isAdmin) { throw 'Must run elevated as Administrator.' }

    $safeOpt = Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\SafeBoot\Option' -Name 'OptionValue' -ErrorAction SilentlyContinue
    $receipt.SafeMode = ($safeOpt -in @(1, 2))

    $resolvedInf = Resolve-RollbackTargetInf -Requested $TargetInf
    $receipt.TargetInfPath = $resolvedInf

    $stagedPatched = @()
    if ($isAdmin) {
        $stagedPatched = @(Get-WindowsDriver -Online -All | Where-Object {
            $_.OriginalFileName -match '(?i)[\\/]amddeckoled\.inf$' -and
            $_.OriginalFileName -ine $resolvedInf
        })
    }

    Write-Host 'Steam Deck OLED Manual Display Driver Rollback' -ForegroundColor Cyan
    Write-Host "  Rollback Target : $resolvedInf"
    Write-Host "  Safe Mode       : $($receipt.SafeMode)"
    Write-Host "  Patched OEM(s)  : $(if ($stagedPatched.Count -gt 0) { ($stagedPatched.Driver -join ', ') } else { 'none staged' })"

    if ($DryRun) {
        Write-Host 'DRY RUN PASS: Rollback target verified. No driver changes made.' -ForegroundColor Green
        Save-Receipt
        return
    }

    $confirm = Read-Host 'Type ROLLBACK to continue (anything else cancels)'
    if ($confirm -cne 'ROLLBACK') {
        throw 'Rollback cancelled by user.'
    }

    if (-not $KeepPatchedStaged) {
        foreach ($drv in $stagedPatched) {
            $delOut = @(& "$env:SystemRoot\System32\pnputil.exe" /delete-driver $drv.Driver /uninstall /force 2>&1 | ForEach-Object { "$_" })
            $receipt.RemovedPatchedOems += [ordered]@{
                Driver = [string]$drv.Driver
                ExitCode = $LASTEXITCODE
                Output = ($delOut -join ' | ')
            }
            if ($LASTEXITCODE -ne 0) {
                throw "Failed to remove $($drv.Driver) (pnputil exit $LASTEXITCODE): $($delOut -join ' | ')"
            }
        }
    }

    $bindCode = @'
using System;
using System.Runtime.InteropServices;
public static class DeckRollbackBinder {
    [DllImport("newdev.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool UpdateDriverForPlugAndPlayDevicesW(IntPtr hwndParent, string hardwareId, string fullInfPath, uint installFlags, out bool rebootRequired);
}
'@
    Add-Type -TypeDefinition $bindCode -ErrorAction Stop
    $rebootReq = $false
    $ok = [DeckRollbackBinder]::UpdateDriverForPlugAndPlayDevicesW([IntPtr]::Zero, $script:DeckOledHardwareIdExact, $resolvedInf, [uint32]0x1, [ref]$rebootReq)
    $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
    $receipt.BindResult = [ordered]@{
        Method = 'UpdateDriverForPlugAndPlayDevicesW(INSTALLFLAG_FORCE)'
        Success = [bool]$ok
        RebootRequired = [bool]$rebootReq
        Win32Error = $err
    }
    if (-not $ok) {
        $pnpOut = @(& "$env:SystemRoot\System32\pnputil.exe" /add-driver $resolvedInf /install 2>&1 | ForEach-Object { "$_" })
        $receipt.BindResult.FallbackExitCode = $LASTEXITCODE
        $receipt.BindResult.FallbackOutput = ($pnpOut -join ' | ')
        if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne 259 -and $LASTEXITCODE -ne 3010) {
            throw "Both forced binding (Win32 $err) and pnputil fallback (exit $LASTEXITCODE) failed."
        }
    }

    $receipt.ConfiguredAfter = Get-DeckGpuSnapshot
    Save-Receipt
    Write-Host ''
    Write-Host "SUCCESS: Rollback to $resolvedInf configured." -ForegroundColor Green
    Write-Host "Receipt: $ReceiptPath" -ForegroundColor Cyan
    Write-Host 'Please perform a full shutdown and power on manually to complete rollback.' -ForegroundColor Yellow
}
catch {
    $receipt.Error = $_.Exception.Message
    Save-Receipt
    throw
}
