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

## 2. The 14 Surgical KMD Patches (`amdkmdag.sys`) & Dual-SKU Support

For Adrenalin **26.12.1** (`Display2/B026884`, `32.0.21045.35002`):
- **Steam Deck OLED (`-Sku Oled`, `DEV_1435`)**: applies all **14 context-guarded patches** (`34` code/data bytes + `7` PE header bytes = `41` body bytes changed; `13` patches / `35` bytes with `-DisableVsrUnlock`).
- **Steam Deck LCD (`-Sku Lcd`, `DEV_163F`)**: because `26.12.1` `Display2` already matches `DEV_163F` (`REV_AE`) natively across all 11 Van Gogh tables and predicates, LCD mode applies **only 3 patches** (`#1 AMDGCF`, `#2 VCE SWIP-12`, `#14 VSR unlock`; `2` patches with `-DisableVsrUnlock`) and preserves all 18 native `0x163F` sites untouched!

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
| 14 | OLED, LCD | `.text` | `0x00199A7E` | `0F 87 8E 00 00 00` → `90 90 90 90 90 90` | `ja 0x14019a112` → `nop × 6` | **AMD Video Super Resolution (`VideoUpscale`) unlock**: bypasses the APU allowlist check in `KMD_VideoUpscaleSupport` factory (`0x140199F40`), which already allows RDNA 2 dGPUs (`0x8F`) and RDNA 2 APUs (`DEV_1900`/`DEV_1901`) but omitted Van Gogh (`0x90`). Optional via `-DisableVsrUnlock`. |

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

## 4. Native Feature Unlocks, Vari-Bright Auto-Off, & WHQL Sidecar Binding

### FSR 4.1 Compact/Lite INT8 (`ADL2_DriverMLSRSupport_Get = 1`)
- KMD escape `0x03007805` (`0x1401674EF..0x1401675BF`) checks exact magic sentinel `KMD_InferenceScalingConfigAPU == 0x074D8B45` for `family 0x90` (do NOT alter this key; any other value clears bit `0x15` and disables MLSR!).
- Inside `Display2\B026884\amdxcffx64.dll` (`v2.4.0.4541`, `85.7 MB`), `AVffxProvider_FSR4Lite_Int8::CanProvide` (`0x180112AC0`) explicitly matches **`family == 0x90 && eRevId <= 0x7E`**, automatically selecting AMD's handheld-optimized **Compact/Lite INT8 (`FSR4L-i8`)** model on Steam Deck.

### AFMF 2.1 (`ADL2_DriverFrameGenerationSupport_Get = 1`) & Enhanced Sync (`ADL2_TurboSyncSupport_Get = 1`)
- AFMF 2.1 (escape `0x03007805` bit `0x12`) and borderless/DWM capture (`KMD_DirectCaptureFrameGenDwm = 1`) are natively enabled for `family 0x90`.
- Enhanced Sync is unlocked by **Patch #5 (Gate C6-B)** paired with `KMD_TurboSyncControl = 2` (stripped from `DelReg`).

### Vari-Bright Default-Off & Stability Registry Policy (`New-DeckOledInf.ps1`)
- `PP_VariBrightFeatureEnable = 0` & `DALRULE_DISABLEVARIBRIGHTBYDEFAULT = 1` (stripped from `DelReg`) — prevents AMD Vari-Bright from washing out OLED gamma/contrast on battery, even on driver-only prepatched installs.
- `KMD_EnableTtl = 1`, `KMD_ForceScatterGather = 0`, `PP_GfxOffControl = 1`, `DalDisableHDCP = 1`, `DisableFBCSupport = 1`, `EnableVCNDPG = 1`, `EnableswVcnFwLoading = 0`, `EnableUlps = 0`, `UMD\ShaderCache = 32,00`, `UMD\DXC\AllowDelag = "1"`.

### WHQL Sidecar Binding (`Sync-Sidecars.ps1`: OpenCL + HIP 6 + AMD AI Noise Suppression)
- Staging Microsoft WHQL-signed sidecars (`amdocl.inf`, `amdfdans.inf`, `amdwin.inf`, `amdfendr.inf`, `amdxe.inf`) via `pnputil /add-driver` alone can leave `SWC\AMDOCL*` pinned to an older Valve INF (leaving `OpenCL.dll` at `CL_PLATFORM_NOT_FOUND_KHR -1001`) and `SWC\AMDFDANS*` on Windows inbox `c_swcomponent.inf`.
- Running `Invoke-DeckAmd.ps1 bind-sidecars` post-boot binds the staged `26.12.1` Microsoft WHQL sidecars directly onto the live `SWD\DRIVERENUM\AMD*` software components and registers the OpenCL ICD — unlocking live **OpenCL**, **HIP 6 (`amdhip64_6.dll`)**, **HIP-RT**, and **AMD Dynamic Audio Noise Suppression** (`DirectML` + `ONNX`) with 100% unmodified Microsoft-signed binaries.

---

## 5. PE Hygiene, Per-Machine Signing, & Deferred Cold-Shutdown Install

1. **PE Hygiene**: `Patch-VanGoghKmd.ps1` zeroes PE Optional Header `DataDirectory[4]`, truncates trailing stale AMD Authenticode bytes (`102,770,840 B → 102,740,992 B`), and recomputes & cross-checks PE `CheckSum` against `imagehlp.dll!CheckSumMappedFile`.
2. **Per-Machine Local Test Signing**: Each user's Deck generates its own local `CN=Deck AMD Adrenalin Local Test Signing` cert (no shared private key). Only `amdkmdag.sys` and `amddeckoled.cat` / `amddecklcd.cat` are locally signed; all 131 AMD UMDs and all 5 Microsoft-signed sidecars remain byte-identical with their original vendor signatures intact.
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
