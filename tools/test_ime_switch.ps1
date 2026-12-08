#Requires -Version 5.1
<#
    End-to-end test for tools/ime_switch.ahk.

    It starts its own copy of the AutoHotkey script, opens Notepad, drives the
    Win+1/Win+2/Win+3 hotkeys with synthetic input, and checks:

      P1  Win+1 moves the foreground thread's keyboard layout to English (0x0409)
          and Win+2/Win+3 move it to Chinese (0x0804).
      P2  Win+2 and Win+3 pick *different* text services. Both Chinese IMEs share
          HKL 0x08040804, so the layout alone cannot tell them apart; Weasel
          injects weasel.dll into the target process while Microsoft Pinyin does
          not, which is a reliable discriminator.
      P3  Switching never blocks the foreground window for a noticeable time.
          This is the regression test for "the window freezes when I switch IME".

    Usage:
        powershell -ExecutionPolicy Bypass -File tools\test_ime_switch.ps1
        powershell -ExecutionPolicy Bypass -File tools\test_ime_switch.ps1 -KeepOpen
#>

param(
    [switch]$KeepOpen,
    [int]$FreezeLimitMs = 1000
)

$ErrorActionPreference = "Stop"

# ---------------------------------------------------------------- AHK lookup
function Find-AutoHotkey {
    $candidates = @()
    $open = "HKCU:\Software\Classes\AutoHotkeyScript\Shell\Open\Command"
    if (Test-Path $open) {
        $cmd = (Get-ItemProperty $open).'(default)'
        if ($cmd -match '"([^"]*AutoHotkey[^"]*\.exe)"') { $candidates += $Matches[1] }
    }
    $candidates += @(
        "$env:LOCALAPPDATA\Programs\AutoHotkey\v2\AutoHotkey64.exe",
        "$env:ProgramFiles\AutoHotkey\v2\AutoHotkey64.exe",
        "${env:ProgramFiles(x86)}\AutoHotkey\v2\AutoHotkey32.exe"
    )
    foreach ($c in $candidates) { if (Test-Path $c) { return $c } }
    throw "AutoHotkey v2 not found. Install it from https://www.autohotkey.com/ and rerun."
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
}
"@

# --------------------------------------------------------------- test rig
$script = Join-Path $PSScriptRoot "ime_switch.ahk"
if (-not (Test-Path $script)) { throw "Missing $script" }
$ahk = Find-AutoHotkey
Write-Host "AutoHotkey : $ahk"
Write-Host "Script     : $script"

Get-Process AutoHotkey64, AutoHotkey32 -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Milliseconds 400
$ahkProc = Start-Process $ahk -ArgumentList ('"' + $script + '"') -PassThru
Start-Sleep -Milliseconds 1800
if ($ahkProc.HasExited) { throw "AutoHotkey exited immediately (syntax error?) - run the script by hand to see it." }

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

Write-Host ""
Write-Host "P1/P3 - language id and window responsiveness after each hotkey"

$results = @{}
foreach ($digit in 2, 3, 1) {
    $raw = [ImeTest]::PressAndWatch([uint16](0x30 + $digit), 1200)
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
Write-Host "P2 - the two Chinese IMEs are really different text services"

function Start-FreshNotepad {
    $np = Start-Process notepad -PassThru
    Start-Sleep -Milliseconds 1000
    $shell = New-Object -ComObject WScript.Shell
    [void]$shell.AppActivate($np.Id)
    Start-Sleep -Milliseconds 700
    return $np
}

# Microsoft Pinyin does not inject a DLL into Win32 apps; Weasel does. Check
# each IME in a brand new process so a previously loaded weasel.dll cannot
# pollute the result.

$npPinyin = Start-FreshNotepad
[ImeTest]::WinDigit(0x32)   # Win+2 -> Microsoft Pinyin
Start-Sleep -Milliseconds 900
$weaselWithPinyin = [ImeTest]::HasModule($npPinyin.Id, "weasel.dll")

$pinyinText = Type-Probe "nihao"
if ($pinyinText -notmatch '[\u4e00-\u9fff]') {
    # Microsoft Pinyin can be left in closed (English) state; open it and retry.
    [ImeTest]::Combo(0x11, 0x20)   # Ctrl+Space = IME on/off
    Start-Sleep -Milliseconds 700
    $pinyinText = Type-Probe "nihao"
}
Assert ($pinyinText -match '[\u4e00-\u9fff]') ("Win+2 is a working Chinese IME (got [" + $pinyinText + "])")
if ($npPinyin -and -not $npPinyin.HasExited) { $npPinyin | Stop-Process -Force -ErrorAction SilentlyContinue }

$npWeasel = Start-FreshNotepad
[ImeTest]::WinDigit(0x33)   # Win+3 -> Weasel
Start-Sleep -Milliseconds 900
$weaselWithWeasel = [ImeTest]::HasModule($npWeasel.Id, "weasel.dll")

$weaselText = Type-Probe "nihao"
Assert ($weaselWithWeasel) "Win+3 loads Weasel's text service into the target process"
Assert (-not $weaselWithPinyin) "Win+2 does not load Weasel (Microsoft Pinyin was the active service)"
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

# --------------------------------------------------------------- teardown
if (-not $KeepOpen) {
    if ($notepad -and -not $notepad.HasExited) { $notepad | Stop-Process -Force -ErrorAction SilentlyContinue }
    if ($ahkProc -and -not $ahkProc.HasExited) { $ahkProc | Stop-Process -Force -ErrorAction SilentlyContinue }
}

Write-Host ""
if ($failures.Count -eq 0) {
    Write-Host "ALL CHECKS PASSED" -ForegroundColor Green
    exit 0
}
Write-Host ("FAILURES: " + $failures.Count) -ForegroundColor Red
$failures | ForEach-Object { Write-Host ("  - " + $_) -ForegroundColor Red }
exit 1
