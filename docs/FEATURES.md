# Unlocked Features, Ecosystem Tools & Hardware Boundaries

This document details every feature verified live on **AMD Software: Adrenalin Edition 26.12.1** (`Display2`, branch `25.10.45.35`, Store `32.0.21045.35002`) running on Steam Deck OLED (`PCI\VEN_1002&DEV_1435`, Windows 11 25H2) and supported on Steam Deck LCD (`PCI\VEN_1002&DEV_163F`), alongside complementary Windows power-user tools and assembly-verified silicon boundaries.

---

## 1. Live-Verified Driver Unlocks (`v1.1.0` "Max Unlocks")

### DirectX 12 Ultimate & Vulkan 1.4 Compute / Graphics (10 / 10 API Pass)
Verified across both 64-bit (`x64`) and 32-bit (`x86`) probes with zero WARP/software fallback:
- **Direct3D 12 Ultimate (`FL 12_2`, WDDM 3.2):** Shader Model **`6.8`**, **Raytracing Tier `1.1`**, **Mesh Shader Tier `1`**, **Variable Rate Shading (VRS) Tier `2` (`8x8`)**, **Sampler Feedback Tier `1.0`**, Native 16-bit Shader Ops (FP16/INT16), WaveOps (`32..64`, 512 lanes), FP64/Int64/AtomicInt64, Enhanced Barriers, Barycentrics, UMA (`NodeCount=1`).
- **Vulkan `1.4.315` (`198` device extensions):** `VK_KHR_ray_tracing_pipeline`, `VK_KHR_ray_query`, `VK_EXT_mesh_shader`, `VK_KHR_fragment_shading_rate`, `VK_KHR_shader_float16_int8`, `VK_KHR_shader_integer_dot_product`, `VK_EXT_shader_object`, `VK_KHR_maintenance7`/`8`, `VK_EXT_hdr_metadata`, Vulkan Video (H.264/H.265/AV1 decode + H.264/H.265 encode), and **`VK_KHR_cooperative_matrix`** (**11 live `16×16×16` subgroup configs**: `F16→F32`, `F16→F16`, `U8/S8→S32`).
  - **Local AI / LLM Win:** **`llama.cpp` compiled with `-DGGML_VULKAN=ON`** cleanly leverages Vulkan `1.4.315` + `VK_KHR_cooperative_matrix` (`16×16×16`) with unified 16 GB `--gpu-layers` offload — and now sits right alongside our newly unlocked **OpenCL 2.1 + AMD HIP 6 (`gfx1033`)** GPU compute stack below!
- **Direct3D 11 (`FL 11_1`), Direct3D 9 (`AMDXN`), and OpenGL (`4.6.0 Compat`):** All run on mutually matched `26.12.1` UMDs.

### AMD FSR 4.1 (`FSR4Lite_Int8` Native + OptiScaler Guide)
- Disassembly of `amdxcffx64.dll` (`v2.4.0.4541`) confirms **`AVffxProvider_FSR4Lite_Int8` (`FSR4L-i8`)** explicitly matches Van Gogh (`family == 0x90 && eRevId <= 0x7E`) natively (`MLSR_FSR4 = 1`).
- **Activating in Adrenalin:** Enable **AMD FSR Upscaling ("Upgrade when supported")** globally under *Gaming → Graphics* — signed FSR 3.1+ games on **both DX12 and Vulkan** automatically upgrade to AMD's handheld-tuned compact INT8 ML upscaler (<50% parameter count of Full INT8, ~5–8% faster with minimal perceptual loss).
- **Important:** Do **not** modify `KMD_InferenceScalingConfigAPU` (it is a magic sentinel `0x074D8B45` for `family 0x90`; any other value disables FSR 4.1!).
- **Using OptiScaler (`v10+`) for Older Titles or Full vs. Lite INT8 Testing:** We intentionally leave `amdxcffx64.dll` untouched and AMD-signed. For games using FSR 2.x, DLSS, or XeSS—or if you want to compare `INT8 Lite` vs. Full `INT8`—drop **OptiScaler** into single-player game directories.

