# Changelog

All notable changes to `deck-amd-adrenalin` are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.2.0] - 2026-12-30

### Added ("Max-FPS Toolkit")
- **Reversible Adrenalin & Windows 11 Max-FPS Preset (`src/Set-PerformanceProfile.ps1` / `Invoke-DeckAmd.ps1 perf-profile`):**
  - Pure Windows PowerShell 5.1 helper (`-Action Status|Apply|Reset`, `-Tessellation 16|8|App`, `-DisableAntiLag`, `-SkipWindowsTweaks`, `-DryRun`) with automatic pre-change JSON backup for exact 1-command rollback.
  - Applies verified free FPS wins using exact UTF-16LE (no trailing null) `0000\UMD` `REG_BINARY` encoding: Texture Filtering Quality = Performance (`TFQ='2'`), Surface Format Optimization (`SurfaceFormatReplacements='1'`), Tessellation 16x/8x override (`Tessellation_OPTION='2'`, `Tessellation='16'` / `'8'`), Shader Cache Always On (`'2'`), FSR 4.1 global override (`'1'`), Anti-Stuttering (`'1'`), Anti-Lag (`KMD_DeLagEnabled=1`), clears `KMD_ChillEnabled=0` & leftover `DalLogMask_Display Connectivity` DCE trace logging, resets stale `PROFILE_POWERSAVER`, disables Windows `GameDVR` capture hooks, and enables Windows `Game Mode` (`AutoGameModeEnabled=1`).
  - Explicitly preserves `DalBr3SdrSupport = 2` and DMUB ABM v2.4 backlight safety (`PP_VariBrightFeatureEnable` untouched).
- **Per-Game Single-Player Boost Helper (`src/Install-GameBoost.ps1` / `Invoke-DeckAmd.ps1 game-boost`):**
  - Pure Windows PowerShell 5.1 installer/uninstaller (`-Tool dxvk-gplasync|dxvk|optiscaler`, `-Action Install|Uninstall|Status`, `-Arch Auto|x64|x86`, `-Api d3d11|d3d9|all`, `-ProxyDll dxgi.dll|winmm.dll|version.dll`, `-DryRun`) with PE32/PE32+ auto-detection, upstream GitHub/GitLab download + local caching (zero binaries in Git), Steam Deck OLED-tuned `dxvk.conf` / `OptiScaler.ini`, automatic original-file backup, and 1-command clean uninstall.
  - Fail-closed **anti-cheat safety guard** scanning game directories for EasyAntiCheat, BattlEye, Vanguard, FACEIT, Ricochet, GameGuard, XignCode, nProtect, and EA Anti-Cheat (refuses install without explicit `-Force`).
- **Docked External Monitor `59 Hz` Support (`src/Verify-PostBoot.ps1`):**
  - Cleanly recognizes `59 Hz` (`59.94 Hz` integer rounding) and external display modes when docked to an HDMI/DisplayPort monitor instead of flagging a false refresh-rate warning.
- **Documentation Upgrades (`docs/FEATURES.md`, `docs/TROUBLESHOOTING.md`):**
  - Added stability-first **Valve Stock OLED BIOS Undervolting Guide** (`-20 mV` starting point + hardware CMOS reset shortcut), `perf-profile` & `game-boost` references, and a **Windows 11 15W APU Overhead Checklist**.

## [1.1.0] - 2026-12-20

### Added ("Max Unlocks" — Steam Deck OLED & LCD)
- **World-First OpenCL 2.1 + AMD HIP 6 (`gfx1033`) GPU Compute Unlock (`src/Patch-VanGoghCompute.ps1`, `recipes/26.12.1.json`):**
  - Pure PS5.1 + inline C# ROCclr table patcher (Recipe + portable Auto/Pattern mode) patching 3 identical sites in `amdocl64.dll`, `amdocl32.dll`, and `amdhip64_6.dll` (`PalAsicMap[0]` -> `gfx1033`/`Pal::AsicRevision::VanGogh #41` with ASLR-safe `.reloc`, `Isa[gfx1033].runtimePalSupported = 1`, and `pal::Settings::create` switch slot `41` -> `case 5`), cleanly stripping stale certs, recomputing PE checksums, bumping `amdocl.inf` `DriverVer` date, and signing `amdocl.cat` via `Invoke-SignAmdoclSidecar` (enabled by default; optional `-DisableComputeUnlock`).
  - Verified live on Steam Deck OLED (`DEV_1435`, `gfx1033`): **OpenCL 2.1** compiles via `amd_comgr_2.dll` v2.9 (`amdgcn-amd-amdhsa--gfx1033`) and executes GPU kernels bit-exact (`4` WGP / `8` CUs @ `1600 MHz`); **AMD HIP 6 (`amdhip64_6.dll`)** enumerates `gfx1033` and executes `hipMalloc` / `hipMemset` / `hipMemcpy` bit-exact!
