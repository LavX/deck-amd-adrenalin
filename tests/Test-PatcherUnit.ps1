#Requires -Version 5.1
<#
.SYNOPSIS
    Pure Windows PowerShell 5.1 unit test suite for src\Patch-VanGoghKmd.ps1,
    src\Patch-VanGoghCompute.ps1, and recipes\26.12.1.json.
.DESCRIPTION
    Runs completely offline with zero proprietary binaries required (CI-safe on windows-latest):
      1. Synthetic PE64 -Sku Oled Pattern mode default (11 patches, VSR ja preserved untouched, 4 skipped guards, cert strip, checksum).
      2. Synthetic PE64 -Sku Oled -EnableExperimentalVsrKmd Pattern mode (12 patches incl. opt-in VSR NOP).
      3. Synthetic PE64 -Sku Lcd Pattern mode default (2 patches: AMDGCF + VCE, all 13 0x163F preserved)
         and -Sku Lcd -EnableExperimentalVsrKmd (3 patches: AMDGCF + VCE + opt-in VSR).
      4. Synthetic Recipe-mode equivalence (all 4 Oled/Lcd default & opt-in VSR variants) and fail-closed context-guard tests.
      5. Unsupported-branch guard test (rejects RDNA 3/4 KMD missing Van Gogh TTL rows for BOTH Oled & Lcd).
      6. Static structural validation of recipes\26.12.1.json (14 KMD patches w/ opt-in #14 + 7 skipped guards + 4 variants + compute section).
      7. Synthetic PE32+ (x64) & PE32 (x86) Compute patcher tests (Pattern == Recipe equivalence, cert strip, checksum, fail-closed guards).
      8. Optional real-binary Recipe == Pattern equivalence checks for KMD (-ExtractedKmdPath),
         RDNA 3/4 rejection (-Rdna34KmdPath), and OpenCL/HIP 6 compute DLLs (-AmdocDir).
.PARAMETER ExtractedKmdPath
    Optional local path to an extracted pristine 26.12.1 Display2 amdkmdag.sys.
.PARAMETER ExpectedSha256
    Expected unsigned patched KMD SHA256 for default -Sku Oled (13 patches, without experimental VSR).
.PARAMETER Rdna34KmdPath
    Optional local path to an RDNA 3/4 (Display / 26.20+) amdkmdag.sys to verify UNSUPPORTED BRANCH rejection.
.PARAMETER AmdocDir
    Optional local path to an extracted pristine 26.12.1 Display2\WT6A_INF\amdocl directory to verify
    Recipe == Pattern byte-for-byte equivalence across amdocl64.dll, amdocl32.dll, and amdhip64_6.dll.
#>
[CmdletBinding()]
param(
    [string]$ExtractedKmdPath,
    [string]$ExpectedSha256 = '2F930BA39BAB417DCA3B3C40276D717DBDCBD2AD60A6983D769207A0F81F3E55',
    [string]$Rdna34KmdPath,
    [string]$AmdocDir
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$patcherPath = Join-Path $repoRoot 'src\Patch-VanGoghKmd.ps1'
$computePatcherPath = Join-Path $repoRoot 'src\Patch-VanGoghCompute.ps1'
$gameBoostPath = Join-Path $repoRoot 'src\Install-GameBoost.ps1'
$recipePath = Join-Path $repoRoot 'recipes\26.12.1.json'

if (-not (Test-Path -LiteralPath $patcherPath -PathType Leaf)) {
    throw "Patcher script missing: $patcherPath"
}
if (-not (Test-Path -LiteralPath $computePatcherPath -PathType Leaf)) {
    throw "Compute patcher script missing: $computePatcherPath"
}
if (-not (Test-Path -LiteralPath $gameBoostPath -PathType Leaf)) {
    throw "GameBoost script missing: $gameBoostPath"
}
if (-not (Test-Path -LiteralPath $recipePath -PathType Leaf)) {
    throw "Recipe missing: $recipePath"
}

$script:Passed = 0
$script:Failed = 0

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) {
        throw "ASSERTION FAILED: $Message"
    }
}

function Invoke-TestCase([string]$Name, [scriptblock]$Body) {
    try {
        & $Body
        $script:Passed++
        Write-Host ("[PASS] {0}" -f $Name) -ForegroundColor Green
    } catch {
        $script:Failed++
        Write-Host ("[FAIL] {0}: {1}" -f $Name, $_.Exception.Message) -ForegroundColor Red
    }
}

function Set-UInt16LE([byte[]]$Buf, [int]$Off, [uint16]$Val) {
    $b = [BitConverter]::GetBytes($Val)
    [Array]::Copy($b, 0, $Buf, $Off, 2)
}

function Set-UInt32LE([byte[]]$Buf, [int]$Off, [uint32]$Val) {
    $b = [BitConverter]::GetBytes($Val)
    [Array]::Copy($b, 0, $Buf, $Off, 4)
}

function Set-UInt64LE([byte[]]$Buf, [int]$Off, [uint64]$Val) {
    $b = [BitConverter]::GetBytes($Val)
    [Array]::Copy($b, 0, $Buf, $Off, 8)
}

function Set-HexBytes([byte[]]$Buf, [int]$Off, [string]$Hex) {
    $clean = ($Hex -replace '\s+', '')
    for ($i = 0; $i -lt $clean.Length; $i += 2) {
        $Buf[$Off + ($i / 2)] = [Convert]::ToByte($clean.Substring($i, 2), 16)
    }
}