### Experimental Opt-In: AMD Video Super Resolution KMD Patch (`-EnableExperimentalVsrKmd`)
- In `26.12.1`, AMD's KMD `VIDEOUPSCALE` controller factory (`0x140199F40`) blocks Van Gogh at a 6-byte `ja` (`0x00199A7E`).
- **Live Hardware Finding:** While Patch #14 unlocks KMD-side `VIDEOUPSCALE` instantiation, live `atiadlxx.dll!ADL2_MMD_Features_Caps` verification showed that `amdxx64.dll` UMD still independently masks `VideoUpScale` / `SuperResolution` bit 0 off on Van Gogh.
- Accordingly, Patch #14 is **opt-in via `-EnableExperimentalVsrKmd`** (default OFF) so default releases stay 100% focused on live-verified unlocks and zero unverified KMD edits.

### OpenCL 2.1 + AMD HIP 6 (`gfx1033`) GPU Compute & AMD AI Noise Suppression — **LIVE & UNLOCKED!**
- **Why Stock AMD Drivers Failed:** PAL already identifies Steam Deck as `Pal::AsicRevision::VanGogh` (`#41`), and AMD's bundled `amd_comgr_2.dll` (v2.9) already compiles `amdgcn-amd-amdhsa--gfx1033` natively—yet ROCclr omitted `#41` / `gfx1033` in 3 table entries across `amdocl64.dll`, `amdocl32.dll`, and `amdhip64_6.dll`.
- **Our Unlock (`src/Patch-VanGoghCompute.ps1` + `bind-sidecars`):**
  - Patches those 3 exact ROCclr table spots per DLL (ASLR-safe `.reloc` preserved; optional `-DisableComputeUnlock`), signs `amdocl.cat`, and registers OpenCL via `regamdcomp.exe` on **both Steam Deck OLED (`DEV_1435`) and LCD (`DEV_163F`)**.
  - **OpenCL 2.1 (`gfx1033`):** Verified live on hardware (`CL_DEVICE_NAME="gfx1033"`, `4` WGP / `8` CUs @ `1600 MHz`, `8646 MB`) with `amd_comgr_2.dll` v2.9 compiling and executing GPU compute kernels bit-exact!
  - **AMD HIP 6 (`amdhip64_6.dll`, `gfx1033`) + HIP-RT:** Verified live (`hipGetDeviceCount = 1`, `gcnArchName = "gfx1033"`, bit-exact `hipMalloc`/`hipMemset`/`hipMemcpy`). *(Note: full Linux desktop ROCm library ecosystems remain separate; for local LLMs on Windows, `llama.cpp` Vulkan `VK_KHR_cooperative_matrix` and DirectML remain strong companions alongside OpenCL 2.1 / HIP 6.)*
  - **AMD Dynamic Audio Noise Suppression (`amdfdans.inf`, WHQL Microsoft-signed):** Bound cleanly via `bind-sidecars` (`AMDNoiseSuppression.exe` + DirectML/ONNX `STLN_modelv2.onnx`, selectable CPU or GPU backend in Adrenalin *Audio & Video*).

### AFMF 2.1 (`AFMF = 1`) + Recommended OLED 45 → 90 Hz Tuning
- Confirmed active live (`ADL2_DriverFrameGenerationSupport_Get = 1`), with **`KMD_DirectCaptureFrameGenDwm = 1`** (borderless/windowed AFMF 2.1) enabled by default.
- **Best Steam Deck OLED Setup:**
  1. Set AFMF 2.1 to **Performance Mode** (lowers shared LPDDR5 bandwidth pressure).
  2. Pair with per-game **Radeon Chill** (`Min = 45`, `Max = 45`) on titles holding 45+ FPS to double cleanly into the OLED's **90 Hz** refresh rate.
  3. Ensure you ran `.\Invoke-DeckAmd.ps1 ui -DisablePowerSaverCap` (or `Install-UiBundle.ps1`) so Adrenalin's default `PROFILE_POWERSAVER` does not cap your 90 Hz screen to 60 FPS.

