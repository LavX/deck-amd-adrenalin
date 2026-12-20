# Contributing to `deck-amd-adrenalin`

Contributions are welcome—especially new `25.10.45.xx` Adrenalin release recipes, hardware test reports, probe improvements, and documentation updates.

## Ground Rules

1. **Zero Proprietary Binaries or Secrets:** Never commit `.exe`, `.msi`, `.sys`, `.dll`, `.cat`, `.pfx`, `.cer`, private keys, or personal paths. All PRs must pass `tests/Test-RepoHygiene.ps1`.
2. **Pure Windows PowerShell 5.1 Compatibility:** All shipped runtime scripts must run on stock Windows 11 **Windows PowerShell 5.1** (`powershell.exe`) with zero Python, `pip`, or third-party module dependencies. Inline C# (`Add-Type`) is welcome where Win32/PE/ADL2 interop is required.
3. **No Automatic Rollback Timers:** Recovery must remain strictly explicit (`.\Invoke-DeckAmd.ps1 rollback`). Do not add scheduled dead-man switches or background rollback daemons.
4. **GPL-3.0 Licensing:** All contributions are licensed under the GNU General Public License v3.0 (`LICENSE`).

## Testing a New `25.10.45.xx` Adrenalin Release

AMD's unified RDNA 1/2/3/4 installer bundles two display branches:
- `Display\` (`26.20.xx` / `32.0.320xx.xxxx`): RDNA 3 & 4 only — **drops Van Gogh (`family 0x90`)** and is unsupported.
- `Display2\` (`25.10.45.xx` / `32.0.21045.xxxxx`): RDNA 1 & 2 — **retains full Van Gogh (`DEV_163F`) / DCN 3.01 / VCN3 support**.

To test and add a new `25.10.45.xx` release:

1. **Download the official combined RDNA installer** from AMD (`RN-RAD-WIN-26-xx-x`) and record its SHA-256 (`Get-FileHash <installer.exe> -Algorithm SHA256`).
2. **Test portable Auto-pattern mode first:**
   ```powershell
   .\Invoke-DeckAmd.ps1 build -InstallerPath .\whql-amd-software-adrenalin-edition-<ver>-win11-c.exe -PatchMode Auto
   ```
   Verify that `src\Patch-VanGoghKmd.ps1` cleanly locates:
   - The AMDGCF internal verifier stub
   - The removed VCE SWIP-12 registration branch
   - All real `.text` / `.rdata` TTL (`0xDEADCAFE`) / `.data` PCI membership / `.data` family-`0x90` ASIC caps / `PAGEKMDD` `0x163F` sites
   - While skipping non-PCI-ID sites (`.rdata` float `1.0f`, `PAGED3PR`, `PAGEDCIR`).
3. **Author a pinned recipe JSON** under `recipes\<version>.json` following the schema of `recipes\26.12.1.json`:
   - Official `drivers.amd.com` URL + installer SHA-256
   - Target `Display2` driver version and pristine `amdkmdag.sys` SHA-256
   - Expected unsigned patched `amdkmdag.sys` SHA-256
   - Explicit patch list (`id`, `offset`, `before`, `after`, `description`) and skipped-site guard list.
4. **Verify end-to-end on real Steam Deck OLED (`DEV_1435`) hardware:**
   - Install via `.\Invoke-DeckAmd.ps1 install` -> **full cold shutdown** -> power on
   - Upgrade Adrenalin UI via `.\Invoke-DeckAmd.ps1 ui -DisablePowerSaverCap`
   - Run `.\Invoke-DeckAmd.ps1 verify` and confirm 10/10 Graphics API pass (x64+x86 D3D9/D3D11/D3D12/Vulkan/OpenGL), ADL2 (`MLSR_FSR4=1`, `TurboSync=1`, `AFMF=1`, `RSR=1`), VCN3 AMF/DXVA, and zero Event Log TDRs/errors.

## Running Local Tests

Run both automated test suites in Windows PowerShell 5.1 before opening a PR:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-RepoHygiene.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-PatcherUnit.ps1
```

If you have an extracted pristine `26.12.1` `Display2` KMD locally, you can also run the full real-binary equivalence check:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-PatcherUnit.ps1 `
    -ExtractedKmdPath <path-to-26.12.1-Display2-amdkmdag.sys>
```

## Pull Request Checklist

- [ ] Both `tests\Test-RepoHygiene.ps1` and `tests\Test-PatcherUnit.ps1` pass with exit code `0`.
- [ ] All PowerShell files parse cleanly under Windows PowerShell 5.1.
- [ ] No proprietary binaries, certificates, keys, or personal paths are included.
- [ ] New recipes include verified `verify` probe output in the PR description.
