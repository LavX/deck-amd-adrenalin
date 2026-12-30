# Technical Architecture

This document explains the binary, driver-model, and platform engineering behind **Deck AMD Adrenalin** for both the **Steam Deck OLED** (*Galileo / Sephiroth*, 6 nm Van Gogh RDNA 2 APU, `PCI\VEN_1002&DEV_1435&SUBSYS_01231002&REV_AE`) and the **Steam Deck LCD** (*Jupiter / Aerith*, 7 nm Van Gogh RDNA 2 APU, `PCI\VEN_1002&DEV_163F&SUBSYS_01231002&REV_AE`).

---

## 1. Why the `25.10.45.xx` (`Display2`) Branch — Not `26.20+` (`Display`)

Starting with AMD's split-branch Adrenalin unified Windows 11 installers (such as `whql-amd-software-adrenalin-edition-26.12.1-win11-c.exe`), AMD ships **two separate display driver packages** inside the same archive:

| Package Path | Branch | Version (26.12.1) | Target Architectures | Van Gogh (`family 0x90`) Support |
| :--- | :--- | :--- | :--- | :--- |
| `Packages\Drivers\Display\WT6A_INF\` | `26.20.31.05` | `32.0.32031.5009` | RDNA 3 / RDNA 4 | **Removed** (0 Van Gogh TTL rows in KMD; `amdxn64`/`amdxx64` stripped `gfx1033`) |
| `Packages\Drivers\Display2\WT6A_INF\` | `25.10.45.35` | `32.0.21045.35002` | RDNA 1 / RDNA 2 | **Intact** (native `family 0x90` IP/TTL/DCN3/VCN3 support for `DEV_163F`) |

Inside the RDNA 1/2 `Display2` KMD (`amdkmdag.sys`), AMD carries complete Van Gogh (`family 0x90`) hardware initialization, DCN 3.01 display, SMU/PSP firmware, and VCN 3.0 video support — keyed to `0x163F` (`REV_AE` / `REV_AF`). `src\Patch-VanGoghKmd.ps1` enforces Van Gogh TTL presence in Pattern/Auto mode for both SKUs and fails fast with `UNSUPPORTED BRANCH` if pointed at a `26.20+` KMD.

---

## 2. Surgical KMD Patches (`amdkmdag.sys`) & Dual-SKU Support

For Adrenalin **26.12.1** (`Display2/B026884`, `32.0.21045.35002`):
- **Steam Deck OLED (`-Sku Oled`, `DEV_1435`)**: applies **13 context-guarded patches by default** (`28` code/data bytes + `7` PE header bytes = `35` body bytes changed, unsigned SHA256 `2F930BA3...`; `14` patches / `41` bytes when opt-in `-EnableExperimentalVsrKmd` is passed).
- **Steam Deck LCD (`-Sku Lcd`, `DEV_163F`)**: because `26.12.1` `Display2` already matches `DEV_163F` (`REV_AE`) natively across all 11 Van Gogh tables and predicates, LCD mode applies **only 2 patches by default** (`#1 AMDGCF`, `#2 VCE SWIP-12`, unsigned SHA256 `721D7267...`; `3` patches with `-EnableExperimentalVsrKmd`) and preserves all 18 native `0x163F` sites untouched!

