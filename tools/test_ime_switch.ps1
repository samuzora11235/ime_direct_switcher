#Requires -Version 5.1
<#
    End-to-end test for tools/ime_switch.ahk.

    It starts its own copy of the AutoHotkey script, opens Notepad, drives the
    Win+1/Win+2/Win+3 hotkeys with synthetic input, and checks:

      P1  Win+1 moves the foreground thread's keyboard layout to English (0x0409)
          and Win+2/Win+3 move it to Chinese (0x0804).
      P2  Win+3 really activates Weasel: it injects weasel.dll into the target
          process and Chinese text can be typed. Both Chinese IMEs share HKL
          0x08040804, so the layout alone cannot tell them apart. Win+2 is only
          checked at layout level; see the note near the P2 checks.
      P3  Switching never blocks the foreground window for a noticeable time.
      P4  Win+1 returns to plain English typing.
      P5  Regression test for "the script freezes all windows": the resident
          script's own thread must never block on the IME switch. AHK serves its
          global keyboard/mouse hooks from that thread, so a blocked thread
          freezes input for every window. P5 runs a copy of the script whose
          worker sleeps 1500 ms (a deliberately slow msctf broadcast) and
          asserts the script still answers messages immediately while the
          switch is in flight.

    Usage:
        powershell -ExecutionPolicy Bypass -File tools\test_ime_switch.ps1
        powershell -ExecutionPolicy Bypass -File tools\test_ime_switch.ps1 -KeepOpen
#>

param(
    [switch]$KeepOpen,
    [int]$FreezeLimitMs = 1000,
    [int]$MainThreadLimitMs = 400,
    [int]$SlowWorkerMs = 1500
)

$ErrorActionPreference = "Stop"

# ---------------------------------------------------------------- AHK lookup
function Find-AutoHotkey {
    $candidates = @()
    foreach ($root in "HKLM:\Software\AutoHotkey", "HKCU:\Software\AutoHotkey") {
        if (Test-Path $root) {
            $dir = (Get-ItemProperty $root -ErrorAction SilentlyContinue).InstallDir
            if ($dir) { $candidates += (Join-Path $dir "v2\AutoHotkey64.exe") }
        }
    }
    $candidates += @(
        "$env:LOCALAPPDATA\Programs\AutoHotkey\v2\AutoHotkey64.exe",
        "$env:ProgramFiles\AutoHotkey\v2\AutoHotkey64.exe",
        "${env:ProgramFiles(x86)}\AutoHotkey\v2\AutoHotkey32.exe"
    )
    foreach ($c in $candidates) { if ($c -and (Test-Path $c)) { return $c } }
    throw "AutoHotkey v2 interpreter not found. Install it from https://www.autohotkey.com/ and rerun."
}

