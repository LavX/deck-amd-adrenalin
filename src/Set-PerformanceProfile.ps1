#Requires -Version 5.1
<#
.SYNOPSIS
    Reversible AMD Adrenalin Max-FPS & Windows 11 gaming profile for Steam Deck OLED & LCD.
.DESCRIPTION
    Applies verified zero-downside AMD UMD/KMD rendering optimizations and Windows 11 gaming
    overhead tweaks while preserving Steam Deck OLED Brightness3 (DalBr3SdrSupport=2) and
    DMUB ABM v2.4 backlight control (never modifies PP_VariBrightFeatureEnable).

    All HKLM\...\0000\UMD REG_BINARY settings use exact UTF-16LE encoding without trailing NUL
    (matching AMD 25.10.45.xx UMD binary format, e.g. "16" = 31 00 36 00, "2" = 32 00).

    Before applying any change, saves an exact baseline snapshot JSON so "-Action Reset"
    restores every modified value (or removes newly created values) cleanly.
.EXAMPLE
    .\src\Set-PerformanceProfile.ps1 -Action Status
    .\src\Set-PerformanceProfile.ps1 -Action Apply -DryRun
    .\src\Set-PerformanceProfile.ps1 -Action Apply -Tessellation 16
    .\src\Set-PerformanceProfile.ps1 -Action Reset
#>
[CmdletBinding()]
param(
    [ValidateSet('Status', 'Apply', 'Reset')]
    [string]$Action = 'Status',

    [ValidateSet('16', '8', 'App')]
    [string]$Tessellation = '16',

    [switch]$DisableAntiLag,
    [switch]$SkipWindowsTweaks,
    [switch]$DryRun,
    [string]$BackupPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Common.ps1')

$repoRoot = Get-DeckRepoRoot
if ([string]::IsNullOrWhiteSpace($BackupPath)) {
    $BackupPath = Join-Path (Join-Path $repoRoot '.work') 'perf-profile-backup.json'
}

function ConvertTo-UmdUtf16Bytes {
    param([Parameter(Mandatory)][string]$Text)
    # AMD 25.10.45.xx 0000\UMD REG_BINARY strings are UTF-16LE WITHOUT trailing NUL
    # (e.g. "16" = 31 00 36 00, "8" = 38 00, "2" = 32 00, "1" = 31 00, "0" = 30 00).
    return [Text.Encoding]::Unicode.GetBytes($Text)
}

function Format-BytesHex {
    param([byte[]]$Bytes)
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) { return '<empty>' }
    return (($Bytes | ForEach-Object { $_.ToString('X2') }) -join ' ')
}

function Format-UmdValue {
    param($Raw)
    if ($null -eq $Raw) { return '<absent>' }
    if ($Raw -is [byte[]]) {
        $txt = [Text.Encoding]::Unicode.GetString($Raw).TrimEnd([char]0)
        return ('"{0}" [{1}]' -f $txt, (Format-BytesHex $Raw))
    }
    return [string]$Raw
}

function Compare-ByteArrays {
    param([byte[]]$A, [byte[]]$B)
    if ($null -eq $A -and $null -eq $B) { return $true }
    if ($null -eq $A -or $null -eq $B) { return $false }
    if ($A.Length -ne $B.Length) { return $false }
    for ($i = 0; $i -lt $A.Length; $i++) {
        if ($A[$i] -ne $B[$i]) { return $false }
    }
    return $true
}

function Open-RegHive {
    param([Parameter(Mandatory)][string]$Hive)
    switch ($Hive) {
        'HKLM' { return [Microsoft.Win32.Registry]::LocalMachine }
        'HKCU' { return [Microsoft.Win32.Registry]::CurrentUser }
        default { throw "Unsupported registry hive: $Hive" }
    }
}