- **Steam Deck LCD (`DEV_163F`) Support (`-Sku Auto|Oled|Lcd`):**
  - Added 2-patch LCD mode (AMDGCF bypass + VCE SWIP-12 skip, preserving all 18 native `0x163F` sites untouched) alongside full 13-patch OLED (`DEV_1435`) mode across `Patch-VanGoghKmd.ps1`, `New-DeckOledInf.ps1`, `Build-Package.ps1`, `Build-ReleaseBundle.ps1`, and `Verify-PostBoot.ps1`.
- **Native OLED Brightness3 (`DalBr3SdrSupport = 2`) & DMUB ABM v2.4 / `DeckLux` Fix (`src/New-DeckOledInf.ps1`, `src/Verify-PostBoot.ps1`):**
  - Adds **`HKR,,DalBr3SdrSupport,%REG_DWORD%,2`** to `[ati2mtag_VanGogh_SoftwareDeviceSettings]` (stripped from `DelReg`), restoring Valve `11002`'s exact default (`DalBrightnessDDI = 3` + `DalNitsBasedBrightness = 1` + `{db524086-ba90-4e1e-be42-894e94ecf289}\brightness`) that AMD `21045` defaulted to `0` and omitted from the Per-ASIC table on Van Gogh — fixing physical OLED eDP AUX nits (`6–496 nits`) backlight control & **`DeckLux`** adaptive brightness with zero KMD bytes!
  - Explicitly keeps `PP_VariBrightFeatureEnable` and `DALRULE_DISABLEVARIBRIGHTBYDEFAULT` in `DelReg` (never setting `PP_VariBrightFeatureEnable=0`, which disables DMUB ABM v2.4 hardware backlight control on `VLV3003` / `ANX7530 U`), and adds live `DalBr3SdrSupport == 2`, `{db524086...}\brightness`, `WmiMonitorBrightness`, and `PP_VariBrightFeatureEnable != 0` checks in `Verify-PostBoot.ps1`.
- **Opt-In Experimental KMD VSR Patch (`-EnableExperimentalVsrKmd`, `0x00199A7E`) & `ADL2_MMD_Features_Caps` Probe:**
  - Kept Patch #14 (`vsr_vangogh_unlock` at `0x00199A7E`) available as opt-in `-EnableExperimentalVsrKmd` (default `$false` because live `ADL2_MMD_Features_Caps` attestation confirmed `amdxx64.dll` UMD still independently masks `VideoUpScale` bit 0 off on Van Gogh).
- **Sidecar Binder (`src/Sync-Sidecars.ps1` / `Invoke-DeckAmd.ps1 bind-sidecars`):**
  - Binds our patched `amdocl.inf` (OpenCL 2.1 + HIP 6 `gfx1033`, syncing `amdhip64_6.dll` to `System32`) and `26.12.1` Microsoft WHQL sidecars (`amdfdans.inf`, `amdwin.inf`, `amdfendr.inf`, `amdxe.inf`), registering OpenCL via `regamdcomp.exe` — unlocking live **OpenCL 2.1**, **HIP 6**, **HIP-RT**, and **AMD Dynamic Audio Noise Suppression**.
- **Reversible Windows Update GPU Driver Blocker (`src/Set-WuDriverLock.ps1` / `wu-lock` & `wu-unlock`):**
  - Granular `DenyDeviceIDs` policy targeting only Steam Deck GPU PCI IDs (works on both Windows 11 Home & Pro while preserving unrelated user rules); `install` / `Install-Prepatched.ps1` disarms the lock across the pending cold boot so Windows PnP cleanly activates the new driver, and users re-arm `wu-lock` after boot.