| # | SKUs | Section | File Offset (26.12.1) | Change | Disassembly / Structure | Engineering Purpose |
| :-: | :--- | :--- | :--- | :--- | :--- | :--- |
| 1 | OLED, LCD | `.text` | `0x00056490` | `48 89 5C 24 18` → `31 C0 C3 90 90` | `mov [rsp+0x18], rbx` → `xor eax, eax ; ret` | **AMDGCF internal verifier bypass**: returns `STATUS_SUCCESS` for locally patched / test-signed KMDs. |
| 2 | OLED, LCD | `.text` | `0x0046620B` | `74 0D` → `EB 0D` | `je +0x0D` → `jmp +0x0D` | **Legacy VCE SWIP-12 skip**: skips removed legacy VCE (`ipi_vce.c`, bit `0x100`); modern **VCN3 SWIP-13** (`ipi_vcn.c`, bit `0x200`) remains 100% intact. |
| 3 | OLED | `.text` | `0x0001A424` | `3F 16 00 00` → `35 14 00 00` | `cmp dword ptr [rdi+0x528], 0x163f` → `0x1435` | **Gate C6-A (`EvaluateScatterGatherSupport`)**: matches `DEV_1435` so scatter-gather stays OFF natively (fixes cold-boot black primary plane). |
| 4 | OLED | `.text` | `0x000DD3EF` | `3F 16 00 00` → `35 14 00 00` | `cmp edi, 0x163f` → `0x1435` | **Boot-display classifier** (`DxgkDdiExchangePreStartInfo`): classifies `DEV_1435` as Van Gogh during pre-start handoff. |
| 5 | OLED | `.text` | `0x00194A58` | `3F 16 00 00` → `35 14 00 00` | `cmp dword ptr [rdi+8], 0x163f` → `0x1435` | **Gate C6-B (`KMD_TurboSyncControl`)**: unlocks **Enhanced Sync** (`ADL2_TurboSyncSupport_Get = 1`). |
| 6 | OLED | `.text` | `0x002E918B` | `3F 16 00 00` → `35 14 00 00` | `cmp dword ptr [rsi+0x6fc], 0x163f` → `0x1435` | **Van Gogh 4 KB alignment/query fix (26.12.1+)**: extends AMD's 26.12.1 Van Gogh fix to `DEV_1435`. |
| 7 | OLED | `.text` | `0x002EBDD8` | `3F 16 00 00` → `35 14 00 00` | `cmp dword ptr [rdi+0x724], 0x163f` → `0x1435` | **Van Gogh engine/segment flag fix (26.12.1+)**: extends AMD's 26.12.1 Van Gogh fix to `DEV_1435`. |
| 8 | OLED | `.text` | `0x00503570` | `3F 16 00 00` → `35 14 00 00` | `cmp edx, 0x163f` → `0x1435` | **APU platform capability predicate**: recognizes `DEV_1435` in Van Gogh APU capability checks. |
| 9 | OLED | `.rdata` | `0x009F7CB0` | `3F 16 00 00` → `35 14 00 00` | `family=0x90, flag=1, dev=0x163F, 0xDEADCAFE, rev=0xAE` | **TTL backend row (`REV_AE`)**: binds Steam Deck OLED `REV_AE` hardware to Van Gogh TTL callbacks. |
| 10 | OLED | `.rdata` | `0x009F7D00` | `3F 16 00 00` → `35 14 00 00` | `family=0x90, flag=1, dev=0x163F, 0xDEADCAFE, rev=0xAF` | **TTL backend row (`REV_AF`)**: binds `REV_AF` TTL backend callbacks for revision completeness. |
| 11 | OLED | `.data` | `0x00C6E4F0` | `3F 16 00 00` → `35 14 00 00` | Supported PCI-ID membership array | **Outer `AddDevice` membership table**: prevents `AddDevice` rejection for `DEV_1435`. |
| 12 | OLED | `.data` | `0x00DB99F4` | `3F 16 00 00` → `35 14 00 00` | `family=0x90, dev=0x163F, ..., 0xFFFFFFFF` | **Family-`0x90` Van Gogh ASIC-caps row**: assigns Van Gogh ASIC identity and descriptors to `DEV_1435`. |
| 13 | OLED | `PAGEKMDD` | `0x01941A68` | `3F 16 00 00` → `35 14 00 00` | `0xFFFFFFFE, 0x90, 0x163F, 0xFFFFFFFE` | **`KMD_ActiveCrashRecoverySupport` table**: enables active crash recovery support for `DEV_1435`. |
| 14 | OLED, LCD *(opt-in)* | `.text` | `0x00199A7E` | `0F 87 8E 00 00 00` → `90 90 90 90 90 90` | `ja 0x14019a112` → `nop × 6` | **Experimental KMD Video Super Resolution (`VideoUpscale`) unlock (`-EnableExperimentalVsrKmd`, OFF by default)**: bypasses the APU allowlist check in `KMD_VideoUpscaleSupport` factory (`0x140199F40`) so KMD instantiates `VIDEOUPSCALE` object `0xBEBE00E9` (escape `0x06003703`). `amdxx64.dll` UMD still independently masks `ADL2_MMD_Features_Caps` (`0x06003603`) bit 0 off on Van Gogh. |

