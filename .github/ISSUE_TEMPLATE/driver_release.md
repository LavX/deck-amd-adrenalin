---
name: New AMD Driver Release Recipe
about: Request or report test results for a newer 25.10.45.xx AMD Adrenalin release
title: "[Release]: AMD Adrenalin "
labels: [ "driver-release" ]
---

## Target AMD Software: Adrenalin Edition Release

- **Adrenalin Version:** (e.g., `27.1.1`)
- **Official Release Notes URL:** (e.g., `https://www.amd.com/en/resources/support-articles/release-notes/RN-RAD-WIN-...`)
- **Installer Filename:** (must be the unified RDNA 1/2/3/4 installer containing `Display2`, NOT the Polaris/Vega legacy build)
- **Installer SHA-256:**
- **`Display2` Driver Store Version:** (e.g., `32.0.21045.xxxxx` — confirm it is still on the `25.10.45.xx` RDNA 1/2 branch)
- **Pristine `Display2` `amdkmdag.sys` SHA-256:**

## Portable Auto-Pattern Mode Test (`-PatchMode Auto`)

- [ ] `.\Invoke-DeckAmd.ps1 build -InstallerPath <installer.exe> -PatchMode Auto` succeeded
- [ ] `.\Invoke-DeckAmd.ps1 install` + full cold shutdown booted cleanly to `800x1280 @ 90 Hz` (`ProblemCode 0`)
- [ ] `.\Invoke-DeckAmd.ps1 ui -DisablePowerSaverCap` succeeded
- [ ] `.\Invoke-DeckAmd.ps1 verify` passed 10/10 Graphics APIs, ADL2 unlocks, VCN3 AMF/DXVA, and zero Event Log errors

## Output / Notes

```text
# Paste build/patch summary or verify output here (redact personal paths)
```
