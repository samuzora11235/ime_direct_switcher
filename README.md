<p align="center">
  <img src="assets/ime_switch.png" width="96" alt="IME Direct Switcher icon" />
</p>

<p align="center">
  <strong>English</strong> | <a href="README.zh.md">简体中文</a>
</p>

# IME Direct Switcher

Fast, non-blocking Windows input method switcher powered by AutoHotkey v2 and a
lightweight native TSF hook DLL.

Map **`Win+X`** (`X = 1, 2, 3, ...`) directly to any user-configured list of
keyboard layouts and TSF text services (IMEs) — switching in **~10–20 ms**
without cycling through `Win+Space`, without freezing Chromium/Electron windows,
and without restarting `explorer.exe`.

## Hotkeys

| Hotkey | Action |
| --- | --- |
| `Win+0` | Open the interactive slot manager & installed profile inspector GUI |
| `Win+1`, `Win+2`, ... | Switch directly to configured slot `X` in `ime_switch.ini` |

- When all configured slots are single digits (`1..9`), only configured keys are
  hooked; unused `Win+1..9` shortcuts remain available to the Windows taskbar.
- If any slot `>= 10` is configured, hold `Win` and type the digits (e.g.
  `Win+1` then `0` for slot `10`; non-prefix digits still fire immediately on
  key-down, and prefix digits commit as soon as `Win` is released).
- Switching to a Chinese TSF input method also normalises it to an open,
  native (Chinese) input mode, even if it was left in English mode before.

## Quick Start

### Option A — Portable Release (Zero Install)

1. Download and unzip `ime_switch-<version>-win64-portable.zip` from Releases.
2. Double-click `ime_switch.exe` (bundles AutoHotkey v2 runtime; no installation
   required).
3. On first run, `ime_switch.ini` is auto-generated from your Windows installed
   input methods in order.
4. Press `Win+0` (or right-click the tray icon → **Configure IME Slots...**) to
   add, remove, or reorder `Win+X` bindings with instant live reload.
5. Optional: run `install_startup.ps1` to launch automatically on Windows sign-in
   (`uninstall_startup.ps1` removes it).

### Option B — Run from Source

Requires [AutoHotkey v2](https://www.autohotkey.com/):

```powershell
AutoHotkey64.exe ime_switch.ahk
```

Running as Administrator is recommended so `Win+X` also works over elevated
windows and overrides taskbar shortcuts cleanly (the tray menu provides a
**Restart as Administrator** item).

## Configuration (`ime_switch.ini`)

You can edit `ime_switch.ini` either via the `Win+0` GUI or directly in any
UTF-8 editor, then click **Reload Config** in the tray menu:

```ini
[Settings]
FastTimeoutMs=120
LayoutVerifyMs=80
ShowSwitchToast=0

[Slots]
1=0409:00000409 | English (US)
2=0804:{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}{FA550B04-5AD7-411F-A5AC-CA038EC515D7} | Microsoft Pinyin
3=0804:{A3F4CDED-B1E9-41EE-9CA6-7B4D0DE6CB0A}{3D02CAB6-2B8E-4781-BA20-1C9267529467} | Weasel
4=0411:{D5A86FD5-5308-47EA-AD16-9C4EB160EC3C}{773EB24E-CA1D-4B1B-B420-FA985BB0B80D} | Google Japanese Input
```

Each entry under `[Slots]` uses standard Windows `InputMethodTips` notation:

- **Plain keyboard layout**: `<langid>:<klid>` (e.g. `0409:00000409`) or
  shorthand `<klid>`
- **TSF text service (IME)**: `<langid>:<clsid><profileGuid>`
- Optional custom label after `|` (UTF-8 supported)

Environment overrides:
- `IME_SWITCH_CONFIG` — custom path to `ime_switch.ini`
- `IME_SWITCH_LOG` — log file path for switch latencies and `HRESULT` values

## Architecture

Calling `ITfInputProcessorProfileMgr::ActivateProfile(..., TF_IPPMF_FORSESSION)`
broadcasts to every TSF client on the desktop and blocks while Chromium/Electron
windows and `explorer.exe` rebuild their input contexts. Running that on
AutoHotkey's main thread freezes global input hooks.

To stay fast and stable across all apps (including Medium-IL and AppContainer
windows when running elevated as Administrator):

- `ime_switch.ahk` — resident hotkey script. Dynamically binds configured
  `Win+X` slots, coalesces rapid switches, cancels stale verification timers,
  and never blocks on TSF session broadcasts.
- `native/ime_hook.cpp` → `bin/ime_hook64.dll` — native thread-local hook DLL
  (`WH_GETMESSAGE` + `WH_CALLWNDPROC` fallback for WinUI/XAML islands). Runs
  `ActivateProfile(..., TF_IPPMF_FORPROCESS)` inside the focused window's own
  thread (~10–20 ms, touching only one process), uses a low-IL / AppContainer
  shared memory security descriptor, and supports exact KLID matching for plain
  layouts. Build with `native\build.ps1`.
- `ime_switch_tsf.ahk` — shared TSF/hook bindings, Windows User Profile + TSF
  auto-discovery, and UTF-8 INI config parser/writer.
- `ime_switch_apply.ahk` — short-lived out-of-process worker for fallback
  session-wide activation (`tip`, `layout`, `slot`), profile reports (`list`),
  and the interactive `Win+0` configuration GUI (`config`).

## Testing

Offline unit & cross-process hook checks (safe in any session):

```powershell
powershell -ExecutionPolicy Bypass -File test_ime_switch.ps1 -UnitOnly
```

Full interactive desktop end-to-end suite (requires a logged-in desktop):

```powershell
powershell -ExecutionPolicy Bypass -File test_ime_switch.ps1
```

## Building a Release Package

Build a self-contained portable release zip (strips `bin\ime_hook64.dll`, runs
unit + staged smoke tests, embeds `assets\ime_switch.ico` into `ime_switch.exe`,
and outputs `.zip` + `.sha256` under `dist\`):

```powershell
powershell -ExecutionPolicy Bypass -File build_release.ps1
powershell -ExecutionPolicy Bypass -File build_release.ps1 -Version v1.0.0
```

Useful flags:
- `-NoBundleAhk` — slim script-only zip (requires AutoHotkey v2 installed)
- `-IncludeLocalIni` — bundle your local `ime_switch.ini`
- `-SkipBuild` / `-SkipTests` — reuse the existing DLL or skip tests
