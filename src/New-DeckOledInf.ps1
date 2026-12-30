#Requires -Version 5.1
<#
.SYNOPSIS
    Generates a clean, self-contained Steam Deck OLED (DEV_1435) or LCD (DEV_163F) display INF
    from any official AMD 25.10.45.xx Display2 WT6A_INF source - with ZERO external OEM INF dependencies.
.DESCRIPTION
    Auto-discovers DriverVer, CatalogFile, B0xxxxx payload folder, KMD service name, ReleaseVersion,
    RadeonSoftwareVersion, and amdwin sidecar INF directly from the extracted official AMD INF.
    Injects a clean, self-contained [ati2mtag_VanGogh] + [ati2mtag_VanGogh_SoftwareDeviceSettings]
    policy with all verified Steam Deck stability fixes, ABM v2.4 backlight preservation, and unlocks.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$ExtractedRoot,

    [Parameter(Mandatory)]
    [string]$OutputPath,

    [ValidateSet('Oled', 'Lcd')]
    [string]$Sku = 'Oled',

    [int]$DriverDateOffsetDays = 1,

    [string]$CatalogFileName = '',
    [string]$DisplayName = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Common.ps1')

if ([string]::IsNullOrWhiteSpace($CatalogFileName)) {
    $CatalogFileName = if ($Sku -eq 'Lcd') { 'amddecklcd.cat' } else { 'amddeckoled.cat' }
}
if ([string]::IsNullOrWhiteSpace($DisplayName)) {
    $DisplayName = if ($Sku -eq 'Lcd') {
        'AMD Custom GPU 0405 (Steam Deck LCD)'
    } else {
        'AMD Custom GPU 0932 (Steam Deck OLED)'
    }
}
$hwidExact = if ($Sku -eq 'Lcd') { $script:DeckLcdHardwareIdExact } else { $script:DeckOledHardwareIdExact }
$hwidShort = if ($Sku -eq 'Lcd') { $script:DeckLcdHardwareIdShort } else { $script:DeckOledHardwareIdShort }
$stringId  = if ($Sku -eq 'Lcd') { 'AMD163F.1' } else { 'AMD1435.1' }
$forbidHwid = if ($Sku -eq 'Lcd') { 'PCI\VEN_1002&DEV_1435' } else { 'PCI\VEN_1002&DEV_163F' }

function Replace-LiteralExactly {
    param(
        [ref]$Text,
        [string]$Old,
        [string]$New,
        [int]$ExpectedCount = 1
    )
    $count = [regex]::Matches($Text.Value, [regex]::Escape($Old)).Count
    if ($count -ne $ExpectedCount) {
        throw "Expected $ExpectedCount occurrence(s) of '$Old', found $count."
    }
    $Text.Value = $Text.Value.Replace($Old, $New)
}

$src = Find-Display2SourceInfo -ExtractedRoot $ExtractedRoot
$text = [IO.File]::ReadAllText($src.OfficialInfPath, [Text.Encoding]::ASCII)
if ($text.Contains("`n") -and -not $text.Contains("`r`n")) {
    $text = $text.Replace("`n", "`r`n")
}

foreach ($section in @(
    'ati2mtag_VanGogh',
    'ati2mtag_VanGogh.Services',
    'ati2mtag_VanGogh.HW',
    'ati2mtag_VanGogh.Software',
    'ati2mtag_VanGogh.Components',
    'ati2mtag_VanGogh_SoftwareDeviceSettings',
    'ati2mtag_VanGogh.GeneralConfigData'
)) {
    if ($text.IndexOf("[$section]", [StringComparison]::OrdinalIgnoreCase) -ge 0) {
        throw "Official INF unexpectedly already defines [$section]."
    }
}

# 1. Replace CatalogFile with our local catalog name and optionally bump DriverVer date (+1 day by default)
#    so equal-version toolkit upgrades (e.g. v1.0.0 -> v1.1.0 of 26.12.1) strictly outrank prior builds in PnP.
Replace-LiteralExactly ([ref]$text) ("CatalogFile=$($src.OfficialCatalogName)") ("CatalogFile=$CatalogFileName") 1
$effectiveDriverDate = $src.DriverDate
if ($DriverDateOffsetDays -ne 0) {
    $parsedDate = [DateTime]::ParseExact($src.DriverDate, 'MM/dd/yyyy', [Globalization.CultureInfo]::InvariantCulture)
    $effectiveDriverDate = $parsedDate.AddDays($DriverDateOffsetDays).ToString('MM/dd/yyyy', [Globalization.CultureInfo]::InvariantCulture)
    $drvVerRx = '(?im)^DriverVer\s*=\s*' + [regex]::Escape($src.DriverDate) + '\s*,\s*' + [regex]::Escape($src.DriverVersion) + '\b'
    $drvMatches = [regex]::Matches($text, $drvVerRx)
    if ($drvMatches.Count -ne 1) {
        throw "Expected 1 DriverVer line matching '$($src.DriverDate), $($src.DriverVersion)', found $($drvMatches.Count)."
    }
    $text = [regex]::Replace($text, $drvVerRx, ("DriverVer={0}, {1}" -f $effectiveDriverDate, $src.DriverVersion), 1)
}