function New-SyntheticPe64 {
    param(
        [switch]$OmitTtlRows,
        [switch]$WithFakeCert
    )
    # 6 sections of 0x200 raw bytes each starting at 0x400 -> PE body = 0x1000 (4096 bytes)
    $bodyLen = 0x1000
    $certLen = if ($WithFakeCert) { 0x200 } else { 0 }
    $buf = New-Object byte[] ($bodyLen + $certLen)

    $buf[0] = [byte][char]'M'
    $buf[1] = [byte][char]'Z'
    $peOff = 0x80
    Set-UInt32LE $buf 0x3C ([uint32]$peOff)

    $buf[$peOff]     = [byte][char]'P'
    $buf[$peOff + 1] = [byte][char]'E'
    Set-UInt16LE $buf ($peOff + 4) 0x8664
    Set-UInt16LE $buf ($peOff + 6) 6
    Set-UInt16LE $buf ($peOff + 20) 0xF0
    Set-UInt16LE $buf ($peOff + 22) 0x0022

    $optOff = $peOff + 24
    Set-UInt16LE $buf $optOff 0x020B
    Set-UInt64LE $buf ($optOff + 24) ([uint64]0x140000000)
    Set-UInt32LE $buf ($optOff + 32) 0x1000
    Set-UInt32LE $buf ($optOff + 36) 0x200
    Set-UInt32LE $buf ($optOff + 56) 0x7000
    Set-UInt32LE $buf ($optOff + 60) 0x400
    Set-UInt32LE $buf ($optOff + 108) 16

    if ($WithFakeCert) {
        $secDirOff = $optOff + 112 + (4 * 8)
        Set-UInt32LE $buf $secDirOff ([uint32]$bodyLen)
        Set-UInt32LE $buf ($secDirOff + 4) ([uint32]$certLen)
        Set-UInt32LE $buf $bodyLen ([uint32]$certLen)
        Set-UInt16LE $buf ($bodyLen + 4) 0x0200
        Set-UInt16LE $buf ($bodyLen + 6) 0x0002
        for ($i = 8; $i -lt $certLen; $i++) { $buf[$bodyLen + $i] = [byte](($i * 17 + 3) -band 0xFF) }
    }

    $secDefs = @(
        @{ Name = '.text';    Rva = 0x1000; Raw = 0x400; Size = 0x200; Chars = [uint32]0x60000020 },
        @{ Name = '.rdata';   Rva = 0x2000; Raw = 0x600; Size = 0x200; Chars = [uint32]0x40000040 },
        @{ Name = '.data';    Rva = 0x3000; Raw = 0x800; Size = 0x200; Chars = [Convert]::ToUInt32('C0000040', 16) },
        @{ Name = 'PAGEKMDD'; Rva = 0x4000; Raw = 0xA00; Size = 0x200; Chars = [uint32]0x40000040 },
        @{ Name = 'PAGED3PR'; Rva = 0x5000; Raw = 0xC00; Size = 0x200; Chars = [uint32]0x40000040 },
        @{ Name = 'PAGEDCIR'; Rva = 0x6000; Raw = 0xE00; Size = 0x200; Chars = [uint32]0x40000040 }
    )
    $secTableOff = $optOff + 0xF0
    for ($s = 0; $s -lt $secDefs.Count; $s++) {
        $sd = $secDefs[$s]
        $o = $secTableOff + ($s * 40)
        $nameBytes = [Text.Encoding]::ASCII.GetBytes($sd.Name)
        [Array]::Copy($nameBytes, 0, $buf, $o, $nameBytes.Length)
        Set-UInt32LE $buf ($o + 8)  ([uint32]$sd.Size)
        Set-UInt32LE $buf ($o + 12) ([uint32]$sd.Rva)
        Set-UInt32LE $buf ($o + 16) ([uint32]$sd.Size)
        Set-UInt32LE $buf ($o + 20) ([uint32]$sd.Raw)
        Set-UInt32LE $buf ($o + 36) $sd.Chars
    }

    # .text (0x400..0x5FF)
    # 1. AMDGCF verifier at 0x410
    Set-HexBytes $buf 0x400 '5E 5D 5B C3 CC CC CC CC CC CC CC CC CC CC CC CC'
    Set-HexBytes $buf 0x410 '48 89 5C 24 18 48 89 74 24 20 55 57 41 54 41 56 41 57 48 8B EC 48 83 EC 70 48 8B 05 11 22 33 44 48 33 C4 48 89 45 F0 33 C0 C7 45 E0 01 00 00 00'
    # 2. VCE SWIP-12 at 0x460 -> patch at 0x46B (74 0D -> EB 0D)
    Set-HexBytes $buf 0x460 '48 8B 47 30 F7 40 58 00 01 00 00 74 0D BA 0C 00 00 00 48 8B CB E8'
    # 3. .text CMP disp32 (Gate C6-A): 0x496
    Set-HexBytes $buf 0x490 '81 BF 28 05 00 00 3F 16 00 00 74 44'
    # 4. .text CMP reg (Boot-display): 0x4B2
    Set-HexBytes $buf 0x4B0 '81 FF 3F 16 00 00 74 70'
    # 5. .text CMP disp8 (Gate C6-B): 0x4D3
    Set-HexBytes $buf 0x4D0 '81 7F 08 3F 16 00 00 0F 85'
    # 6. .text CMP disp32 (VG_4K): 0x4F6
    Set-HexBytes $buf 0x4F0 '81 BE FC 06 00 00 3F 16 00 00 0F 85'
    # 7. .text FALSE POSITIVE: RIP-relative LEA at 0x523 -> MUST BE SKIPPED!
    Set-HexBytes $buf 0x520 '48 8D 15 3F 16 00 00 48 8D 4F 78'
    # 8. .text VideoUpscale (VSR) APU allowlist gate at 0x550 -> ja rel32 at 0x567 (0F 87 8E 00 00 00)
    Set-HexBytes $buf 0x550 '8D 86 6A FF FF FF A9 FB FF FF FF 74 10 41 8D 86 00 E7 FF FF 83 F8 01 0F 87 8E 00 00 00 48 8B 13'

    # .rdata (0x600..0x7FF)
    # 1. Float 1.0f false positive at 0x613 -> MUST BE SKIPPED!
    Set-HexBytes $buf 0x610 '00 00 80 3F 16 00 00 00 01 00 00'
    if (-not $OmitTtlRows) {
        Set-HexBytes $buf 0x640 '90 00 00 00 00 00 00 00 01 00 00 00 00 00 00 00 3F 16 00 00 00 00 00 00 FE CA AD DE 00 00 00 00 AE 00 00 00 00 00 00 00'
        Set-HexBytes $buf 0x680 '90 00 00 00 00 00 00 00 01 00 00 00 00 00 00 00 3F 16 00 00 00 00 00 00 FE CA AD DE 00 00 00 00 AF 00 00 00 00 00 00 00'
    }

    # .data (0x800..0x9FF)
    Set-HexBytes $buf 0x810 '4D 16 00 00 81 16 00 00 E7 15 00 00 3F 16 00 00 4E 16 00 00 C0 13 00 00 06 15 00 00'
    Set-HexBytes $buf 0x860 '90 00 00 00 3F 16 00 00 00 00 00 00 01 00 00 00 FF FF FF FF 00 00 00 00'

    # PAGEKMDD (0xA00..0xBFF)
    Set-HexBytes $buf 0xA10 'FE FF FF FF 90 00 00 00 3F 16 00 00 FE FF FF FF 92 00 00 00'

    # PAGED3PR (0xC00..0xDFF) -> MUST BE SKIPPED!
    Set-HexBytes $buf 0xC10 '3F 16 00 00 FF FF FF FF'

    # PAGEDCIR (0xE00..0xFFF) -> MUST BE SKIPPED!
    Set-HexBytes $buf 0xE10 '00 00 00 00 3F 16 00 00 20 16 00 00 1F 16 00 00 1C 16 00 00'

    return ,$buf
}