---

## 3. The 7 Non-Target `0x163F` Sites Strictly Skipped

Naive search-and-replace patchers corrupt unrelated constants that happen to contain little-endian `3F 16 00 00`. Both Recipe and Pattern modes explicitly preserve all **7 non-target sites** in `26.12.1`:

| # | Section | File Offset (26.12.1) | Why It MUST Remain Untouched |
| :-: | :--- | :--- | :--- |
| 1 | `.rdata` | `0x007B956F` | Unaligned false positive straddling IEEE-754 float `1.0f` (`00 00 80 3F`) + `16 00 00`. |
| 2–3 | `PAGED3PR` | `0x059AAE28`, `0x05BB9B00` | Direct3D profile tables — `DEV_1435` is **already natively present**. |
| 4–7 | `PAGEDCIR` | `0x05CCA184`, `0x05CD2C14`, `0x05CD2C84`, `0x05CD2E44` | Display Core (DC) hardware register offset arrays (`0, 0x163F, 0x1620, 0x161F, 0x161C`). |

Pattern mode also rejects non-`CMP` executable immediates (such as RIP-relative `lea reg, [rip+0x163F]` or `call +0x163F`) by validating x86-64 `CMP imm32` opcodes (`0x81 /7` or `0x3D`).

---

## 4. Native Feature Unlocks, OLED Brightness3 (`DalBr3SdrSupport=2`) & ABM Safety, & WHQL Sidecar Binding

### FSR 4.1 Compact/Lite INT8 (`ADL2_DriverMLSRSupport_Get = 1`)
- KMD escape `0x03007805` (`0x1401674EF..0x1401675BF`) checks exact magic sentinel `KMD_InferenceScalingConfigAPU == 0x074D8B45` for `family 0x90` (do NOT alter this key; any other value clears bit `0x15` and disables MLSR!).
- Inside `Display2\B026884\amdxcffx64.dll` (`v2.4.0.4541`, `85.7 MB`), `AVffxProvider_FSR4Lite_Int8::CanProvide` (`0x180112AC0`) explicitly matches **`family == 0x90 && eRevId <= 0x7E`**, automatically selecting AMD's handheld-optimized **Compact/Lite INT8 (`FSR4L-i8`)** model on Steam Deck.

### AFMF 2.1 (`ADL2_DriverFrameGenerationSupport_Get = 1`) & Enhanced Sync (`ADL2_TurboSyncSupport_Get = 1`)
- AFMF 2.1 (escape `0x03007805` bit `0x12`) and borderless/DWM capture (`KMD_DirectCaptureFrameGenDwm = 1`) are natively enabled for `family 0x90`.
- Enhanced Sync is unlocked by **Patch #5 (Gate C6-B)** paired with `KMD_TurboSyncControl = 2` (stripped from `DelReg`).