# 2. Restrict the primary Windows 10/11 model section strictly to the selected Steam Deck SKU
$modelPattern = '(?ms)^\[ATI\.Mfg\.NTamd64\.10\.0\.1\.\.19044\]\r\n.*?(?=^;\r\n; General installation section)'
$modelMatches = [regex]::Matches($text, $modelPattern)
if ($modelMatches.Count -ne 1) {
    throw "Expected one primary [ATI.Mfg.NTamd64.10.0.1..19044] section, found $($modelMatches.Count)."
}
$modelBlock = @(
    '[ATI.Mfg.NTamd64.10.0.1..19044]'
    ('"%{0}%" = ati2mtag_VanGogh, {1}' -f $stringId, $hwidExact)
    ('"%{0}%" = ati2mtag_VanGogh, {1}' -f $stringId, $hwidShort)
    ''
) -join "`r`n"
$text = [regex]::Replace($text, $modelPattern, $modelBlock, 1)

# 3. Remove dangling/unreachable CopyINF lines belonging to pruned non-VanGogh model sections
$text = [regex]::Replace($text, '(?im)^\s*CopyINF\s*=\s*amduw23e\.inf\s*\r?\n', '')
$text = [regex]::Replace($text, '(?im)^\s*CopyINF\s*=\s*\.\\amdafd\\amdafd\.inf\s*\r?\n', '')
$text = [regex]::Replace($text, '(?im)^\s*CopyINF\s*=\s*\.\\amdpcibridge\\amdpcibridgeextension\.inf\s*\r?\n', '')

# 4. Ensure KMD_TurboSyncControl and DalBr3SdrSupport are NOT deleted by [ati2mtag_RemoveDeviceSettings].
#    CRITICAL: Keep PP_VariBrightFeatureEnable and DALRULE_DISABLEVARIBRIGHTBYDEFAULT in DelReg so upgrades
#    clean any stale PP_VariBrightFeatureEnable=0 (which kills DMUB ABM v2.4 OLED backlight & DeckLux!).
$text = [regex]::Replace($text, '(?im)^HKR,,KMD_TurboSyncControl\s*\r?\n', '')
$text = [regex]::Replace($text, '(?im)^HKR,,DalBr3SdrSupport\s*\r?\n', '')

