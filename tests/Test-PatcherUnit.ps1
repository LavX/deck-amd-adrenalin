#Requires -Version 5.1
<#
.SYNOPSIS
    Pure Windows PowerShell 5.1 unit test suite for src\Patch-VanGoghKmd.ps1 and recipes\26.12.1.json.
.DESCRIPTION
    Runs completely offline with zero proprietary binaries required (CI-safe on windows-latest):
      1. Synthetic PE64 -Sku Oled Pattern mode (12 patches incl. VSR, 4 skipped guards, cert strip, checksum).
      2. Synthetic PE64 -Sku Oled -DisableVsrUnlock Pattern mode (11 patches, VSR ja preserved untouched).
      3. Synthetic PE64 -Sku Lcd Pattern mode (3 patches: AMDGCF + VCE + VSR, all 13 0x163F preserved)
         and -Sku Lcd -DisableVsrUnlock (2 patches: AMDGCF + VCE).
      4. Synthetic Recipe-mode equivalence (Oled & Lcd) and fail-closed context-guard tests.
      5. Unsupported-branch guard test (rejects RDNA 3/4 KMD missing Van Gogh TTL rows for BOTH Oled & Lcd).
      6. Static structural validation of recipes\26.12.1.json (14 patches + 7 skipped guards + 4 variants).
      7. Optional real-binary Recipe == Pattern equivalence check for BOTH Oled (14/13) and Lcd (3/2)
         plus real RDNA 3/4 rejection when -ExtractedKmdPath / -Rdna34KmdPath are supplied locally.
.PARAMETER ExtractedKmdPath
    Optional local path to an extracted pristine 26.12.1 Display2 amdkmdag.sys.
.PARAMETER ExpectedSha256
    Expected unsigned patched KMD SHA256 for default -Sku Oled (with VSR enabled).
.PARAMETER Rdna34KmdPath
    Optional local path to an RDNA 3/4 (Display / 26.20+) amdkmdag.sys to verify UNSUPPORTED BRANCH rejection.