- **1-Click Companion Adrenalin UI Bundle & `-FetchUi` (`Build-ReleaseBundle.ps1 -BuildUiBundle`, `Install-AdrenalinUI.ps1 -FetchUi`):**
  - Builds `deck-amd-adrenalin-<ver>-ui.zip` (`ccc2_install.exe` + `AMDSoftwareCompatibilityTool.exe` + `ADDL_Common.dll` + `Install-UiBundle.ps1`) to upgrade Adrenalin UI, clear the 60 FPS Power Saver cap, and bind sidecars in one command.
- **Enhanced Diagnostics & Automated 3-Bundle GitHub Releases:**
  - `Probe-Adl2.ps1` & `Verify-PostBoot.ps1` now verify `ADL2_MMD_Features_Caps`, live **OpenCL 2.1 (`gfx1033`)**, live **HIP 6 (`amdhip64_6.dll`, `gfx1033`)**, `AMDOCL`/`AMDFDANS` sidecar binding, and ABM v2.4 backlight safety (`PP_VariBrightFeatureEnable != 0` + `WmiMonitorBrightness`).
  - `doctor` auto-detects SKU (`OLED DEV_1435` vs `LCD DEV_163F`), WU lock state, OpenCL / HIP 6 / sidecar binding, and checks for unpatched OLED Bluetooth `qcbtuart.sys` (`1.0.0.14`) sleep BSOD risk.
  - `.github/workflows/release-driver.yml` now validates both KMD (OLED + LCD) and Compute (`Patch-VanGoghCompute.ps1`) gates, builds/smoke-tests (`-DryRun`) all 3 verified bundles (`oled-prepatched.zip`, `lcd-prepatched.zip`, `ui.zip`), and attaches combined `SHA256SUMS.txt` + unified `release-notes.md`.

## [1.0.0] - 2026-12-20

### Added
- **Zero-Dependency Windows PowerShell 5.1 CLI Toolkit (`Invoke-DeckAmd.ps1`):**
  - Unified subcommands: `doctor`, `build`, `install`, `ui`, `verify`, `rollback`, `clean`, `check-updates`, `release`.
  - Automatic discovery and optional bootstrap of `7z.exe` (via `winget`) and Microsoft's official `Inf2Cat.exe` (via NuGet `Microsoft.Windows.WDK.x64` without installing the multi-GB WDK MSI).
  - Per-machine local test-signing certificate generation (`New-SelfSignedCertificate`) and native SHA-256 Authenticode/catalog signing (`Set-AuthenticodeSignature` + native WinTrust `CryptCAT` verification) with zero shared keys.
- **Automated GitHub Releases & 1-Click Prepatched Bundles:**
  - `src/Check-AmdRelease.ps1`: Auto-discovers latest official AMD Adrenalin WHQL `win11-c.exe` installers from `drivers.amd.com` and checks existing GitHub Release tags.
  - `src/Build-ReleaseBundle.ps1`: Packages compact, self-contained prepatched driver ZIPs (`Display2`-only selective extraction, `SHA256SUMS.txt`, `patch-receipt.json`, `build-manifest.json`, `release-notes.md`), supporting both default unsigned local-sign bundles and optional CI PFX pre-signing.
  - `src/Install-Prepatched.ps1`: 1-command installer shipped inside every Release ZIP that automatically generates a per-machine local cert, builds/signs `amddeckoled.cat`, verifies `133/133` WinTrust `CryptCAT` members, and stages the driver set via `DiInstallDriverW(DIIRFLAG_INSTALL_AS_SET)`.
  - `.github/workflows/release-driver.yml`: Weekly scheduled + manual `workflow_dispatch` GitHub Actions release pipeline with Authenticode verification, KMD patcher gate, and `Install-Prepatched.ps1 -DryRun` smoke testing.
- **Pure PS5.1 + Inline C# KMD Patcher (`src/Patch-VanGoghKmd.ps1`):**
  - Pinned recipe mode (`recipes/26.12.1.json`) and portable `25.10.45.xx` Auto-pattern mode with fail-fast `UNSUPPORTED BRANCH` guard against RDNA 3/4 `26.20` KMDs.
  - Clean PE Authenticode certificate-table stripping and native PE `CheckSum` recomputation.