function Read-RegEntry {
    param(
        [Parameter(Mandatory)][string]$Hive,
        [Parameter(Mandatory)][string]$SubKey,
        [Parameter(Mandatory)][string]$Name
    )
    $root = Open-RegHive $Hive
    $k = $root.OpenSubKey($SubKey, $false)
    if ($null -eq $k) {
        return [ordered]@{ Exists = $false; Kind = $null; Value = $null }
    }
    try {
        $names = @($k.GetValueNames())
        $exists = $false
        foreach ($n in $names) {
            if ($n -ieq $Name) { $exists = $true; break }
        }
        if (-not $exists) {
            return [ordered]@{ Exists = $false; Kind = $null; Value = $null }
        }
        $val = $k.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $kind = [string]$k.GetValueKind($Name)
        return [ordered]@{ Exists = $true; Kind = $kind; Value = $val }
    } finally {
        $k.Close()
    }
}

function Write-RegEntry {
    param(
        [Parameter(Mandatory)][string]$Hive,
        [Parameter(Mandatory)][string]$SubKey,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Kind,
        $Value
    )
    $root = Open-RegHive $Hive
    $k = $root.CreateSubKey($SubKey, $true)
    if ($null -eq $k) { throw "Failed to open/create registry key $Hive\$SubKey" }
    try {
        $rk = [Microsoft.Win32.RegistryValueKind]::$Kind
        if ($rk -eq [Microsoft.Win32.RegistryValueKind]::DWord) {
            $k.SetValue($Name, [int]$Value, $rk)
        } elseif ($rk -eq [Microsoft.Win32.RegistryValueKind]::Binary) {
            $k.SetValue($Name, [byte[]]$Value, $rk)
        } else {
            $k.SetValue($Name, [string]$Value, $rk)
        }
    } finally {
        $k.Close()
    }
}

function Remove-RegEntry {
    param(
        [Parameter(Mandatory)][string]$Hive,
        [Parameter(Mandatory)][string]$SubKey,
        [Parameter(Mandatory)][string]$Name
    )
    $root = Open-RegHive $Hive
    $k = $root.OpenSubKey($SubKey, $true)
    if ($null -eq $k) { return }
    try {
        $k.DeleteValue($Name, $false)
    } finally {
        $k.Close()
    }
}

$gpu = Get-DeckGpuSnapshot
if ($null -eq $gpu -or [string]::IsNullOrWhiteSpace($gpu.DriverKey)) {
    throw 'Steam Deck display adapter (DEV_1435 OLED or DEV_163F LCD) not found.'
}

$classSubKey = "SYSTEM\CurrentControlSet\Control\Class\$($gpu.DriverKey)"
$umdSubKey   = "$classSubKey\UMD"

# Build desired target settings list
$targets = [Collections.Generic.List[object]]::new()

function Add-Target {
    param(
        [string]$Group,
        [string]$Hive,
        [string]$SubKey,
        [string]$Name,
        [string]$Kind,
        $TargetValue,
        [string]$DisplayTarget,
        [string]$Purpose,
        [bool]$OnlyIfPresent = $false
    )
    # Hard safety invariant: NEVER touch OLED Brightness3 or DMUB ABM v2.4 backlight keys
    if ($Name -in @('PP_VariBrightFeatureEnable', 'DALRULE_DISABLEVARIBRIGHTBYDEFAULT', 'DalBr3SdrSupport')) {
        throw "Safety guard blocked modification of protected OLED backlight key: $Name"
    }
    $targets.Add([ordered]@{
        Group         = $Group
        Hive          = $Hive
        SubKey        = $SubKey
        Name          = $Name
        Kind          = $Kind
        TargetValue   = $TargetValue
        DisplayTarget = $DisplayTarget
        Purpose       = $Purpose
        OnlyIfPresent = $OnlyIfPresent
    })
}

# 1. AMD UMD Rendering Optimizations (UTF-16LE REG_BINARY without trailing NUL)
Add-Target -Group 'AMD UMD' -Hive 'HKLM' -SubKey $umdSubKey -Name 'TFQ' -Kind 'Binary' `
    -TargetValue (ConvertTo-UmdUtf16Bytes '2') -DisplayTarget '"2" [32 00] (Performance)' `
    -Purpose 'Texture Filtering Quality: Performance (free FPS win)'
