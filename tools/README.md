# tools

Windows desktop helpers. Not part of the Android app.

## IME hotkeys: `ime_switch.ahk`

Maps `Win+1/2/3` (and `Win+4` for Japanese) to the input methods installed on
this PC, because all three share or ignore the keyboard layout that Windows
normally switches on:

| Hotkey | Target |
| --- | --- |
| `Win+0` | list TSF keyboard profiles, marking the active one |
| `Win+1` | English (US) |
| `Win+2` | Microsoft Pinyin |
| `Win+3` | Weasel (小狼毫) |
| `Win+4` | Japanese, if installed |

Run it with AutoHotkey v2 and keep it running (a shortcut in
`shell:startup` works). `Win+1..4` are normally reserved by the taskbar.

### Why there are three files

`ITfInputProcessorProfileMgr::ActivateProfile(..., TF_IPPMF_FORSESSION)` only
switches one of several TSF text services; the keyboard layout alone cannot
distinguish Microsoft Pinyin from Weasel, because both sit on the Chinese
layout `HKL 0x08040804`. That call also notifies every TSF client on the
desktop and blocks until they rebuild their input context. A busy
Chromium/Electron window makes it block for a long time.

AutoHotkey serves its global keyboard and mouse hooks from the script's main
thread. A hotkey handler that blocks therefore stops input for **every**
window on the desktop: everything looks frozen, not just the focused window.
Deferring the call to a timer does not help, because the timer runs on the same
thread.

So the blocking call lives in its own process:

- `ime_switch.ahk` — resident hotkey script. Hotkeys only post
  `WM_INPUTLANGCHANGEREQUEST` for plain layouts or `Run` the worker. It never
  waits for anything.
- `ime_switch_apply.ahk` — short-lived worker. Performs the blocking TSF
  activation and exits. Usage:
  `AutoHotkey64.exe ime_switch_apply.ahk pinyin|weasel|layout <klid> <langid>|query <outfile>`.
- `ime_switch_tsf.ahk` — shared TSF definitions and helpers.

### Test

`test_ime_switch.ps1` drives the real hotkeys with synthetic input in an
interactive desktop session:

```
powershell -ExecutionPolicy Bypass -File tools\test_ime_switch.ps1
```

It checks that the layout switches, that `Win+2` and `Win+3` pick different
text services, that English typing comes back, and — the regression test for
"the script freezes all windows" — that the resident script keeps answering
messages while a deliberately slowed (1500 ms) IME switch is in flight.

The test needs a real logged-on desktop: `GetForegroundWindow`, `SendInput`
and TSF activation are per-session, so running it from a service session
(session 0) cannot see or switch the user's input methods.

Set `IME_SWITCH_LOG` to a file path to make the worker log each call and its
`HRESULT`.
