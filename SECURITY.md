# Security Policy

## Trust & Signing Model

`deck-amd-adrenalin` is designed so that **no proprietary binaries and no shared signing keys are ever committed or redistributed**:

1. **Official Upstream Downloads Only**
   - AMD Adrenalin installers are downloaded directly by the user's machine from AMD's official CDN (`drivers.amd.com`) or supplied locally via `-InstallerPath`.
   - Before extraction, `Build-Package.ps1` validates the installer's **Authenticode digital signature** (confirming a valid signature from `Advanced Micro Devices, Inc.`) and checks its **SHA-256 hash** against the pinned release recipe (e.g., `recipes/26.12.1.json`).
   - All AMD User-Mode Drivers (UMDs), Vulkan/OpenGL runtimes, AMF media libraries, sidecar components (`AMDWIN`, `AMDOCL`, `AMDFENDR`, `AMDXE`, `AMDFDANS`), and the Adrenalin UI (`ccc2_install.exe`) remain **100% untouched and original AMD/Microsoft-signed**.

2. **Per-Machine Local Test-Signing Certificate (No Shared Private Key)**
   - Modifying even a single byte of `amdkmdag.sys` invalidates AMD/Microsoft's WHQL catalog signature.
   - Instead of distributing a shared `.pfx` private key (which would be a severe supply-chain vulnerability), `deck-amd-adrenalin` generates a **unique, per-machine self-signed code-signing certificate** (`CN=Deck AMD Adrenalin Local Test Signing`) locally inside the user's Windows certificate store (`Cert:\CurrentUser\My`).
   - During `install`, only the public `.cer` certificate is added to `LocalMachine\Root` and `LocalMachine\TrustedPublisher` so Windows Test-Signing accepts your locally built `amdkmdag.sys` and `amddeckoled.cat`.
   - Your private key never leaves your machine and is excluded from Git via `.gitignore`.

3. **Kernel Signing & Anti-Cheat Implications**
   - Running a locally patched KMD requires **Secure Boot OFF** and Windows **Test-Signing ON** (`bcdedit /set testsigning on`).
   - **Important:** Enabling Test-Signing reduces Windows kernel code-integrity enforcement and will cause strict kernel-level anti-cheat systems (such as Riot Vanguard, BattlEye, Easy Anti-Cheat, FACEIT, and Ricochet) to refuse to launch.
   - Do **not** use this toolkit on a machine where kernel anti-cheat compatibility or Secure Boot attestation is required.

4. **Safe Manual Recovery (Zero Automatic Rollback Timers)**
   - `deck-amd-adrenalin` deliberately does **not** install background services, scheduled dead-man tasks, or automatic rollback timers that could unexpectedly alter your display driver mid-boot.
   - Rollback to Valve's stock WHQL driver (`u0403558.inf`) is strictly explicit and manual via `.\Invoke-DeckAmd.ps1 rollback` (usable from normal Windows or Safe Mode).

5. **Non-Redistribution Guarantee**
   - This repository contains **only** GPL-3.0 PowerShell source code, patch offset/pattern recipes, tests, and documentation.
   - Zero AMD, Valve, Microsoft, or OEM binaries are stored in Git or attached to GitHub Releases.

## Reporting a Vulnerability

If you discover a security issue in the build, patching, signing, or installation scripts (for example, unsafe download handling, command injection, or certificate scope bugs):

- Please use GitHub's **Private Vulnerability Reporting** ("Security" tab -> "Report a vulnerability") on `LavX/deck-amd-adrenalin`, or open a minimal issue requesting private contact if private reporting is unavailable.
- Include reproduction steps, affected script paths, and Windows build / PowerShell version details.
- Please do **not** report upstream AMD driver vulnerabilities here—report those directly to [AMD Product Security](https://www.amd.com/en/resources/product-security.html).