Add-Target -Group 'AMD UMD' -Hive 'HKLM' -SubKey $umdSubKey -Name 'SurfaceFormatReplacements' -Kind 'Binary' `
    -TargetValue (ConvertTo-UmdUtf16Bytes '1') -DisplayTarget '"1" [31 00] (Enabled)' `
    -Purpose 'Surface Format Optimization: Enabled (lower VRAM bandwidth)'
Add-Target -Group 'AMD UMD' -Hive 'HKLM' -SubKey $umdSubKey -Name 'ShaderCache' -Kind 'Binary' `
    -TargetValue (ConvertTo-UmdUtf16Bytes '2') -DisplayTarget '"2" [32 00] (Always On)' `
    -Purpose 'AMD Shader Cache: Always On (reduced shader stutter)'
Add-Target -Group 'AMD UMD' -Hive 'HKLM' -SubKey $umdSubKey -Name 'FsrOverride' -Kind 'Binary' `
    -TargetValue (ConvertTo-UmdUtf16Bytes '1') -DisplayTarget '"1" [31 00] (Enabled)' `
    -Purpose 'Global FSR 3.1 -> FSR 4.1 Lite INT8 driver upgrade'
Add-Target -Group 'AMD UMD' -Hive 'HKLM' -SubKey $umdSubKey -Name 'AntiStuttering' -Kind 'Binary' `
    -TargetValue (ConvertTo-UmdUtf16Bytes '1') -DisplayTarget '"1" [31 00] (Enabled)' `
    -Purpose 'UMD Anti-Stuttering optimization: Enabled'

if ($Tessellation -eq 'App') {
    Add-Target -Group 'AMD UMD' -Hive 'HKLM' -SubKey $umdSubKey -Name 'Tessellation_OPTION' -Kind 'Binary' `
        -TargetValue (ConvertTo-UmdUtf16Bytes '0') -DisplayTarget '"0" [30 00] (AMD Optimized)' `
        -Purpose 'Tessellation Mode: AMD Optimized'
} else {
    $tessBytes = ConvertTo-UmdUtf16Bytes $Tessellation
    Add-Target -Group 'AMD UMD' -Hive 'HKLM' -SubKey $umdSubKey -Name 'Tessellation_OPTION' -Kind 'Binary' `
        -TargetValue (ConvertTo-UmdUtf16Bytes '2') -DisplayTarget '"2" [32 00] (Override)' `
        -Purpose "Tessellation Mode: Override (cap at ${Tessellation}x)"
    Add-Target -Group 'AMD UMD' -Hive 'HKLM' -SubKey $umdSubKey -Name 'Tessellation' -Kind 'Binary' `
        -TargetValue $tessBytes -DisplayTarget ('"{0}" [{1}] ({0}x max)' -f $Tessellation, (Format-BytesHex $tessBytes)) `
        -Purpose "Max Tessellation Level: ${Tessellation}x (cuts over-tessellation tax)"
}

# 2. AMD KMD Performance & Trace Cleanup
$antiLagVal = if ($DisableAntiLag) { 0 } else { 1 }
Add-Target -Group 'AMD KMD' -Hive 'HKLM' -SubKey $classSubKey -Name 'KMD_DeLagEnabled' -Kind 'DWord' `
    -TargetValue $antiLagVal -DisplayTarget "$antiLagVal ($(if ($antiLagVal -eq 1) { 'Anti-Lag ON' } else { 'Anti-Lag OFF' }))" `
    -Purpose 'Radeon Anti-Lag global input latency reduction'
Add-Target -Group 'AMD KMD' -Hive 'HKLM' -SubKey $classSubKey -Name 'KMD_ChillEnabled' -Kind 'DWord' `
    -TargetValue 0 -DisplayTarget '0 (Uncapped)' `
    -Purpose 'Ensure Radeon Chill 60 FPS PowerSaver cap is OFF'
