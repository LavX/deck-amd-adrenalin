---
name: Bug Report
about: Report a bug with building, patching, installing, or verifying a driver
title: "[Bug]: "
labels: [ "bug" ]
---

## Summary

A clear and concise description of what went wrong.

## Environment

- **Steam Deck Model:** OLED (`DEV_1435`) / Other (specify Hardware ID)
- **BIOS Version:** (e.g., `F7G0112`)
- **UMA Frame Buffer Size:** (e.g., `4 GB`)
- **Windows 11 Version / Build:** (output of `winver`, e.g., `25H2 26200.7623`)
- **Target Adrenalin Version / Recipe:** (e.g., `26.12.1` / `recipes/26.12.1.json` / `-PatchMode Auto`)
- **Test-Signing / Secure Boot:** (`bcdedit /enum {current}` -> `testsigning Yes`, Secure Boot OFF)

## Steps to Reproduce

1. Command run (e.g., `.\Invoke-DeckAmd.ps1 build` or `.\Invoke-DeckAmd.ps1 install`)
2. Did you perform a **full cold shutdown** (`shutdown /s /t 0`) rather than Restart? (Yes / No)
3. Exact error message or observed behavior

## Verification & Diagnostic Output

Please paste the relevant output from `.\Invoke-DeckAmd.ps1 doctor` and/or `.\Invoke-DeckAmd.ps1 verify` (redact any personal username/paths if present).

```text
# Paste output here
```

## Additional Context

Any relevant Event Viewer entries (`System` log `Display` / `amdkmdag` / `amduw23g` / `4101`), external dock details, or game-specific symptoms.