function New-SyntheticComputePe {
    param(
        [switch]$Is32Bit,
        [switch]$WithFakeCert
    )
    # 2 sections (.text @ 0x400, .rdata @ 0x600), body = 0x800 (2048 bytes)
    $bodyLen = 0x800
    $certLen = if ($WithFakeCert) { 0x200 } else { 0 }
    $buf = New-Object byte[] ($bodyLen + $certLen)

    $buf[0] = [byte][char]'M'
    $buf[1] = [byte][char]'Z'
    $peOff = 0x80
    Set-UInt32LE $buf 0x3C ([uint32]$peOff)

    $buf[$peOff]     = [byte][char]'P'
    $buf[$peOff + 1] = [byte][char]'E'
    $optSize = if ($Is32Bit) { 0xE0 } else { 0xF0 }
    Set-UInt16LE $buf ($peOff + 4) $(if ($Is32Bit) { [uint16]0x014C } else { [uint16]0x8664 })
    Set-UInt16LE $buf ($peOff + 6) 2
    Set-UInt16LE $buf ($peOff + 20) ([uint16]$optSize)
    Set-UInt16LE $buf ($peOff + 22) 0x2022

    $optOff = $peOff + 24
    $imgBase = if ($Is32Bit) { [uint64]0x10000000 } else { [uint64]0x180000000 }
    Set-UInt16LE $buf $optOff $(if ($Is32Bit) { [uint16]0x010B } else { [uint16]0x020B })
    if ($Is32Bit) {
        Set-UInt32LE $buf ($optOff + 28) ([uint32]$imgBase)
        Set-UInt32LE $buf ($optOff + 92) 16
    } else {
        Set-UInt64LE $buf ($optOff + 24) $imgBase
        Set-UInt32LE $buf ($optOff + 108) 16
    }
    Set-UInt32LE $buf ($optOff + 32) 0x1000
    Set-UInt32LE $buf ($optOff + 36) 0x200
    Set-UInt32LE $buf ($optOff + 56) 0x3000
    Set-UInt32LE $buf ($optOff + 60) 0x400

    if ($WithFakeCert) {
        $secDirOff = $optOff + $(if ($Is32Bit) { 96 } else { 112 }) + (4 * 8)
        Set-UInt32LE $buf $secDirOff ([uint32]$bodyLen)
        Set-UInt32LE $buf ($secDirOff + 4) ([uint32]$certLen)
        Set-UInt32LE $buf $bodyLen ([uint32]$certLen)
        Set-UInt16LE $buf ($bodyLen + 4) 0x0200
        Set-UInt16LE $buf ($bodyLen + 6) 0x0002
        for ($i = 8; $i -lt $certLen; $i++) { $buf[$bodyLen + $i] = [byte](($i * 13 + 7) -band 0xFF) }
    }

    $secDefs = @(
        @{ Name = '.text';  Rva = 0x1000; Raw = 0x400; Size = 0x200; Chars = [uint32]0x60000020 },
        @{ Name = '.rdata'; Rva = 0x2000; Raw = 0x600; Size = 0x200; Chars = [uint32]0x40000040 }
    )
    $secTableOff = $optOff + $optSize
    for ($s = 0; $s -lt $secDefs.Count; $s++) {
        $sd = $secDefs[$s]
        $o = $secTableOff + ($s * 40)
        $nameBytes = [Text.Encoding]::ASCII.GetBytes($sd.Name)
        [Array]::Copy($nameBytes, 0, $buf, $o, $nameBytes.Length)
        Set-UInt32LE $buf ($o + 8)  ([uint32]$sd.Size)
        Set-UInt32LE $buf ($o + 12) ([uint32]$sd.Rva)
        Set-UInt32LE $buf ($o + 16) ([uint32]$sd.Size)
        Set-UInt32LE $buf ($o + 20) ([uint32]$sd.Raw)
        Set-UInt32LE $buf ($o + 36) $sd.Chars
    }

    # .text (0x400..0x5FF): pal::Settings::create switch table centered at 0x448
    Set-HexBytes $buf 0x440 '04 07 04 05 05 05 05 07 07 07 07 06 06 06 05 07 07'

    # .rdata (0x600..0x7FF):
    # - "VANGOGH:gfx1033\0" at 0x610 (must NOT be chosen as standalone gfx1033!)
    $vgBytes = [Text.Encoding]::ASCII.GetBytes("VANGOGH:gfx1033`0")
    [Array]::Copy($vgBytes, 0, $buf, 0x610, $vgBytes.Length)
    # - standalone "gfx1033\0" at 0x630 -> VA = imgBase + 0x2030
    $g33Bytes = [Text.Encoding]::ASCII.GetBytes("gfx1033`0")
    [Array]::Copy($g33Bytes, 0, $buf, 0x630, $g33Bytes.Length)
    $g33Va = $imgBase + 0x2030
    # - "Carrizo\0" at 0x640 -> VA = imgBase + 0x2040
    $czBytes = [Text.Encoding]::ASCII.GetBytes("Carrizo`0")
    [Array]::Copy($czBytes, 0, $buf, 0x640, $czBytes.Length)
    $czVa = $imgBase + 0x2040

    # - Isa[gfx1033] at 0x680
    if ($Is32Bit) {
        Set-UInt32LE $buf 0x680 ([uint32]$g33Va)
        Set-UInt32LE $buf 0x684 ([uint32]$g33Va)
        $buf[0x688] = 1; $buf[0x689] = 0
        Set-UInt32LE $buf 0x68C 10
        Set-UInt32LE $buf 0x690 3
        Set-UInt32LE $buf 0x694 3
    } else {
        Set-UInt64LE $buf 0x680 $g33Va
        Set-UInt64LE $buf 0x688 $g33Va
        $buf[0x690] = 1; $buf[0x691] = 0
        Set-UInt32LE $buf 0x694 10
        Set-UInt32LE $buf 0x698 3
        Set-UInt32LE $buf 0x69C 3
    }

    # - PalAsicMap[0] (Carrizo rev 14) + PalAsicMap[1] (Bristol Ridge rev 15) at 0x700
    Set-HexBytes $buf 0x6F8 '4A 00 00 00 02 02 02 02'
    if ($Is32Bit) {
        Set-HexBytes $buf 0x700 '08 00 00 00 00 00 00 00 01 00 00 00 03 00 00 00'
        Set-UInt32LE $buf 0x710 ([uint32]$czVa)
        Set-UInt32LE $buf 0x714 14
        Set-HexBytes $buf 0x718 '08 00 00 00 00 00 00 00 01 00 00 00 03 00 00 00'
        Set-UInt32LE $buf 0x728 ([uint32]$czVa)
        Set-UInt32LE $buf 0x72C 15
    } else {
        Set-HexBytes $buf 0x700 '08 00 00 00 00 00 00 00 01 00 00 00 03 00 00 00'
        Set-UInt64LE $buf 0x710 $czVa
        Set-UInt32LE $buf 0x718 14
        Set-HexBytes $buf 0x720 '08 00 00 00 00 00 00 00 01 00 00 00 03 00 00 00'
        Set-UInt64LE $buf 0x730 $czVa
        Set-UInt32LE $buf 0x738 15
    }

    return ,$buf
}

