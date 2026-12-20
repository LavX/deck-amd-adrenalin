# Technical Architecture

This document explains the binary, driver-model, and platform engineering behind **Deck AMD Adrenalin** for the **Steam Deck OLED** (*Galileo / Sephiroth*, 6 nm Van Gogh RDNA 2 APU, `PCI\VEN_1002&DEV_1435&SUBSYS_01231002&REV_AE`).

---

## 1. Why the `25.10.45.xx` (`Display2`) Branch — Not `26.20+` (`Display`)

Starting with AMD's split-branch Adrenalin unified Windows 11 installers (such as `whql-amd-software-adrenalin-edition-26.12.1-win11-c.exe`), AMD ships **two separate display driver packages** inside the same archive:

| Package Path | Branch | Version (26.12.1) | Target Architectures | Van Gogh (`family 0x90`) Support |
| :--- | :--- | :--- | :--- | :--- |
| `Packages\Drivers\Display\WT6A_INF\` | `26.20.31.05` | `32.0.32031.5009` | RDNA 3 / RDNA 4 | **Removed** (0 Van Gogh TTL backend rows) |
| `Packages\Drivers\Display2\WT6A_INF\` | `25.10.45.35` | `32.0.21045.35002` | RDNA 1 / RDNA 2 | **Intact** (native `family 0x90` IP/TTL/DCN3/VCN3 support for `DEV_163F`) |

Desktop and laptop Van Gogh silicon uses PCI Device ID **`0x163F`** (`REV_AE` / `REV_AF`), while the Steam Deck OLED uses the custom 6 nm Sephiroth Device ID **`0x1435` (`REV_AE`)**.

Inside the RDNA 1/2 `Display2` KMD (`amdkmdag.sys`), AMD already carries complete Van Gogh (`family 0x90`) hardware initialization, DCN 3.01 display, SMU/PSP firmware, and VCN 3.0 video support — keyed to `0x163F`. By contrast, the RDNA 3/4 `Display` KMD omits Van Gogh's `.rdata` TTL backend rows entirely. `src\Patch-VanGoghKmd.ps1` enforces this boundary in Pattern/Auto mode and fails fast with `UNSUPPORTED BRANCH` if pointed at a `26.20+` KMD.

---

## 2. The 13 Surgical KMD Patches (`amdkmdag.sys`)

For Adrenalin **26.12.1** (`Display2/B026884`, `32.0.21045.35002`), the patcher applies exactly **13 context-guarded mutations** (**28 code/data bytes** + **7 PE header bytes** = **35 body bytes changed**, plus clean stripping of the trailing 29,848-byte stale AMD Authenticode certificate table):

| # | Section | File Offset (26.12.1) | Change | Disassembly / Structure | Engineering Purpose |
| :-: | :--- | :--- | :--- | :--- | :--- |
| 1 | `.text` | `0x00056490` | `48 89 5C 24 18` → `31 C0 C3 90 90` | `mov [rsp+0x18], rbx` → `xor eax, eax ; ret` | **AMDGCF internal verifier bypass**: returns `STATUS_SUCCESS` when the KMD is locally patched and test-signed. |
| 2 | `.text` | `0x0046620B` | `74 0D` → `EB 0D` | `je +0x0D` → `jmp +0x0D` | **Legacy VCE SWIP-12 skip**: defensively skips removed legacy VCE (`ipi_vce.c`, bit `0x100`) registration; modern **VCN3 SWIP-13** (`ipi_vcn.c`, bit `0x200`) immediately follows and remains 100% intact. |
| 3 | `.text` | `0x0001A424` | `3F 16 00 00` → `35 14 00 00` | `cmp dword ptr [rdi+0x528], 0x163f` → `0x1435` | **Gate C6-A (`EvaluateScatterGatherSupport`)**: matches `DEV_1435` to Van Gogh's native scatter-gather exclusion so scatter-gather stays OFF natively (eliminates cold-boot black primary plane). |
| 4 | `.text` | `0x000DD3EF` | `3F 16 00 00` → `35 14 00 00` | `cmp edi, 0x163f` → `0x1435` | **Boot-display classifier** (`DxgkDdiExchangePreStartInfo`): classifies `DEV_1435` as Van Gogh during pre-start display handoff. |
| 5 | `.text` | `0x00194A58` | `3F 16 00 00` → `35 14 00 00` | `cmp dword ptr [rdi+8], 0x163f` → `0x1435` | **Gate C6-B (`KMD_TurboSyncControl`)**: unlocks **Enhanced Sync** (`ADL2_TurboSyncSupport_Get = 1`) on `DEV_1435`. |
| 6 | `.text` | `0x002E918B` | `3F 16 00 00` → `35 14 00 00` | `cmp dword ptr [rsi+0x6fc], 0x163f` → `0x1435` | **Van Gogh 4 KB alignment/query fix (26.12.1+)**: extends AMD's new 26.12.1 Van Gogh `[rsi+0x6fc]` path to `DEV_1435`. |
| 7 | `.text` | `0x002EBDD8` | `3F 16 00 00` → `35 14 00 00` | `cmp dword ptr [rdi+0x724], 0x163f` → `0x1435` | **Van Gogh engine/segment flag fix (26.12.1+)**: extends AMD's new 26.12.1 Van Gogh `[rdi+0x724]` path to `DEV_1435`. |
| 8 | `.text` | `0x00503570` | `3F 16 00 00` → `35 14 00 00` | `cmp edx, 0x163f` → `0x1435` | **APU platform capability predicate**: recognizes `DEV_1435` in Van Gogh APU capability checks. |
| 9 | `.rdata` | `0x009F7CB0` | `3F 16 00 00` → `35 14 00 00` | `family=0x90, flag=1, dev=0x163F, 0xDEADCAFE, rev=0xAE` | **TTL backend row (`REV_AE`)**: binds Steam Deck OLED's `REV_AE` hardware to Van Gogh's native TTL backend callbacks. |
| 10 | `.rdata` | `0x009F7D00` | `3F 16 00 00` → `35 14 00 00` | `family=0x90, flag=1, dev=0x163F, 0xDEADCAFE, rev=0xAF` | **TTL backend row (`REV_AF`)**: binds `REV_AF` TTL backend callbacks for revision completeness. |
| 11 | `.data` | `0x00C6E4F0` | `3F 16 00 00` → `35 14 00 00` | Supported PCI-ID membership array | **Outer `AddDevice` membership table**: prevents `AddDevice` rejection for `DEV_1435`. |
| 12 | `.data` | `0x00DB99F4` | `3F 16 00 00` → `35 14 00 00` | `family=0x90, dev=0x163F, ..., 0xFFFFFFFF` | **Family-`0x90` Van Gogh ASIC-caps row**: assigns Van Gogh ASIC identity and relocated HW descriptors to `DEV_1435`. |
| 13 | `PAGEKMDD` | `0x01941A68` | `3F 16 00 00` → `35 14 00 00` | `0xFFFFFFFE, 0x90, 0x163F, 0xFFFFFFFE` | **`KMD_ActiveCrashRecoverySupport` table**: enables active crash recovery support for `DEV_1435`. |

---

## 3. The 7 Non-Target `0x163F` Sites Strictly Skipped

Naive search-and-replace patchers corrupt unrelated constants that happen to contain the little-endian bytes `3F 16 00 00`. Both Recipe mode and Pattern mode explicitly preserve all **7 non-target sites** in `26.12.1` (leaving PE-body `0x163F` count at `18 → 7` and `0x1435` at `25 → 36`):

| # | Section | File Offset (26.12.1) | Why It MUST Remain Untouched |
| :-: | :--- | :--- | :--- |
| 1 | `.rdata` | `0x007B956F` | Unaligned false positive straddling IEEE-754 float `1.0f` (`00 00 80 3F`) followed by `16 00 00`. |
| 2 | `PAGED3PR` | `0x059AAE28` | Direct3D profile table #1 — `DEV_1435` is **already natively present** in this table. |
| 3 | `PAGED3PR` | `0x05BB9B00` | Direct3D profile table #2 — `DEV_1435` is **already natively present** in this table. |
| 4–7 | `PAGEDCIR` | `0x05CCA184`, `0x05CD2C14`, `0x05CD2C84`, `0x05CD2E44` | Display Core (DC) hardware register offset arrays (`0x00000000, 0x0000163F, 0x00001620, 0x0000161F, 0x0000161C`). Corrupting these breaks display register addressing. |

Pattern mode additionally rejects non-`CMP` executable immediates (such as RIP-relative `lea reg, [rip + 0x163F]` or `call +0x163F`) by verifying x86-64 `CMP imm32` opcode prefixes (`0x81 /7` or `0x3D`).

---

## 4. PE Hygiene & Test-Signing Pipeline

1. **Authenticode stripping**: Modifying any byte invalidates AMD's original Authenticode signature. Before test-signing, `Patch-VanGoghKmd.ps1` zeroes PE Optional Header `DataDirectory[4]` (Security Directory VA and Size) and truncates the trailing stale certificate blob cleanly (`102,770,840 B → 102,740,992 B` on `26.12.1`).
2. **PE CheckSum recomputation**: The PE Optional Header `CheckSum` is recomputed in pure C# and cross-checked against `imagehlp.dll!CheckSumMappedFile` (`0x0620F951 → 0x062032F0` on `26.12.1`), which Windows kernel loader (`ntoskrnl`) requires for `.sys` drivers.
3. **Per-machine local test signing**: Each user's machine generates its own local self-signed code-signing certificate (`CN=Deck AMD Adrenalin Local Test Signing`) — no private key is ever shared or committed to the repository. Only `amdkmdag.sys` and the generated `amddeckoled.cat` are signed with this local certificate; all 131 AMD UMD binaries and all 5 Microsoft-signed sidecars (`amdfdans`, `amdfendr`, `amdocl`, `amdwin`, `amdxe`) remain **100% byte-identical and unmodified** with their original AMD/Microsoft signatures intact.

---

## 5. Native Feature Unlocks in 26.12.1

### FSR 4.1 INT8 MLSR (`ADL2_DriverMLSRSupport_Get = 1`)
- In `26.12.1`, AMD queries driver capabilities via KMD escape `0x03007805` (capability bit `0x15` = `0x200000` for MLSR).
- The KMD evaluates `KMD_InferenceScalingConfigAPU` (default `0x074D8B45`) for `family 0x90` (Van Gogh) and enables MLSR natively without requiring a hacky registry override.
- `Display2/B026884/amdxcffx64.dll` (`v2.4.0.4541`, `85.7 MB`) ships AMD's RDNA 2 INT8 shader models (`AVffxProvider_FSR4Lite_Int8` / `AVffxProvider_FSR4_Int8_Navi2`), matching the RDNA 3/4 DLL byte-for-byte.

### AFMF 2.1 (`ADL2_DriverFrameGenerationSupport_Get = 1`)
- Queried via KMD escape `0x03007805` bit `0x12` (`0x40000`), evaluated natively for Van Gogh (`family 0x90`) at default `KMD_DirectCaptureFrameGenRatio`.

### Enhanced Sync (`ADL2_TurboSyncSupport_Get = 1`)
- Unlocked by **Patch #5 (Gate C6-B)** paired with `KMD_TurboSyncControl = 2` in `amddeckoled.inf` (and removing `KMD_TurboSyncControl` from the INF's `DelReg` list so Windows does not delete it on install).

### Stability & Performance Registry Policy (`amddeckoled.inf`)
- `KMD_EnableTtl = 1` — enables Van Gogh TTL backend callbacks (Patches #9–#10).
- `KMD_ForceScatterGather = 0` — defense-in-depth alongside Patch #3 (Gate C6-A) to prevent cold-boot black primary plane on Steam Deck OLED's MIPI-to-eDP bridge (`ANX7530`).
- `PP_GfxOffControl = 1`, `EnableVCNDPG = 1`, `EnableswVcnFwLoading = 0` — preserves Deck APU power gating and hardware VCN3 firmware loading.
- `DalDisableHDCP = 1`, `DisableFBCSupport = 1` — prevents OLED panel link/framebuffer-compression artifacts.
- `EnableUlps = 0` — prevents ultra-low-power state transition stutters.
- `UMD\ShaderCache = 32,00` (Always On) & `UMD\DXC\AllowDelag = "1"` — reduces shader-compilation hitching and enables Anti-Lag.

---

## 6. Why `DIIRFLAG_INSTALL_AS_SET` + Full Cold Shutdown Are Required

1. **Deferred set installation (`DiInstallDriverW` with `DIIRFLAG_INSTALL_AS_SET` = `0x40`)**: Hot-swapping an active AMD GPU KMD on the Steam Deck OLED while the `ANX7530` eDP panel is live can leave the display controller or PSP/SMU firmware in a mismatched state. Installing as a deferred set stages `amddeckoled.inf` and all 5 sidecars cleanly into the Windows DriverStore without tearing down the live display session.
2. **Full cold shutdown (`shutdown /s /t 0`, not Restart)**: A warm Windows reboot does **not** fully power-cycle the Steam Deck's SMU/PSP/APU rails. Booting a different AMD KMD branch across a warm reboot commonly triggers **Code 43** or a black primary plane on `DEV_1435`. A full power-off resets SMU/PSP state cleanly so the new `amdkmdag.sys` initializes from a clean hardware reset.
3. **Zero automatic rollback timers**: This toolkit intentionally never installs boot-time rollback scripts or dead-man timers. Recovery is always explicit and manual via Windows Safe Mode (`Invoke-DeckAmd.ps1 rollback`).
