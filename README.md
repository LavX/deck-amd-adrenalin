# deck-amd-adrenalin

[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)
[![Platform: Windows 11 x64](https://img.shields.io/badge/Platform-Windows%2011%20x64-0078D6.svg)](#prerequisites--tradeoffs)
[![Target: Steam Deck OLED & LCD](https://img.shields.io/badge/Steam%20Deck-OLED%20(1435)%20%26%20LCD%20(163F)-1b2838.svg)](#before-vs-after)
[![Verified: Adrenalin 26.12.1 (v1.2.0)](https://img.shields.io/badge/Adrenalin-26.12.1%20(v1.2.0%20Max--FPS)-ED1C24.svg)](CHANGELOG.md)

**Zero-dependency Windows PowerShell 5.1 toolkit to download, patch, sign, install, and verify official AMD Software: Adrenalin Edition (`25.10.45.xx` RDNA 2 branch) drivers on Steam Deck OLED (`DEV_1435`) and Steam Deck LCD (`DEV_163F`) running Windows 11.**

> **No Python. No `pip`. No full WDK MSI. No OEM/ASUS INF dependency. Zero committed binaries.**  
> Everything runs on stock Windows 11 PowerShell 5.1 — install in 1 command from automated GitHub Releases (OLED, LCD, and Companion UI bundles) or build locally straight from official `drivers.amd.com` WHQL installers with per-machine local code signing.

---

## Before vs. After (`v1.1.0` "Max Unlocks")

| Capability | Stock Valve Windows APU Driver (`32.0.11002.3007`, Aug 2024) | Patched Adrenalin `26.12.1` (`32.0.21045.35002`, Dec 2026) |
|---|---|---|
| **AMD Driver Branch** | `24.10.02.03` (stagnant since Aug 2024) | **`25.10.45.35`** (active RDNA 1/2 `Display2` branch) |
| **Supported Steam Decks** | Valve OEM only | **Steam Deck OLED (`DEV_1435`) & LCD (`DEV_163F`)** |
| **DirectX 12 / WDDM** | WDDM 2.0 / D3D12 FL `12_0` | **WDDM 3.2 / DX12 Ultimate FL `12_2`** (SM `6.8`, RT `1.1`, Mesh Shaders, VRS `2`) |
| **Vulkan / OpenGL** | Older 2024 runtimes | **Vulkan `1.4.315`** (`198` exts, **`VK_KHR_cooperative_matrix`**) / **OpenGL `4.6`** |
| **AMD FSR 4.1 (INT8 MLSR)** | Unsupported | **Unlocked natively (`FSR4Lite_Int8`, `MLSR_FSR4 = 1`)** |
| **AFMF 2.1 (Frame Gen)** | Unsupported | **Unlocked (`AFMF = 1`, incl. DWM/borderless mode)** |
| **Enhanced Sync (TurboSync)** | Unsupported / Gated | **Unlocked (`TurboSync = 1`, `KMD_TurboSyncControl=2`)** |
| **OpenCL 2.1 + AMD HIP 6 (`gfx1033`)** | Broken (`CL_PLATFORM_NOT_FOUND` / ROCclr omits `#41`) | **WORLD-FIRST UNLOCK (`Patch-VanGoghCompute.ps1`):** live **OpenCL 2.1** (bit-exact GPU kernels) & **AMD HIP 6** (`hipMalloc`/`hipMemcpy`) on OLED & LCD! |
| **AMD AI Audio Noise Suppression** | Unbound (`c_swcomponent.inf`) | **WHQL Sidecar Binder (`bind-sidecars`):** live **AMD Dynamic Audio Noise Suppression** (`amdfdans.inf`) |
| **OLED Backlight & `DeckLux`** | Stock Brightness3 / EPROCESS leak | **`DalBr3SdrSupport = 2`** (restores native **Brightness3 / eDP AUX nits** + **`DeckLux`**) + DMUB ABM v2.4 preserved, `EnableUlps=0`, `ShaderCache=Always On`, **90 Hz uncapped** |
| **Windows Update Protection** | WU silently downgrades driver | **Reversible `wu-lock` / `wu-unlock`** (granular `DenyDeviceIDs` on Win11 Home & Pro) |
| **VCN3 Hardware Video** | Limited / missing encode paths | **24 DXVA profiles (incl. AV1 10-bit decode) + AMF H.264/HEVC encode** |

---

## Prerequisites & Tradeoffs

Read carefully before installing:

- **Target Hardware:** Valve **Steam Deck OLED** (`Galileo`, `PCI\VEN_1002&DEV_1435`) and **Steam Deck LCD** (`Jupiter`, `PCI\VEN_1002&DEV_163F`) running **Windows 11 x64** (attested on OLED 25H2, BIOS `F7G0112`, 4 GB UMA VRAM).
- **Test-Signing ON & Secure Boot OFF Required:** Modifying even 1 byte of `amdkmdag.sys` invalidates AMD/Microsoft's WHQL catalog. Windows must have **Secure Boot disabled** in UEFI and **Test-Signing enabled** (`bcdedit /set testsigning on` + reboot).
- **Kernel Anti-Cheat Incompatibility:** Games using strict kernel-level anti-cheat systems that reject Windows Test-Signing (**Riot Vanguard, BattlEye, Easy Anti-Cheat, FACEIT, Ricochet, etc.**) **will not run** under Test-Signing. Do not use this toolkit if you need kernel anti-cheat compatibility.
- **Clean Git Source Repository:** The Git repository contains **zero** AMD, Valve, Microsoft, or OEM binaries and **zero** signing keys. You can either build directly from official `drivers.amd.com` installers on your Deck, or use a prepatched GitHub Release bundle built automatically by GitHub Actions (with per-machine local signing on your Deck by default).
- **Cold Shutdown Required for Activation:** Do **not** use Restart after `install`. The `25.10.45.xx` KMD requires `DIIRFLAG_INSTALL_AS_SET` staging followed by a **full cold shutdown** (`shutdown /s /t 0`) so hardware initializes cleanly without Code 43.
- **No Automatic Rollback Timers:** Rollback is strictly explicit and manual via `.\Invoke-DeckAmd.ps1 rollback` (works in normal Windows and Safe Mode).

---

## Quick Start

### Option A: Quick Install from Prepatched GitHub Releases (Fastest)

Each [GitHub Release](https://github.com/LavX/deck-amd-adrenalin/releases) publishes **3 verified bundles** alongside `SHA256SUMS.txt`:
- `deck-amd-adrenalin-<ver>-oled-prepatched.zip` — **Steam Deck OLED (`DEV_1435`)** driver bundle (13 live-verified KMD patches + **OpenCL 2.1 & HIP 6 `gfx1033` compute unlock** + **`DalBr3SdrSupport = 2` OLED Brightness3 & `DeckLux` fix**)
- `deck-amd-adrenalin-<ver>-lcd-prepatched.zip` — **Steam Deck LCD (`DEV_163F`)** driver bundle (2 live-verified KMD patches + **OpenCL 2.1 & HIP 6 `gfx1033` compute unlock**)
- `deck-amd-adrenalin-<ver>-ui.zip` — **Companion Adrenalin UI + Sidecar Binder** (official `ccc2_install.exe` + 1-click `Install-UiBundle.ps1`)

1. Download the driver ZIP matching your Deck (`oled` or `lcd`) plus `deck-amd-adrenalin-<ver>-ui.zip` (verify hashes against `SHA256SUMS.txt`).
2. Extract the driver ZIP to a short path (e.g., `C:\DeckAmd`), open an **Administrator Windows PowerShell 5.1** window inside it, and run:

```powershell
# Creates your own per-machine local test-signing cert, builds & signs amddeck*.cat
# and patched amdocl.cat (OpenCL 2.1 + HIP 6), verifies catalog integrity via WinTrust
# CryptCAT, trusts your local cert, disarms any active wu-lock for the pending cold boot,
# and stages the driver set via DiInstallDriverW(DIIRFLAG_INSTALL_AS_SET).
.\Install-Prepatched.ps1
```

3. Perform a **FULL COLD SHUTDOWN** (do **NOT** click Restart):

```powershell
shutdown /s /t 0
```

Wait ~10 seconds after the Deck powers off completely, then press the Power button.

4. After booting back into Windows, extract `deck-amd-adrenalin-<ver>-ui.zip` and run (Admin PowerShell 5.1) to install matching Adrenalin `26.12.1` UI, clear the 60 FPS Power Saver cap, and bind OpenCL 2.1 / HIP 6 + WHQL AMD AI Noise Suppression sidecars (then optionally arm `wu-lock` so Windows Update cannot downgrade your GPU driver):

```powershell
.\Install-UiBundle.ps1
.\tools\Set-WuDriverLock.ps1 -Action Lock
```

5. Verify the live driver, all 10 Graphics APIs, ADL2 feature unlocks (incl. `ADL2_MMD_Features_Caps` VSR), live OpenCL 2.1 & HIP 6 (`gfx1033`), sidecars, and VCN3 hardware video:

```powershell
.\tools\Verify-PostBoot.ps1
```

---

### Option B: Build & Install Locally from Source

Open an **elevated (Administrator) Windows PowerShell 5.1** window in the cloned repository folder:

```powershell
# 1. Check prerequisites (detected OLED/LCD SKU, TestSigning, Secure Boot, tools, OpenCL/HIP 6, BT advisory)
.\Invoke-DeckAmd.ps1 doctor

# 2. Download official Adrenalin 26.12.1 from drivers.amd.com, patch Display2 KMD + ROCclr OpenCL/HIP 6
#    for your SKU, generate self-contained INF (with DalBr3SdrSupport=2 OLED Brightness3 & DeckLux fix), build catalogs, and sign locally.
.\Invoke-DeckAmd.ps1 build -AutoBootstrap

# 3. Stage the signed driver set + patched amdocl + Microsoft-signed sidecars (Admin required).
#    Automatically disarms wu-lock across the pending cold boot so Windows PnP cleanly activates the driver.
.\Invoke-DeckAmd.ps1 install
```

**4. Perform a FULL COLD SHUTDOWN (`shutdown /s /t 0`, wait ~10s, press Power — do NOT click Restart).**

```powershell
# 5. Install matching Adrenalin 26.12.1 UI (pass -FetchUi if you don't have local extracted UI files),
#    clear any 60 FPS Power Saver / Chill cap, bind OpenCL 2.1 / HIP 6 + WHQL Noise Suppression sidecars,
#    apply the reversible Max-FPS gaming preset, and re-arm Windows Update GPU protection
.\Invoke-DeckAmd.ps1 ui -DisablePowerSaverCap
.\Invoke-DeckAmd.ps1 bind-sidecars
.\Invoke-DeckAmd.ps1 perf-profile -Action Apply
.\Invoke-DeckAmd.ps1 wu-lock

# 6. Run full post-boot verification (10/10 Graphics APIs, ADL2/VSR unlocks, live OpenCL 2.1 + HIP 6, VCN3, Event Log)
.\Invoke-DeckAmd.ps1 verify

# Optional (single-player titles ONLY): deploy DXVK-GPLAsync, DXVK, or OptiScaler (FSR 4.1) into a game folder
.\Invoke-DeckAmd.ps1 game-boost -GameDir "C:\Games\MySinglePlayerGame" -Tool dxvk-gplasync -Action Install
```

### Rolling Back to Stock Valve Driver

If you ever want to return to Valve's stock WHQL driver (`u0403558.inf` / `32.0.11002.3007`), run from normal Windows or Windows Safe Mode (automatically pauses any WU GPU lock):

```powershell
.\Invoke-DeckAmd.ps1 rollback
```

To target a specific DriverStore INF instead of auto-detecting Valve's stock driver:

```powershell
.\Invoke-DeckAmd.ps1 rollback -TargetInf oem10.inf
```

---

## CLI Reference

| Command | Admin? | Purpose |
|---|---|---|
| `.\Invoke-DeckAmd.ps1 doctor` | No | Preflight check: detected SKU (`OLED DEV_1435` / `LCD DEV_163F`), OS, Test-Signing, Secure Boot, WU lock state, sidecar binding, `7z.exe`/`Inf2Cat.exe`, OLED `qcbtuart.sys` BT BSOD advisory. |
| `.\Invoke-DeckAmd.ps1 build` | No | Downloads/extracts official AMD installer (or `-InstallerPath` / `-ExtractedDir`), patches `amdkmdag.sys` (`-Sku Auto\|Oled\|Lcd`, `-PatchMode Auto\|Recipe\|Pattern`, optional `-EnableExperimentalVsrKmd`) and ROCclr `amdocl64`/`amdocl32`/`amdhip64_6` (optional `-DisableComputeUnlock`), builds INF with `DalBr3SdrSupport=2` (OLED Brightness3 & `DeckLux`) + ABM v2.4 safety, creates & signs `.cat` files. |
| `.\Invoke-DeckAmd.ps1 install` | **Yes** | Disarms `wu-lock` across the pending cold boot so Windows PnP activates cleanly, trusts local `.cer`, stages patched `amdocl` + Microsoft-signed sidecars, installs signed set via `DiInstallDriverW(DIIRFLAG_INSTALL_AS_SET)`, prompts for full cold shutdown (re-arm `wu-lock` after boot). |
| `.\Invoke-DeckAmd.ps1 ui` | **Yes** | Installs matching official `ccc2_install.exe` via `AMDSoftwareCompatibilityTool.exe`; pass `-DisablePowerSaverCap` to uncap 90 Hz OLED and `-FetchUi` to auto-download/extract only the UI binaries when not extracted locally. |
| `.\Invoke-DeckAmd.ps1 bind-sidecars` | **Yes** | Binds our patched `amdocl.inf` (OpenCL 2.1 + AMD HIP 6 `gfx1033`) and `26.12.1` Microsoft WHQL sidecars (`amdfdans.inf`, `amdwin.inf`, `amdfendr.inf`, `amdxe.inf`), registering OpenCL via `regamdcomp.exe` (`-DryRun` supported). |
| `.\Invoke-DeckAmd.ps1 wu-lock` | **Yes** | Reversible Windows Update blocker (`DenyDeviceIDs`) targeting ONLY Steam Deck GPU PCI IDs (`-Sku Auto\|Oled\|Lcd\|All`); works on both Windows 11 Home & Pro. |
| `.\Invoke-DeckAmd.ps1 wu-unlock` | **Yes** | Cleanly removes Steam Deck GPU `DenyDeviceIDs` entries while preserving unrelated user policies. |
| `.\Invoke-DeckAmd.ps1 verify` | No | Verifies active KMD/DriverStore hash, OLED Brightness3 (`DalBr3SdrSupport=2` + `{db524086...}\brightness` + `PP_VariBrightFeatureEnable != 0` + `WmiMonitorBrightness`), docked external `59 Hz` / `60 Hz` displays, Event Log health, x64/x86 D3D9/11/12/Vulkan/OpenGL, live ADL2 + `ADL2_MMD_Features_Caps`, live OpenCL 2.1 & HIP 6 (`gfx1033`), sidecar binding, and VCN3 DXVA/AMF. |
| `.\Invoke-DeckAmd.ps1 perf-profile` | **Yes** (`Apply`/`Reset`) | 100% reversible Max-FPS gaming preset (`-Action Status\|Apply\|Reset`, `-Tessellation 16\|8\|App`, `-DisableAntiLag`, `-SkipWindowsTweaks`, `-DryRun`): Texture Filtering Performance (`TFQ=2`), Surface Format Optimization, Tessellation 16x/8x override, Anti-Lag, FSR 4.1 override, Shader Cache Always On, GameDVR off, Game Mode on (leaves `DalBr3SdrSupport=2` & ABM v2.4 untouched). |
| `.\Invoke-DeckAmd.ps1 game-boost` | No | Per-game **single-player-only** helper (`-GameDir`, `-Tool dxvk-gplasync\|dxvk\|optiscaler`, `-Action Install\|Uninstall\|Status`, `-Arch Auto\|x64\|x86`, `-Api d3d11\|d3d9\|all`, `-ProxyDll dxgi.dll\|winmm.dll\|version.dll`, `-DryRun`) with fail-closed anti-cheat guard, automatic backup, and 1-command rollback. |
| `.\Invoke-DeckAmd.ps1 rollback` | **Yes** | Manual rollback to stock Valve `u0403558.inf` (or `-TargetInf oemXX.inf`). |
| `.\Invoke-DeckAmd.ps1 check-updates` | No | Checks `drivers.amd.com` for the latest official WHQL `win11-c.exe` Adrenalin release (and optional GitHub Release tag status). |
| `.\Invoke-DeckAmd.ps1 release` | No | Builds compact prepatched Release ZIPs (`-Sku Oled\|Lcd`, `-BuildUiBundle` for companion `ui.zip`), `SHA256SUMS.txt`, `patch-receipt.json`, `build-manifest.json`, and `release-notes.md`. |
| `.\Invoke-DeckAmd.ps1 clean` | No | Cleans temporary `.work/` staging artifacts (leaves installed driver and certificates untouched). |

---

## Automated GitHub Actions Release Pipeline

[`.github/workflows/release-driver.yml`](.github/workflows/release-driver.yml) automates building, verifying, and packaging **all 3 Release bundles (`oled`, `lcd`, `ui`)** on `windows-latest`:

- **Triggers:** Runs every **Monday at 06:00 UTC** (`schedule`) and on demand via **Actions → Build & Release Prepatched Driver → Run workflow** (`workflow_dispatch` with `amd_version`, `patch_mode`, `draft`, `prerelease`, `force_rebuild`).
- **Verification Gates:** Runs `Test-RepoHygiene.ps1` + `Test-PatcherUnit.ps1`, verifies AMD's Authenticode signature on the downloaded `drivers.amd.com` installer, selectively extracts `Display2` + UI tools, validates the KMD patcher gate for **both OLED & LCD**, builds all 3 bundles + combined `SHA256SUMS.txt`, and smoke-tests **all 3 extracted ZIPs (`-DryRun`)** before creating the Release.
- **Default Safe Mode (Zero Secrets Needed):** Produces unsigned prepatched ZIPs as a **draft** GitHub Release; each Steam Deck signs locally with its own per-machine certificate via `Install-Prepatched.ps1`.
- **Optional Maintainer Configuration:**
  - Set repository variable `AUTO_PUBLISH_RELEASES = true` to publish scheduled releases automatically instead of creating drafts.
  - Optionally set repository secrets `SIGNING_PFX_BASE64` and `SIGNING_PFX_PASSWORD` to emit pre-signed bundles (ephemeral PFX deleted immediately in `finally`). See [SECURITY.md](SECURITY.md) for tradeoffs.

---

## Documentation

- [**Architecture & KMD Patch Deep-Dive (`docs/ARCHITECTURE.md`)**](docs/ARCHITECTURE.md) — The `25.10.45.xx` vs `26.20.xx` branch split, 13 OLED / 2 LCD verified KMD patches + 9 ROCclr OpenCL/HIP 6 patches + opt-in experimental VSR KMD patch, **`DalBr3SdrSupport = 2` OLED Brightness3 / eDP AUX nits fix**, ABM v2.4 safety, WHQL sidecar binding, and verified hardware boundaries.
- [**Unlocked Features & Hardware Limits (`docs/FEATURES.md`)**](docs/FEATURES.md) — Live-attested capabilities (DX12 Ultimate, Vulkan 1.4 `cooperative_matrix`, FSR 4.1 + OptiScaler, AFMF 2.1, VSR, OpenCL/HIP 6, Noise Suppression, DXVK-GPLAsync, Special K, Windows 11 ACM, complementary BIOS OC/UV) vs. assembly-verified hardware walls.
- [**Troubleshooting & Recovery (`docs/TROUBLESHOOTING.md`)**](docs/TROUBLESHOOTING.md) — Cold shutdown vs. Code 43, Safe Mode recovery, `wu-lock`/`wu-unlock`, `bind-sidecars`, OLED CRU refresh-rate warning (`60/80/90 Hz` vs. broken `40/45 Hz`), and `qcbtuart.sys` Bluetooth BSOD advisory.
- [**Security Model (`SECURITY.md`)**](SECURITY.md) — Local per-machine certificate model, upstream verification, and Git-vs-Release separation.
- [**Contributing (`CONTRIBUTING.md`)**](CONTRIBUTING.md) — Adding future `25.10.45.xx` recipes and running automated CI tests.
- [**Changelog (`CHANGELOG.md`)**](CHANGELOG.md) — Version history and hardware attestations.

---

## Credits & Acknowledgements

- `deck-amd-adrenalin` is a **clean-room GPL-3.0 toolkit** written in pure Windows PowerShell 5.1 + inline C#.
- Independent community research that helped illuminate Windows-on-Deck driver behavior and deserves recognition includes [`wzpyh/steamdeck-windows-drivers`](https://github.com/wzpyh/steamdeck-windows-drivers), the `Ally2Deck` lineage (`otti83`, `4PERTURE`, `SuperSkypper`, `steminvader`), and the `r/WindowsOnDeck` community.
- AMD, Radeon, Adrenalin, FidelityFX, and FreeSync are trademarks of Advanced Micro Devices, Inc. Steam Deck and SteamOS are trademarks of Valve Corporation. This project is unaffiliated with AMD or Valve.

## License & Redistribution Note

- All source code, PowerShell scripts, patch recipes, tests, workflows, and documentation in this repository are licensed under the **GNU General Public License v3.0** — see [LICENSE](LICENSE) for the full verbatim license text.
- **Zero proprietary binaries are committed to Git.** Any AMD driver binaries packaged in optional GitHub Release bundles remain proprietary to **Advanced Micro Devices, Inc.** and are subject to AMD's software license terms.
