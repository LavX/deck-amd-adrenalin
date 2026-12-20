# Troubleshooting & Recovery Guide

---

## 1. Code 43 / Software-DOD Fallback After Installation

**Symptom:** Display Adapter shows yellow bang (`Code 43`) in Device Manager or drops to Microsoft Basic Display Driver after installing.

**Cause:** Warm Windows reboots (`Restart`) or live PnP driver restarts do **not** cleanly reinitialize the `25.10.45.xx` Van Gogh KMD when transitioning from an older driver or during hot reloads.

**Fix:**
1. Always install with `.\Invoke-DeckAmd.ps1 install` (which stages via `DiInstallDriverW(DIIRFLAG_INSTALL_AS_SET)`).
2. Perform a **full cold shutdown** instead of Restart:
   ```powershell
   shutdown /s /t 0
   ```
3. Wait **10 seconds** after the fan and power LED turn off, then press the Power button.

---

## 2. Black Screen with Live Cursor (or Blank Display on Boot)

**Cause:** On `25.10.45.xx`, scatter-gather scanout defaults to ON for `DEV_1435` unless `KMD_ForceScatterGather = 0` is present in `[ati2mtag_VanGogh_SoftwareDeviceSettings]`.

**Check:**
- Ensure you built the package with `.\Invoke-DeckAmd.ps1 build` (which bakes `KMD_ForceScatterGather=0` into `amddeckoled.inf`).
- If you ever get stuck on a black screen on boot, recover cleanly in **Safe Mode** (see Section 3).

---

## 3. Manual Safe-Mode Recovery (Zero Automatic Rollback Timers)

`deck-amd-adrenalin` deliberately never arms automatic rollback tasks or dead-man timers. You remain in complete control of recovery:

### Entering Windows Safe Mode
1. Power on the Steam Deck and interrupt Windows boot 3 times (or hold **Shift** while clicking **Restart** -> **Troubleshoot** -> **Advanced options** -> **Startup Settings** -> **Restart**).
2. Press **4** (or **F4**) for **Enable Safe Mode**.
3. Open an **Administrator PowerShell 5.1** window in the `deck-amd-adrenalin` folder.

### Rolling Back to Stock Valve Driver
```powershell
.\Invoke-DeckAmd.ps1 rollback
```
This auto-discovers Valve's staged WHQL driver (`u0403558.inf` / `32.0.11002.*`) in the Windows DriverStore and rebinds `PCI\VEN_1002&DEV_1435` cleanly.

If you want to roll back to a specific staged Display INF instead:
```powershell
pnputil /enum-drivers /class Display
.\Invoke-DeckAmd.ps1 rollback -TargetInf oem10.inf
```
Then perform a **full cold shutdown** (`shutdown /s /t 0`) and power back on.

---

## 4. Blocking Windows Update from Overwriting Your Driver

Windows Update may attempt to push Valve's older `32.0.11002.3007` package over your custom-signed `26.12.1` driver, causing version mismatches or breaking Adrenalin UI.

**Recommended Fixes (choose one or both):**

- **Group Policy (Windows 11 Pro — cleanest):**
  1. Run `gpedit.msc`.
  2. Navigate to **Computer Configuration -> Administrative Templates -> Windows Components -> Windows Update -> Manage updates offered from Windows Update**.
  3. Enable **Do not include drivers with Windows Updates**.