### Enhanced Sync, Adrenalin Suite, VCN3 Video, & OLED Backlight Safety
- **Enhanced Sync (`TurboSync = 1`):** Unlocked via `KMD_TurboSyncControl = 2` (bypassing Gate C6-B).
- **Adrenalin Suite:** Full **RSR (`RSR = 1`)**, **Anti-Lag** (`UMD\DXC\AllowDelag = "1"`; plus **Anti-Lag 2** in supported SDK titles), **RIS**, **Chill**, **Boost**, and **ReLive (`DVR_ReLive = 1`)**.
- **VCN3 Media Engine:** **24** D3D11 DXVA decode profiles (H.264, HEVC 8/10-bit, VP9 8/10-bit, **AV1 8/10-bit**, MPEG-2, VC-1, MJPEG) and **AMF `v1.4.37.0`** hardware H.264 (`AMFVideoEncoderVCE_AVC`) & HEVC (`AMFVideoEncoderHW_HEVC`) encoding.
- **Baked-In INF Stability & OLED Backlight Policy:** **`DalBr3SdrSupport = 2`**, `KMD_ForceScatterGather = 0`, `EnableUlps = 0`, `UMD\ShaderCache = 32,00` (Always On), `PP_GfxOffControl = 1`, `EnableVCNDPG = 1`, `DisableFBCSupport = 1`, `DalDisableHDCP = 1`.
- **Native OLED Brightness3 (`DalBr3SdrSupport = 2`) & DMUB ABM v2.4 / `DeckLux` Fix:**
  - AMD `25.10.45.xx` (`21045`) changed `DalBr3SdrSupport`'s default from `2` to `0` and omitted Van Gogh from the Per-ASIC override table, disabling WDDM Brightness3 eDP AUX nits luminance control on `VLV3003` / `ANX7530 U`.
  - Setting **`DalBr3SdrSupport = 2`** in `amddeckoled.inf` restores Valve `11002`'s exact default (`DalBrightnessDDI = 3`, `DalNitsBasedBrightness = 1`, `{db524086-ba90-4e1e-be42-894e94ecf289}\brightness` Enabled) — restoring smooth `6–496 nits` physical OLED brightness slider control and **`DeckLux`** adaptive brightness with zero KMD patch bytes!
  - In addition, `amddeckoled.inf` keeps `PP_VariBrightFeatureEnable` and `DALRULE_DISABLEVARIBRIGHTBYDEFAULT` in `DelReg` (never setting `PP_VariBrightFeatureEnable=0`, which kills Van Gogh's **DMUB ABM v2.4** hardware backlight controller). Toggle Vari-Bright **only** via Adrenalin Software Display settings if desired.

### Reversible Max-FPS Gaming Preset (`Invoke-DeckAmd.ps1 perf-profile`)
`src/Set-PerformanceProfile.ps1` applies verified, zero-risk Adrenalin + Windows 11 free FPS wins with an automatic pre-change snapshot so `-Action Reset` restores your exact prior values:

```powershell
# Inspect current vs. recommended values (no Admin required)
.\Invoke-DeckAmd.ps1 perf-profile -Action Status

# Apply Max-FPS preset (default 16x tessellation cap; use -Tessellation 8 for heavier cap or App to leave app-controlled)
.\Invoke-DeckAmd.ps1 perf-profile -Action Apply

# Revert cleanly to pre-change snapshot at any time
.\Invoke-DeckAmd.ps1 perf-profile -Action Reset
```

- **Exact `0000\UMD` `REG_BINARY` Encoding (UTF-16LE without trailing null):**
  - `TFQ = '2'` (`32 00` — Texture Filtering Quality: Performance)
  - `SurfaceFormatReplacements = '1'` (`31 00` — Surface Format Optimization: Enabled)
  - `Tessellation_OPTION = '2'` (`32 00` — Override) + `Tessellation = '16'` (`31 00 36 00`) or `'8'` (`38 00`)
  - `ShaderCache = '2'` (`32 00` — Always On), `FsrOverride = '1'` (`31 00` — FSR 3.1 → FSR 4.1 upgrade), `AntiStuttering = '1'` (`31 00`)
- **KMD & Windows 11 Tweaks:** Enables Anti-Lag (`KMD_DeLagEnabled = 1`, opt-out `-DisableAntiLag`), clears `KMD_ChillEnabled = 0` & leftover `DalLogMask_Display Connectivity` trace logging, resets stale `HKCU\Software\AMD\CN\WizardProfile` to `PROFILE_DEFAULT`, disables `GameDVR` background capture hooks (`GameDVR_Enabled = 0`, `AppCaptureEnabled = 0`), and enables Windows `Game Mode` (`AutoGameModeEnabled = 1`).
- **Backlight Safety Guarantee:** Never modifies `DalBr3SdrSupport = 2` or `PP_VariBrightFeatureEnable` (DMUB ABM v2.4 & `DeckLux` remain 100% intact).

---

## 2. High-Value Complementary Windows Ecosystem Tools

### Per-Game Single-Player Boost Helper (`Invoke-DeckAmd.ps1 game-boost`)
`src/Install-GameBoost.ps1` downloads official upstream releases on demand (zero binaries in Git), auto-detects `x64`/`x86`, backs up any overwritten files into `.deck-amd-boost-backup\`, and uninstalls cleanly in one command:

```powershell
# DX9/DX11 stutter elimination via Ph42oN/dxvk-gplasync (writes optimal dxvk.conf automatically)
.\Invoke-DeckAmd.ps1 game-boost -GameDir "C:\Games\MySinglePlayerGame" -Tool dxvk-gplasync -Action Install

# Upstream mainline DXVK (uses VK_EXT_graphics_pipeline_library on our Vulkan 1.4.315 driver)
.\Invoke-DeckAmd.ps1 game-boost -GameDir "C:\Games\MySinglePlayerGame" -Tool dxvk -Action Install

# OptiScaler v0.9.5+ (injects FSR 4.1 INT8 / FSR-FG into DLSS/XeSS/FSR2/3 titles; switch -ProxyDll winmm.dll if dxgi.dll conflicts)
.\Invoke-DeckAmd.ps1 game-boost -GameDir "C:\Games\MySinglePlayerGame" -Tool optiscaler -Action Install

# Check status or cleanly remove and restore any backed-up files
.\Invoke-DeckAmd.ps1 game-boost -GameDir "C:\Games\MySinglePlayerGame" -Action Status
.\Invoke-DeckAmd.ps1 game-boost -GameDir "C:\Games\MySinglePlayerGame" -Action Uninstall
```

- **STRICT SINGLE-PLAYER-ONLY WARNING:** `Install-GameBoost.ps1` includes a fail-closed anti-cheat guard (scanning for EasyAntiCheat, BattlEye, Vanguard, FACEIT, Ricochet, GameGuard, XignCode, nProtect, and EA Anti-Cheat) and refuses to deploy wrapper DLLs unless `-Force` is passed. **Never inject DXVK, OptiScaler, or Special K into multiplayer anti-cheat titles.**

### Windows 11 Auto Color Management (ACM) on Wide-Gamut OLED (`VLV3003`)
- Live EDID inspection confirms `VLV3003`'s primaries (`R 0.6797/0.3193`, `G 0.2373/0.7227`, `B 0.1377/0.0498`) exceed full **DCI-P3**, and Windows 11 natively reports `advancedColorSupported = True`.
- Under **Settings → System → Display → Color profile**:
  - Toggle **"Automatically manage color for apps" (ACM) ON** to clamp desktop apps and browsers to accurate sRGB (fixing neon SDR oversaturation).
  - Toggle **ACM OFF** if you prefer raw unmanaged wide-gamut OLED pop in SDR games (or install a calibrated Samsung OLED `.icc` via `colorcpl`).

### Special K (Single-Player Frame Pacing & External HDR)
- **Special K** provides elite frame pacing, latent sync, and 16-bit scRGB **HDR Retrofitting** for SDR games when docked to an external HDR monitor/TV (single-player only).

### Stability-First Undervolting (Valve Stock OLED BIOS) & SMU Tuning
- **Recommended First Step — Valve's Built-In Official BIOS Undervolt (OS-Independent & Safe):**
  1. Perform a full shutdown, then hold **Volume Up (`+`) + Power** until you hear the chime.
  2. Navigate to **Setup Utility → Advanced Settings → CPU / GPU / SoC Voltage Offset** (Valve caps offsets safely at `0` to `-50 mV`).
  3. **Stability-First Approach:** Start conservatively at **`-20 mV`** across CPU, GPU, and SoC, and test heavy games for stability before stepping to **`-30 mV`** (freeing thermal/power headroom inside the 15W envelope for higher sustained clocks!).
  4. **Hardware CMOS Reset (if unstable or no-POST):** Hold **Volume Down (`-`) + `...` (Quick Access) + Power** simultaneously until the power LED blinks or the Steam logo appears — resets offsets cleanly back to `0 mV`.
- **TDP / Clocks / Fan Control in Windows:** Use **Handheld Companion**, **Steam Deck Tools**, or **RyzenAdj** (direct SMU mailbox control).
- **Advanced BIOS OC (`Smokeless_UMAF` / `SREP`, BIOS `F7G0112`):**
  - Community-verified sweet spot (always back up BIOS first!): **TDP `18–20W`**, **GPU Clock `1800 MHz`** (up to `2000 MHz` silicon-lottery; keep APU `<85°C`), and **4 GB UMA VRAM**.
  - **Caution on LPDDR5 Overclocking (`6400 → 6800–7200 MT/s`):** Carries high risk of failed memory training requiring a physical battery disconnect / CMOS reset to recover.

---

## 3. Assembly-Verified Hardware & Platform Boundaries (Not Unlockable)

Every item below was verified via disassembly of `26.12.1` binaries and live `VLV3003` EDID/hardware probes — these are genuine silicon/firmware walls rather than missing driver tweaks:

| Feature | Why It Cannot Be Unlocked on Van Gogh (RDNA 2) | Practical Alternative |
|---|---|---|
| **HAGS (Hardware Scheduling)** | `amdkmdag.sys` MES init requires GFX IP `>= 0x0B0000` (RDNA 3+); Van Gogh (`GFX 10.3.3`) uses F32 CP and has **no MES silicon/FW**. | Keep `HwSchMode` unset/OFF (avoids RDNA 2 + AFMF stutter). |
| **Adrenalin WattMan / Overdrive8** | `PhwVanGogh_HwMgrInit` & `smu_11_5_0` wire zero OD8 callbacks; Valve's SMU 11.5 FW lacks desktop OD8 tables. | **RyzenAdj**, **Steam Deck Tools**, **Handheld Companion**, `Smokeless_UMAF`. |
| **FSR Redstone ML Frame Gen / Ray Regen / NRC** | `AVffxProvider_MLFrameGeneration` requires `family 0x98` (RDNA 4) FP8/WMMA; zero INT8 MLFI shaders exist; MLD/NRC are absent in `26.12.1`. | **AFMF 2.1** (native), in-game **FSR 3.1 FG**, or **Lossless Scaling**. |
| **RIS 2 & AFMF 3 (`afmf3dev`)** | Zero RIS 2 or AFMF 3 code exists in `Display2` `amdkmdag.sys` or `RadeonSoftware.exe` (RDNA 4 exclusive). | Standard **RIS** + **AFMF 2.1** (both live and verified). |
| **Frankenstein `26.20` UMDs** | AMD stripped `gfx1033` / Van Gogh from `26.20` `amdxn64` & `amdxx64` UMDs. | Stay on active `Display2` (`25.10.45.xx`) branch. |
| **Internal OLED 1000-nit HDR & VRR** | `VLV3003` EDID declares `8-bit`, `EOTF=0x01` (SDR only, `496 nits`), fixed refresh, and `ANX7530` MIPI-DSI bridge lacks Windows HDR DCS commands. | **External USB-C DP-Alt / HDMI 2.1 monitor or TV** supports full **FreeSync/VRR & HDR**; use Windows 11 **ACM** on internal OLED. |
| **SAM / ReBAR Toggle & SmartAccess Video** | SAM UI checks `!IsApu()`; SAV requires dual-VCN (Ryzen iGPU + Radeon dGPU). | Set **4 GB UMA Frame Buffer** in BIOS. |
| **Hardware AV1 Encode** | Van Gogh VCN 3.0 hardware supports **AV1 8/10-bit decode** only (encode requires VCN 4.0+). | **AMF H.264 / HEVC** hardware encode (verified live). |
| **AMD Video Super Resolution (VSR)** | KMD `0x00199A7E` is patchable (`-EnableExperimentalVsrKmd`), but `amdxx64.dll` UMD independently gates `ADL2_MMD_Features_Caps` bit 0 off on Van Gogh. | Opt-in `-EnableExperimentalVsrKmd` for research only; browser/player native upscaling for daily use. |
| **Placebo / Harmful Tweaks** | `PP_VariBrightFeatureEnable=0` (**breaks DMUB ABM v2.4 OLED brightness & `DeckLux`**), `DisableDMACopy`/`DisableBlockWrite` (ignored/stutter), `KMD_EnableInternalLargePage=2` (Compute Mode hurts gaming), `FlipQueueSize`/`Main3D` (obsolete vs Anti-Lag). | Leave untouched; rely on our verified INF defaults and toggle Vari-Bright only in Adrenalin UI. |
