#Requires -Version 5.1
<#
.SYNOPSIS
    Unified CLI for LavX/deck-amd-adrenalin — Steam Deck OLED Windows AMD Adrenalin Driver Toolkit.
.EXAMPLE
    .\Invoke-DeckAmd.ps1 doctor
    .\Invoke-DeckAmd.ps1 build -AutoBootstrap
    .\Invoke-DeckAmd.ps1 install
    .\Invoke-DeckAmd.ps1 ui -DisablePowerSaverCap
    .\Invoke-DeckAmd.ps1 verify
    .\Invoke-DeckAmd.ps1 rollback
    .\Invoke-DeckAmd.ps1 clean
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('', 'help', 'doctor', 'check-updates', 'build', 'release', 'install', 'ui', 'verify', 'rollback', 'clean')]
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
    Write-Host 'deck-amd-adrenalin — Steam Deck OLED (Van Gogh / DEV_1435) AMD Adrenalin Toolkit' -ForegroundColor Cyan
    Write-Host ''
    Write-Host 'Usage:' -ForegroundColor Yellow
    Write-Host '  .\Invoke-DeckAmd.ps1 <command> [options]'
    Write-Host ''
    Write-Host 'Commands:' -ForegroundColor Yellow
    Write-Host '  doctor         Check hardware ID, OS, Test-Signing, Secure Boot, free space, and build tools'
    Write-Host '  check-updates  Query official AMD Adrenalin WHQL releases (and optionally check GitHub Releases)'
    Write-Host '  build          Download/extract official AMD installer, patch KMD, build INF & test-sign catalog'
    Write-Host '  release        Build a self-contained prepatched/presigned GitHub Release ZIP + checksums + notes'
    Write-Host '  install        [Admin] Trust local cert, stage sidecars, install via DIIRFLAG_INSTALL_AS_SET'
    Write-Host '  ui             [Admin] Install official Adrenalin UI (pass -DisablePowerSaverCap to uncap 90 Hz)'
    Write-Host '  verify         Read-only post-boot check: 10/10 3D APIs, ADL2 unlocks, VCN3 AMF/DXVA, Event Log'
    Write-Host '  rollback       [Admin] Manual rollback to stock Valve u0403558.inf (or -TargetInf oemXX.inf)'
    Write-Host '  clean          Remove temporary .work\ build artifacts (leaves installed driver & cert intact)'
    Write-Host ''
}

function Invoke-Doctor {
    $pre = Get-SystemPreflight
    $sevenZip = Find-SevenZip
    $inf2Cat = Find-Inf2Cat
    $signTool = Find-SignTool

    Write-Host ''
    Write-Host '=== Steam Deck OLED AMD Adrenalin Preflight (doctor) ===' -ForegroundColor Cyan
    $rows = @(
        [pscustomobject]@{ Check = '64-bit PowerShell'; Status = $(if ($pre.Is64Bit) { 'OK' } else { 'FAIL' }); Detail = "OS $($pre.OsVersion)" }
        [pscustomobject]@{ Check = 'Administrator';     Status = $(if ($pre.IsAdministrator) { 'OK' } else { 'INFO' }); Detail = $(if ($pre.IsAdministrator) { 'Elevated' } else { 'Non-elevated (required for install/ui/rollback)' }) }
        [pscustomobject]@{ Check = 'Steam Deck OLED';   Status = $(if ($pre.DeckOledDetected) { 'OK' } else { 'WARN' }); Detail = $(if ($pre.Gpu) { "$($pre.Gpu.Name) | $($pre.Gpu.DriverVersion) ($($pre.Gpu.DriverInf), Code $($pre.Gpu.ProblemCode))" } else { 'PCI\VEN_1002&DEV_1435 not detected' }) }
        [pscustomobject]@{ Check = 'Test-Signing';      Status = $(if ($pre.TestSigningOn) { 'OK' } else { 'ACTION' }); Detail = $(if ($pre.TestSigningOn) { 'ON' } else { 'OFF — run: bcdedit /set {current} testsigning on' }) }
        [pscustomobject]@{ Check = 'Secure Boot';       Status = $(if ($pre.SecureBootOff) { 'OK' } else { 'ACTION' }); Detail = $(if ($pre.SecureBootOff) { 'OFF' } else { "UEFISecureBootEnabled=$($pre.UEFISecureBootEnabled) — disable in BIOS" }) }
        [pscustomobject]@{ Check = 'C: Free Space';     Status = $(if ($pre.FreeSpaceCBytes -ge 4GB) { 'OK' } else { 'FAIL' }); Detail = "$($pre.FreeSpaceCGB) GB free (min 4.0 GB)" }
        [pscustomobject]@{ Check = '7-Zip (7z.exe)';    Status = $(if ($sevenZip) { 'OK' } else { 'MISSING' }); Detail = $(if ($sevenZip) { $sevenZip } else { 'Pass -AutoBootstrap to build (uses winget)' }) }
        [pscustomobject]@{ Check = 'Inf2Cat.exe';       Status = $(if ($inf2Cat) { 'OK' } else { 'MISSING' }); Detail = $(if ($inf2Cat) { $inf2Cat } else { 'Pass -AutoBootstrap to build (fetches official NuGet WDK)' }) }
        [pscustomobject]@{ Check = 'signtool.exe';      Status = $(if ($signTool) { 'OK' } else { 'OPTIONAL' }); Detail = $(if ($signTool) { $signTool } else { 'Not installed — native Set-AuthenticodeSignature + WinTrust CryptCAT will be used' }) }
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
        foreach ($sub in @('extracted', 'patched-kmd', 'signed', 'verify-probes')) {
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
    ''       { Show-Usage; exit 0 }
    'help'   { Show-Usage; exit 0 }
    'doctor' { Invoke-Doctor; exit 0 }
    'clean'  {
        $incDl = ($null -ne $ForwardArgs -and ($ForwardArgs -contains '-IncludeDownloads'))
        Invoke-Clean -IncludeDownloads:$incDl
        exit 0
    }
    'check-updates' { Invoke-ForwardedScript (Join-Path $srcDir 'Check-AmdRelease.ps1') $ForwardArgs }
    'build'         { Invoke-ForwardedScript (Join-Path $srcDir 'Build-Package.ps1') $ForwardArgs }
    'release'       { Invoke-ForwardedScript (Join-Path $srcDir 'Build-ReleaseBundle.ps1') $ForwardArgs }
    'install'       { Invoke-ForwardedScript (Join-Path $srcDir 'Install-Driver.ps1') $ForwardArgs }
    'ui'            { Invoke-ForwardedScript (Join-Path $srcDir 'Install-AdrenalinUI.ps1') $ForwardArgs }
    'verify'        { Invoke-ForwardedScript (Join-Path $srcDir 'Verify-PostBoot.ps1') $ForwardArgs }
    'rollback'      { Invoke-ForwardedScript (Join-Path $srcDir 'Rollback-Driver.ps1') $ForwardArgs }
}