### OLED Brightness3 (`DalBr3SdrSupport = 2`) — Native eDP AUX Nits Backlight & `DeckLux` Fix (Zero KMD Patch Bytes)
- **Why stock `25.10.45.xx` (`21045`) disabled Windows `Brightness3` on Steam Deck OLED (`DISPLAY\VLV3003` / `ANX7530 U`)**:
  - `amdkmdag.sys`'s DAL Registry Table bulk loader (`PAGED3PC 0x1414F931A..0x1414F9368`) stores every DAL knob at `[dal + 0x4D0 + id * 0x28]`, including `DalBr3SdrSupport` (`id = 217 / 0xD9`, offset `0x26B8`), `DalBrightnessDDI` (`id = 73 / 0x49`, offset `0x1038`, default `2`), and `DalNitsBasedBrightness` (`id = 80 / 0x50`, offset `0x1150`, default `0`).
  - Between Valve's stock `32.0.11002.3007` driver and AMD's `32.0.21045.xx` branch (`26.12.1`), AMD changed the global default of **`DalBr3SdrSupport` from `2` to `0`**, and added `DalBr3SdrSupport = 1` to the 158-entry Per-ASIC DAL override table (`0x1459DA550`) only for newer APUs (`asic = 0x8..0x11`) — **omitting Van Gogh**.
  - Inside `IsBr3SdrSupported` (`PAGED3PC 0x1414C2750`, called from DAL display init at `0x14149A027`):
    - Because `VLV3003` exposes an SDR-only EDID (`Min[6] Avg[496] Max[496]`, HDR flag `[rax + 0x882] == 0`), DAL checks `DalBr3SdrSupport` (`[rdi + 0x26B8]`): `2` returns `TRUE` unconditionally (Valve `11002` behavior), `1` enables Br3 for eDP AUX/OLED panels, and `0` returns `FALSE`.
    - When `IsBr3SdrSupported` returns `FALSE`, `PAGED3PC 0x14149A04B` jumps past **both** `DalBrightnessDDI = 3` (`0x14149A05B`) and `DalNitsBasedBrightness = 1` (`0x14149A06F`), leaving `DISPLAY\VLV3003` with `{db524086-ba90-4e1e-be42-894e94ecf289}\brightness` (`DXGK_BRIGHTNESS_INTERFACE_3`, referenced by `monitor.sys` and `DisplayEnhancementService.dll`) **Disabled** and breaking physical OLED luminance modulation + `DeckLux` adaptive brightness.