$tmpRoot = Join-Path $env:TEMP ('deck-amd-unit-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $tmpRoot -Force

try {
    $script:SynthOledDefaultSha = $null
    $script:SynthOledVsrExpSha = $null
    $script:SynthLcdDefaultSha = $null
    $script:SynthLcdVsrExpSha = $null
    $script:SynthSrcPath = Join-Path $tmpRoot 'synth-vangogh.sys'
    $synthBytes = New-SyntheticPe64 -WithFakeCert
    [IO.File]::WriteAllBytes($script:SynthSrcPath, $synthBytes)

    # -------------------------------------------------------------------------
    # Test 1: Synthetic PE64 -Sku Oled Pattern mode default (VSR opt-in OFF)
    # -------------------------------------------------------------------------
    Invoke-TestCase 'Synthetic PE64 -Sku Oled Pattern mode default (11 patches, VSR ja preserved, 4 skipped, cert strip, checksum)' {
        $outPath = Join-Path $tmpRoot 'synth-oled-default.sys'
        $rcpPath = Join-Path $tmpRoot 'synth-oled-default-receipt.json'
        $res = & $patcherPath -SourcePath $script:SynthSrcPath -OutputPath $outPath -ReceiptPath $rcpPath -Mode Pattern -Sku Oled

        Assert-True ($res.mode_used -eq 'Pattern') "Expected Pattern mode, got $($res.mode_used)"
        Assert-True ($res.sku -eq 'Oled') "Expected sku=Oled, got $($res.sku)"
        Assert-True ($res.vsr_unlock_enabled -eq $false) 'Expected vsr_unlock_enabled=false by default'
        Assert-True ($res.written -eq $true) 'Expected written=true'
        Assert-True ($res.output.size -eq 0x1000) "Expected stripped PE size 4096, got $($res.output.size)"
        Assert-True ($res.source.stripped_authenticode_size -eq 0x200) 'Expected 512-byte cert stripped'
        Assert-True ($res.output.pe_checksum_valid -eq $true) 'Expected valid PE checksum'
        Assert-True ($res.output.security_directory_zeroed -eq $true) 'Expected zeroed Security DataDirectory[4]'
        Assert-True ($res.diff_summary.patch_site_count -eq 11) "Expected 11 patches, got $($res.diff_summary.patch_site_count)"
        Assert-True ($res.skipped_0x163f_sites_verified_untouched.Count -eq 4) "Expected 4 skipped sites, got $($res.skipped_0x163f_sites_verified_untouched.Count)"
        Assert-True ($res.diff_summary.body_0x163f_before -eq 13 -and $res.diff_summary.body_0x163f_after -eq 4) 'Unexpected 0x163F before/after counts'

        $outBytes = [IO.File]::ReadAllBytes($outPath)
        Assert-True ($outBytes[0x410] -eq 0x31 -and $outBytes[0x411] -eq 0xC0 -and $outBytes[0x412] -eq 0xC3) 'AMDGCF bypass bytes incorrect'
        Assert-True ($outBytes[0x46B] -eq 0xEB -and $outBytes[0x46C] -eq 0x0D) 'VCE SWIP-12 jump bytes incorrect'
        Assert-True ($outBytes[0x567] -eq 0x0F -and $outBytes[0x568] -eq 0x87 -and $outBytes[0x569] -eq 0x8E) 'VSR ja bytes were unexpectedly modified in default mode'
        foreach ($preservedOff in @(0x523, 0x613, 0xC10, 0xE14)) {
            $ok = ($outBytes[$preservedOff] -eq 0x3F -and $outBytes[$preservedOff + 1] -eq 0x16 -and $outBytes[$preservedOff + 2] -eq 0x00 -and $outBytes[$preservedOff + 3] -eq 0x00)
            Assert-True $ok ("Skipped site at 0x{0:X4} was mutated!" -f $preservedOff)
        }
        $script:SynthOledDefaultSha = [string]$res.output.sha256
    }

    # -------------------------------------------------------------------------
    # Test 2: Synthetic PE64 -Sku Oled -EnableExperimentalVsrKmd (12 patches)
    # -------------------------------------------------------------------------
    Invoke-TestCase 'Synthetic PE64 -Sku Oled -EnableExperimentalVsrKmd (12 patches, opt-in VSR NOPped)' {
        $outPath = Join-Path $tmpRoot 'synth-oled-vsrexp.sys'
        $res = & $patcherPath -SourcePath $script:SynthSrcPath -OutputPath $outPath -Mode Pattern -Sku Oled -EnableExperimentalVsrKmd
        Assert-True ($res.vsr_unlock_enabled -eq $true) 'Expected vsr_unlock_enabled=true when -EnableExperimentalVsrKmd is set'
        Assert-True ($res.diff_summary.patch_site_count -eq 12) "Expected 12 patches, got $($res.diff_summary.patch_site_count)"
        $outBytes = [IO.File]::ReadAllBytes($outPath)
        for ($n = 0; $n -lt 6; $n++) { Assert-True ($outBytes[0x567 + $n] -eq 0x90) "VSR NOP byte $n incorrect" }
        $script:SynthOledVsrExpSha = [string]$res.output.sha256
    }

    # -------------------------------------------------------------------------
    # Test 3: Synthetic PE64 -Sku Lcd (default 2 patches & opt-in 3 patches; all 0x163F untouched)
    # -------------------------------------------------------------------------
    Invoke-TestCase 'Synthetic PE64 -Sku Lcd Pattern mode (default 2 patches & opt-in 3 patches w/ VSR; all 0x163F untouched)' {
        $outLcdDef = Join-Path $tmpRoot 'synth-lcd-default.sys'
        $resLcdDef = & $patcherPath -SourcePath $script:SynthSrcPath -OutputPath $outLcdDef -Mode Pattern -Sku Lcd
        Assert-True ($resLcdDef.sku -eq 'Lcd') "Expected sku=Lcd, got $($resLcdDef.sku)"
        Assert-True ($resLcdDef.vsr_unlock_enabled -eq $false) 'Expected vsr_unlock_enabled=false by default for Lcd'
        Assert-True ($resLcdDef.diff_summary.patch_site_count -eq 2) "Expected 2 patches for default Lcd, got $($resLcdDef.diff_summary.patch_site_count)"
        Assert-True ($resLcdDef.diff_summary.body_0x163f_before -eq 13 -and $resLcdDef.diff_summary.body_0x163f_after -eq 13) 'Lcd mode must preserve ALL 0x163F sites untouched'
        $outBytesDef = [IO.File]::ReadAllBytes($outLcdDef)
        Assert-True ($outBytesDef[0x567] -eq 0x0F -and $outBytesDef[0x568] -eq 0x87 -and $outBytesDef[0x569] -eq 0x8E) 'Lcd default mode unexpectedly modified VSR ja bytes'
        $script:SynthLcdDefaultSha = [string]$resLcdDef.output.sha256

        $outLcdVsr = Join-Path $tmpRoot 'synth-lcd-vsrexp.sys'
        $resLcdVsr = & $patcherPath -SourcePath $script:SynthSrcPath -OutputPath $outLcdVsr -Mode Pattern -Sku Lcd -EnableExperimentalVsrKmd
        Assert-True ($resLcdVsr.vsr_unlock_enabled -eq $true) 'Expected vsr_unlock_enabled=true for Lcd -EnableExperimentalVsrKmd'
        Assert-True ($resLcdVsr.diff_summary.patch_site_count -eq 3) "Expected 3 patches for Lcd -EnableExperimentalVsrKmd, got $($resLcdVsr.diff_summary.patch_site_count)"
        Assert-True ($resLcdVsr.diff_summary.body_0x163f_after -eq 13) 'Lcd -EnableExperimentalVsrKmd must preserve ALL 0x163F sites'
        $outBytesVsr = [IO.File]::ReadAllBytes($outLcdVsr)
        for ($n = 0; $n -lt 6; $n++) { Assert-True ($outBytesVsr[0x567 + $n] -eq 0x90) "Lcd VSR NOP byte $n incorrect" }
        $script:SynthLcdVsrExpSha = [string]$resLcdVsr.output.sha256
    }

    # -------------------------------------------------------------------------
    # Test 4: Synthetic Recipe mode equivalence (Oled & Lcd, default & opt-in VSR) + fail-closed guard
    # -------------------------------------------------------------------------
    Invoke-TestCase 'Synthetic PE64 Recipe mode equivalence (Oled & Lcd default/VSR-exp) and fail-closed guards' {
        $srcSha = (Get-FileHash -LiteralPath $script:SynthSrcPath -Algorithm SHA256).Hash.ToUpperInvariant()
        $synthRecipePath = Join-Path $tmpRoot 'synth-recipe.json'
        $synthRecipe = [ordered]@{
            schema = 'deck-amd-adrenalin-recipe/v1'
            kmd    = [ordered]@{
                source_size        = 0x1200
                source_sha256      = $srcSha
                source_pe_checksum = '0x00000000'
                body_0x163f_before = 13
                variants           = [ordered]@{
                    oled_default = @{ sha256 = $script:SynthOledDefaultSha }
                    oled_vsr_exp = @{ sha256 = $script:SynthOledVsrExpSha }
                    lcd_default  = @{ sha256 = $script:SynthLcdDefaultSha }
                    lcd_vsr_exp  = @{ sha256 = $script:SynthLcdVsrExpSha }
                }
            }
            patches = @(
                @{ id=1;  name='AMDGCF';     skus=@('Oled','Lcd'); section='.text';    offset='0x00000410'; before='48 89 5C 24 18'; after='31 C0 C3 90 90'; guard_offset='0x00000400'; guard_bytes='5E 5D 5B C3 CC CC CC CC CC CC CC CC CC CC CC CC 48 89 5C 24 18 48 89 74 24 20'; purpose='AMDGCF' },
                @{ id=2;  name='VCE';        skus=@('Oled','Lcd'); section='.text';    offset='0x0000046B'; before='74 0D';          after='EB 0D';          guard_offset='0x00000460'; guard_bytes='48 8B 47 30 F7 40 58 00 01 00 00 74 0D BA 0C 00 00 00'; purpose='VCE' },
                @{ id=3;  name='C6A';        skus=@('Oled');       section='.text';    offset='0x00000496'; before='3F 16 00 00';    after='35 14 00 00';    guard_offset='0x00000490'; guard_bytes='81 BF 28 05 00 00 3F 16 00 00 74 44'; purpose='C6A' },
                @{ id=4;  name='BootDisp';   skus=@('Oled');       section='.text';    offset='0x000004B2'; before='3F 16 00 00';    after='35 14 00 00';    guard_offset='0x000004B0'; guard_bytes='81 FF 3F 16 00 00 74 70'; purpose='BootDisp' },
                @{ id=5;  name='C6B';        skus=@('Oled');       section='.text';    offset='0x000004D3'; before='3F 16 00 00';    after='35 14 00 00';    guard_offset='0x000004D0'; guard_bytes='81 7F 08 3F 16 00 00 0F 85'; purpose='C6B' },
                @{ id=6;  name='VG4K';       skus=@('Oled');       section='.text';    offset='0x000004F6'; before='3F 16 00 00';    after='35 14 00 00';    guard_offset='0x000004F0'; guard_bytes='81 BE FC 06 00 00 3F 16 00 00 0F 85'; purpose='VG4K' },
                @{ id=7;  name='TTL_AE';     skus=@('Oled');       section='.rdata';   offset='0x00000650'; before='3F 16 00 00';    after='35 14 00 00';    guard_offset='0x00000640'; guard_bytes='90 00 00 00 00 00 00 00 01 00 00 00 00 00 00 00 3F 16 00 00 00 00 00 00 FE CA AD DE 00 00 00 00 AE 00 00 00 00 00 00 00'; purpose='TTL_AE' },
                @{ id=8;  name='TTL_AF';     skus=@('Oled');       section='.rdata';   offset='0x00000690'; before='3F 16 00 00';    after='35 14 00 00';    guard_offset='0x00000680'; guard_bytes='90 00 00 00 00 00 00 00 01 00 00 00 00 00 00 00 3F 16 00 00 00 00 00 00 FE CA AD DE 00 00 00 00 AF 00 00 00 00 00 00 00'; purpose='TTL_AF' },
                @{ id=9;  name='Membership'; skus=@('Oled');       section='.data';    offset='0x0000081C'; before='3F 16 00 00';    after='35 14 00 00';    guard_offset='0x00000810'; guard_bytes='4D 16 00 00 81 16 00 00 E7 15 00 00 3F 16 00 00 4E 16 00 00 C0 13 00 00 06 15 00 00'; purpose='Membership' },
                @{ id=10; name='AsicCaps';   skus=@('Oled');       section='.data';    offset='0x00000864'; before='3F 16 00 00';    after='35 14 00 00';    guard_offset='0x00000860'; guard_bytes='90 00 00 00 3F 16 00 00 00 00 00 00 01 00 00 00 FF FF FF FF 00 00 00 00'; purpose='AsicCaps' },
                @{ id=11; name='PAGEKMDD';   skus=@('Oled');       section='PAGEKMDD'; offset='0x00000A18'; before='3F 16 00 00';    after='35 14 00 00';    guard_offset='0x00000A10'; guard_bytes='FE FF FF FF 90 00 00 00 3F 16 00 00 FE FF FF FF 92 00 00 00'; purpose='PAGEKMDD' },
                @{ id=12; name='VSR';        skus=@('Oled','Lcd'); optional_group='vsr'; opt_in=$true; section='.text'; offset='0x00000567'; before='0F 87 8E 00 00 00'; after='90 90 90 90 90 90'; guard_offset='0x00000550'; guard_bytes='8D 86 6A FF FF FF A9 FB FF FF FF 74 10 41 8D 86 00 E7 FF FF 83 F8 01 0F 87 8E 00 00 00 48 8B 13'; purpose='VSR' }
            )
            skipped_0x163f_sites = @(
                @{ offset='0x00000523'; section='.text';    reason='RIP-rel LEA false positive' },
                @{ offset='0x00000613'; section='.rdata';   reason='float 1.0f false positive' },
                @{ offset='0x00000C10'; section='PAGED3PR'; reason='PAGED3PR native 1435' },
                @{ offset='0x00000E14'; section='PAGEDCIR'; reason='PAGEDCIR register offset' }
            )
        }
        [IO.File]::WriteAllText($synthRecipePath, ($synthRecipe | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))

        $resOledDef = & $patcherPath -SourcePath $script:SynthSrcPath -OutputPath (Join-Path $tmpRoot 'r-oled-def.sys') -RecipePath $synthRecipePath -Mode Recipe -Sku Oled
        Assert-True ($resOledDef.output.sha256 -eq $script:SynthOledDefaultSha) 'Oled default Recipe SHA256 != Pattern SHA256'

        $resOledVsr = & $patcherPath -SourcePath $script:SynthSrcPath -OutputPath (Join-Path $tmpRoot 'r-oled-vsrexp.sys') -RecipePath $synthRecipePath -Mode Recipe -Sku Oled -EnableExperimentalVsrKmd
        Assert-True ($resOledVsr.output.sha256 -eq $script:SynthOledVsrExpSha) 'Oled -EnableExperimentalVsrKmd Recipe SHA256 != Pattern SHA256'

        $resLcdDef = & $patcherPath -SourcePath $script:SynthSrcPath -OutputPath (Join-Path $tmpRoot 'r-lcd-def.sys') -RecipePath $synthRecipePath -Mode Recipe -Sku Lcd
        Assert-True ($resLcdDef.output.sha256 -eq $script:SynthLcdDefaultSha) 'Lcd default Recipe SHA256 != Pattern SHA256'

        $resLcdVsr = & $patcherPath -SourcePath $script:SynthSrcPath -OutputPath (Join-Path $tmpRoot 'r-lcd-vsrexp.sys') -RecipePath $synthRecipePath -Mode Recipe -Sku Lcd -EnableExperimentalVsrKmd
        Assert-True ($resLcdVsr.output.sha256 -eq $script:SynthLcdVsrExpSha) 'Lcd -EnableExperimentalVsrKmd Recipe SHA256 != Pattern SHA256'

        # Fail-closed guard test
        $badGuardPath = Join-Path $tmpRoot 'synth-bad-guard.json'
        $synthRecipe.patches[2].guard_bytes = '81 BF 99 05 00 00 3F 16 00 00 74 44'
        [IO.File]::WriteAllText($badGuardPath, ($synthRecipe | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
        $badOut = Join-Path $tmpRoot 'synth-bad-out.sys'
        $threw = $false
        try {
            $null = & $patcherPath -SourcePath $script:SynthSrcPath -OutputPath $badOut -RecipePath $badGuardPath -Mode Recipe
        } catch {
            $threw = ($_.Exception.Message -match 'context guard mismatch')
        }
        Assert-True $threw 'Recipe mode did not fail closed on context guard mismatch'
        Assert-True (-not (Test-Path -LiteralPath $badOut)) 'Output file should not exist after fail-closed rejection'
    }

    # -------------------------------------------------------------------------
    # Test 5: Unsupported-branch guard (rejects RDNA 3/4 in BOTH Oled & Lcd)
    # -------------------------------------------------------------------------
    Invoke-TestCase 'Unsupported-branch guard rejects RDNA 3/4 KMD for BOTH Oled and Lcd' {
        $rdna34Path = Join-Path $tmpRoot 'synth-rdna34.sys'
        $rdna34Bytes = New-SyntheticPe64 -OmitTtlRows
        [IO.File]::WriteAllBytes($rdna34Path, $rdna34Bytes)
        foreach ($sku in @('Oled', 'Lcd')) {
            $rejected = $false
            try {
                $null = & $patcherPath -SourcePath $rdna34Path -OutputPath (Join-Path $tmpRoot "rdna-$sku.sys") -Mode Auto -Sku $sku -DryRun
            } catch {
                $rejected = ($_.Exception.Message -match 'UNSUPPORTED BRANCH')
            }
            Assert-True $rejected "Patcher did not throw UNSUPPORTED BRANCH for -Sku $sku on RDNA 3/4 KMD"
        }
    }

    # -------------------------------------------------------------------------
    # Test 6: Static validation of recipes\26.12.1.json (14 patches + 4 variants)
    # -------------------------------------------------------------------------
    Invoke-TestCase 'recipes\26.12.1.json structural integrity (14 patches, 7 skipped guards, 4 variants)' {
        $rec = [IO.File]::ReadAllText($recipePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
        Assert-True ($rec.schema -eq 'deck-amd-adrenalin-recipe/v1') 'Unexpected recipe schema'
        Assert-True ($rec.release.adrenalin_version -eq '26.12.1') 'Unexpected adrenalin_version'
        Assert-True ($rec.release.driver_version -eq '32.0.21045.35002') 'Unexpected driver_version'
        Assert-True ($rec.installer.sha256 -match '^[0-9A-F]{64}$') 'Invalid installer SHA256'
        Assert-True ($rec.kmd.source_sha256 -match '^[0-9A-F]{64}$') 'Invalid KMD source SHA256'
        Assert-True ($rec.kmd.expected_unsigned_sha256 -match '^[0-9A-F]{64}$') 'Invalid expected unsigned SHA256'
        Assert-True ($rec.patches.Count -eq 14) "Expected 14 patches, got $($rec.patches.Count)"
        Assert-True ($rec.skipped_0x163f_sites.Count -eq 7) "Expected 7 skipped sites, got $($rec.skipped_0x163f_sites.Count)"

        foreach ($vk in @('oled_default', 'oled_vsr_exp', 'lcd_default', 'lcd_vsr_exp')) {
            Assert-True ($rec.kmd.variants.PSObject.Properties.Name -contains $vk) "Missing kmd.variants.$vk"
            Assert-True ($rec.kmd.variants.$vk.sha256 -match '^[0-9A-F]{64}$') "Invalid SHA256 in kmd.variants.$vk"
        }
        Assert-True ($rec.kmd.expected_unsigned_sha256 -eq $rec.kmd.variants.oled_default.sha256) 'Top-level expected_unsigned_sha256 must match oled_default'
        $vsrPatch = @($rec.patches | Where-Object { $_.name -eq 'vsr_vangogh_unlock' }) | Select-Object -First 1
        Assert-True ($null -ne $vsrPatch -and $vsrPatch.opt_in -eq $true) 'Patch #14 (vsr_vangogh_unlock) must be marked opt_in=true'

        foreach ($p in $rec.patches) {
            $off = [Convert]::ToInt32(($p.offset -replace '^0x', ''), 16)
            $gOff = [Convert]::ToInt32(($p.guard_offset -replace '^0x', ''), 16)
            $beforeHex = ($p.before -replace '\s+', '').ToUpperInvariant()
            $afterHex  = ($p.after -replace '\s+', '').ToUpperInvariant()
            $guardHex  = ($p.guard_bytes -replace '\s+', '').ToUpperInvariant()
            Assert-True ($beforeHex.Length -eq $afterHex.Length) "Patch #$($p.id) changes length"
            $rel = ($off - $gOff) * 2
            Assert-True ($rel -ge 0 -and ($rel + $beforeHex.Length) -le $guardHex.Length) "Patch #$($p.id) guard does not enclose offset"
            $slice = $guardHex.Substring($rel, $beforeHex.Length)
            Assert-True ($slice -eq $beforeHex) "Patch #$($p.id) guard bytes do not match before bytes"
            Assert-True ($p.PSObject.Properties.Name -contains 'skus' -and @($p.skus).Count -ge 1) "Patch #$($p.id) missing skus tag"
        }

        Assert-True ($rec.PSObject.Properties.Name -contains 'compute' -and $null -ne $rec.compute) 'Missing compute section in 26.12.1.json'
        Assert-True ($rec.compute.files.Count -eq 3) "Expected 3 compute DLLs in recipe, got $($rec.compute.files.Count)"
        foreach ($cf in $rec.compute.files) {
            Assert-True ($cf.source_sha256 -match '^[0-9A-F]{64}$') "Invalid compute source SHA256 for $($cf.file_name)"
            Assert-True ($cf.expected_unsigned_sha256 -match '^[0-9A-F]{64}$') "Invalid compute output SHA256 for $($cf.file_name)"
            Assert-True ($cf.patches.Count -eq 3) "Expected 3 compute patches for $($cf.file_name), got $($cf.patches.Count)"
            foreach ($cp in $cf.patches) {
                $cOff = [Convert]::ToInt32(($cp.offset -replace '^0x', ''), 16)
                $cGOff = [Convert]::ToInt32(($cp.guard_offset -replace '^0x', ''), 16)
                $cBefore = ($cp.before -replace '\s+', '').ToUpperInvariant()
                $cAfter  = ($cp.after -replace '\s+', '').ToUpperInvariant()
                $cGuard  = ($cp.guard_bytes -replace '\s+', '').ToUpperInvariant()
                Assert-True ($cBefore.Length -eq $cAfter.Length) "$($cf.file_name) patch #$($cp.id) changes length"
                $cRel = ($cOff - $cGOff) * 2
                Assert-True ($cRel -ge 0 -and ($cRel + $cBefore.Length) -le $cGuard.Length) "$($cf.file_name) patch #$($cp.id) guard does not enclose offset"
                Assert-True ($cGuard.Substring($cRel, $cBefore.Length) -eq $cBefore) "$($cf.file_name) patch #$($cp.id) guard bytes mismatch"
            }
        }
    }

    # -------------------------------------------------------------------------
    # Test 7: Synthetic PE32+ (x64) & PE32 (x86) Compute Patcher (Pattern & Recipe)
    # -------------------------------------------------------------------------
    Invoke-TestCase 'Synthetic PE32+/PE32 Compute patcher (amdocl64/amdocl32/amdhip64_6 Pattern mode, cert strip, checksum)' {
        $compSrc = Join-Path $tmpRoot 'synth-amdocl-src'
        $compOut = Join-Path $tmpRoot 'synth-amdocl-out'
        $null = New-Item -ItemType Directory -Path $compSrc -Force
        [IO.File]::WriteAllBytes((Join-Path $compSrc 'amdocl64.dll'),   (New-SyntheticComputePe -WithFakeCert))
        [IO.File]::WriteAllBytes((Join-Path $compSrc 'amdocl32.dll'),   (New-SyntheticComputePe -Is32Bit -WithFakeCert))
        [IO.File]::WriteAllBytes((Join-Path $compSrc 'amdhip64_6.dll'), (New-SyntheticComputePe -WithFakeCert))

        $cres = & $computePatcherPath -SourceDir $compSrc -OutputDir $compOut -Mode Pattern
        Assert-True ($cres.mode_used -eq 'Pattern') "Expected Pattern mode, got $($cres.mode_used)"
        Assert-True ($cres.file_count -eq 3) "Expected 3 patched files, got $($cres.file_count)"
        Assert-True ($cres.total_patch_sites -eq 9) "Expected 9 patch sites, got $($cres.total_patch_sites)"
        Assert-True ($cres.written -eq $true) 'Expected written=true'
        foreach ($fr in $cres.files) {
            Assert-True ($fr.output.size -eq 0x800) "$($fr.file_name): expected stripped size 0x800, got $($fr.output.size)"
            Assert-True ($fr.output.pe_checksum_valid -eq $true) "$($fr.file_name): PE checksum invalid"
            Assert-True ($fr.output.security_directory_zeroed -eq $true) "$($fr.file_name): SecurityDir not zeroed"
        }

        $b64 = [IO.File]::ReadAllBytes((Join-Path $compOut 'amdocl64.dll'))
        Assert-True ($b64[0x448] -eq 0x05) 'x64 switch[41] not patched to 5'
        Assert-True ($b64[0x691] -eq 0x01) 'x64 Isa[gfx1033].runtimePalSupported not patched to 1'
        Assert-True ($b64[0x700] -eq 0x0A -and $b64[0x718] -eq 0x29) 'x64 PalAsicMap[0] not patched to gfx1033/rev41'

        $b32 = [IO.File]::ReadAllBytes((Join-Path $compOut 'amdocl32.dll'))
        Assert-True ($b32[0x448] -eq 0x05) 'x86 switch[41] not patched to 5'
        Assert-True ($b32[0x689] -eq 0x01) 'x86 Isa[gfx1033].runtimePalSupported not patched to 1'
        Assert-True ($b32[0x700] -eq 0x0A -and $b32[0x714] -eq 0x29) 'x86 PalAsicMap[0] not patched to gfx1033/rev41'
    }

    # -------------------------------------------------------------------------
    # Test 8: Offline Install-GameBoost.ps1 (PE32+/PE32 arch, anti-cheat guard, Install->Status->Uninstall)
    # -------------------------------------------------------------------------
    Invoke-TestCase 'Install-GameBoost.ps1 PE32+/PE32 arch detection, anti-cheat guard, and Install/Status/Uninstall round-trip' {
        $game64 = Join-Path $tmpRoot 'mock-game-x64'
        $game32 = Join-Path $tmpRoot 'mock-game-x86'
        $gameAc = Join-Path $tmpRoot 'mock-game-eac'
        $null = New-Item -ItemType Directory -Path $game64, $game32, $gameAc -Force

        [IO.File]::WriteAllBytes((Join-Path $game64 'Game64.exe'), (New-SyntheticComputePe))
        [IO.File]::WriteAllBytes((Join-Path $game32 'Game32.exe'), (New-SyntheticComputePe -Is32Bit))
        [IO.File]::WriteAllBytes((Join-Path $gameAc 'OnlineGame.exe'), (New-SyntheticComputePe))
        $null = New-Item -ItemType Directory -Path (Join-Path $gameAc 'EasyAntiCheat') -Force
        [IO.File]::WriteAllText((Join-Path $gameAc 'EasyAntiCheat\EasyAntiCheat_EOS.dll'), 'stub')

        # Pre-existing dxgi.dll to verify backup + exact SHA256 restoration on Uninstall
        $origDxgiPath = Join-Path $game64 'dxgi.dll'
        $origDxgiText = 'ORIGINAL-DXGI-STUB-BYTES-12345'
        [IO.File]::WriteAllText($origDxgiPath, $origDxgiText)
        $origDxgiSha = (Get-FileHash -LiteralPath $origDxgiPath -Algorithm SHA256).Hash.ToUpperInvariant()

        # 1. Verify PE32+ and PE32 auto-detection via Status
        $st64 = & $gameBoostPath -GameDir $game64 -Action Status
        Assert-True ($st64.detected_arch -eq 'x64' -and $st64.primary_exe -eq 'Game64.exe') "Expected x64/Game64.exe, got $($st64.detected_arch)/$($st64.primary_exe)"
        Assert-True ($st64.anticheat_blocked -eq $false -and $st64.boost_active -eq $false) 'Clean x64 dir should have 0 anti-cheat hits and no active boost'

        $st32 = & $gameBoostPath -GameDir $game32 -Action Status
        Assert-True ($st32.detected_arch -eq 'x86' -and $st32.primary_exe -eq 'Game32.exe') "Expected x86/Game32.exe, got $($st32.detected_arch)/$($st32.primary_exe)"

        # 2. Verify fail-closed anti-cheat guard blocks Install without -Force
        $acBlocked = $false
        try {
            $null = & $gameBoostPath -GameDir $gameAc -Tool dxvk-gplasync -Action Install -DryRun
        } catch {
            $acBlocked = ($_.Exception.Message -match 'Anti-cheat safety guard blocked')
        }
        Assert-True $acBlocked 'Install-GameBoost.ps1 did not fail closed on EasyAntiCheat directory'

        # 3. Create synthetic DXVK-GPLAsync .zip archive and run full Install -> Status -> Uninstall round-trip
        $mockStage = Join-Path $tmpRoot 'mock-dxvk-stage'
        $mockX64 = Join-Path $mockStage 'dxvk-gplasync-v9.9.9-1\x64'
        $null = New-Item -ItemType Directory -Path $mockX64 -Force
        [IO.File]::WriteAllText((Join-Path $mockX64 'd3d11.dll'), 'MOCK-DXVK-D3D11')
        [IO.File]::WriteAllText((Join-Path $mockX64 'dxgi.dll'),  'MOCK-DXVK-DXGI')
        $mockZip = Join-Path $tmpRoot 'mock-dxvk-gplasync.zip'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::CreateFromDirectory($mockStage, $mockZip)

        $insRes = & $gameBoostPath -GameDir $game64 -Tool dxvk-gplasync -Api d3d11 -LocalArchivePath $mockZip
        Assert-True ($insRes.arch -eq 'x64') 'Expected x64 install'
        Assert-True (@($insRes.deployed_files).Count -eq 3) "Expected 3 deployed files (d3d11, dxgi, dxvk.conf), got $(@($insRes.deployed_files).Count)"
        Assert-True (@($insRes.backed_up_files).Count -eq 1 -and $insRes.backed_up_files[0].name -eq 'dxgi.dll') 'Expected pre-existing dxgi.dll to be backed up'
        $confText = [IO.File]::ReadAllText((Join-Path $game64 'dxvk.conf'))
        Assert-True ($confText -match 'dxvk\.enableAsync\s*=\s*true' -and $confText -match 'dxvk\.gplAsyncCache\s*=\s*true') 'dxvk.conf missing OLED async settings'

        $stActive = & $gameBoostPath -GameDir $game64 -Action Status
        Assert-True ($stActive.boost_active -eq $true -and $stActive.active_manifest.tool -eq 'dxvk-gplasync') 'Status did not reflect active boost'

        $unRes = & $gameBoostPath -GameDir $game64 -Action Uninstall
        Assert-True ($unRes.uninstalled -eq $true -and @($unRes.removed_files).Count -eq 3 -and @($unRes.restored_files).Count -eq 1) 'Unexpected uninstall counts'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $game64 'd3d11.dll'))) 'd3d11.dll not removed on uninstall'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $game64 'dxvk.conf'))) 'dxvk.conf not removed on uninstall'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $game64 '.deck-amd-boost-manifest.json'))) 'Manifest not removed on uninstall'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $game64 '.deck-amd-boost-backup'))) 'Backup dir not removed on uninstall'
        $restoredSha = (Get-FileHash -LiteralPath $origDxgiPath -Algorithm SHA256).Hash.ToUpperInvariant()
        Assert-True ($restoredSha -eq $origDxgiSha) 'Original dxgi.dll was not restored bit-identically'
    }

    # -------------------------------------------------------------------------
    # Test 9 (Optional): Real 26.12.1 KMD Recipe == Pattern equivalence (Oled & Lcd)
    # -------------------------------------------------------------------------
    if ($ExtractedKmdPath) {
        Invoke-TestCase 'Real 26.12.1 KMD Recipe == Pattern byte-for-byte equivalence (Oled 13/14 & Lcd 2/3)' {
            Assert-True (Test-Path -LiteralPath $ExtractedKmdPath -PathType Leaf) "ExtractedKmdPath not found: $ExtractedKmdPath"
            $rec = [IO.File]::ReadAllText($recipePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
            $dummyOut = Join-Path $tmpRoot 'real-dryrun.sys'

            foreach ($cfg in @(
                @{ Key='oled_default'; Sku='Oled'; ExpVsr=$false; Count=13; Exp163f=7  },
                @{ Key='oled_vsr_exp'; Sku='Oled'; ExpVsr=$true;  Count=14; Exp163f=7  },
                @{ Key='lcd_default';  Sku='Lcd';  ExpVsr=$false; Count=2;  Exp163f=18 },
                @{ Key='lcd_vsr_exp';  Sku='Lcd';  ExpVsr=$true;  Count=3;  Exp163f=18 }
            )) {
                $expSha = [string]$rec.kmd.variants.($cfg.Key).sha256
                $expCsum = [string]$rec.kmd.variants.($cfg.Key).pe_checksum
                $rRec = & $patcherPath -SourcePath $ExtractedKmdPath -OutputPath $dummyOut -RecipePath $recipePath -Mode Recipe -Sku $cfg.Sku -EnableExperimentalVsrKmd:($cfg.ExpVsr) -DryRun
                $rPat = & $patcherPath -SourcePath $ExtractedKmdPath -OutputPath $dummyOut -Mode Auto -Sku $cfg.Sku -EnableExperimentalVsrKmd:($cfg.ExpVsr) -DryRun

                Assert-True ($rRec.mode_used -eq 'Recipe' -and $rPat.mode_used -eq 'Pattern') "$($cfg.Key): unexpected mode"
                Assert-True ($rRec.output.sha256 -eq $expSha) "$($cfg.Key) Recipe SHA mismatch: $($rRec.output.sha256) != $expSha"
                Assert-True ($rPat.output.sha256 -eq $expSha) "$($cfg.Key) Pattern SHA mismatch: $($rPat.output.sha256) != $expSha"
                Assert-True ($rRec.output.pe_checksum -eq $expCsum -and $rPat.output.pe_checksum -eq $expCsum) "$($cfg.Key) checksum mismatch"
                Assert-True ($rRec.diff_summary.patch_site_count -eq $cfg.Count -and $rPat.diff_summary.patch_site_count -eq $cfg.Count) "$($cfg.Key) patch count mismatch"
                Assert-True ($rPat.diff_summary.body_0x163f_after -eq $cfg.Exp163f) "$($cfg.Key) post-patch 0x163F count mismatch"
                if ($cfg.Key -eq 'oled_default' -and $ExpectedSha256) {
                    Assert-True ($rRec.output.sha256 -eq $ExpectedSha256) "oled_default SHA mismatch vs -ExpectedSha256"
                }
            }
        }
    }

    if ($Rdna34KmdPath) {
        Invoke-TestCase 'Real RDNA 3/4 (26.20+) KMD fails fast with UNSUPPORTED BRANCH (Oled & Lcd)' {
            Assert-True (Test-Path -LiteralPath $Rdna34KmdPath -PathType Leaf) "Rdna34KmdPath not found: $Rdna34KmdPath"
            foreach ($sku in @('Oled', 'Lcd')) {
                $rejected = $false
                try {
                    $null = & $patcherPath -SourcePath $Rdna34KmdPath -OutputPath (Join-Path $tmpRoot "real-rdna-$sku.sys") -Mode Auto -Sku $sku -DryRun
                } catch {
                    $rejected = ($_.Exception.Message -match 'UNSUPPORTED BRANCH')
                }
                Assert-True $rejected "Real RDNA 3/4 KMD did not fail with UNSUPPORTED BRANCH for -Sku $sku"
            }
        }
    }

    if ($AmdocDir) {
        Invoke-TestCase 'Real 26.12.1 Compute DLLs Recipe == Pattern byte-for-byte equivalence (amdocl64/amdocl32/amdhip64_6)' {
            Assert-True (Test-Path -LiteralPath $AmdocDir -PathType Container) "AmdocDir not found: $AmdocDir"
            $rec = [IO.File]::ReadAllText($recipePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
            $dummyCompOut = Join-Path $tmpRoot 'real-comp-dryrun'

            $rRec = & $computePatcherPath -SourceDir $AmdocDir -OutputDir $dummyCompOut -RecipePath $recipePath -Mode Recipe -DryRun
            $rPat = & $computePatcherPath -SourceDir $AmdocDir -OutputDir $dummyCompOut -Mode Pattern -DryRun
            Assert-True ($rRec.mode_used -eq 'Recipe' -and $rPat.mode_used -eq 'Pattern') 'Unexpected compute patcher modes'
            Assert-True ($rRec.file_count -eq 3 -and $rPat.file_count -eq 3) 'Expected 3 compute files'
            Assert-True ($rRec.total_patch_sites -eq 9 -and $rPat.total_patch_sites -eq 9) 'Expected 9 compute patch sites'

            foreach ($cf in $rec.compute.files) {
                $fn = [string]$cf.file_name
                $fRec = @($rRec.files | Where-Object { $_.file_name -eq $fn }) | Select-Object -First 1
                $fPat = @($rPat.files | Where-Object { $_.file_name -eq $fn }) | Select-Object -First 1
                Assert-True ($null -ne $fRec -and $null -ne $fPat) "Missing receipt entry for $fn"
                Assert-True ($fRec.output.sha256 -eq [string]$cf.expected_unsigned_sha256) "${fn}: Recipe SHA mismatch ($($fRec.output.sha256) != $($cf.expected_unsigned_sha256))"
                Assert-True ($fPat.output.sha256 -eq [string]$cf.expected_unsigned_sha256) "${fn}: Pattern SHA mismatch ($($fPat.output.sha256) != $($cf.expected_unsigned_sha256))"
                Assert-True ($fRec.output.pe_checksum -eq [string]$cf.expected_unsigned_pe_checksum -and $fPat.output.pe_checksum -eq [string]$cf.expected_unsigned_pe_checksum) "${fn}: PE checksum mismatch"
            }
        }
    }
} finally {
    if (Test-Path -LiteralPath $tmpRoot) {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ("`nPatcher unit tests: {0} passed, {1} failed." -f $script:Passed, $script:Failed) -ForegroundColor $(if ($script:Failed -eq 0) { 'Green' } else { 'Red' })
if ($script:Failed -gt 0) { exit 1 }
exit 0
