# tools

Windows desktop helpers. Not part of the Android app.

## IME hotkeys: `ime_switch.ahk`

Maps `Win+X` (`X = 1, 2, 3, ...`) to any user-configured list of keyboard
layouts and TSF text services (IMEs), switching fast (~10–20 ms) without
freezing other windows or restarting `explorer.exe`.

| Hotkey | Action |
| --- | --- |
| `Win+0` | Open the interactive slot manager / installed profile inspector GUI |
| `Win+1`, `Win+2`, ... | Switch directly to configured slot `X` in `ime_switch.ini` |

Unused `Win+1..9` keys remain unbound for the Windows taskbar when all
configured slots are single digits (`1..9`). If any slot `>= 10` is configured,
hold `Win` and type the digits (e.g. `Win+1` then `0` for slot `10`; non-prefix
digits still fire immediately on key-down, and prefix digits commit as soon as
`Win` is released).

Run `ime_switch.ahk` with AutoHotkey v2 and keep it running (a shortcut in
`shell:startup` works). Running as Administrator is recommended so `Win+X` also
works over elevated windows and overrides taskbar shortcuts cleanly; the tray
menu includes a **Restart as Administrator** option.

### Configuration: `ime_switch.ini`

If `ime_switch.ini` does not exist on first run, it is automatically generated
from the user's installed Windows input methods in order. You can edit it via
the `Win+0` GUI (which hot-reloads the running script automatically) or by hand
in any UTF-8 editor:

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
- Optional custom label after `|` (UTF-8 supported).

Set `IME_SWITCH_CONFIG` to override the config file path, or `IME_SWITCH_LOG`
to log every switch and its latency / `HRESULT`.

### Architecture

`ITfInputProcessorProfileMgr::ActivateProfile(..., TF_IPPMF_FORSESSION)`
notifies every TSF client on the desktop and blocks until Chromium/Electron
windows and `explorer.exe` rebuild their input contexts. Running that on
AutoHotkey's main thread freezes input for the entire desktop.

To stay fast and stable across all apps (including Medium-IL / AppContainer
windows when the script runs elevated as Administrator):

- `ime_switch.ahk` — resident hotkey script. Dynamically binds configured
  `Win+X` slots, coalesces rapid switches, cancels stale verification timers,
  and never blocks on TSF session broadcasts.
- `native/ime_hook.cpp` → `bin/ime_hook64.dll` — native thread-local hook DLL
  (`WH_GETMESSAGE` + `WH_CALLWNDPROC` fallback for WinUI/XAML islands). Runs
  `ActivateProfile(..., TF_IPPMF_FORPROCESS)` directly inside the focused
  window's own thread (~10–20 ms, one process only), uses a low-IL /
  AppContainer-accessible shared memory mapping, and supports exact KLID
  matching for plain layouts. Build with `tools\native\build.ps1`.
- `ime_switch_tsf.ahk` — shared TSF/hook bindings, Windows User Profile + TSF
  auto-discovery, and UTF-8 INI config parser/writer.
- `ime_switch_apply.ahk` — short-lived out-of-process worker for fallback
  session-wide activation (`tip`, `layout`, `slot`), profile reports (`list`),
  and the interactive `Win+0` configuration GUI (`config`).

### Test

Run the offline unit & integration checks (safe in any session):

```powershell
powershell -ExecutionPolicy Bypass -File tools\test_ime_switch.ps1 -UnitOnly
```

Run the full interactive desktop end-to-end suite (requires a logged-in
interactive desktop session):

```powershell
powershell -ExecutionPolicy Bypass -File tools\test_ime_switch.ps1
```

### Build a release package

Build a self-contained portable release zip (bundles `AutoHotkey64.exe` as
`ime_switch.exe` so target PCs do not need AutoHotkey installed, strips
`bin\ime_hook64.dll`, runs unit + staged smoke tests, and writes a `.sha256`
checksum under `tools\dist\`):

```powershell
powershell -ExecutionPolicy Bypass -File tools\build_release.ps1
powershell -ExecutionPolicy Bypass -File tools\build_release.ps1 -Version v1.0.0
```

Useful flags:

- `-NoBundleAhk` — build a slim script-only zip (requires AutoHotkey v2 on the
  target machine).
- `-IncludeLocalIni` — bundle your local `ime_switch.ini` (by default only
  `ime_switch.ini.example` is shipped so the first run auto-detects the target
  PC's input methods).
- `-SkipBuild` / `-SkipTests` — reuse the existing DLL or skip tests.

Unzip anywhere and double-click `ime_switch.exe` (or run
`install_startup.ps1` to add it to Windows Startup).
