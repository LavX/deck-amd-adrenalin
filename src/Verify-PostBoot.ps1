#Requires -Version 5.1
<#
.SYNOPSIS
    Strictly read-only post-boot verification for a Steam Deck OLED AMD Adrenalin driver install.
.DESCRIPTION
    Checks active PnP GPU state, active KMD hash vs build-manifest.json (if present), display
    resolution & refresh rate, System Event Log health since boot, registry stability & unlock
    knobs, 10/10 x64+x86 hardware 3D APIs (D3D9/D3D11/D3D12/Vulkan/OpenGL), live ADL2 feature
    unlocks (Probe-Adl2.ps1), VCN3 AMF/DXVA video capabilities, and Adrenalin UI status.
#>
[CmdletBinding()]
param(
    [string]$WorkDir,
    [string]$ManifestPath,
    [string]$ReportPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Common.ps1')

$repoRoot = Get-DeckRepoRoot
$baseWork = if (-not [string]::IsNullOrWhiteSpace($WorkDir)) { $WorkDir } else { Join-Path $repoRoot '.work' }
if ([string]::IsNullOrWhiteSpace($ManifestPath)) {
    $ManifestPath = Join-Path $baseWork 'signed\Display\build-manifest.json'
}
if ([string]::IsNullOrWhiteSpace($ReportPath)) {
    $ReportPath = Join-Path $baseWork 'postboot-verification.json'
}

$probesDir = Join-Path $PSScriptRoot 'probes'
$gfxProbe = Join-Path $probesDir 'Probe-GraphicsApi.ps1'
$adlProbe = Join-Path $probesDir 'Probe-Adl2.ps1'
$vidProbe = Join-Path $probesDir 'Probe-VideoCaps.ps1'

function Resolve-KernelImagePath([string]$Raw) {
    $p = [Environment]::ExpandEnvironmentVariables($Raw.Trim().Trim('"'))
    if ($p -match '^\\SystemRoot\\(.+)$') { return Join-Path $env:SystemRoot $Matches[1] }
    if (-not [IO.Path]::IsPathRooted($p)) { return Join-Path $env:SystemRoot $p }
    return [IO.Path]::GetFullPath($p)
}

$failures = [Collections.Generic.List[string]]::new()
function Check([bool]$Condition, [string]$FailMsg) {
    if (-not $Condition) { $failures.Add($FailMsg) }
}

$manifest = $null
if (Test-Path -LiteralPath $ManifestPath -PathType Leaf) {
    $manifest = [IO.File]::ReadAllText($ManifestPath) | ConvertFrom-Json
}

$report = [ordered]@{
    Schema = 'deck-amd-adrenalin-verify/v1'
    VerifiedAt = (Get-Date).ToUniversalTime().ToString('o')
    Passed = $false
    Failures = @()
    Device = $null
    DisplayMode = $null
    EventLogErrorsSinceBoot = 0
    Registry = [ordered]@{}
    GraphicsApis = @()
    Adl2 = $null
    VideoCaps = $null
    AdrenalinUi = $null
}

# 1. PnP Device & active KMD
$gpu = Get-DeckGpuSnapshot
if ($null -eq $gpu) { throw 'Steam Deck display adapter (DEV_1435 OLED or DEV_163F LCD) not found.' }
$svcReg = Get-ItemProperty -LiteralPath ("HKLM:\SYSTEM\CurrentControlSet\Services\$($gpu.Service)") -ErrorAction SilentlyContinue
$kmdPath = if ($svcReg -and $svcReg.ImagePath) { Resolve-KernelImagePath ([string]$svcReg.ImagePath) } else { $null }
$kmdSha = if ($kmdPath -and (Test-Path -LiteralPath $kmdPath -PathType Leaf)) { Get-FileSha256 $kmdPath } else { $null }

$report.Device = [ordered]@{
    Sku = $gpu.Sku
    InstanceId = $gpu.InstanceId
    Name = $gpu.Name
    Status = $gpu.Status
    ProblemCode = $gpu.ProblemCode
    PublishedInf = $gpu.DriverInf
    DriverVersion = $gpu.DriverVersion
    Service = $gpu.Service
    ActiveKmdPath = $kmdPath
    ActiveKmdSha256 = $kmdSha
}

Check ($null -ne $gpu.ProblemCode -and [int]$gpu.ProblemCode -eq 0) "ProblemCode is $($gpu.ProblemCode) (expected 0)"
if ($null -ne $manifest) {
    if ($manifest.PSObject.Properties.Name -contains 'Sku' -and -not [string]::IsNullOrWhiteSpace([string]$manifest.Sku)) {
        Check ($gpu.Sku -ieq [string]$manifest.Sku) "Host SKU is $($gpu.Sku) (expected $($manifest.Sku))"
    }
    Check ($gpu.DriverVersion -eq [string]$manifest.DriverVersion) "DriverVersion is $($gpu.DriverVersion) (expected $($manifest.DriverVersion))"
    Check ($gpu.Service -eq [string]$manifest.ServiceName) "Service is $($gpu.Service) (expected $($manifest.ServiceName))"
    if (-not [string]::IsNullOrWhiteSpace([string]$manifest.PatchedKmdSignedSha256)) {
        Check ($kmdSha -eq ([string]$manifest.PatchedKmdSignedSha256).ToUpperInvariant()) "Active KMD SHA256 ($kmdSha) does not match manifest ($($manifest.PatchedKmdSignedSha256))"
    }
}

# 2. Display mode (handles both internal 800x1280/1280x800@45-90Hz and docked external monitors e.g. 59.94Hz reported as 59Hz)
$vc = Get-CimInstance Win32_VideoController | Where-Object { $_.PNPDeviceID -eq $gpu.InstanceId } | Select-Object -First 1
if ($vc) {
    $w = [int]$vc.CurrentHorizontalResolution
    $h = [int]$vc.CurrentVerticalResolution
    $hz = [int]$vc.CurrentRefreshRate
    $isInternalRes = (($w -eq 800 -and $h -eq 1280) -or ($w -eq 1280 -and $h -eq 800))
    $isDocked = (-not $isInternalRes -and $w -gt 0 -and $h -gt 0)
    $report.DisplayMode = [ordered]@{
        Width = $w
        Height = $h
        RefreshRateHz = $hz
        BitsPerPixel = $vc.CurrentBitsPerPixel
        DockedExternal = $isDocked
    }
    $minHz = if ($isDocked) { 50 } else { 45 }
    Check ($hz -ge $minHz) "Unexpected refresh rate: $hz Hz (expected >= $minHz Hz; note 59.94 Hz external monitors report 59 Hz)"
}

# 3. System Event Log health since boot (Display / TDR 4101 / amdkmdag errors)
try {
    $bootTime = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
    $badEvts = @(Get-WinEvent -FilterHashtable @{LogName='System'; StartTime=$bootTime; Level=@(1,2)} -ErrorAction SilentlyContinue |
        Where-Object { $_.ProviderName -match 'Display|amdkmdag|amduw23g|dxg' -or $_.Id -in @(4101, 4109, 3085) })
    $report.EventLogErrorsSinceBoot = $badEvts.Count
    Check ($badEvts.Count -eq 0) "Found $($badEvts.Count) Display/TDR/KMD error event(s) in System log since boot."
} catch {}

# 4. Registry policy & unlock checks
$baseSubKey = "SYSTEM\CurrentControlSet\Control\Class\$($gpu.DriverKey)"
$kBase = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($baseSubKey)
$kUmd = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("$baseSubKey\UMD")
$kDxc = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("$baseSubKey\UMD\DXC")
try {
    if ($kBase) {
        foreach ($n in @('RadeonSoftwareVersion','ReleaseVersion','KMD_ForceScatterGather','KMD_EnableTtl','KMD_TurboSyncControl','EnableUlps','DisableFBCSupport','PP_GfxOffControl','DalDisableHDCP','DalBr3SdrSupport','KMD_ChillEnabled','PP_VariBrightFeatureEnable','DALRULE_DISABLEVARIBRIGHTBYDEFAULT','KMD_VideoUpscaleSupport','OpenCLDriverName')) {
            $report.Registry[$n] = $kBase.GetValue($n)
        }
    }
    if ($kUmd) {
        $scBytes = $kUmd.GetValue('ShaderCache')
        $report.Registry['UMD_ShaderCache'] = if ($scBytes -is [byte[]]) { ($scBytes | ForEach-Object { $_.ToString('X2') }) -join ' ' } else { "$scBytes" }
    }
    if ($kDxc) {
        $report.Registry['UMD_DXC_AllowDelag'] = $kDxc.GetValue('AllowDelag')
    }
} finally {
    if ($kDxc) { $kDxc.Close() }
    if ($kUmd) { $kUmd.Close() }
    if ($kBase) { $kBase.Close() }
}

Check ($null -ne $report.Registry['KMD_ForceScatterGather'] -and [int]$report.Registry['KMD_ForceScatterGather'] -eq 0) 'KMD_ForceScatterGather missing or != 0'
Check ($null -ne $report.Registry['KMD_EnableTtl'] -and [int]$report.Registry['KMD_EnableTtl'] -eq 1) 'KMD_EnableTtl missing or != 1'
Check ($null -ne $report.Registry['KMD_TurboSyncControl'] -and [int]$report.Registry['KMD_TurboSyncControl'] -eq 2) 'KMD_TurboSyncControl missing or != 2'
Check ($null -ne $report.Registry['EnableUlps'] -and [int]$report.Registry['EnableUlps'] -eq 0) 'EnableUlps missing or != 0'
Check ($null -ne $report.Registry['DalBr3SdrSupport'] -and [int]$report.Registry['DalBr3SdrSupport'] -eq 2) 'DalBr3SdrSupport missing or != 2 (required for Windows Brightness3 / eDP AUX nits OLED backlight & DeckLux)'
Check ($report.Registry['UMD_ShaderCache'] -eq '32 00') "UMD\ShaderCache is '$($report.Registry['UMD_ShaderCache'])' (expected '32 00')"
Check ([string]$report.Registry['UMD_DXC_AllowDelag'] -eq '1') 'UMD\DXC\AllowDelag != 1'

# Safety assertion: NEVER allow PP_VariBrightFeatureEnable=0 (kills DMUB ABM v2.4 OLED backlight & DeckLux!)
if ($null -ne $report.Registry['PP_VariBrightFeatureEnable']) {
    Check ([int]$report.Registry['PP_VariBrightFeatureEnable'] -ne 0) 'PP_VariBrightFeatureEnable is 0 (disables DMUB ABM v2.4 OLED backlight control & breaks brightness/DeckLux; remove this key!)'
}

# Read-only WmiMonitorBrightness + Windows Brightness3 ({db524086-ba90-4e1e-be42-894e94ecf289}\brightness) check
$br3Enabled = $false
$br3Path = $null
try {
    $pnpBr3 = @(& pnputil.exe /enum-interfaces /class '{db524086-ba90-4e1e-be42-894e94ecf289}' /enabled 2>&1 | ForEach-Object { "$_" })
    foreach ($ln in $pnpBr3) {
        if ($ln -match '(?i)(\\\\\?\\DISPLAY#[^\s]+#\{db524086-ba90-4e1e-be42-894e94ecf289\}\\brightness)') {
            $br3Enabled = $true
            $br3Path = $Matches[1]
            break
        }
    }
} catch {}

try {
    $wmiBr = @(Get-CimInstance -Namespace root/wmi -ClassName WmiMonitorBrightness -ErrorAction Stop | Select-Object -First 1)
    if ($wmiBr.Count -eq 1) {
        $report['Brightness'] = [ordered]@{
            InstanceName           = [string]$wmiBr[0].InstanceName
            Active                 = [bool]$wmiBr[0].Active
            CurrentBrightness      = [int]$wmiBr[0].CurrentBrightness
            Levels                 = [int]$wmiBr[0].Levels
            Brightness3Enabled     = $br3Enabled
            Brightness3InterfacePath = $br3Path
        }
        Check ([int]$wmiBr[0].Levels -gt 0) "WmiMonitorBrightness reported Levels=$($wmiBr[0].Levels) (expected > 0)"
        if ($gpu.Sku -eq 'Oled') {
            Check $br3Enabled 'Windows Brightness3 interface ({db524086-ba90-4e1e-be42-894e94ecf289}\brightness) is not Enabled on Steam Deck OLED (ensure DalBr3SdrSupport=2 and perform a full cold shutdown)'
        }
    } else {
        $report['Brightness'] = [ordered]@{
            InstanceName = $null; Active = $false; CurrentBrightness = $null; Levels = 0
            Brightness3Enabled = $br3Enabled; Brightness3InterfacePath = $br3Path
        }
    }
} catch {
    $report['Brightness'] = [ordered]@{
        InstanceName = $null; Active = $false; CurrentBrightness = $null; Levels = 0
        Brightness3Enabled = $br3Enabled; Brightness3InterfacePath = $br3Path; Note = $_.Exception.Message
    }
}

# 5. 10/10 Graphics API Matrix (x64 & x86 D3D9/D3D11/D3D12/Vulkan/OpenGL)
Assert-FileLeaf $gfxProbe 'Graphics API probe'
$tmpDir = Join-Path (Split-Path -Parent $ReportPath) 'verify-probes'
$null = New-Item -ItemType Directory -Path $tmpDir -Force
$ps64 = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$ps32 = "$env:SystemRoot\SysWOW64\WindowsPowerShell\v1.0\powershell.exe"
$gfxResults = @()
foreach ($a in @(@{Arch='x64';Exe=$ps64}, @{Arch='x86';Exe=$ps32})) {
    foreach ($api in @('D3D9', 'D3D11', 'D3D12', 'Vulkan', 'OpenGL')) {
        $outFile = Join-Path $tmpDir ("gfx-$($a.Arch)-$($api.ToLower()).json")
        $p = Start-Process -FilePath $a.Exe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',$gfxProbe,'-Api',$api,'-OutPath',$outFile) -NoNewWindow -PassThru -Wait
        $obj = if (Test-Path -LiteralPath $outFile) { [IO.File]::ReadAllText($outFile) | ConvertFrom-Json } else { $null }
        $ok = ($p.ExitCode -eq 0 -and $null -ne $obj -and [bool]$obj.Success -and -not [bool]$obj.IsSoftwareFallback)
        Check $ok "Graphics API probe failed: $($a.Arch) $api (Exit=$($p.ExitCode))"
        $gfxResults += [ordered]@{
            Arch = $a.Arch
            Api = $api
            Success = $ok
            SoftwareFallback = if ($obj) { [bool]$obj.IsSoftwareFallback } else { $null }
            Adapter = if ($obj) { [string]$obj.AdapterName } else { $null }
            VersionOrFL = if ($obj) { if ($obj.FeatureLevel) { [string]$obj.FeatureLevel } else { [string]$obj.VersionInfo } } else { $null }
        }
    }
}
$report.GraphicsApis = $gfxResults

# 6. Live ADL2 feature unlock probe (pure PS5.1 Probe-Adl2.ps1)
if (Test-Path -LiteralPath $adlProbe -PathType Leaf) {
    $adlOut = Join-Path $tmpDir 'adl2.json'
    $adlRaw = (& $ps64 -NoProfile -ExecutionPolicy Bypass -File $adlProbe -OutPath $adlOut) -join "`n"
    $adlObj = if (Test-Path -LiteralPath $adlOut) { [IO.File]::ReadAllText($adlOut) | ConvertFrom-Json } else { $adlRaw | ConvertFrom-Json }
    $report.Adl2 = $adlObj
    # Support flat or nested .Features schema cleanly
    $fNode = if ($adlObj.PSObject.Properties.Name -contains 'Features' -and $adlObj.Features) { $adlObj.Features } else { $adlObj }
    foreach ($pair in @(
        @{ Key='MLSR_FSR4'; Label='FSR 4.1 MLSR' },
        @{ Key='TurboSync_EnhancedSync'; Label='Enhanced Sync (TurboSync)' },
        @{ Key='AFMF'; Label='AFMF 2.1' },
        @{ Key='RSR'; Label='RSR' }
    )) {
        if ($fNode.PSObject.Properties.Name -contains $pair.Key) {
            $val = $fNode.($pair.Key)
            $num = if ($val -is [bool]) { if ($val) { 1 } else { 0 } }
                   elseif ($val -is [psobject] -and $val.PSObject.Properties.Name -contains 'Supported') { [int]$val.Supported }
                   else { [int]$val }
            Check ($num -eq 1) "ADL2 $($pair.Label) is $num (expected 1)"
        }
    }
    if ($adlObj.PSObject.Properties.Name -contains 'opencl' -and $adlObj.opencl) {
        $report['OpenCl'] = $adlObj.opencl
        if (-not [bool]$adlObj.opencl.available) {
            Write-Warning 'OpenCL GPU device not active yet. Run ".\Invoke-DeckAmd.ps1 bind-sidecars" (or .\tools\Sync-Sidecars.ps1) as Admin to bind patched AMDOCL + WHQL AMDFDANS.'
        }
    }
    if ($adlObj.PSObject.Properties.Name -contains 'hip' -and $adlObj.hip) {
        $report['Hip'] = $adlObj.hip
    }
    if ($adlObj.PSObject.Properties.Name -contains 'sidecars' -and $adlObj.sidecars) {
        $report['Sidecars'] = $adlObj.sidecars
    }
}

# 7. VCN3 / AMF / D3D11 Video Decode probe
if (Test-Path -LiteralPath $vidProbe -PathType Leaf) {
    $vidOut = Join-Path $tmpDir 'video.json'
    $null = & $ps64 -NoProfile -ExecutionPolicy Bypass -File $vidProbe -OutPath $vidOut
    if (Test-Path -LiteralPath $vidOut) {
        $vObj = [IO.File]::ReadAllText($vidOut) | ConvertFrom-Json
        $report.VideoCaps = $vObj
        Check ([int]$vObj.DecoderProfileCount -ge 15) "Low D3D11 video decoder profile count: $($vObj.DecoderProfileCount)"
        Check ([int]$vObj.AmfInitDX11RC -eq 0) "AMF InitDX11 failed: RC=$($vObj.AmfInitDX11RC)"
        Check ([bool]$vObj.AvcEncodeInitOk) 'AMF VCN3 H.264 encode init failed'
        Check ([bool]$vObj.HevcEncodeInitOk) 'AMF VCN3 HEVC encode init failed'
    }
}

# 8. Adrenalin UI status
$rsPath = 'C:\Program Files\AMD\CNext\CNext\RadeonSoftware.exe'
if (Test-Path -LiteralPath $rsPath -PathType Leaf) {
    $rsItem = Get-Item -LiteralPath $rsPath
    $report.AdrenalinUi = [ordered]@{
        Path = $rsPath
        FileVersion = [string]$rsItem.VersionInfo.FileVersion
        ProductVersion = [string]$rsItem.VersionInfo.ProductVersion
        Running = (@(Get-Process -Name RadeonSoftware -ErrorAction SilentlyContinue).Count -gt 0)
    }
}

$report.Failures = @($failures)
$report.Passed = ($failures.Count -eq 0)

$parent = Split-Path -Parent $ReportPath
if ($parent -and -not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
[IO.File]::WriteAllText($ReportPath, ($report | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))

Write-Host "=== Post-Boot Verification: $(if ($report.Passed) { 'PASS' } else { 'FAIL' }) ===" -ForegroundColor $(if ($report.Passed) { 'Green' } else { 'Red' })
Write-Host "  Driver : $($report.Device.DriverVersion) ($($report.Device.PublishedInf), Sku=$($report.Device.Sku), ProblemCode=$($report.Device.ProblemCode))"
if ($report.DisplayMode) {
    $dockTag = if ($report.DisplayMode.DockedExternal) { ' (docked external)' } else { '' }
    Write-Host "  Mode   : $($report.DisplayMode.Width)x$($report.DisplayMode.Height)@$($report.DisplayMode.RefreshRateHz)Hz$dockTag"
}
if ($report.Contains('Brightness') -and $report['Brightness']) {
    Write-Host "  Panel  : Brightness Active=$($report['Brightness'].Active) | Levels=$($report['Brightness'].Levels) | Current=$($report['Brightness'].CurrentBrightness)% | Br3=$($report['Brightness'].Brightness3Enabled)"
}
Write-Host "  3D APIs: $(@($gfxResults | Where-Object { $_.Success }).Count) / $($gfxResults.Count) PASS"
if ($report.VideoCaps) {
    Write-Host "  VCN3   : $($report.VideoCaps.DecoderProfileCount) DXVA profiles | AMF AVC=$($report.VideoCaps.AvcEncodeInitOk) HEVC=$($report.VideoCaps.HevcEncodeInitOk)"
}
if ($report.Contains('Adl2') -and $report['Adl2'] -and $report['Adl2'].PSObject.Properties.Name -contains 'summary' -and $report['Adl2'].summary) {
    $sNode = $report['Adl2'].summary
    $vsrVal = if ($sNode.PSObject.Properties.Name -contains 'VideoUpScale_VSR') { $sNode.VideoUpScale_VSR } else { 'n/a' }
    Write-Host "  Unlocks: FSR4=$($sNode.MLSR_FSR4) | AFMF=$($sNode.AFMF) | EnhancedSync=$($sNode.TurboSync_EnhancedSync) | RSR=$($sNode.RSR) | VSR=$vsrVal"
}
if ($report.Contains('OpenCl') -and $report['OpenCl']) {
    Write-Host "  OpenCL : Available=$($report['OpenCl'].available) ($($report['OpenCl'].device_name), CUs=$($report['OpenCl'].compute_units))"
}
if ($report.Contains('Hip') -and $report['Hip']) {
    Write-Host "  HIP 6  : Available=$($report['Hip'].available) ($($report['Hip'].device_name) / $($report['Hip'].gcn_arch_name))"
}
Write-Host "  Events : $($report.EventLogErrorsSinceBoot) Display/TDR errors since boot"
if ($failures.Count -gt 0) {
    Write-Host '  Failures:' -ForegroundColor Red
    foreach ($msg in $failures) { Write-Host "    - $msg" -ForegroundColor Red }
}
Write-Host "Report saved: $ReportPath"
if (-not $report.Passed) { exit 1 }
