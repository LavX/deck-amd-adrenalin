# Security Policy

## Trust & Signing Model

`deck-amd-adrenalin` is designed so that **no proprietary binaries and no shared signing keys are ever committed or redistributed**:

1. **Official Upstream Downloads Only**
   - AMD Adrenalin installers are downloaded directly by the user's machine from AMD's official CDN (`drivers.amd.com`) or supplied locally via `-InstallerPath`.
   - Before extraction, `Build-Package.ps1` validates the installer's **Authenticode digital signature** (confirming a valid signature from `Advanced Micro Devices, Inc.`) and checks its **SHA-256 hash** against the pinned release recipe (e.g., `recipes/26.12.1.json`).
   - All AMD User-Mode Drivers (UMDs), Vulkan/OpenGL runtimes, AMF media libraries, sidecar components (`AMDWIN`, `AMDOCL`, `AMDFENDR`, `AMDXE`, `AMDFDANS`), and the Adrenalin UI (`ccc2_install.exe`) remain **100% untouched and original AMD/Microsoft-signed**.

2. **Two Release Signing Models (Per-Machine Local Signing by Default)**
   - Modifying even a single byte of `amdkmdag.sys` invalidates AMD/Microsoft's WHQL catalog signature.
   - **Default Model (Recommended — Unsigned Prepatched Releases & Local Source Builds):**
     - Neither the repository nor default GitHub Releases ship a shared `.pfx` private key (which would create a supply-chain risk if compromised).
     - Both `.\Invoke-DeckAmd.ps1 build` and the 1-click `Install-Prepatched.ps1` script inside an unsigned prepatched Release ZIP generate a **unique, per-machine self-signed code-signing certificate** (`CN=Deck AMD Adrenalin Local Test Signing`) locally inside your Windows certificate store (`Cert:\CurrentUser\My`), build `amddeckoled.cat`, sign `amdkmdag.sys` + `amddeckoled.cat` locally, and verify `133/133` catalog members via WinTrust `CryptCAT` before installation.
     - During installation, only your own public `.cer` certificate is trusted in `LocalMachine\Root` and `LocalMachine\TrustedPublisher`. Your private key never leaves your Steam Deck and is excluded from Git via `.gitignore`.
   - **Optional CI Pre-Signed Model (`SIGNING_PFX_BASE64` Secret):**
     - Maintainers or forks may optionally configure `SIGNING_PFX_BASE64` and `SIGNING_PFX_PASSWORD` as GitHub Actions Secrets so `.github/workflows/release-driver.yml` produces a pre-signed bundle (`deck-amd-adrenalin-<ver>-oled-presigned.zip`).
     - In CI, the PFX is decoded to an ephemeral runner temp file, imported temporarily, removed from both disk (`finally` block) and the runner store immediately after signing, and only the public `.cer` is bundled.
     - **Why Per-Machine Local Signing Is Safer:** Trusting a single maintainer's test-signing certificate in `LocalMachine\Root` grants trust to anything signed by that key. Per-machine local signing avoids any shared root trust and is therefore the default.

3. **Kernel Signing & Anti-Cheat Implications**
   - Running a locally patched KMD requires **Secure Boot OFF** and Windows **Test-Signing ON** (`bcdedit /set testsigning on`).
   - **Important:** Enabling Test-Signing reduces Windows kernel code-integrity enforcement and will cause strict kernel-level anti-cheat systems (such as Riot Vanguard, BattlEye, Easy Anti-Cheat, FACEIT, and Ricochet) to refuse to launch.
   - Do **not** use this toolkit on a machine where kernel anti-cheat compatibility or Secure Boot attestation is required.

4. **Safe Manual Recovery (Zero Automatic Rollback Timers)**
   - `deck-amd-adrenalin` deliberately does **not** install background services, scheduled dead-man tasks, or automatic rollback timers that could unexpectedly alter your display driver mid-boot.
   - Rollback to Valve's stock WHQL driver (`u0403558.inf`) is strictly explicit and manual via `.\Invoke-DeckAmd.ps1 rollback` (usable from normal Windows or Safe Mode).

5. **Repository vs. Release Binary Separation**
   - The Git repository contains **only** GPL-3.0 PowerShell source code, patch offset/pattern recipes, tests, and documentation—zero AMD, Valve, Microsoft, or OEM binaries are ever committed to Git.
   - Automated GitHub Releases (produced by `.github/workflows/release-driver.yml`) attach convenience prepatched driver bundles built directly from Authenticode-verified official `drivers.amd.com` installers alongside `SHA256SUMS.txt`, `patch-receipt.json`, and `build-manifest.json` for full auditability. Proprietary AMD driver files in Release assets remain subject to AMD's license terms.

## Reporting a Vulnerability

If you discover a security issue in the build, patching, signing, or installation scripts (for example, unsafe download handling, command injection, or certificate scope bugs):

- Please use GitHub's **Private Vulnerability Reporting** ("Security" tab -> "Report a vulnerability") on `LavX/deck-amd-adrenalin`, or open a minimal issue requesting private contact if private reporting is unavailable.
- Include reproduction steps, affected script paths, and Windows build / PowerShell version details.
- Please do **not** report upstream AMD driver vulnerabilities here—report those directly to [AMD Product Security](https://www.amd.com/en/resources/product-security.html).