# 5. Self-contained Van Gogh / Steam Deck OLED hardware policy & feature unlock section
#    Zero external OEM INF dependency: every setting below is explicitly authored for Deck OLED.
$payloadDir = $src.PayloadDirName
$vanGoghPolicy = @(
    '[ati2mtag_VanGogh_SoftwareDeviceSettings]'
    '; --- Steam Deck OLED (Van Gogh / DEV_1435) Stability & Cold-Boot Fixes ---'
    'HKR,,KMD_EnableTtl,%REG_DWORD%,1'
    'HKR,,KMD_ForceScatterGather,%REG_DWORD%,0'
    'HKR,,PP_GfxOffControl,%REG_DWORD%,1'
    'HKR,,DalDisableHDCP,%REG_DWORD%,1'
    'HKR,,DisableFBCSupport,%REG_DWORD%,1'
    'HKR,,EnableVCNDPG,%REG_DWORD%,1'
    'HKR,,EnableswVcnFwLoading,%REG_DWORD%,0'
    'HKR,,EnableswGcFwLoading,%REG_DWORD%,0'
    'HKR,,EnableswSdmaFwLoading,%REG_DWORD%,0'
    'HKR,,DisableCailLoadUcode,%REG_DWORD%,1'
    'HKR,,KMD_GartCheck,%REG_DWORD%,0'
    'HKR,,DisableAllClockGating,%REG_DWORD%,0'
    'HKR,,DisableSysClockGating,%REG_DWORD%,0'
    'HKR,,DisableGfxClockGating,%REG_DWORD%,0'
    'HKR,,DisableGfxCGPowerGating,%REG_DWORD%,0'
    'HKR,,DisableCpPowerGating,%REG_DWORD%,0'
    'HKR,,DisableStaticGfxMGPowerGating,%REG_DWORD%,0'
    'HKR,,DisableDynamicGfxMGPowerGating,%REG_DWORD%,1'
    'HKR,,DisableSAMUPowerGating,%REG_DWORD%,0'
    'HKR,,DisablePowerGating,%REG_DWORD%,0'
    'HKR,,DisablePCIConfigAsicReset,%REG_DWORD%,0'
    'HKR,,DisableRlcSmuPGHandshake,%REG_DWORD%,0'
    'HKR,,EnableLBPWSupport,%REG_DWORD%,0'
    'HKR,,KMD_CursorMagnificationThreshold,%REG_DWORD%,0xFFFFFFFF'
    'HKR,,WmAgpMaxIdleClk,%REG_DWORD%,0x20'
    'HKR,,MemInitLatencyTimer,%REG_DWORD%,0x775771BF'
    'HKR,,ExtEvent_BIOSEventByInterrupt,%REG_DWORD%,1'
    'HKR,,LazyPreload,%REG_DWORD%,1'
    'HKR,MemoryManager,EnablePromotion,%REG_DWORD%,0'
    ''
    '; --- Performance, Display Brightness3 & Feature Unlocks ---'
    '; FSR 4.1 MLSR (KMD_InferenceScalingConfigAPU) and AFMF 2.1 (KMD_DirectCaptureFrameGenRatio)'
    '; are left at native 25.10.45.35+ defaults (both natively enabled for Van Gogh family 0x90).'
    '; AMD 21045 changed DalBr3SdrSupport default 2 -> 0 and omitted Van Gogh from the Per-ASIC'
    '; override table (0x1459DA550), disabling DXGK_BRIGHTNESS_INTERFACE_3 on SDR eDP panels.'
    '; Setting DalBr3SdrSupport=2 restores Valve 11002''s exact default -> DalBrightnessDDI=3 +'
    '; DalNitsBasedBrightness=1 ({db524086-ba90-4e1e-be42-894e94ecf289}\brightness) for native'
    '; Steam Deck OLED (VLV3003 / ANX7530 U) eDP AUX nits backlight control & DeckLux ALS.'
    '; CRITICAL: NEVER set PP_VariBrightFeatureEnable=0 on Steam Deck OLED (VLV3003 / ANX7530 U) -'
    '; it disables AMD DMUB ABM v2.4 hardware backlight control and breaks Windows brightness & DeckLux!'
    'HKR,,DalBr3SdrSupport,%REG_DWORD%,2'
    'HKR,,EnableUlps,%REG_DWORD%,0'
    'HKR,,KMD_TurboSyncControl,%REG_DWORD%,2'
    'HKR,UMD,ShaderCache,%REG_BINARY%,32,00'
    'HKR,"UMD\DXC",AllowDelag,%REG_SZ%,1'
    ''
    '; --- User-Mode Shader Compiler & Media Defaults ---'
    ("HKR,,UserModeDriverCompiler,%REG_SZ%,%13%\{0}\amdxc64.dll" -f $payloadDir)
    ("HKR,,UserModeDriverCompilerWow,%REG_SZ%,%13%\{0}\amdxc32.dll" -f $payloadDir)
    'HKR,"UMD\DXVA",EnableHLGSupport,%REG_SZ%,1'
    'HKR,"UMD\DXVA",VForceUVDH265OEM,%REG_SZ%,1'
    'HKR,"UMD\DXVA",3to2Pulldown,%REG_SZ%,"1"'
    'HKR,"UMD\DXVA",3to2Pulldown_DEF,%REG_SZ%,"1"'
    'HKR,"UMD\DXVA",StaticGamma,%REG_SZ%,"100"'
    'HKR,"UMD\DXVA",StaticGamma_DEF,%REG_SZ%,"100"'
    'HKR,"UMD\DXVA",W7VideoExperience_NA,%REG_SZ%,0'
    'HKR,"UMD\DXVA",DI_METHOD_DEF,%REG_SZ%,-1'
    'HKR,UMD,Main3D_DEF,%REG_SZ%,3'
    'HKR,UMD,VSyncControl_DEF,%REG_SZ%,1'
    'HKR,UMD,ExportCompressedTex_DEF,%REG_SZ%,1'
    'HKR,UMD,CatalystAI_DEF,%REG_SZ%,1'
    'HKR,UMD,NoOSPowerOptions,%REG_SZ%,0'
    'HKR,UMD,TFQ_DEF,%REG_SZ%,1'
    'HKR,UMD,GLPBMode_DEF,%REG_SZ%,0'
    'HKR,,3D_Refresh_Rate_Override_DEF,%REG_DWORD%,0'
    'HKR,,Display_Detection_DEF,%REG_DWORD%,0'
    'HKR,,Panning_Mode_DEF,%REG_DWORD%,0'
    'HKR,,Force_TV_Detection_DEF,%REG_DWORD%,0'
) -join "`r`n"