- **Zero-KMD-Patch Fix (`New-DeckOledInf.ps1`)**:
  - Setting **`HKR,,DalBr3SdrSupport,%REG_DWORD%,2`** in `[ati2mtag_VanGogh_SoftwareDeviceSettings]` (stripped from `DelReg`) makes `0x1414C27D5` return `TRUE` on Van Gogh, automatically enabling **`DalBrightnessDDI = 3`** (`{db524086-ba90-4e1e-be42-894e94ecf289}\brightness` **Enabled**) and **`DalNitsBasedBrightness = 1`** (nits-based eDP AUX luminance control across `ANX7530 U`'s `6–496 nits` range) — restoring both manual Windows brightness sliders and `DeckLux` (`ACPI\PRP0001\0`) adaptive brightness with **zero KMD binary edits**.

### CRITICAL: Why `PP_VariBrightFeatureEnable=0` MUST NEVER Be Set (DMUB ABM v2.4 Backlight & `DeckLux`)
- **Do NOT set `PP_VariBrightFeatureEnable = 0` in the INF or display class registry (`0000`)!**
- Binary disassembly of `amdkmdag.sys` proves that:
  - `DALRULE_DISABLEVARIBRIGHTBYDEFAULT` has **zero occurrences** across `amdkmdag.sys`, `atiadlxx.dll`, `amdadlx64.dll`, `amdxx64.dll`, and `amdxc64.dll` (dead legacy Catalyst key).
  - `PP_VariBrightFeatureEnable` is **DAL Registry Table ID `0x15`** (`amdkmdag.sys` file offset `0x596A538`, default `1`, bulk-loaded at `PAGED3PC 0x1414F9327`, stride `0x28`). It is the low-level **DMUB ABM v2.4 hardware killswitch** — distinct from the user-preference toggle `PP_UserVariBrightEnable` (ID `0x4C`, default `1`).
  - When `PP_VariBrightFeatureEnable = 0`, `PAGED3PC 0x1414B68F5..0x1414B695D` disables ABM v2.4 hardware support on `EDP-1` (`byte [rax+0xF8] = 0`, `ADL2_Adapter_VariBright_Caps = (0, 0)`), confirmed verbatim in `atikmdag_dce_4.log`:
    - Default (working brightness): `[Varibright_State] [EDP-1] - Supported: True - ABM Version: 0x24`
    - With `PP_VariBrightFeatureEnable=0` (broken brightness): `[Varibright_State] [EDP-1] - Supported: False`
  - On Steam Deck OLED (`DISPLAY\VLV3003` behind the `ANX7530 U` eDP-to-MIPI bridge), DMUB ABM v2.4 drives physical panel backlight modulation (`dmub_abm_*`). Disabling it silently breaks **Windows display brightness sliders and `DeckLux` (`ACPI\PRP0001\0`)** even though `WmiMonitorBrightness` and `DeckLux` still appear healthy to Windows.
- `New-DeckOledInf.ps1` therefore explicitly **deletes** `PP_VariBrightFeatureEnable` and `DALRULE_DISABLEVARIBRIGHTBYDEFAULT` via `DelReg` on install/upgrade (cleaning up any stale keys from earlier builds) and keeps safe stability policy: `DalBr3SdrSupport = 2`, `KMD_EnableTtl = 1`, `KMD_ForceScatterGather = 0`, `PP_GfxOffControl = 1`, `DalDisableHDCP = 1`, `DisableFBCSupport = 1`, `EnableVCNDPG = 1`, `EnableswVcnFwLoading = 0`, `EnableUlps = 0`, `UMD\ShaderCache = 32,00`, `UMD\DXC\AllowDelag = "1"`.

### Experimental Opt-In: KMD Video Super Resolution (`VideoUpscale`, Patch #14) & UMD Cap Boundary
- **Patch #14 (`0x00199A7E`, opt-in via `-EnableExperimentalVsrKmd`, OFF by default)** bypasses the APU allowlist jump in `KMD_VideoUpscaleSupport` factory (`0x140199F40`), allowing KMD to instantiate object `0xBEBE00E9` (`VIDEOUPSCALE`, D3DKMTEscape `0x06003703`, used by `ADL2_MMD_FeatureValuesX2_Set` and `amdxx64.dll @ 0xB1C2F`) when `KMD_VideoUpscaleSupport == 1` (`RVA 0x7CA7D8`).
- **Why it is opt-in (verified live on booted Steam Deck OLED)**: `amdadlx64.dll` (`AVVideoUpscaleImpl::UpdateState` @ `0x180097BE0`) and `src\probes\Probe-Adl2.ps1` query `atiadlxx.dll!ADL2_MMD_Features_Caps` (`0x180106818`), which issues D3D11/UMD escape **`0x06003603`** against the 23-entry MMD feature table in **`amdxx64.dll`** (`0xFDE690..0xFDE950`, stride `0x5C`). On Van Gogh, `amdxx64.dll` independently keeps `"VideoUpScale"` (`0xFDE930`) and `"SuperResolution"` (`0xFDE950`) at `iCapFlags = 0x10` (`bit 0 = 0`), so Adrenalin UI / ADLX still reports `VideoUpScale_VSR = 0` even with KMD Patch #14 active. Patch #14 therefore stays **opt-in** until/unless a matching UMD capability path is desired (which would break unmodified AMD Authenticode on `amdxx64.dll`). *(Note: `ADL2_DriverUpscaleSupport_Get` — escape `0x03007805` — is Radeon Super Resolution / RSR, not Video Upscale.)*

### OpenCL 2.1 & AMD HIP 6 (`gfx1033`) ROCclr Unlock (`Patch-VanGoghCompute.ps1`)
- **Why stock `26.12.1` `amdocl.inf` returned `CL_DEVICE_NOT_FOUND` (`-1`) and `hipErrorNoDevice` (`100`) on Steam Deck**:
  - The lone `0x163F` dword in `amdocl64.dll` (`0x00623DD4`), `amdocl32.dll` (`0x0059AD20`), and `amdhip64_6.dll` (`0x00956884`) is **only** PAL's offline `NullGpuInfoTable` (looked up by `"VANGOGH"` string) — NOT live GPU matching.
  - PAL inside all three DLLs **already classifies** live Steam Deck OLED (`DEV_1435`) and LCD (`DEV_163F`) as **`Pal::AsicRevision::VanGogh` (`#41` / `0x29`)**, and `amd_comgr_2.dll` (`v2.9`) **already compiles `amdgcn-amd-amdhsa--gfx1033`**.
  - ROCclr rejects `#41` / `gfx1033` at **3 identical table spots** across `amdocl64.dll`, `amdocl32.dll`, and `amdhip64_6.dll` (9 context-guarded sites total, verified on both OLED and LCD):
    1. **`PalAsicMap` (`SupportedDevices`, 36 entries)**: omits `palRev = 41` (jumps `gfx1034 = 39` → `gfx1035 = 47`), causing `paldevice.cpp:938: Unsupported PAL device with ASIC revision #41`. Repurposing unused GCN 3 entry `[0]` (`Carrizo`, `gfx801`, `palRev = 14`) to `gfx(10, 3, 3), gfxIp = 9, name = "gfx1033", palRev = 41` resolves all 4 linear-scan lookups. The `+0x10` string pointer slot carries a native PE base relocation (`IMAGE_REL_BASED_DIR64` on x64 / `HIGHLOW` on x86), so pointing it at the in-image `"gfx1033"` string VA is **100% ASLR-safe**.
    2. **`amd::Isa[gfx1033].runtimePalSupported`**: `gfx1033` already exists in the `amd::Isa` table, with only its `runtimePalSupported` flag (`+0x11` x64 / `+0x09` x86) set to `0x00` (all other `gfx103x` entries are `0x01`). Flipping `00 → 01` passes `pal::Device::init`.
    3. **`pal::Settings::create` switch table** (`rev - 6`): slot `41 - 6 = 0x23` routes to `case 7` (`default: return false`), while every other `gfx103x` (`36, 37, 38, 39, 47, 52`) routes to `case 5`. Flipping `07 → 05` unlocks full PAL settings creation.
- **Authenticode & Signing**: Neither `OpenCL.dll` (`amd_opencl64/32.dll`) nor `amdhip64_6.dll` nor `regamdcomp.exe` calls `WinVerifyTrust`. `Patch-VanGoghCompute.ps1` strips stale AMD certs, recomputes PE32+/PE32 checksums, and `Build-Package.ps1` regenerates & signs `Display\amdocl\amdocl.cat` with the user's per-machine cert (and bumps `amdocl.inf` `DriverVer` by `+1` day so PnP strictly outranks stock WHQL `amdocl.inf`).
- **Live Verification on Steam Deck OLED (`DEV_1435`)**: Unlocked `OpenCL 2.0 AMD-APP (3652.0)` (`gfx1033`, 4 WGP / 8 CUs, 1600 MHz, 8646 MB, bit-exact `clBuildProgram` + `vadd(1024)` GPU kernel execution) AND `AMD HIP 6` (`hipGetDeviceCount = 1`, `gcnArchName = gfx1033`, bit-exact `hipMalloc`/`hipMemset`/`hipMemcpy`).

### WHQL Sidecar Binding (`Sync-Sidecars.ps1`: OpenCL + HIP 6 + AMD AI Noise Suppression)
- Staging sidecar INFs (`amdocl.inf`, `amdfdans.inf`, `amdwin.inf`, `amdfendr.inf`, `amdxe.inf`) via `pnputil /add-driver` alone can leave `SWC\AMDOCL*` pinned to an older Valve INF (leaving `OpenCL.dll` at `CL_PLATFORM_NOT_FOUND_KHR -1001`) and `SWC\AMDFDANS*` on Windows inbox `c_swcomponent.inf`.
- Running `Invoke-DeckAmd.ps1 bind-sidecars` post-boot binds the staged `26.12.1` sidecars (including the locally signed `amdocl.inf` with unlocked `gfx1033` OpenCL 2.1 + HIP 6, plus unmodified Microsoft WHQL-signed `amdfdans.inf`, `amdwin.inf`, `amdfendr.inf`, and `amdxe.inf`) directly onto the live `SWD\DRIVERENUM\AMD*` software components.

---

## 5. PE Hygiene, Per-Machine Signing, & Deferred Cold-Shutdown Install

1. **PE Hygiene**: `Patch-VanGoghKmd.ps1` zeroes PE Optional Header `DataDirectory[4]`, truncates trailing stale AMD Authenticode bytes (`102,770,840 B → 102,740,992 B`), and recomputes & cross-checks PE `CheckSum` against `imagehlp.dll!CheckSumMappedFile`.
2. **Per-Machine Local Test Signing**: Each user's Deck generates its own local `CN=Deck AMD Adrenalin Local Test Signing` cert (no shared private key). Only `amdkmdag.sys` / `amddeckoled.cat` (`amddecklcd.cat`) and the 3 ROCclr compute DLLs (`amdocl64.dll`, `amdocl32.dll`, `amdhip64_6.dll`) / `amdocl.cat` are locally signed; all 131 display UMDs and the 4 other Microsoft-signed sidecars (`amdfdans.inf`, `amdwin.inf`, `amdfendr.inf`, `amdxe.inf`) remain byte-identical with their original vendor signatures intact.
3. **Why `DIIRFLAG_INSTALL_AS_SET` + Full Cold Shutdown**: Deferred set staging avoids tearing down the live `ANX7530` eDP link mid-install, and a full power-off (`shutdown /s /t 0`) resets Van Gogh SMU/PSP hardware state (preventing warm-reboot Code 43). Recovery is always explicit and manual via Safe Mode (`Invoke-DeckAmd.ps1 rollback`) — zero automatic rollback timers.

---

## 6. Assembly-Verified Hardware Boundaries (Not Unlockable in Software)

| Feature | Root Cause Proven in Binary / Hardware Audit |
| :--- | :--- |
| **HAGS (`HardwareScheduling` / MES)** | `amdkmdag.sys` MES init (`0x1404CC580`) & `IsMesSupported_1` (`0x14146EAB8`) require GFX IP `>= 0x0B0000` (RDNA 3+ RS64 MES). Van Gogh (`GFX 10.3.3` / `0x0A0303`) uses F32 CP and has no MES hardware or firmware. |
| **WattMan / Overdrive8 (`ADL2_Overdrive_Caps`)** | `PhwVanGogh_HwMgrInit` (`0x1413686A1`) & `smu_11_5_0` (`0x141435BC8`) wire zero Overdrive8 callbacks; Valve's SMU 11.5 firmware omits desktop OD8 tables. Use RyzenAdj / Handheld Companion / Steam Deck Tools / Smokeless_UMAF. |
| **FSR Redstone ML FrameGen / Ray Regen / NRC** | `AVffxProvider_MLFrameGeneration` (`0x1800E6E00`) & `SwapChain` (`0x1800EED10`) require RDNA 4 (`family 0x98`) FP8/WMMA; zero INT8 MLFI shaders exist; MLD/NRC have 0 vtables in `26.12.1`. |
| **RIS 2 & AFMF 3** | Zero `ris2` / `afmf3` code exists in `Display2` (`25.10`) KMD or `RadeonSoftware.exe`; both are RDNA 4 / `26.20+` exclusives. Standard **RIS 1** and **AFMF 2.1** work natively. |
| **Frankenstein `26.20` UMDs on `25.10` KMD** | `26.20` (`Display/B026907`) stripped `gfx1033`/Van Gogh from `amdxn64.dll` and `amdxx64.dll`; mixing branches is unviable. |
| **Internal OLED 1000-nit HDR10 / VRR** | Live `VLV3003` EDID declares `8-bit`, `EOTF=0x01` (SDR only, `496 nits`), and fixed 90 Hz TCON; no Windows driver sends Linux MIPI-DCS 1000-nit HDR commands over `ANX7530`. Windows 11 **ACM** works natively on internal OLED; HDR10 + FreeSync work on external USB-C DP-Alt displays. |