Add-Target -Group 'AMD KMD' -Hive 'HKLM' -SubKey $classSubKey -Name 'DalLogMask_Display Connectivity' -Kind 'Binary' `
    -TargetValue ([byte[]](0, 0, 0, 0)) -DisplayTarget '[00 00 00 00] (Trace OFF)' `
    -Purpose 'Disable leftover DCE display connectivity disk trace log' -OnlyIfPresent $true

# 3. Windows 11 Gaming & Adrenalin Profile Cleanup (HKCU)
if (-not $SkipWindowsTweaks) {
    Add-Target -Group 'Adrenalin UI' -Hive 'HKCU' -SubKey 'Software\AMD\CN' -Name 'WizardProfile' -Kind 'String' `
        -TargetValue 'PROFILE_DEFAULT' -DisplayTarget 'PROFILE_DEFAULT' `
        -Purpose 'Clear stale PROFILE_POWERSAVER wizard state'
    Add-Target -Group 'Adrenalin UI' -Hive 'HKCU' -SubKey 'Software\AMD\CN' -Name 'LastSavedExpID' -Kind 'String' `
        -TargetValue 'PROFILE_DEFAULT' -DisplayTarget 'PROFILE_DEFAULT' `
        -Purpose 'Keep Adrenalin experience profile on Default'
    Add-Target -Group 'Win11 Gaming' -Hive 'HKCU' -SubKey 'System\GameConfigStore' -Name 'GameDVR_Enabled' -Kind 'DWord' `
        -TargetValue 0 -DisplayTarget '0 (OFF)' `
        -Purpose 'Disable GameDVR capture hook overhead'
    Add-Target -Group 'Win11 Gaming' -Hive 'HKCU' -SubKey 'Software\Microsoft\Windows\CurrentVersion\GameDVR' -Name 'AppCaptureEnabled' -Kind 'DWord' `
        -TargetValue 0 -DisplayTarget '0 (OFF)' `
        -Purpose 'Disable background Xbox Game Bar recording'
    Add-Target -Group 'Win11 Gaming' -Hive 'HKCU' -SubKey 'Software\Microsoft\GameBar' -Name 'AutoGameModeEnabled' -Kind 'DWord' `
        -TargetValue 1 -DisplayTarget '1 (ON)' `
        -Purpose 'Enable Windows 11 Game Mode scheduling priority'
}

function Format-CurrentValue {
    param($Cur, $Target)
    if (-not $Cur.Exists) { return '<absent>' }
    if ($Target.Group -eq 'AMD UMD' -and $Cur.Value -is [byte[]]) {
        return (Format-UmdValue $Cur.Value)
    }
    if ($Cur.Value -is [byte[]]) {
        return ('[{0}]' -f (Format-BytesHex $Cur.Value))
    }
    return [string]$Cur.Value
}

function Test-MatchesTarget {
    param($Cur, $Target)
    if ($Target.OnlyIfPresent -and -not $Cur.Exists) { return $true }
    if (-not $Cur.Exists) { return $false }
    if ($Target.Kind -eq 'Binary') {
        if (-not ($Cur.Value -is [byte[]])) { return $false }
        return (Compare-ByteArrays -A ([byte[]]$Cur.Value) -B ([byte[]]$Target.TargetValue))
    }
    if ($Target.Kind -eq 'DWord') {
        try { return ([int]$Cur.Value -eq [int]$Target.TargetValue) } catch { return $false }
    }
    return ([string]$Cur.Value -eq [string]$Target.TargetValue)
}

# Read-only OLED Brightness3 / ABM v2.4 safety status
$br3Val = Read-RegEntry -Hive 'HKLM' -SubKey $classSubKey -Name 'DalBr3SdrSupport'
$vbVal  = Read-RegEntry -Hive 'HKLM' -SubKey $classSubKey -Name 'PP_VariBrightFeatureEnable'