- **Registry Equivalent (works on Home & Pro):**
  ```powershell
  New-Item -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' -Force | Out-Null
  Set-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' `
      -Name 'ExcludeWUDriversInQualityUpdate' -Type DWord -Value 1
  ```
- **Targeted Hide (`wushowhide.diagcab`):** Use Microsoft's *Show or Hide Updates* troubleshooter to hide only the `Advanced Micro Devices, Inc. - Display` driver update while keeping other driver updates enabled.

---

## 5. Washed-Out Colors or Automatic Brightness Shifts on OLED

**Cause:** **AMD Vari-Bright** dynamically alters panel gamma/contrast based on image content, which looks washed out on the Steam Deck OLED panel.

**Fix:**
1. Open **AMD Software: Adrenalin Edition**.
2. Go to **Gaming -> Display**.
3. Toggle **Vari-Bright** to **Disabled**.

---

## 6. Games Stuck at 60 FPS on the 90 Hz OLED Display

**Cause:** Adrenalin's first-run wizard can leave `PROFILE_POWERSAVER` active, enabling **Radeon Chill** at `60 / 60 FPS`.

**Fix:**
```powershell
.\Invoke-DeckAmd.ps1 ui -DisablePowerSaverCap
```
Or open **AMD Software -> Gaming -> Graphics**, switch the global profile from **Power Saving** to **Default / Custom**, and disable global **Radeon Chill** (use per-game Chill profiles instead).

---

## 7. Sleep / Resume, Audio Static & External Docking

- **Prefer Hibernate or Shutdown over Modern Standby (S0):** Windows Modern Standby on Van Gogh APUs can cause wake hangs, TDRs, or battery drain in carrying cases. Configure the power button to **Hibernate** in *Control Panel -> Power Options*.
- **OLED Post-Sleep Speaker Static:** If waking from sleep causes screeching audio static on the built-in speakers, open **Device Manager -> Sound, video and game controllers**, right-click the Nuvoton / AMD audio codec, select **Disable device**, then **Enable device**.
- **OLED Bluetooth Sleep BSODs (`0x10D` / `0x9F`):** Valve's stock Qualcomm `qcbtuart.sys` Bluetooth driver has a known pool-exhaustion/power-timeout bug unrelated to the GPU driver (see community fixes in `wzpyh/steamdeck-windows-drivers`).
- **External Monitors & USB-C Docks:**
  - Wake the Steam Deck **before** plugging it into a USB-C dock/hub for the most reliable display handshake.
  - If an external display blanks out or shows "Out of Range", press **`Win + Ctrl + Shift + B`** to reset the display pipeline without rebooting.

---

## 8. Browser Video Stuttering / Flickering on `26.12.1`

Some Radeon RX 6000 / RDNA 2 users have reported occasional web-browser video stuttering or short frame loops under hardware acceleration on `26.12.1` (Chrome, Edge, Firefox).

**Workarounds:**
1. Toggle **Use graphics acceleration when available** OFF in browser settings, **or**
2. If you notice Chromium/overlay flickering during Alt-Tab, disable Windows Multi-Plane Overlay (MPO):
   ```powershell
   Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\Dwm' -Name 'OverlayTestMode' -Type DWord -Value 5
   ```
   (Remove `OverlayTestMode` and reboot to restore MPO.)

---

## 9. `Inf2Cat.exe` or `7z.exe` Not Found During `build`

Run:
```powershell
.\Invoke-DeckAmd.ps1 build -AutoBootstrap
```
- `Inf2Cat.exe` is fetched automatically into `.tools\wdk\` from Microsoft's official NuGet package (`Microsoft.Windows.WDK.x64`) — no multi-GB WDK MSI install required.
- `7z.exe` is auto-detected from `PATH` or `C:\Program Files\7-Zip\7z.exe`, or installed via `winget install -e --id 7zip.7zip` when `-AutoBootstrap` is passed.
- Ensure at least **5 GB free** on the drive hosting the repo (extraction + signed build staging lives in `.work/`).

---

## 10. `Adrenalin` UI Shows Version Mismatch or Fails to Open

1. Confirm the new driver is actually active after a full cold shutdown (`.\Invoke-DeckAmd.ps1 verify` -> `DriverVersion` should be `32.0.21045.35002`).
2. Re-run `.\Invoke-DeckAmd.ps1 ui -DisablePowerSaverCap` as Administrator.
3. Verify `RadeonSoftware.exe` starts cleanly and matches `26.12.1`.