$installBlock = @(
    '[ati2mtag_VanGogh]'
    'FeatureScore=CE'
    'CopyFiles=DS.Graphics'
    'CopyFiles=DS.Graphics2'
    'CopyFiles=DS.System32'
    'CopyFiles=DS.SysWow64'
    'CopyFiles=R300.AMDKMPFD'
    'AddReg=ati2mtag_SoftwareDeviceSettings'
    'AddReg=ati2mtag_NAVIA_SoftwareDeviceSettings'
    'AddReg=ati2mtag_VanGogh_SoftwareDeviceSettings'
    'AddReg=ati2mtag_Post_EG'
    'AddReg=ati2mtag_MultiUVD_SoftwareDeviceSettings'
    'AddReg=ati2mtag_Mobile_SoftwareDeviceSettings'
    'AddReg=ati2mtag_Mobile_NONPX_SoftwareDeviceSettings'
    'AddReg=ati2mtag_Mobile_PX_SoftwareDeviceSettings'
    'AddReg=ati2mtag_Mobile_PXAA_SoftwareDeviceSettings'
    'AddReg=ati2mtag_PXAA'
    'AddReg=ati2mtag_Manhattan_PX'
    'AddReg=ati2mtag_PXAA_IGPU_Only_2ID'
    'AddReg=ati2mtag_DSUMD'
    'AddReg=ati2mtag_DSUMD_GFX10_1'
    'DelReg=ati2mtag_RemoveDeviceSettings'
    'AddReg=MFTENCRegister'
    'AddReg=MFTDECRegister'
    'AddReg=MFTMJPEGRegister'
    'AddReg=MFTHEVCRegister'
    'CopyINF=.\amdxe\amdxe.inf'
    'CopyINF=.\amdfendr\amdfendr.inf'
    'CopyINF=.\amdfdans\amdfdans.inf'
    'CopyINF=.\amdocl\amdocl.inf'
    ("CopyINF={0}" -f $src.AmdWinCopyInf)
    'AddPowerSetting=PowerSlider'
    ''
    '[ati2mtag_VanGogh.Services]'
    ("AddService = {0}, 0x00000002, ati2mtag_KMD_DS, R300_EventLog_Inst" -f $src.ServiceName)
    'AddService = AMD External Events Utility, 0x00000800, Ati2evxx_Generic_Service_Inst, Ati2evxx_EventLog_Inst, APPLICATION, ATIeRecord'
    ''
    '[ati2mtag_VanGogh.HW]'
    'AddReg = atikmdag_MSI_HardwareDeviceSettings'
    ''
    '[ati2mtag_VanGogh.Software]'
    ''
    '[ati2mtag_VanGogh.Components]'
    'AddComponent = AMDFDANS,,FDANSComponent'
    'AddComponent = AMDOCL,,AMDOCLComponent'
    'AddComponent = AMDWIN,,AMDWINComponent'
    ''
    $vanGoghPolicy
    ''
    '[ati2mtag_VanGogh.GeneralConfigData]'
    'MaximumDeviceMemoryConfiguration=128'
    'MaximumNumberOfDevices=4'
    ''
) -join "`r`n"