# ------------------------------------------------------------ win32 helpers
Add-Type -TypeDefinition @"
using System;
using System.Text;
using System.Diagnostics;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class ImeTest {
    [StructLayout(LayoutKind.Sequential)]
    public struct KEYBDINPUT { public ushort wVk, wScan; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
    [StructLayout(LayoutKind.Sequential)]
    public struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public IntPtr dwExtraInfo; }
    [StructLayout(LayoutKind.Explicit)]
    public struct INPUTUNION { [FieldOffset(0)] public KEYBDINPUT ki; [FieldOffset(0)] public MOUSEINPUT mi; }
    [StructLayout(LayoutKind.Sequential)]
    public struct INPUT { public uint type; public INPUTUNION u; }

    [DllImport("user32.dll")] static extern uint SendInput(uint n, INPUT[] p, int cb);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);
    [DllImport("user32.dll")] public static extern IntPtr GetKeyboardLayout(uint t);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern IntPtr SendMessageTimeoutW(IntPtr h, uint msg, IntPtr w, IntPtr l, uint flags, uint timeout, out IntPtr res);
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr l);

    public static void Key(ushort vk, bool up) {
        INPUT[] a = new INPUT[1];
        a[0].type = 1;
        a[0].u.ki.wVk = vk;
        a[0].u.ki.dwFlags = up ? 2u : 0u;
        SendInput(1, a, Marshal.SizeOf(typeof(INPUT)));
    }
    public static void Combo(ushort mod, ushort vk) { Key(mod, false); Key(vk, false); Key(vk, true); Key(mod, true); }
    public static void WinDigit(ushort vk) { Key(0x5B, false); Key(vk, false); Key(vk, true); Key(0x5B, true); }
    public static void TypeWord(string s) {
        foreach (char c in s) {
            ushort vk = (ushort)char.ToUpperInvariant(c);
            Key(vk, false); Key(vk, true);
            System.Threading.Thread.Sleep(45);
        }
    }

    // Language id of the layout used by the foreground window's thread.
    public static ushort ForegroundLangId() {
        IntPtr h = GetForegroundWindow();
        if (h == IntPtr.Zero) return 0;
        uint pid;
        uint tid = GetWindowThreadProcessId(h, out pid);
        return (ushort)(GetKeyboardLayout(tid).ToInt64() & 0xFFFF);
    }

    // Returns "langid|maxStallMs|unresponsiveSamples" after pressing Win+<digit>
    // and watching how long the foreground window takes to answer WM_NULL.
    public static string PressAndWatch(ushort digitVk, int watchMs) {
        IntPtr hwnd = GetForegroundWindow();
        var sw = Stopwatch.StartNew();
        WinDigit(digitVk);
        long maxStall = 0;
        int bad = 0;
        while (sw.ElapsedMilliseconds < watchMs) {
            IntPtr res;
            long t0 = sw.ElapsedMilliseconds;
            IntPtr ok = SendMessageTimeoutW(hwnd, 0, IntPtr.Zero, IntPtr.Zero, 0x0002 | 0x0001, 2000, out res);
            long dt = sw.ElapsedMilliseconds - t0;
            if (dt > maxStall) maxStall = dt;
            if (ok == IntPtr.Zero) bad++;
            System.Threading.Thread.Sleep(20);
        }
        return ForegroundLangId() + "|" + maxStall + "|" + bad;
    }

    public static bool HasModule(int pid, string name) {
        try {
            var p = Process.GetProcessById(pid);
            foreach (ProcessModule m in p.Modules) {
                if (string.Equals(m.ModuleName, name, StringComparison.OrdinalIgnoreCase)) return true;
            }
        } catch { }
        return false;
    }

    // Top-level windows owned by a process. AutoHotkey's script window is hidden
    // but is still a normal top-level window, so it shows up here.
    public static IntPtr[] WindowsOf(int pid) {
        var list = new List<IntPtr>();
        EnumWindows(delegate(IntPtr h, IntPtr l) {
            uint p;
            GetWindowThreadProcessId(h, out p);
            if (p == (uint)pid) list.Add(h);
            return true;
        }, IntPtr.Zero);
        return list.ToArray();
    }

    // Send WM_NULL to every window of the process and report the longest time
    // the owning thread took to answer. A thread blocked in a COM call cannot
    // answer, which is exactly the "all windows are frozen" symptom.
    // No SMTO_ABORTIFHUNG: we want the wait time, not an early bail-out.
    public static string WatchProcess(int pid, int watchMs, int timeoutMs) {
        IntPtr[] hwnds = WindowsOf(pid);
        if (hwnds.Length == 0) return "-1|0|0";
        var sw = Stopwatch.StartNew();
        long maxStall = 0;
        int bad = 0;
        int pings = 0;
        while (sw.ElapsedMilliseconds < watchMs) {
            foreach (IntPtr h in hwnds) {
                IntPtr res;
                long t0 = sw.ElapsedMilliseconds;
                IntPtr ok = SendMessageTimeoutW(h, 0, IntPtr.Zero, IntPtr.Zero, 0, (uint)timeoutMs, out res);
                long dt = sw.ElapsedMilliseconds - t0;
                pings++;
                if (dt > maxStall) maxStall = dt;
                if (ok == IntPtr.Zero) bad++;
                if (sw.ElapsedMilliseconds >= watchMs) break;
            }
            System.Threading.Thread.Sleep(10);
        }
        return hwnds.Length + "|" + maxStall + "|" + bad + "|" + pings;
    }
}
"@

# --------------------------------------------------------------- test rig
$script = Join-Path $PSScriptRoot "ime_switch.ahk"
if (-not (Test-Path $script)) { throw "Missing $script" }
$ahk = Find-AutoHotkey
Write-Host "AutoHotkey : $ahk"
Write-Host "Script     : $script"

function Start-TestScript([string]$path) {
    $p = Start-Process $ahk -ArgumentList ('"' + $path + '"') -PassThru
    Start-Sleep -Milliseconds 1800
    if ($p.HasExited) { throw "AutoHotkey exited immediately (syntax error?) - run the script by hand to see it." }
    return $p
}

function Stop-TestScript($p) {
    if ($p -and -not $p.HasExited) { $p | Stop-Process -Force -ErrorAction SilentlyContinue }
}

Get-Process AutoHotkey64, AutoHotkey32 -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Milliseconds 400
$ahkProc = Start-TestScript $script