- **Self-Contained Steam Deck OLED INF Generator (`src/New-DeckOledInf.ps1`):**
  - Zero OEM/ASUS INF dependency; dynamically extracts driver metadata and sidecar `CopyINF` references from official AMD `Display2` payloads and writes a minimal Van Gogh OLED policy (`amddeckoled.inf`).
  - Sets `KMD_ForceScatterGather=0` (fixes black primary plane with live cursor on `DEV_1435`), `KMD_EnableTtl=1`, `KMD_TurboSyncControl=2` (unlocks Enhanced Sync), `EnableUlps=0`, `UMD\ShaderCache=32,00` (Always On), `UMD\DXC\AllowDelag=1`, `PP_GfxOffControl=1`, `DalDisableHDCP=1`, `DisableFBCSupport=1`, `EnableVCNDPG=1`.
- **Adrenalin Software UI Installer (`src/Install-AdrenalinUI.ps1`):**
  - Installs official `ccc2_install.exe` via `AMDSoftwareCompatibilityTool.exe -RSX -Install` and provides `-DisablePowerSaverCap` to clear the 60 FPS `PROFILE_POWERSAVER` / Radeon Chill cap on the 90 Hz OLED display.
- **Pure PS5.1 Post-Boot Verification Suite (`src/Verify-PostBoot.ps1` & `src/probes/`):**
  - Multi-arch (x64 & x86) D3D9, D3D11, D3D12, Vulkan, and OpenGL hardware probes.
  - Live `atiadlxx.dll` (ADL2) capability probe (`Probe-Adl2.ps1`) and VCN3 AMF / D3D11 DXVA video capability probe (`Probe-VideoCaps.ps1`).
- **Manual Safe-Mode Rollback (`src/Rollback-Driver.ps1`):**
  - Auto-discovers stock Valve `u0403558.inf` (`32.0.11002.*`) in the DriverStore (or targets any staged `-TargetInf`). Zero automatic rollback timers.
- **Documentation & CI:**
  - `README.md`, `SECURITY.md`, `CONTRIBUTING.md`, `docs/ARCHITECTURE.md`, `docs/FEATURES.md`, `docs/TROUBLESHOOTING.md`, GitHub Actions CI (`ci.yml`), issue templates, `tests/Test-RepoHygiene.ps1`, and `tests/Test-PatcherUnit.ps1`.

### Verified Hardware Attestation (`26.12.1` / `32.0.21045.35002`)
- **Device:** Valve Steam Deck OLED (`Galileo`, BIOS `F7G0112`, `PCI\VEN_1002&DEV_1435&SUBSYS_01231002&REV_AE`, 4 GB UMA VRAM) on Windows 11 Pro 25H2 x64 (`10.0.26200.7623`).
- **Driver Stack:** Official AMD Software: Adrenalin Edition **26.12.1 WHQL** (`Display2`, branch `25.10.45.35`, Store `32.0.21045.35002`) — `Status: OK`, `ProblemCode: 0`, `800x1280 @ 90 Hz`, zero TDR (`4101`) or Display Event Log errors.
- **Graphics APIs:** 10/10 hardware pass (zero WARP/software fallback) — x64 & x86 D3D9, D3D11 (`FL 11_1`), D3D12 (`FL 12_2`, WDDM 3.2), Vulkan (`1.4.315`), OpenGL (`4.6.0 Compat`).
- **Unlocked Features (Live ADL2):** `MLSR_FSR4 = 1` (**FSR 4.1 INT8**), `TurboSync_EnhancedSync = 1`, `AFMF = 1` (**AFMF 2.1**), `RSR = 1`, `DVR_ReLive = 1`, Anti-Lag / RIS / Chill / Boost active.
- **Video Engine (VCN3):** 24 D3D11 DXVA decode profiles (H.264, HEVC 8/10-bit, VP9 8/10-bit, AV1 8/10-bit, MPEG2, VC-1, MJPEG) and AMF `v1.4.37.0` H.264 (`AMFVideoEncoderVCE_AVC`) & HEVC (`AMFVideoEncoderHW_HEVC`) hardware encode initialized cleanly.
