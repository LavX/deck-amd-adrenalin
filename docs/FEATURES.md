# Unlocked Features & Hardware Limits (Steam Deck OLED `DEV_1435`)

This document details every feature verified on **AMD Software: Adrenalin Edition 26.12.1** (`Display2`, branch `25.10.45.35`, Store `32.0.21045.35002`) running on Steam Deck OLED (`PCI\VEN_1002&DEV_1435`, Windows 11 25H2), alongside genuine silicon and platform boundaries so you know exactly what to expect.

---

## Verified Working Features (`26.12.1` Live Attestation)

### 1. Graphics APIs (10 / 10 Hardware Pass, Zero WARP Fallback)
Verified across both 64-bit (`x64`) and 32-bit (`x86`) probes:
- **Direct3D 12:** Feature Level **`12_2`** on **WDDM 3.2** (`NodeCount=1`) — up from Valve stock WDDM 2.0 / FL `12_0`.
- **Direct3D 11:** Feature Level **`11_1`** with modern `26.12.1` DXNAVI UMDs.
- **Direct3D 9:** Full hardware acceleration via matching `26.12.1` `atidx9loader` + `AMDXN` (no hybrid KMD/UMD ABI mismatch).
- **Vulkan:** **API `1.4.315`** (`VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU`).
- **OpenGL:** **OpenGL `4.6.0 Compatibility Profile`** (`26.12.1.261204`).

### 2. AMD FSR 4.1 (INT8 MLSR — `MLSR_FSR4 = 1`)
- Introduced to RDNA 2 in Adrenalin `26.10.1` and shipped in `26.12.1`, AMD's **INT8 machine-learning upscaling model** (including a lightweight APU variant via `KMD_InferenceScalingConfigAPU`) is natively unlocked on `DEV_1435` once the `26.12.1` `Display2` KMD + `amdxcffx64.dll` stack is active.
- Works natively in DX12 / Vulkan 1.2+ titles supporting FSR 4.1 / FSR SDK 2.4+, and can also be leveraged in older FSR 2/3/DLSS/XeSS titles via community tools such as OptiScaler.