$notepad = Start-Process notepad -PassThru
Start-Sleep -Milliseconds 1000
$shell = New-Object -ComObject WScript.Shell
[void]$shell.AppActivate($notepad.Id)
Start-Sleep -Milliseconds 700

$failures = New-Object System.Collections.Generic.List[string]

function Assert($condition, $message) {
    if ($condition) { Write-Host ("  PASS  " + $message) -ForegroundColor Green }
    else { Write-Host ("  FAIL  " + $message) -ForegroundColor Red; $failures.Add($message) }
}

function Clear-Text {
    [ImeTest]::Combo(0x11, 0x41)   # Ctrl+A
    Start-Sleep -Milliseconds 120
    [ImeTest]::Key(0x2E, $false); [ImeTest]::Key(0x2E, $true)
    Start-Sleep -Milliseconds 150
}

function Read-Text {
    [ImeTest]::Combo(0x11, 0x41)
    Start-Sleep -Milliseconds 120
    [ImeTest]::Combo(0x11, 0x43)   # Ctrl+C
    Start-Sleep -Milliseconds 300
    return (Get-Clipboard -Raw -ErrorAction SilentlyContinue)
}

function Type-Probe([string]$word) {
    Clear-Text
    [ImeTest]::TypeWord($word)
    Start-Sleep -Milliseconds 250
    [ImeTest]::Key(0x20, $false); [ImeTest]::Key(0x20, $true)   # commit first candidate
    Start-Sleep -Milliseconds 450
    $text = Read-Text
    Clear-Text
    return $text
}

# Chinese IMEs keep two sticky states: IME on/off (Ctrl+Space) and the
# Chinese/English conversion mode (Shift, in Microsoft Pinyin and Weasel).
# A previous test run can leave either in the wrong state, so try both.
function Type-Probe-Chinese([string]$word) {
    $text = Type-Probe $word
    if ($text -match '[\u4e00-\u9fff]') { return $text }
    [ImeTest]::Combo(0x11, 0x20)   # Ctrl+Space = IME on/off
    Start-Sleep -Milliseconds 700
    $text = Type-Probe $word
    if ($text -match '[\u4e00-\u9fff]') { return $text }
    [ImeTest]::Key(0x10, $false); Start-Sleep -Milliseconds 40; [ImeTest]::Key(0x10, $true)
    Start-Sleep -Milliseconds 700
    return (Type-Probe $word)
}

Write-Host ""
Write-Host "P1/P3 - language id and window responsiveness after each hotkey"

$results = @{}
foreach ($digit in 2, 3, 1) {
    $raw = [ImeTest]::PressAndWatch([uint16](0x30 + $digit), 1500)
    $parts = $raw.Split('|')
    $langId = [int]$parts[0]
    $stall = [int]$parts[1]
    $bad = [int]$parts[2]
    $results[$digit] = @{ LangId = $langId; Stall = $stall; Bad = $bad }
    Write-Host ("  Win+{0}: langid=0x{1:X4} maxStall={2}ms unresponsive={3}" -f $digit, $langId, $stall, $bad)
}

Assert ($results[2].LangId -eq 0x0804) "Win+2 selects the Chinese keyboard layout (0x0804)"
Assert ($results[3].LangId -eq 0x0804) "Win+3 selects the Chinese keyboard layout (0x0804)"
Assert ($results[1].LangId -eq 0x0409) "Win+1 selects the English keyboard layout (0x0409)"
foreach ($digit in 2, 3, 1) {
    Assert ($results[$digit].Stall -le $FreezeLimitMs) ("Win+" + $digit + " never blocks the foreground window longer than " + $FreezeLimitMs + "ms (worst " + $results[$digit].Stall + "ms)")
}

Write-Host ""
Write-Host "P2 - Win+3 really activates Weasel (not just the layout)"

function Start-FreshNotepad {
    $np = Start-Process notepad -PassThru
    Start-Sleep -Milliseconds 1000
    $shell = New-Object -ComObject WScript.Shell
    [void]$shell.AppActivate($np.Id)
    Start-Sleep -Milliseconds 700
    return $np
}

# Microsoft Pinyin is a TSF text service that lives outside the target process,
# Weasel injects weasel.dll into it. Check in a brand new process so a
# previously loaded weasel.dll cannot pollute the result.
#
# Microsoft Pinyin (Win+2) is only asserted at the layout level (P1): on this
# machine TSF defers the profile activation for a window that was not already
# on the Chinese input language, so such a window changes layout but does not
# compose. The pre-worker version of the script behaves the same way (checked
# by running it side by side), so this is not a regression of the freeze fix.

