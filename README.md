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
- **Zero Redistributed Binaries:** This repository contains **zero** AMD, Valve, Microsoft, or OEM binaries and **zero** signing keys. Official AMD installers are downloaded directly from `drivers.amd.com` on your machine, verified via Authenticode + SHA-256, and signed using a per-machine self-signed certificate generated locally in your Windows cert store.
- **Cold Shutdown Required for Activation:** Do **not** use Restart after `install`. The `25.10.45.xx` KMD requires `DIIRFLAG_INSTALL_AS_SET` staging followed by a **full cold shutdown** (`shutdown /s /t 0`) so hardware initializes cleanly without Code 43.
- **No Automatic Rollback Timers:** Rollback is strictly explicit and manual via `.\Invoke-DeckAmd.ps1 rollback` (works in normal Windows and Safe Mode).

---

## Quick Start

Open an **elevated (Administrator) Windows PowerShell 5.1** window in the repository folder:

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
| `.\Invoke-DeckAmd.ps1 clean` | No | Cleans temporary `.work/` staging artifacts (leaves installed driver and certificates untouched). |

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

## License

Licensed under the **GNU General Public License v3.0** — see [LICENSE](LICENSE) for the full verbatim license text.