if ($Action -eq 'Status') {
    $rows = @()
    foreach ($t in $targets) {
        $cur = Read-RegEntry -Hive $t.Hive -SubKey $t.SubKey -Name $t.Name
        $ok = Test-MatchesTarget -Cur $cur -Target $t
        $rows += [pscustomobject]@{
            Group       = $t.Group
            Setting     = $t.Name
            Current     = (Format-CurrentValue -Cur $cur -Target $t)
            Recommended = $t.DisplayTarget
            State       = if ($ok) { 'OPTIMAL' } else { 'PENDING' }
        }
    }
    Write-Host ''
    Write-Host "=== Steam Deck Performance Profile Status ($($gpu.Sku) / $($gpu.DriverInf)) ===" -ForegroundColor Cyan
    $rows | Format-Table -AutoSize
    $pendingCount = @($rows | Where-Object { $_.State -eq 'PENDING' }).Count
    Write-Host ("  Protected OLED Backlight (untouched): DalBr3SdrSupport={0} | PP_VariBrightFeatureEnable={1}" -f `
        $(if ($br3Val.Exists) { $br3Val.Value } else { '<absent>' }),
        $(if ($vbVal.Exists) { $vbVal.Value } else { '<absent (ABM v2.4 OK)>' })) -ForegroundColor Gray
    Write-Host ("  Backup Snapshot : {0} ({1})" -f $BackupPath, $(if (Test-Path -LiteralPath $BackupPath -PathType Leaf) { 'present - Reset available' } else { 'none yet' })) -ForegroundColor Gray
    Write-Host ("  Summary         : {0} / {1} optimal ({2} pending; run with -Action Apply as Admin to optimize)" -f ($rows.Count - $pendingCount), $rows.Count, $pendingCount) -ForegroundColor $(if ($pendingCount -eq 0) { 'Green' } else { 'Yellow' })
    return
}

if ($Action -eq 'Apply') {
    if (-not $DryRun -and -not (Test-IsAdministrator)) {
        throw 'Applying HKLM AMD driver performance settings requires an elevated Administrator PowerShell 5.1 window (or pass -DryRun to preview).'
    }

    $backupEntries = @()
    $changes = @()
    foreach ($t in $targets) {
        $cur = Read-RegEntry -Hive $t.Hive -SubKey $t.SubKey -Name $t.Name
        $bEntry = [ordered]@{
            Hive        = $t.Hive
            SubKey      = $t.SubKey
            Name        = $t.Name
            Exists      = $cur.Exists
            Kind        = $cur.Kind
            Value       = if ($cur.Exists -and $cur.Kind -ne 'Binary') { $cur.Value } else { $null }
            Base64Bytes = if ($cur.Exists -and $cur.Kind -eq 'Binary' -and $cur.Value -is [byte[]]) { [Convert]::ToBase64String([byte[]]$cur.Value) } else { $null }
        }
        $backupEntries += $bEntry

        $alreadyOk = Test-MatchesTarget -Cur $cur -Target $t
        $willSkip = ($t.OnlyIfPresent -and -not $cur.Exists)
        $changes += [pscustomobject]@{
            Group   = $t.Group
            Setting = $t.Name
            Before  = (Format-CurrentValue -Cur $cur -Target $t)
            After   = if ($willSkip) { '<absent (skip)>' } else { $t.DisplayTarget }
            Action  = if ($willSkip) { 'SKIP' } elseif ($alreadyOk) { 'UNCHANGED' } elseif ($DryRun) { 'WOULD SET' } else { 'SET' }
        }
    }

    if (-not $DryRun) {
        $backupParent = Split-Path -Parent $BackupPath
        if ($backupParent -and -not (Test-Path -LiteralPath $backupParent)) {
            $null = New-Item -ItemType Directory -Path $backupParent -Force
        }
        if (-not (Test-Path -LiteralPath $BackupPath -PathType Leaf)) {
            $snapshot = [ordered]@{
                Schema     = 'deck-amd-adrenalin-perf-backup/v1'
                CapturedAt = (Get-Date).ToUniversalTime().ToString('o')
                Sku        = $gpu.Sku
                DriverKey  = $gpu.DriverKey
                Entries    = $backupEntries
            }
            [IO.File]::WriteAllText($BackupPath, ($snapshot | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
            Write-Host "Saved baseline backup snapshot: $BackupPath" -ForegroundColor Gray
        } else {
            Write-Host "Preserving existing baseline backup snapshot: $BackupPath" -ForegroundColor Gray
        }

        for ($i = 0; $i -lt $targets.Count; $i++) {
            $t = $targets[$i]
            $chg = $changes[$i]
            if ($chg.Action -eq 'SET') {
                Write-RegEntry -Hive $t.Hive -SubKey $t.SubKey -Name $t.Name -Kind $t.Kind -Value $t.TargetValue
            }
        }
    }

    Write-Host ''
    Write-Host "=== Steam Deck Performance Profile Apply $(if ($DryRun) { '(DRY RUN)' } else { 'Complete' }) ===" -ForegroundColor Cyan
    $changes | Format-Table -AutoSize
    Write-Host ("  Protected OLED Backlight (untouched): DalBr3SdrSupport={0} | PP_VariBrightFeatureEnable={1}" -f `
        $(if ($br3Val.Exists) { $br3Val.Value } else { '<absent>' }),
        $(if ($vbVal.Exists) { $vbVal.Value } else { '<absent (ABM v2.4 OK)>' })) -ForegroundColor Gray
    if (-not $DryRun) {
        Write-Host '  Note: UMD/KMD settings apply immediately to newly launched games; restart any running game or reboot if needed.' -ForegroundColor Green
        Write-Host "  Revert anytime with: .\Invoke-DeckAmd.ps1 perf-profile -Action Reset" -ForegroundColor Gray
    }
    return
}