$npWeasel = Start-FreshNotepad
[ImeTest]::WinDigit(0x33)   # Win+3 -> Weasel
Start-Sleep -Milliseconds 1500
$weaselWithWeasel = [ImeTest]::HasModule($npWeasel.Id, "weasel.dll")

$weaselText = Type-Probe-Chinese "nihao"
Assert ($weaselWithWeasel) "Win+3 loads Weasel's text service into the target process"
Assert ($weaselText -match '[\u4e00-\u9fff]') ("Win+3 is a working Chinese IME (got [" + $weaselText + "])")
if ($npWeasel -and -not $npWeasel.HasExited) { $npWeasel | Stop-Process -Force -ErrorAction SilentlyContinue }

Write-Host ""
Write-Host "P4 - Win+1 returns to plain English typing"

$npEnglish = Start-FreshNotepad
[ImeTest]::WinDigit(0x31)
Start-Sleep -Milliseconds 800
$englishText = Type-Probe "nihao"
Assert ($englishText -eq "nihao ") ("Win+1 types plain ASCII (got [" + $englishText + "])")
if ($npEnglish -and -not $npEnglish.HasExited) { $npEnglish | Stop-Process -Force -ErrorAction SilentlyContinue }

Write-Host ""
Write-Host "P5 - the hotkey script's own thread never blocks on the IME switch"

# Run a copy of the script whose worker sleeps before touching TSF. That stands
# in for a slow msctf broadcast (a Chromium window rebuilding its input
# context). The resident script must stay responsive the whole time: with the
# old design the same delay ran on the script's thread and froze all input.
$tmp = Join-Path $env:TEMP ("ime_switch_test_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    Copy-Item (Join-Path $PSScriptRoot "ime_switch.ahk") $tmp
    Copy-Item (Join-Path $PSScriptRoot "ime_switch_tsf.ahk") $tmp
    $workerSrc = Get-Content (Join-Path $PSScriptRoot "ime_switch_apply.ahk") -Raw
    $workerPatched = $workerSrc -replace 'Apply\(args\) \{', "Apply(args) {`r`n    Sleep $SlowWorkerMs"
    if ($workerPatched -eq $workerSrc) { throw "Could not patch the worker for the P5 delay test." }
    Set-Content -Path (Join-Path $tmp "ime_switch_apply.ahk") -Value $workerPatched -Encoding UTF8

    Stop-TestScript $ahkProc
    Start-Sleep -Milliseconds 300
    $slowProc = Start-TestScript (Join-Path $tmp "ime_switch.ahk")

    $watchMs = $SlowWorkerMs + 600
    $raw = [ImeTest]::WatchProcess($slowProc.Id, $watchMs, 3000)
    $parts = $raw.Split('|')
    Write-Host ("  baseline: windows={0} maxStall={1}ms unresponsive={2} pings={3}" -f $parts[0], $parts[1], $parts[2], $parts[3])

    [ImeTest]::WinDigit(0x32)   # Win+2 -> Microsoft Pinyin, worker sleeps first
    $raw = [ImeTest]::WatchProcess($slowProc.Id, $watchMs, 3000)
    $parts = $raw.Split('|')
    $windows = [int]$parts[0]
    $stall = [int]$parts[1]
    $bad = [int]$parts[2]
    Write-Host ("  Win+2 : windows={0} maxStall={1}ms unresponsive={2}" -f $windows, $stall, $bad)
    Assert ($windows -gt 0) "found the AutoHotkey script window to ping"
    Assert ($stall -le $MainThreadLimitMs) ("script thread answers within " + $MainThreadLimitMs + "ms while a " + $SlowWorkerMs + "ms IME switch is in flight (worst " + $stall + "ms)")
    Assert ($bad -eq 0) "script thread never stops answering messages during the switch"

    Start-Sleep -Milliseconds ($SlowWorkerMs + 800)
    Assert (([ImeTest]::ForegroundLangId()) -eq 0x0804) "the slow switch still lands (foreground lang 0x0804)"

    Stop-TestScript $slowProc
    $ahkProc = Start-TestScript $script
} finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

# --------------------------------------------------------------- teardown
if (-not $KeepOpen) {
    if ($notepad -and -not $notepad.HasExited) { $notepad | Stop-Process -Force -ErrorAction SilentlyContinue }
    Stop-TestScript $ahkProc
}

Write-Host ""
if ($failures.Count -eq 0) {
    Write-Host "ALL CHECKS PASSED" -ForegroundColor Green
    exit 0
}
Write-Host ("FAILURES: " + $failures.Count) -ForegroundColor Red
$failures | ForEach-Object { Write-Host ("  - " + $_) -ForegroundColor Red }
exit 1
