# deck-amd-adrenalin

[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)
[![Platform: Windows 11 x64](https://img.shields.io/badge/Platform-Windows%2011%20x64-0078D6.svg)](#prerequisites--tradeoffs)
[![Target: Steam Deck OLED (DEV_1435)](https://img.shields.io/badge/Steam%20Deck%20OLED-DEV__1435-1b2838.svg)](#before-vs-after)
[![Verified: Adrenalin 26.12.1](https://img.shields.io/badge/Adrenalin-26.12.1%20Verified-ED1C24.svg)](CHANGELOG.md)

**Zero-dependency Windows PowerShell 5.1 toolkit to download, patch, sign, install, and verify official AMD Software: Adrenalin Edition (`25.10.45.xx` RDNA 2 branch) drivers on Steam Deck OLED (`PCI\VEN_1002&DEV_1435`, Sephiroth) running Windows 11.**

> **No Python. No `pip`. No full WDK MSI. No OEM/ASUS INF dependency. Zero redistributed binaries.**  
> Everything runs on stock Windows 11 PowerShell 5.1, fetches the official AMD WHQL installer directly from `drivers.amd.com`, verifies its Authenticode signature and SHA-256 hash, applies 13 surgical KMD patches to `Display2\...\amdkmdag.sys`, signs locally with a unique per-machine certificate, and verifies all 10 Graphics APIs, ADL2 feature flags, and VCN3 hardware video pipelines.

---

## Before vs. After

| Capability | Stock Valve Windows APU Driver (`32.0.11002.3007`, Aug 2024) | Patched Adrenalin `26.12.1` (`32.0.21045.35002`, Dec 2026) |
|---|---|---|
| **AMD Driver Branch** | `24.10.02.03` (stagnant since Aug 2024) | **`25.10.45.35`** (active RDNA 1/2 `Display2` branch) |
| **WDDM / Direct3D 12** | WDDM 2.0 / D3D12 Feature Level `12_0` | **WDDM 3.2 / D3D12 Feature Level `12_2`** |
| **Vulkan / OpenGL** | Older 2024 runtimes | **Vulkan `1.4.315`** / **OpenGL `4.6.0 Compat`** |
| **Direct3D 9 & 11** | 2024 runtimes | **Matching `26.12.1` UMDs** (x64 & x86 verified, zero WARP) |
| **AMD FSR 4.1 (INT8 MLSR)** | Unsupported | **Unlocked (`MLSR_FSR4 = 1`)** |
| **AFMF 2.1 (Frame Gen)** | Unsupported | **Unlocked (`AFMF = 1`)** |
| **Enhanced Sync (TurboSync)** | Unsupported / Gated | **Unlocked (`TurboSync = 1`, `KMD_TurboSyncControl=2`)** |
| **Adrenalin Software UI** | Omitted (no `CCC2`) | **Full Adrenalin `26.12.1` UI** (RSR, Anti-Lag, RIS, Chill, Boost, ReLive) |
| **VCN3 Hardware Video** | Limited / missing encode paths | **24 DXVA profiles (incl. AV1 10-bit decode) + AMF H.264/HEVC encode** |
| **Display Refresh & Tuning** | Stock defaults / EPROCESS kernel leak | **90 Hz uncapped** (`-DisablePowerSaverCap`), `EnableUlps=0`, `ShaderCache=Always On` |

---

## Prerequisites & Tradeoffs

Read carefully before installing:

- **Target Hardware:** Valve **Steam Deck OLED** (`Galileo`, `PCI\VEN_1002&DEV_1435`, Sephiroth 6nm Van Gogh APU) running **Windows 11 x64** (tested on 25H2, BIOS `F7G0112`, 4 GB UMA VRAM).
- **Test-Signing ON & Secure Boot OFF Required:** Modifying even 1 byte of `amdkmdag.sys` invalidates AMD/Microsoft's WHQL catalog. Windows must have **Secure Boot disabled** in UEFI and **Test-Signing enabled** (`bcdedit /set testsigning on` + reboot).
- **Kernel Anti-Cheat Incompatibility:** Games using strict kernel-level anti-cheat systems that reject Windows Test-Signing (**Riot Vanguard, BattlEye, Easy Anti-Cheat, FACEIT, Ricochet, etc.**) **will not run** under Test-Signing. Do not use this toolkit if you need kernel anti-cheat compatibility.
- **Clean Git Source Repository:** The Git repository contains **zero** AMD, Valve, Microsoft, or OEM binaries and **zero** signing keys. You can either build directly from official `drivers.amd.com` installers on your Deck, or use a prepatched GitHub Release bundle built automatically by GitHub Actions (with per-machine local signing on your Deck by default).
- **Cold Shutdown Required for Activation:** Do **not** use Restart after `install`. The `25.10.45.xx` KMD requires `DIIRFLAG_INSTALL_AS_SET` staging followed by a **full cold shutdown** (`shutdown /s /t 0`) so hardware initializes cleanly without Code 43.
- **No Automatic Rollback Timers:** Rollback is strictly explicit and manual via `.\Invoke-DeckAmd.ps1 rollback` (works in normal Windows and Safe Mode).

---

## Quick Start

### Option A: Quick Install from Prepatched GitHub Releases (Fastest)

If you don't want to download the ~1.7 GB full AMD installer on your Deck:

1. Download `deck-amd-adrenalin-<version>-oled-prepatched.zip` (and verify its hash against `SHA256SUMS.txt`) from the [GitHub Releases](https://github.com/LavX/deck-amd-adrenalin/releases) page.
2. Extract the ZIP to a short path (e.g., `C:\DeckAmd`).
3. Open an **elevated (Administrator) Windows PowerShell 5.1** window inside the extracted folder and run:

```powershell
# Automatically creates your own per-machine local test-signing cert, builds & signs
# amddeckoled.cat, verifies 133/133 catalog members via WinTrust CryptCAT, trusts your
# local cert, and stages the driver set via DiInstallDriverW(DIIRFLAG_INSTALL_AS_SET).
.\Install-Prepatched.ps1
```

4. Perform a **FULL COLD SHUTDOWN** (do **NOT** click Restart):

```powershell
shutdown /s /t 0
```

Wait ~10 seconds after the Deck powers off completely, then press the Power button.

5. After booting back into Windows, verify the live driver, all 10 Graphics APIs, ADL2 feature unlocks, and VCN3 hardware video:

```powershell
.\tools\Verify-PostBoot.ps1
```

*(Note: Prepatched driver ZIPs omit the large `ccc2_install.exe` UI installer to stay compact. To install or update the matching Adrenalin Software UI and uncap the 90 Hz display, run `.\Invoke-DeckAmd.ps1 ui -DisablePowerSaverCap` from the repo or run AMD's `ccc2_install.exe`.)*

---

### Option B: Build & Install Locally from Source

Open an **elevated (Administrator) Windows PowerShell 5.1** window in the cloned repository folder:

```powershell
# 1. Check prerequisites (Deck OLED DEV_1435, TestSigning, Secure Boot, tools, disk space)
.\Invoke-DeckAmd.ps1 doctor

# 2. Download official Adrenalin 26.12.1 from drivers.amd.com, patch Display2 KMD,
#    generate self-contained OLED INF, build catalog, and sign with your local per-machine cert.
#    (Add -AutoBootstrap to auto-fetch 7-Zip via winget and Microsoft Inf2Cat via NuGet if missing.)
.\Invoke-DeckAmd.ps1 build -AutoBootstrap

# 3. Stage the signed driver set + official Microsoft-signed sidecars (Admin required)
.\Invoke-DeckAmd.ps1 install
```

**4. Perform a FULL COLD SHUTDOWN (do NOT click Restart):**

```powershell
shutdown /s /t 0
```

Wait ~10 seconds after the Deck powers off completely, then press the Power button to boot into Windows.

```powershell
# 5. Install matching Adrenalin 26.12.1 UI and clear any 60 FPS Power Saver / Chill cap (Admin)
.\Invoke-DeckAmd.ps1 ui -DisablePowerSaverCap

# 6. Run full post-boot verification (10/10 Graphics APIs, ADL2 feature unlocks, VCN3 AMF/DXVA, Event Log)
.\Invoke-DeckAmd.ps1 verify
```

### Rolling Back to Stock Valve Driver

If you ever want to return to Valve's stock WHQL driver (`u0403558.inf` / `32.0.11002.3007`), run from normal Windows or Windows Safe Mode:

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
| `.\Invoke-DeckAmd.ps1 doctor` | No | Preflight check: hardware ID, OS, Test-Signing, Secure Boot, free space, `7z.exe`, `Inf2Cat.exe`. |
| `.\Invoke-DeckAmd.ps1 build` | No | Downloads/extracts official AMD installer (or uses `-InstallerPath` / `-ExtractedDir`), patches `amdkmdag.sys`, builds `amddeckoled.inf`, creates & signs `.cat`. |
| `.\Invoke-DeckAmd.ps1 install` | **Yes** | Trusts your local `.cer`, stages sidecars, installs signed set via `DiInstallDriverW(DIIRFLAG_INSTALL_AS_SET)`, prompts for full cold shutdown. |
| `.\Invoke-DeckAmd.ps1 ui` | **Yes** | Installs matching official `ccc2_install.exe` via `AMDSoftwareCompatibilityTool.exe`; pass `-DisablePowerSaverCap` to uncap 90 Hz OLED. |
| `.\Invoke-DeckAmd.ps1 verify` | No | Verifies active KMD/DriverStore hash, Event Log health, x64/x86 D3D9/11/12/Vulkan/OpenGL, live ADL2 capabilities, and VCN3 DXVA/AMF. |
| `.\Invoke-DeckAmd.ps1 rollback` | **Yes** | Manual rollback to stock Valve `u0403558.inf` (or `-TargetInf oemXX.inf`). |
| `.\Invoke-DeckAmd.ps1 check-updates` | No | Checks `drivers.amd.com` for the latest official WHQL `win11-c.exe` Adrenalin release (and optional GitHub Release tag status). |
| `.\Invoke-DeckAmd.ps1 release` | No | Builds a compact, self-contained prepatched Release ZIP (`Display2`-only), `SHA256SUMS.txt`, `patch-receipt.json`, `build-manifest.json`, and `release-notes.md`. |
| `.\Invoke-DeckAmd.ps1 clean` | No | Cleans temporary `.work/` staging artifacts (leaves installed driver and certificates untouched). |

---

## Automated GitHub Actions Release Pipeline

[`.github/workflows/release-driver.yml`](.github/workflows/release-driver.yml) automates building and verifying prepatched driver bundles on `windows-latest`:

- **Triggers:** Runs automatically every **Monday at 06:00 UTC** (`schedule`) and on demand via **Actions → Build & Release Prepatched Driver → Run workflow** (`workflow_dispatch` with `amd_version`, `patch_mode`, `draft`, `prerelease`, `force_rebuild`).
- **Verification Gates:** Runs `Test-RepoHygiene.ps1` + `Test-PatcherUnit.ps1`, verifies AMD's Authenticode signature on the downloaded `drivers.amd.com` installer, selectively extracts `Display2` only, validates the KMD patcher gate, builds the bundle, and smoke-tests the produced ZIP with `Install-Prepatched.ps1 -DryRun` before publishing.
- **Default Safe Mode (Zero Secrets Needed):** Produces an **unsigned prepatched ZIP** (`deck-amd-adrenalin-<ver>-oled-prepatched.zip`) as a **draft** GitHub Release. Each user's Steam Deck generates and signs with its own per-machine local test certificate via `Install-Prepatched.ps1` (zero shared root trust).
- **Optional Maintainer Configuration:**
  - Set repository variable `AUTO_PUBLISH_RELEASES = true` to publish scheduled releases automatically instead of creating drafts.
  - Optionally set repository secrets `SIGNING_PFX_BASE64` and `SIGNING_PFX_PASSWORD` to emit pre-signed bundles (`deck-amd-adrenalin-<ver>-oled-presigned.zip`); the ephemeral PFX is deleted immediately in a `finally` block. See [SECURITY.md](SECURITY.md) for tradeoffs.

---

## Documentation

- [**Architecture & KMD Patch Deep-Dive (`docs/ARCHITECTURE.md`)**](docs/ARCHITECTURE.md) — The `25.10.45.xx` vs `26.20.xx` branch split, all 13 KMD patches + 7 skipped-site guards, `KMD_ForceScatterGather=0` (C6-A), `KMD_TurboSyncControl=2` (C6-B), FSR 4.1 MLSR, AFMF 2.1, and why `DIIRFLAG_INSTALL_AS_SET` + cold shutdown is required.
- [**Unlocked Features & Hardware Limits (`docs/FEATURES.md`)**](docs/FEATURES.md) — Verified capabilities on Steam Deck OLED vs. genuine platform boundaries (SAM/ReBAR `!IsApu()`, WattMan vs. RyzenAdj, internal MIPI panel vs. external DP-Alt FreeSync/HDR, AFMF 2.1 + Chill 45→90 Hz guide).
- [**Troubleshooting & Recovery (`docs/TROUBLESHOOTING.md`)**](docs/TROUBLESHOOTING.md) — Cold shutdown vs. Code 43, Safe Mode recovery, blocking Windows Update driver overwrites, Vari-Bright OLED gamma fix, sleep/hibernate and docking tips.
- [**Security Model (`SECURITY.md`)**](SECURITY.md) — Local per-machine certificate model, upstream verification, and non-redistribution guarantee.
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