if ($Action -eq 'Reset') {
    if (-not (Test-Path -LiteralPath $BackupPath -PathType Leaf)) {
        throw "No performance profile backup snapshot found at: $BackupPath"
    }
    if (-not $DryRun -and -not (Test-IsAdministrator)) {
        throw 'Resetting HKLM AMD driver performance settings requires an elevated Administrator PowerShell 5.1 window (or pass -DryRun to preview).'
    }

    $snap = [IO.File]::ReadAllText($BackupPath) | ConvertFrom-Json
    $restored = @()
    foreach ($e in @($snap.Entries)) {
        if ($e.Name -in @('PP_VariBrightFeatureEnable', 'DALRULE_DISABLEVARIBRIGHTBYDEFAULT', 'DalBr3SdrSupport')) {
            continue
        }
        $cur = Read-RegEntry -Hive $e.Hive -SubKey $e.SubKey -Name $e.Name
        if ([bool]$e.Exists) {
            $valToRestore = if ($e.Kind -eq 'Binary') {
                [Convert]::FromBase64String([string]$e.Base64Bytes)
            } else {
                $e.Value
            }
            if (-not $DryRun) {
                Write-RegEntry -Hive $e.Hive -SubKey $e.SubKey -Name $e.Name -Kind ([string]$e.Kind) -Value $valToRestore
            }
            $restored += [pscustomobject]@{
                Hive    = $e.Hive
                Setting = $e.Name
                Action  = if ($DryRun) { 'WOULD RESTORE' } else { 'RESTORED' }
                Target  = if ($e.Kind -eq 'Binary') { "[$(Format-BytesHex $valToRestore)]" } else { [string]$valToRestore }
            }
        } else {
            if ($cur.Exists -and -not $DryRun) {
                Remove-RegEntry -Hive $e.Hive -SubKey $e.SubKey -Name $e.Name
            }
            $restored += [pscustomobject]@{
                Hive    = $e.Hive
                Setting = $e.Name
                Action  = if (-not $cur.Exists) { 'ABSENT' } elseif ($DryRun) { 'WOULD REMOVE' } else { 'REMOVED' }
                Target  = '<absent>'
            }
        }
    }

    if (-not $DryRun) {
        Remove-Item -LiteralPath $BackupPath -Force
    }

    Write-Host ''
    Write-Host "=== Steam Deck Performance Profile Reset $(if ($DryRun) { '(DRY RUN)' } else { 'Complete' }) ===" -ForegroundColor Cyan
    $restored | Format-Table -AutoSize
    return
}