### 3. AMD Fluid Motion Frames 2.1 (`AFMF = 1`)
- Confirmed supported live via `atiadlxx.dll!ADL2_DriverFrameGenerationSupport_Get` (`AFMF = 1`).
- Supports DirectX 11, DirectX 12, Vulkan, and OpenGL in fullscreen and borderless fullscreen modes.
- **Recommended Steam Deck OLED Tuning (45 → 90 Hz):**
  1. Set **AFMF 2.1 Search Mode / Performance Mode** to **Performance** (reduces frame-generation GPU/memory bandwidth overhead on Van Gogh's shared LPDDR5).
  2. Enable **Radeon Chill** with **Min FPS = 45** and **Max FPS = 45** on games that comfortably hold 45+ FPS.
  3. AFMF 2.1 doubles a locked 45 FPS cleanly into the OLED's **90 Hz** refresh rate with steady frame pacing and lower power draw than uncapped rendering.
  4. Make sure you ran `.\Invoke-DeckAmd.ps1 ui -DisablePowerSaverCap` so Adrenalin's `PROFILE_POWERSAVER` does not silently cap your 90 Hz display to 60 FPS.

### 4. Enhanced Sync / TurboSync (`TurboSync_EnhancedSync = 1`)
- Stock `25.10.45.xx` gates TurboSync on `DEV_163F` (Gate C6-B). `amddeckoled.inf` sets `KMD_TurboSyncControl=2` (and removes it from `DelReg`), cleanly unlocking Enhanced Sync on `DEV_1435` without extra KMD code patches.

### 5. Full Adrenalin Software Suite
- **Radeon Super Resolution (`RSR = 1`):** Driver-level spatial upscaling for games lacking native FSR.
- **Radeon Anti-Lag (`UMD\DXC\AllowDelag = "1"`):** Reduces CPU-to-GPU queue latency (and **Anti-Lag 2** works per-game in titles integrating the Anti-Lag 2 SDK).
- **Radeon Image Sharpening (RIS), Radeon Chill, Radeon Boost, and AMD Record & Stream (`DVR_ReLive = 1`)** are all active.

### 6. VCN3 Hardware Video Encode & Decode
- **Decode (D3D11 DXVA):** **24** hardware decode profiles enumerated — including **H.264**, **HEVC Main / Main10**, **VP9 8-bit / 10-bit**, **AV1 8-bit / 10-bit**, MPEG-2, VC-1, and MJPEG.
- **Encode (AMF `v1.4.37.0`):** `AMFVideoEncoderVCE_AVC` (H.264) and `AMFVideoEncoderHW_HEVC` (HEVC) both initialize cleanly (`InitDX11=0`, `NV12 1280x720`) for OBS Studio, Moonlight/Sunshine, Discord, and ReLive.

### 7. Baked-In Performance & Stability Tuning (`amddeckoled.inf`)
- `KMD_ForceScatterGather = 0`: Prevents black primary plane on `DEV_1435` (Gate C6-A).
- `EnableUlps = 0`: Disables Ultra-Low Power State to eliminate idle micro-stutters and wake hangs.
- `UMD\ShaderCache = 32,00`: Forces Shader Cache to **Always On** (instead of `AMD Optimized` `31,00`), cutting DX11/DX12 shader compilation stutter.
- `PP_GfxOffControl = 1`, `EnableVCNDPG = 1`, `DisableFBCSupport = 1`, `DalDisableHDCP = 1`: Validated Van Gogh OLED power and display policies.

---

## Genuine Hardware & Platform Limits (Not Bugs)

Understanding these architectural limits saves hours of chasing toggles that cannot physically activate on Van Gogh silicon:

### 1. Smart Access Memory (SAM) / ReBAR Toggle in Adrenalin
- Adrenalin's **Smart Access Memory** UI switch explicitly checks `!IsApu()` because SAM is a PCIe BAR window optimization for discrete GPUs connected over a PCIe bus.
- Van Gogh is a unified-memory APU where CPU and GPU already share the same LPDDR5 pool.
- **What actually matters on Steam Deck Windows:** Set **UMA Frame Buffer Size = 4 GB** in BIOS (or via Smokeless_UMAF if you also want UEFI ReBAR enabled). Avoid shrinking UMA below 4 GB on Windows 11, as Windows dynamic VRAM reporting can cause out-of-VRAM launch failures in modern games.

### 2. WattMan / Overdrive / MorePowerTool (Clocks & TDP)
- Radeon **Performance Tuning (WattMan)** and **MorePowerTool (SPPT)** target discrete Radeon dGPUs and do not control custom Ryzen handheld APUs.
- **Recommended tools for TDP / clocks / fan control on Steam Deck Windows:**
  - **Steam Deck Tools**
  - **Handheld Companion**
  - **RyzenAdj** (PPT / STT / thermal limit overrides)

### 3. Internal OLED Panel vs. External USB-C Monitors (VRR & HDR)
- **Built-in Steam Deck OLED Panel (`DISPLAY\VLV3003` via `ANX7530` DP-to-MIPI bridge):**
  - Native portrait `800x1280 @ 90 Hz` (landscape `1280x800 @ 90 Hz`).
  - **No VRR / FreeSync** on the internal MIPI panel (physical hardware limitation on both Windows and SteamOS).
  - **No native Windows HDR** on the internal panel (`DXDiag: HDR Support: Not Supported` — SteamOS relies on Gamescope's custom compositor path which Windows lacks).
- **External Monitors & TVs (USB-C DP-Alt Mode / HDMI 2.1 Docks):**
  - **FreeSync / VRR and HDR ARE supported** on compatible external displays connected through a capable USB-C dock or direct USB-C-to-DisplayPort cable.

### 4. RDNA 3 / RDNA 4 Exclusive Features
The Steam Deck OLED uses **RDNA 2 (`GFX10_1`, Van Gogh / DCN 3.01 / VCN 3.0)** silicon. Features tied to newer GPU hardware blocks remain unavailable:
- **Radeon Image Sharpening 2 (RIS 2)** and **AMD Video Upscale / ProVSR:** Require RDNA 3+ media/shader pipelines.
- **Microsoft DirectX Compute Graph Compiler (DXCGC):** Added in `26.12.1` exclusively for RDNA 4 (RX 9000) and Ryzen AI MAX/MAX+.
- **Hardware AV1 Encoding:** Van Gogh VCN3 supports **AV1 8/10-bit hardware decode**, and **H.264 / HEVC hardware encode** — hardware AV1 *encoding* requires VCN 4.0+ (RDNA 3/4).