#>
[CmdletBinding()]
param(
    [string]$ExtractedKmdPath,
    [string]$ExpectedSha256 = '002AA953E86C4EF11FD85EDBA72673B7F17575DEED6AD05986D63EF8540022C7',
    [string]$Rdna34KmdPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$patcherPath = Join-Path $repoRoot 'src\Patch-VanGoghKmd.ps1'
$recipePath = Join-Path $repoRoot 'recipes\26.12.1.json'

if (-not (Test-Path -LiteralPath $patcherPath -PathType Leaf)) {
    throw "Patcher script missing: $patcherPath"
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

$tmpRoot = Join-Path $env:TEMP ('deck-amd-unit-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $tmpRoot -Force

try {
    $script:SynthOledVsrSha = $null
    $script:SynthOledNoVsrSha = $null
    $script:SynthLcdVsrSha = $null
    $script:SynthSrcPath = Join-Path $tmpRoot 'synth-vangogh.sys'
    $synthBytes = New-SyntheticPe64 -WithFakeCert
    [IO.File]::WriteAllBytes($script:SynthSrcPath, $synthBytes)

    # -------------------------------------------------------------------------
    # Test 1: Synthetic PE64 -Sku Oled Pattern mode (with VSR unlock)
    # -------------------------------------------------------------------------
    Invoke-TestCase 'Synthetic PE64 -Sku Oled Pattern mode (12 patches incl. VSR, 4 skipped, cert strip, checksum)' {
        $outPath = Join-Path $tmpRoot 'synth-oled-vsr.sys'
        $rcpPath = Join-Path $tmpRoot 'synth-oled-vsr-receipt.json'
        $res = & $patcherPath -SourcePath $script:SynthSrcPath -OutputPath $outPath -ReceiptPath $rcpPath -Mode Pattern -Sku Oled

        Assert-True ($res.mode_used -eq 'Pattern') "Expected Pattern mode, got $($res.mode_used)"
        Assert-True ($res.sku -eq 'Oled') "Expected sku=Oled, got $($res.sku)"
        Assert-True ($res.vsr_unlock_enabled -eq $true) 'Expected vsr_unlock_enabled=true'
        Assert-True ($res.written -eq $true) 'Expected written=true'
        Assert-True ($res.output.size -eq 0x1000) "Expected stripped PE size 4096, got $($res.output.size)"
        Assert-True ($res.source.stripped_authenticode_size -eq 0x200) 'Expected 512-byte cert stripped'
        Assert-True ($res.output.pe_checksum_valid -eq $true) 'Expected valid PE checksum'
        Assert-True ($res.output.security_directory_zeroed -eq $true) 'Expected zeroed Security DataDirectory[4]'
        Assert-True ($res.diff_summary.patch_site_count -eq 12) "Expected 12 patches, got $($res.diff_summary.patch_site_count)"
        Assert-True ($res.skipped_0x163f_sites_verified_untouched.Count -eq 4) "Expected 4 skipped sites, got $($res.skipped_0x163f_sites_verified_untouched.Count)"
        Assert-True ($res.diff_summary.body_0x163f_before -eq 13 -and $res.diff_summary.body_0x163f_after -eq 4) 'Unexpected 0x163F before/after counts'

        $outBytes = [IO.File]::ReadAllBytes($outPath)
        Assert-True ($outBytes[0x410] -eq 0x31 -and $outBytes[0x411] -eq 0xC0 -and $outBytes[0x412] -eq 0xC3) 'AMDGCF bypass bytes incorrect'
        Assert-True ($outBytes[0x46B] -eq 0xEB -and $outBytes[0x46C] -eq 0x0D) 'VCE SWIP-12 jump bytes incorrect'
        for ($n = 0; $n -lt 6; $n++) { Assert-True ($outBytes[0x567 + $n] -eq 0x90) "VSR NOP byte $n incorrect" }
        foreach ($preservedOff in @(0x523, 0x613, 0xC10, 0xE14)) {
            $ok = ($outBytes[$preservedOff] -eq 0x3F -and $outBytes[$preservedOff + 1] -eq 0x16 -and $outBytes[$preservedOff + 2] -eq 0x00 -and $outBytes[$preservedOff + 3] -eq 0x00)
            Assert-True $ok ("Skipped site at 0x{0:X4} was mutated!" -f $preservedOff)
        }
        $script:SynthOledVsrSha = [string]$res.output.sha256
    }

    # -------------------------------------------------------------------------
    # Test 2: Synthetic PE64 -Sku Oled -DisableVsrUnlock (VSR ja untouched)
    # -------------------------------------------------------------------------
    Invoke-TestCase 'Synthetic PE64 -Sku Oled -DisableVsrUnlock (11 patches, VSR ja preserved)' {
        $outPath = Join-Path $tmpRoot 'synth-oled-novsr.sys'
        $res = & $patcherPath -SourcePath $script:SynthSrcPath -OutputPath $outPath -Mode Pattern -Sku Oled -DisableVsrUnlock
        Assert-True ($res.vsr_unlock_enabled -eq $false) 'Expected vsr_unlock_enabled=false'
        Assert-True ($res.diff_summary.patch_site_count -eq 11) "Expected 11 patches, got $($res.diff_summary.patch_site_count)"
        $outBytes = [IO.File]::ReadAllBytes($outPath)
        Assert-True ($outBytes[0x567] -eq 0x0F -and $outBytes[0x568] -eq 0x87 -and $outBytes[0x569] -eq 0x8E) 'VSR ja bytes were unexpectedly modified'
        $script:SynthOledNoVsrSha = [string]$res.output.sha256
    }

    # -------------------------------------------------------------------------
    # Test 3: Synthetic PE64 -Sku Lcd (3 patches & 2 patches; all 0x163F untouched)
    # -------------------------------------------------------------------------
    Invoke-TestCase 'Synthetic PE64 -Sku Lcd Pattern mode (3 patches w/ VSR & 2 patches w/o VSR; all 0x163F untouched)' {
        $outLcd = Join-Path $tmpRoot 'synth-lcd-vsr.sys'
        $resLcd = & $patcherPath -SourcePath $script:SynthSrcPath -OutputPath $outLcd -Mode Pattern -Sku Lcd
        Assert-True ($resLcd.sku -eq 'Lcd') "Expected sku=Lcd, got $($resLcd.sku)"
        Assert-True ($resLcd.vsr_unlock_enabled -eq $true) 'Expected vsr_unlock_enabled=true'
        Assert-True ($resLcd.diff_summary.patch_site_count -eq 3) "Expected 3 patches for Lcd, got $($resLcd.diff_summary.patch_site_count)"
        Assert-True ($resLcd.diff_summary.body_0x163f_before -eq 13 -and $resLcd.diff_summary.body_0x163f_after -eq 13) 'Lcd mode must preserve ALL 0x163F sites untouched'
        $outBytes = [IO.File]::ReadAllBytes($outLcd)
        for ($n = 0; $n -lt 6; $n++) { Assert-True ($outBytes[0x567 + $n] -eq 0x90) "Lcd VSR NOP byte $n incorrect" }
        $script:SynthLcdVsrSha = [string]$resLcd.output.sha256

        $outLcdNoVsr = Join-Path $tmpRoot 'synth-lcd-novsr.sys'
        $resLcd2 = & $patcherPath -SourcePath $script:SynthSrcPath -OutputPath $outLcdNoVsr -Mode Pattern -Sku Lcd -DisableVsrUnlock
        Assert-True ($resLcd2.diff_summary.patch_site_count -eq 2) "Expected 2 patches for Lcd -DisableVsrUnlock, got $($resLcd2.diff_summary.patch_site_count)"
        Assert-True ($resLcd2.diff_summary.body_0x163f_after -eq 13) 'Lcd -DisableVsrUnlock must preserve ALL 0x163F sites'
    }

    # -------------------------------------------------------------------------
    # Test 4: Synthetic Recipe mode equivalence (Oled & Lcd) + fail-closed guard
    # -------------------------------------------------------------------------
    Invoke-TestCase 'Synthetic PE64 Recipe mode equivalence (Oled & Lcd) and fail-closed guards' {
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
                    oled_vsr    = @{ sha256 = $script:SynthOledVsrSha }
                    oled_no_vsr = @{ sha256 = $script:SynthOledNoVsrSha }
                    lcd_vsr     = @{ sha256 = $script:SynthLcdVsrSha }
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
                @{ id=12; name='VSR';        skus=@('Oled','Lcd'); optional_group='vsr'; section='.text'; offset='0x00000567'; before='0F 87 8E 00 00 00'; after='90 90 90 90 90 90'; guard_offset='0x00000550'; guard_bytes='8D 86 6A FF FF FF A9 FB FF FF FF 74 10 41 8D 86 00 E7 FF FF 83 F8 01 0F 87 8E 00 00 00 48 8B 13'; purpose='VSR' }
            )
            skipped_0x163f_sites = @(
                @{ offset='0x00000523'; section='.text';    reason='RIP-rel LEA false positive' },
                @{ offset='0x00000613'; section='.rdata';   reason='float 1.0f false positive' },
                @{ offset='0x00000C10'; section='PAGED3PR'; reason='PAGED3PR native 1435' },
                @{ offset='0x00000E14'; section='PAGEDCIR'; reason='PAGEDCIR register offset' }
            )
        }
        [IO.File]::WriteAllText($synthRecipePath, ($synthRecipe | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))

        $resOled = & $patcherPath -SourcePath $script:SynthSrcPath -OutputPath (Join-Path $tmpRoot 'r-oled.sys') -RecipePath $synthRecipePath -Mode Recipe -Sku Oled
        Assert-True ($resOled.output.sha256 -eq $script:SynthOledVsrSha) 'Oled Recipe SHA256 != Pattern SHA256'

        $resOledNoVsr = & $patcherPath -SourcePath $script:SynthSrcPath -OutputPath (Join-Path $tmpRoot 'r-oled-novsr.sys') -RecipePath $synthRecipePath -Mode Recipe -Sku Oled -DisableVsrUnlock
        Assert-True ($resOledNoVsr.output.sha256 -eq $script:SynthOledNoVsrSha) 'Oled -DisableVsrUnlock Recipe SHA256 != Pattern SHA256'

        $resLcd = & $patcherPath -SourcePath $script:SynthSrcPath -OutputPath (Join-Path $tmpRoot 'r-lcd.sys') -RecipePath $synthRecipePath -Mode Recipe -Sku Lcd
        Assert-True ($resLcd.output.sha256 -eq $script:SynthLcdVsrSha) 'Lcd Recipe SHA256 != Pattern SHA256'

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

        foreach ($vk in @('oled_vsr', 'oled_no_vsr', 'lcd_vsr', 'lcd_no_vsr')) {
            Assert-True ($rec.kmd.variants.PSObject.Properties.Name -contains $vk) "Missing kmd.variants.$vk"
            Assert-True ($rec.kmd.variants.$vk.sha256 -match '^[0-9A-F]{64}$') "Invalid SHA256 in kmd.variants.$vk"
        }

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
    }

    # -------------------------------------------------------------------------
    # Test 7 (Optional): Real 26.12.1 KMD Recipe == Pattern equivalence (Oled & Lcd)
    # -------------------------------------------------------------------------
    if ($ExtractedKmdPath) {
        Invoke-TestCase 'Real 26.12.1 KMD Recipe == Pattern byte-for-byte equivalence (Oled 14/13 & Lcd 3/2)' {
            Assert-True (Test-Path -LiteralPath $ExtractedKmdPath -PathType Leaf) "ExtractedKmdPath not found: $ExtractedKmdPath"
            $rec = [IO.File]::ReadAllText($recipePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
            $dummyOut = Join-Path $tmpRoot 'real-dryrun.sys'

            foreach ($cfg in @(
                @{ Key='oled_vsr';    Sku='Oled'; NoVsr=$false; Count=14; Exp163f=7  },
                @{ Key='oled_no_vsr'; Sku='Oled'; NoVsr=$true;  Count=13; Exp163f=7  },
                @{ Key='lcd_vsr';     Sku='Lcd';  NoVsr=$false; Count=3;  Exp163f=18 },
                @{ Key='lcd_no_vsr';  Sku='Lcd';  NoVsr=$true;  Count=2;  Exp163f=18 }
            )) {
                $expSha = [string]$rec.kmd.variants.($cfg.Key).sha256
                $expCsum = [string]$rec.kmd.variants.($cfg.Key).pe_checksum
                $rRec = & $patcherPath -SourcePath $ExtractedKmdPath -OutputPath $dummyOut -RecipePath $recipePath -Mode Recipe -Sku $cfg.Sku -DisableVsrUnlock:($cfg.NoVsr) -DryRun
                $rPat = & $patcherPath -SourcePath $ExtractedKmdPath -OutputPath $dummyOut -Mode Auto -Sku $cfg.Sku -DisableVsrUnlock:($cfg.NoVsr) -DryRun

                Assert-True ($rRec.mode_used -eq 'Recipe' -and $rPat.mode_used -eq 'Pattern') "$($cfg.Key): unexpected mode"
                Assert-True ($rRec.output.sha256 -eq $expSha) "$($cfg.Key) Recipe SHA mismatch: $($rRec.output.sha256) != $expSha"
                Assert-True ($rPat.output.sha256 -eq $expSha) "$($cfg.Key) Pattern SHA mismatch: $($rPat.output.sha256) != $expSha"
                Assert-True ($rRec.output.pe_checksum -eq $expCsum -and $rPat.output.pe_checksum -eq $expCsum) "$($cfg.Key) checksum mismatch"
                Assert-True ($rRec.diff_summary.patch_site_count -eq $cfg.Count -and $rPat.diff_summary.patch_site_count -eq $cfg.Count) "$($cfg.Key) patch count mismatch"
                Assert-True ($rPat.diff_summary.body_0x163f_after -eq $cfg.Exp163f) "$($cfg.Key) post-patch 0x163F count mismatch"
                if ($cfg.Key -eq 'oled_vsr' -and $ExpectedSha256) {
                    Assert-True ($rRec.output.sha256 -eq $ExpectedSha256) "oled_vsr SHA mismatch vs -ExpectedSha256"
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
} finally {
    if (Test-Path -LiteralPath $tmpRoot) {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ("`nPatcher unit tests: {0} passed, {1} failed." -f $script:Passed, $script:Failed) -ForegroundColor $(if ($script:Failed -eq 0) { 'Green' } else { 'Red' })
if ($script:Failed -gt 0) { exit 1 }
exit 0