$legacyAnchor = '[ati2mtag_Legacy]'
Replace-LiteralExactly ([ref]$text) $legacyAnchor ($installBlock + $legacyAnchor) 1
Replace-LiteralExactly ([ref]$text) "[Strings]`r`n" ("[Strings]`r`n$stringId = `"$DisplayName`"`r`n") 1

$headerBanner = @(
    ("; Generated by deck-amd-adrenalin (GPL-3.0) - Steam Deck {0} (Van Gogh / {1})" -f $Sku.ToUpperInvariant(), $hwidShort)
    ("; Source: AMD Adrenalin {0} ({1} / {2})" -f $src.RadeonSoftwareVersion, $src.DriverVersion, $payloadDir)
    '; Unlocks: FSR 4.1 MLSR (native), AFMF 2.1 (native), Enhanced Sync (TurboSync=2), OpenCL 2.1 + HIP 6, DalBr3SdrSupport=2 (OLED Br3/DeckLux), ULPS=0, ShaderCache=AlwaysOn (ABM v2.4 intact)'
) -join "`r`n"
$text = $headerBanner + "`r`n" + $text

# Verify exact CopyINF closure (5 reachable sidecars)
$copyInfSet = @(
    [regex]::Matches($text, '(?im)^\s*CopyINF\s*=\s*(?<path>[^;\r\n]+)') |
        ForEach-Object { $_.Groups['path'].Value.Trim().ToLowerInvariant() } |
        Sort-Object -Unique
)
$expectedCopyInf = @(
    '.\amdxe\amdxe.inf',
    '.\amdfendr\amdfendr.inf',
    '.\amdfdans\amdfdans.inf',
    '.\amdocl\amdocl.inf',
    $src.AmdWinCopyInf.ToLowerInvariant()
) | Sort-Object
if (($copyInfSet -join '|') -ne ($expectedCopyInf -join '|')) {
    throw "Generated INF CopyINF closure mismatch: $($copyInfSet -join ', ')"
}

# Verify critical invariants
foreach ($req in @(
    ('"%{0}%" = ati2mtag_VanGogh, {1}' -f $stringId, $hwidExact),
    ('"%{0}%" = ati2mtag_VanGogh, {1}' -f $stringId, $hwidShort),
    ("CatalogFile=$CatalogFileName"),
    ("DriverVer={0}, {1}" -f $effectiveDriverDate, $src.DriverVersion),
    ("ServiceBinary = %13%\{0}\amdkmdag.sys" -f $payloadDir),
    'HKR,,KMD_EnableTtl,%REG_DWORD%,1',
    'HKR,,KMD_ForceScatterGather,%REG_DWORD%,0',
    'HKR,,PP_GfxOffControl,%REG_DWORD%,1',
    'HKR,,DalDisableHDCP,%REG_DWORD%,1',
    'HKR,,DisableFBCSupport,%REG_DWORD%,1',
    'HKR,,EnableVCNDPG,%REG_DWORD%,1',
    'HKR,,EnableswVcnFwLoading,%REG_DWORD%,0',
    'HKR,,DalBr3SdrSupport,%REG_DWORD%,2',
    'HKR,,EnableUlps,%REG_DWORD%,0',
    'HKR,,KMD_TurboSyncControl,%REG_DWORD%,2',
    'HKR,UMD,ShaderCache,%REG_BINARY%,32,00',
    'HKR,"UMD\DXC",AllowDelag,%REG_SZ%,1',
    "HKR,,PP_VariBrightFeatureEnable`r`n"
)) {
    if ($text.IndexOf($req, [StringComparison]::Ordinal) -lt 0) {
        throw "Generated INF is missing required line: $req"
    }
}
foreach ($forbid in @(
    'CopyINF=amduw23e.inf',
    $forbidHwid,
    "HKR,,KMD_TurboSyncControl`r`n",
    "HKR,,DalBr3SdrSupport`r`n",
    'HKR,,PP_VariBrightFeatureEnable,%REG_DWORD%,0',
    'HKR,,DALRULE_DISABLEVARIBRIGHTBYDEFAULT,%REG_DWORD%,1'
)) {
    if ($text.IndexOf($forbid, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
        throw "Generated INF contains forbidden content: $forbid"
    }
}

$parent = Split-Path -Parent $OutputPath
if ($parent -and -not (Test-Path -LiteralPath $parent)) {
    $null = New-Item -ItemType Directory -Path $parent -Force
}
[IO.File]::WriteAllText($OutputPath, $text, [Text.Encoding]::ASCII)

[ordered]@{
    OutputPath = [IO.Path]::GetFullPath($OutputPath)
    Sku = $Sku
    HardwareIdExact = $hwidExact
    HardwareIdShort = $hwidShort
    Bytes = (Get-Item -LiteralPath $OutputPath).Length
    Sha256 = Get-FileSha256 $OutputPath
    DriverDate = $effectiveDriverDate
    SourceDriverDate = $src.DriverDate
    DriverDateOffsetDays = $DriverDateOffsetDays
    DriverVersion = $src.DriverVersion
    RadeonSoftwareVersion = $src.RadeonSoftwareVersion
    ReleaseVersion = $src.ReleaseVersion
    CatalogFile = $CatalogFileName
    PayloadDirName = $payloadDir
    ServiceName = $src.ServiceName
    CopyInfSidecars = $copyInfSet
} | ConvertTo-Json -Depth 4
