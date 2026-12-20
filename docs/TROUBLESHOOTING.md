# Troubleshooting & Recovery Guide

---

## 1. Code 43 / Software-DOD Fallback After Installation

**Symptom:** Display Adapter shows yellow bang (`Code 43`) in Device Manager or drops to Microsoft Basic Display Driver after installing.

**Cause:** Warm Windows reboots (`Restart`) or live PnP driver restarts do **not** cleanly reinitialize the `25.10.45.xx` Van Gogh KMD when transitioning from an older driver or during hot reloads.

**Fix:**
1. Always install with `.\Invoke-DeckAmd.ps1 install` or `.\Install-Prepatched.ps1` (which stage via `DiInstallDriverW(DIIRFLAG_INSTALL_AS_SET)`).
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
1. Power on the Steam Deck and interrupt Windows boot 3 times (or hold **Shift** while clicking **Restart** → **Troubleshoot** → **Advanced options** → **Startup Settings** → **Restart**).
2. Press **4** (or **F4**) for **Enable Safe Mode**.
3. Open an **Administrator PowerShell 5.1** window in the `deck-amd-adrenalin` folder (or inside `tools\` of an extracted Release ZIP).

### Rolling Back to Stock Valve Driver
```powershell
.\Invoke-DeckAmd.ps1 rollback
```
This automatically pauses any active Windows Update GPU lock, auto-discovers Valve's staged WHQL driver (`u0403558.inf` / `32.0.11002.*`) in the Windows DriverStore, and rebinds your Steam Deck GPU cleanly.

If you want to roll back to a specific staged Display INF instead:
```powershell
pnputil /enum-drivers /class Display
.\Invoke-DeckAmd.ps1 rollback -TargetInf oem10.inf
```
Then perform a **full cold shutdown** (`shutdown /s /t 0`) and power back on.

---

## 4. Blocking Windows Update from Overwriting Your Driver (`wu-lock` / `wu-unlock`)

Windows Update may silently downgrade your custom `26.12.1` driver back to Valve's older `32.0.11002.3007` package.

### Recommended Method: Built-In Granular `wu-lock` (Works on BOTH Windows 11 Home & Pro)
```powershell
# Lock Windows Update from installing drivers for your Steam Deck GPU PCI IDs only
.\Invoke-DeckAmd.ps1 wu-lock

# Check current lock status
.\Invoke-DeckAmd.ps1 doctor

# Remove the lock cleanly at any time (preserves any unrelated user DenyDeviceIDs entries)
.\Invoke-DeckAmd.ps1 wu-unlock
```
- Uses `HKLM\SOFTWARE\Policies\Microsoft\Windows\DeviceInstall\Restrictions\DenyDeviceIDs` strictly for Steam Deck GPU PCI IDs (`DEV_1435` / `DEV_163F`), so all other Windows and driver updates continue normally.
- `Invoke-DeckAmd.ps1 install`, `Install-Prepatched.ps1`, and `rollback` **automatically pause and re-arm** the WU GPU lock during installation so you never lock yourself out of future updates.

### Alternative Global Policy (Optional)
If you also want to stop Windows Update from bundling *any* drivers in quality updates:
```powershell
New-Item -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' -Force | Out-Null
Set-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' `
    -Name 'ExcludeWUDriversInQualityUpdate' -Type DWord -Value 1
```

---

## 5. OpenCL Missing (`CL_PLATFORM_NOT_FOUND_KHR`) or AMD AI Noise Suppression Missing

**Symptom:** `clinfo` / GPU compute apps report `CL_PLATFORM_NOT_FOUND_KHR (-1001)`, or AMD Dynamic Audio Noise Suppression is unavailable in Adrenalin.

**Cause:** Windows left `SWC\AMDOCL*` bound to Valve's older `32.0.11002.3007` sidecar or left `SWC\AMDFDANS*` on Microsoft's inbox `c_swcomponent.inf`.

**Fix (Admin PowerShell 5.1):**
```powershell
.\Invoke-DeckAmd.ps1 bind-sidecars
```
*(Or run `.\Install-UiBundle.ps1` from the companion `ui.zip` Release bundle, which binds WHQL sidecars automatically.)*  
Verify afterward with `.\Invoke-DeckAmd.ps1 verify` — it checks live OpenCL platform/CUs and `AMDOCL`/`AMDFDANS` sidecar versions.

---

## 6. CRITICAL OLED CRU Refresh-Rate Warning (`60 / 80 / 90 Hz` vs. `40 / 45 Hz`)

**Warning:** **Do NOT force raw `40 Hz` or `45 Hz` timings** or import old LCD `.bin` EDID files onto the Steam Deck OLED (`VLV3003` / `ANX7530`) in CRU (Custom Resolution Utility) — the Samsung OLED timing block frequently responds with **black screens, green tinting, or gamma corruption**.

**Safe Refresh-Rate Workflow on Steam Deck OLED:**
1. Keep native **`90 Hz`** (`800×1280 @ 90.004 Hz`), or add only tested intermediate rates (**`60 Hz`** or **`80 Hz`**) in CRU using the native `90 Hz` timing block as a template (portrait `800×1280`).
2. To get tear-free 40 FPS or 45 FPS frame pacing:
   - Lock **40 FPS at `80 Hz`** (via Radeon Chill or RTSS), **or**
   - Lock **45 FPS at `90 Hz`** (or pair **45 FPS Chill + AFMF 2.1** for smooth 90 Hz output!).
3. **OLED Color Accuracy:** `v1.1.0` disables **AMD Vari-Bright** automatically via INF (`PP_VariBrightFeatureEnable=0`, `DALRULE_DISABLEVARIBRIGHTBYDEFAULT=1`). To clamp wide-gamut DCI-P3 desktop oversaturation, enable **Windows 11 Auto Color Management (ACM)** under *Settings → System → Display → Color profile*, or assign a calibrated Samsung OLED `.icc` profile via `colorcpl`.

---

## 7. Games Stuck at 60 FPS on the 90 Hz OLED Display

**Cause:** Adrenalin's first-run wizard can leave `PROFILE_POWERSAVER` active, enabling **Radeon Chill** at `60 / 60 FPS`.

**Fix:**
```powershell
.\Invoke-DeckAmd.ps1 ui -DisablePowerSaverCap
```
Or open **AMD Software → Gaming → Graphics**, switch the global profile from **Power Saving** to **Default / Custom**, and disable global **Radeon Chill** (use per-game Chill profiles instead).

---

## 8. Sleep / Resume, OLED Audio Static, Bluetooth BSODs & Docking

- **Prefer Hibernate (S4) or Shutdown over Modern Standby (S0):** Windows sleep on Van Gogh APUs with modded drivers frequently causes wake hangs, TDRs, or battery drain in carrying cases. Configure the power button to **Hibernate** in *Control Panel → Power Options*.
- **DO NOT Overwrite Valve's OLED Audio Drivers:** Never install generic desktop AMD ACP audio (`amdacpbus` / `amdacpafd`) over Valve's OLED 3-codec stack (`cs35l41.inf`, `NAU88L21.inf`, `amdi2scodec.inf`) — doing so breaks internal speakers. (`deck-amd-adrenalin` strictly installs `Display2` + WHQL display/compute/noise-suppression sidecars and never touches ACP audio.)
- **OLED Post-Sleep Speaker Static:** If waking from sleep causes loud speaker static, open **Device Manager → Sound, video and game controllers**, right-click the Nuvoton / Cirrus Logic audio codec, select **Disable device**, then **Enable device**.
- **OLED Bluetooth Sleep BSOD Advisory (`qcbtuart.sys` `1.0.0.14` — `0x10D` / `0x9F`):** Valve's stock Qualcomm QCA206x UART Bluetooth driver has a known nonpaged-pool leak (`0x10D`) and power-state timeout (`0x9F`) bug unrelated to the GPU driver. `.\Invoke-DeckAmd.ps1 doctor` checks whether unpatched `qcbtuart.sys 1.0.0.14` is installed on OLED and prints an advisory; for community binary fixes, see [`wzpyh/steamdeck-windows-drivers`](https://github.com/wzpyh/steamdeck-windows-drivers) (`bluetooth/`).
- **External Monitors & USB-C Docks:**
  - Wake the Steam Deck **before** plugging it into a USB-C dock/hub for the most reliable display handshake.
  - If an external display blanks out or shows "Out of Range", press **`Win + Ctrl + Shift + B`** to reset the display pipeline without rebooting.

---

## 9. Browser Video Stuttering / Flickering on `26.12.1`

Some Radeon RX 6000 / RDNA 2 users have reported occasional web-browser video stuttering or short frame loops under hardware acceleration on `26.12.1` (Chrome, Edge, Firefox).

**Workarounds:**
1. Toggle **Use graphics acceleration when available** OFF in browser settings, **or**
2. If you notice Chromium/overlay flickering during Alt-Tab, disable Windows Multi-Plane Overlay (MPO):
   ```powershell
   Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\Dwm' -Name 'OverlayTestMode' -Type DWord -Value 5
   ```
   (Remove `OverlayTestMode` and reboot to restore MPO.)

---

## 10. `Inf2Cat.exe` or `7z.exe` Not Found During `build`

Run:
```powershell
.\Invoke-DeckAmd.ps1 build -AutoBootstrap
```
- `Inf2Cat.exe` is fetched automatically into `.tools\wdk\` from Microsoft's official NuGet package (`Microsoft.Windows.WDK.x64`) — no multi-GB WDK MSI install required.
- `7z.exe` is auto-detected from `PATH` or `C:\Program Files\7-Zip\7z.exe`, or installed via `winget install -e --id 7zip.7zip` when `-AutoBootstrap` is passed.
- Ensure at least **5 GB free** on the drive hosting the repo (extraction + signed build staging lives in `.work/`).

---

## 11. `Adrenalin` UI Shows Version Mismatch or Fails to Open

1. Confirm the new driver is active after a full cold shutdown (`.\Invoke-DeckAmd.ps1 verify` → `DriverVersion` should be `32.0.21045.35002`).
2. Re-run `.\Invoke-DeckAmd.ps1 ui -FetchUi -DisablePowerSaverCap` (or `.\Install-UiBundle.ps1` from `deck-amd-adrenalin-<ver>-ui.zip`) as Administrator.
3. Verify `RadeonSoftware.exe` starts cleanly and matches `26.12.1`.
