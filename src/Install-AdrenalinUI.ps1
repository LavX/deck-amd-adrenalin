#Requires -Version 5.1
<#
.SYNOPSIS
    Installs AMD Software: Adrenalin Edition UI (ccc2_install.exe) from an extracted official
    AMD package (or auto-fetched via -FetchUi) without touching the display INF/KMD, optionally
    clears the 60 FPS PowerSaver cap, and syncs Microsoft WHQL sidecars (OpenCL / Noise Suppression).
#>
[CmdletBinding()]
param(
    [string]$WorkDir,
    [Alias('ExtractedDir')]
    [string]$ExtractedRoot,
    [string]$InstallerPath,
    [string]$Version = 'auto',
    [string]$Ccc2InstallerPath,
    [string]$CompatToolPath,
    [string]$ReceiptPath,
    [ValidateRange(60, 3600)]
    [int]$TimeoutSeconds = 1200,
    [switch]$FetchUi,
    [switch]$AutoBootstrap,
    [switch]$DisablePowerSaverCap,
    [switch]$SkipSidecarSync,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Common.ps1')

$repoRoot = Get-DeckRepoRoot
$baseWork = if (-not [string]::IsNullOrWhiteSpace($WorkDir)) { $WorkDir } else { Join-Path $repoRoot '.work' }
if ([string]::IsNullOrWhiteSpace($ExtractedRoot)) {
    $ExtractedRoot = Join-Path $baseWork 'extracted'
}
if ([string]::IsNullOrWhiteSpace($ReceiptPath)) {
    $ReceiptPath = Join-Path $baseWork 'ui-install-receipt.json'
}

function Assert-AmdSignedBinary {
    param([string]$Path, [string]$Label)
    Assert-FileLeaf $Path $Label
    $sig = Get-AuthenticodeSignature -FilePath $Path
    if ([string]$sig.Status -ne 'Valid') {
        throw "$Label Authenticode status is '$($sig.Status)' (expected Valid)."
    }
    if ([string]$sig.SignerCertificate.Subject -notmatch 'Advanced Micro Devices') {
        throw "$Label is not signed by AMD: $($sig.SignerCertificate.Subject)"
    }
    $item = Get-Item -LiteralPath $Path
    return [ordered]@{
        Path = $item.FullName
        Bytes = $item.Length
        FileVersion = [string]$item.VersionInfo.FileVersion
        Signer = [string]$sig.SignerCertificate.Subject
        Thumbprint = [string]$sig.SignerCertificate.Thumbprint
    }
}

$receipt = [ordered]@{
    Schema = 'deck-amd-adrenalin-ui-install/v1'
    StartedAt = (Get-Date).ToUniversalTime().ToString('o')
    DryRun = [bool]$DryRun
    DisablePowerSaverCap = [bool]$DisablePowerSaverCap
    DisplayBefore = $null
    Ccc2Installer = $null
    CompatTool = $null
    UiInstall = $null
    PowerSaverFix = $null
    RadeonSoftwareAfter = $null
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
    if (-not $DryRun -and -not (Test-IsAdministrator)) { throw 'Must run elevated as Administrator.' }

    if (@(Get-Process -Name explorer -ErrorAction SilentlyContinue).Count -eq 0 -or
        @(Get-Process -Name dwm -ErrorAction SilentlyContinue).Count -eq 0) {
        throw 'Explorer and DWM must be running on a visible desktop before installing Adrenalin UI.'
    }

    $gpu = Get-DeckGpuSnapshot
    if ($null -eq $gpu) { throw 'Steam Deck display adapter (DEV_1435 OLED or DEV_163F LCD) not found.' }
    $receipt.DisplayBefore = $gpu
    if ($null -eq $gpu.ProblemCode -or [int]$gpu.ProblemCode -ne 0) {
        throw "Display GPU is not healthy (ProblemCode=$($gpu.ProblemCode))."
    }

    $downloadedTempInstaller = $null
    $tempUiExtractDir = $null
    try {
        # Optional -FetchUi / -InstallerPath selective extraction path
        if ([string]::IsNullOrWhiteSpace($Ccc2InstallerPath) -and ($FetchUi -or -not [string]::IsNullOrWhiteSpace($InstallerPath))) {
            $sevenZip = Find-SevenZip -AutoBootstrap:$AutoBootstrap
            if (-not $sevenZip) {
                throw '7z.exe is required for -FetchUi / -InstallerPath extraction. Pass -AutoBootstrap or install 7-Zip.'
            }
            if ([string]::IsNullOrWhiteSpace($InstallerPath)) {
                $checkScript = Join-Path $PSScriptRoot 'Check-AmdRelease.ps1'
                Assert-FileLeaf $checkScript 'Check-AmdRelease.ps1'
                $metaFile = Join-Path $baseWork 'fetch-ui-release.json'
                $null = New-Item -ItemType Directory -Path $baseWork -Force
                $null = & $checkScript -Version $Version -OutJsonPath $metaFile
                if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $metaFile -PathType Leaf)) {
                    throw "Check-AmdRelease.ps1 failed to resolve AMD installer URL (exit $LASTEXITCODE)."
                }
                $relInfo = [IO.File]::ReadAllText($metaFile) | ConvertFrom-Json
                $dlPath = Join-Path $baseWork ("fetch-ui-amd-$($relInfo.version).exe")
                $InstallerPath = Invoke-DownloadAmdInstaller -Url ([string]$relInfo.installer_url) -OutFile $dlPath
                $downloadedTempInstaller = $InstallerPath
            }
            $tempUiExtractDir = Join-Path $baseWork 'ui-extract'
            if (Test-Path -LiteralPath $tempUiExtractDir) { Remove-Item -LiteralPath $tempUiExtractDir -Recurse -Force }
            Write-Host "Extracting Adrenalin UI files from $InstallerPath ..." -ForegroundColor Cyan
            $exUi = Expand-AmdUiOnly -InstallerPath $InstallerPath -OutDir $tempUiExtractDir -SevenZipPath $sevenZip
            $Ccc2InstallerPath = $exUi.Ccc2InstallerPath
            $CompatToolPath = $exUi.CompatToolPath
        }

        # Auto-locate ccc2_install.exe and AMDSoftwareCompatibilityTool.exe from extracted package
        if ([string]::IsNullOrWhiteSpace($Ccc2InstallerPath)) {
            $src = Find-Display2SourceInfo -ExtractedRoot $ExtractedRoot
            $Ccc2InstallerPath = Join-Path $src.PayloadDirPath 'ccc2_install.exe'
        }
        if ([string]::IsNullOrWhiteSpace($CompatToolPath)) {
            $CompatToolPath = Join-Path $ExtractedRoot 'Bin64\AMDSoftwareCompatibilityTool.exe'
        }

        $receipt.Ccc2Installer = Assert-AmdSignedBinary $Ccc2InstallerPath 'ccc2_install.exe'
        $receipt.CompatTool = Assert-AmdSignedBinary $CompatToolPath 'AMDSoftwareCompatibilityTool.exe'
        $addlCommon = Join-Path (Split-Path -Parent $CompatToolPath) 'ADDL_Common.dll'
        $null = Assert-AmdSignedBinary $addlCommon 'ADDL_Common.dll'

        $freeC = [Int64](Get-PSDrive -Name C).Free
        if ($freeC -lt 4GB) {
            throw "At least 4 GB free on C: is required for Adrenalin UI install (currently $([Math]::Round($freeC/1GB,2)) GB)."
        }

        if ($DryRun) {
            Write-Host 'DRY RUN PASS: Verified AMD-signed Adrenalin UI installer and healthy display state.' -ForegroundColor Green
            Save-Receipt
            $receipt | ConvertTo-Json -Depth 6
            return
        }

        Write-Host 'Installing AMD Software: Adrenalin Edition UI via AMDSoftwareCompatibilityTool.exe...' -ForegroundColor Cyan
        $logDir = Split-Path -Parent $ReceiptPath
        if ($logDir -and -not (Test-Path -LiteralPath $logDir)) { $null = New-Item -ItemType Directory -Path $logDir -Force }
        $stdoutLog = Join-Path $logDir 'ui-install.stdout.log'
        $stderrLog = Join-Path $logDir 'ui-install.stderr.log'
        $argsList = @('-RSX', '-Install', '-Path', ('"{0}"' -f $Ccc2InstallerPath))
        $proc = Start-Process -FilePath $CompatToolPath -ArgumentList $argsList `
            -WorkingDirectory (Split-Path -Parent $CompatToolPath) `
            -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog `
            -PassThru
        $null = $proc.Handle  # PS 5.1 workaround: reading Handle ensures ExitCode is populated after WaitForExit
        $exited = $proc.WaitForExit($TimeoutSeconds * 1000)
        if (-not $exited) {
            try { $proc.Kill() } catch {}
            throw "Adrenalin UI installer timed out after $TimeoutSeconds seconds."
        }
        $proc.Refresh()
        $exitCode = $proc.ExitCode
        $receipt.UiInstall = [ordered]@{
            ExitCode = $exitCode
            StdOutLog = $stdoutLog
            StdErrLog = $stderrLog
        }
        if ($null -eq $exitCode -or $exitCode -ne 0) {
            throw "AMDSoftwareCompatibilityTool.exe exited with code $exitCode. Check $stdoutLog / $stderrLog."
        }

        if ($DisablePowerSaverCap) {
            $classPath = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\$($gpu.DriverKey)"
            $cnPath = 'HKCU:\Software\AMD\CN'
            $changes = @()
            if (Test-Path -LiteralPath $classPath) {
                $oldChill = Get-RegValueSafe -Path $classPath -Name 'KMD_ChillEnabled'
                Set-ItemProperty -LiteralPath $classPath -Name 'KMD_ChillEnabled' -Value 0 -Type DWord
                $changes += "HKLM $($gpu.DriverKey)\KMD_ChillEnabled: $oldChill -> 0"
            }
            if (Test-Path -LiteralPath $cnPath) {
                foreach ($propName in @('WizardProfile', 'LastSavedExpID')) {
                    $oldVal = Get-RegValueSafe -Path $cnPath -Name $propName
                    if ($oldVal -eq 'PROFILE_POWERSAVER') {
                        Set-ItemProperty -LiteralPath $cnPath -Name $propName -Value 'PROFILE_DEFAULT' -Type String
                        $changes += "HKCU CN\$propName`: $oldVal -> PROFILE_DEFAULT"
                    }
                }
            }
            $receipt.PowerSaverFix = $changes
        }

        if (-not $SkipSidecarSync) {
            $syncScript = Join-Path $PSScriptRoot 'Sync-Sidecars.ps1'
            if (Test-Path -LiteralPath $syncScript -PathType Leaf) {
                Write-Host 'Syncing Microsoft WHQL sidecars (OpenCL / HIP 6 / AMD AI Noise Suppression)...' -ForegroundColor Cyan
                & $syncScript -WorkDir $baseWork
            }
        }

        $rsExe = 'C:\Program Files\AMD\CNext\CNext\RadeonSoftware.exe'
        if (Test-Path -LiteralPath $rsExe -PathType Leaf) {
            $item = Get-Item -LiteralPath $rsExe
            $receipt.RadeonSoftwareAfter = [ordered]@{
                Path = $rsExe
                FileVersion = [string]$item.VersionInfo.FileVersion
                ProductVersion = [string]$item.VersionInfo.ProductVersion
                Running = (@(Get-Process -Name RadeonSoftware -ErrorAction SilentlyContinue).Count -gt 0)
            }
        }

        Save-Receipt
        Write-Host 'SUCCESS: AMD Software: Adrenalin Edition UI installed. No reboot was invoked.' -ForegroundColor Green
        if ($receipt.RadeonSoftwareAfter) {
            Write-Host "  RadeonSoftware.exe: $($receipt.RadeonSoftwareAfter.FileVersion) ($($receipt.RadeonSoftwareAfter.ProductVersion))"
        }
    } finally {
        if ($downloadedTempInstaller -and (Test-Path -LiteralPath $downloadedTempInstaller)) {
            Remove-Item -LiteralPath $downloadedTempInstaller -Force -ErrorAction SilentlyContinue
        }
        if ($tempUiExtractDir -and (Test-Path -LiteralPath $tempUiExtractDir)) {
            Remove-Item -LiteralPath $tempUiExtractDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
catch {
    $receipt.Error = $_.Exception.Message
    Save-Receipt
    throw
}
