#Requires -Version 5.1
<#
    Unit and end-to-end test suite for ime_switch.ahk.

    Offline unit/integration checks (run always, or exclusively with -UnitOnly):
      U1  ime_hook64.dll exports ImeSwitchApply + ImeSwitchApplyEx, rejects
          invalid windows, and completes same-thread query cleanly.
      U2  Config parser/writer handles layouts, TSF TIPs, UTF-8 labels,
          positive integer slots (including >= 10), and prefix detection.
      U3  Missing ime_switch.ini auto-generates from Windows User Profile.
      U4  ime_switch.ahk starts cleanly, binds configured slots, and live-reloads
          new single-digit and multi-digit configs via IME_RELOAD_MSG.
      U5  ime_switch_apply.ahk validates CLI arguments cleanly.

    Interactive desktop checks (skipped with -UnitOnly; require WinSta0\Default):
      P1  Win+1/Win+2/Win+3/Win+4 move the foreground thread's keyboard layout
          to English (0x0409), Chinese (0x0804) and Japanese (0x0411).
      P2  Win+2, Win+3 and Win+4 select their exact configured TSF profiles
          (Microsoft Pinyin, Weasel, Google Japanese Input) inside the target
          process, and Win+3 loads weasel.dll and composes Chinese text.
      P3  Switching never blocks the foreground window for a noticeable time.
      P4  Win+1 returns to plain English typing.
      P8  After Microsoft Pinyin is left in English mode, Win+2 restores
          direct Chinese typing without another Shift.
      P5  Fallback regression test: with the fast DLL path unavailable, the
          script falls back to ime_switch_apply.ahk, whose TSF call is
          deliberately slowed to 1500ms. The resident script must stay
          responsive the whole time.
      P6  explorer.exe is never restarted by a switch.
      P7  The fast in-thread path is actually used and stays within its budget.

    Usage:
        powershell -ExecutionPolicy Bypass -File test_ime_switch.ps1
        powershell -ExecutionPolicy Bypass -File test_ime_switch.ps1 -UnitOnly
        powershell -ExecutionPolicy Bypass -File test_ime_switch.ps1 -KeepOpen
#>

param(
    [switch]$UnitOnly,
    [switch]$KeepOpen,
    [int]$FreezeLimitMs = 1000,
    [int]$MainThreadLimitMs = 400,
    [int]$FastLimitMs = 120,
    [int]$SlowWorkerMs = 1500
)

$ErrorActionPreference = "Stop"

$PinyinProfile = "FA550B04-5AD7-411F-A5AC-CA038EC515D7"
$WeaselProfile = "3D02CAB6-2B8E-4781-BA20-1C9267529467"
$GoogleJpProfile = "773EB24E-CA1D-4B1B-B420-FA985BB0B80D"
$HookDll = Join-Path $PSScriptRoot "bin\ime_hook64.dll"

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

    // Must match ImeResult in tools/native/ime_hook.cpp.
    [StructLayout(LayoutKind.Sequential)]
    public struct ImeResult {
        public int status, hr, activeType, activeLangid;
        public IntPtr activeHkl;
        public Guid activeClsid, activeProfile;
        public int ensureMode, imeConv, tsfConv, immOpen, tsfOpen;
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate int ApplyDel(IntPtr hwnd, int verb, int langid, ref Guid clsid,
                                 ref Guid profile, int timeoutMs, ref ImeResult outRes);

    [UnmanagedFunctionPointer(CallingConvention.StdCall, CharSet = CharSet.Unicode)]
    public delegate int ApplyExDel(IntPtr hwnd, int verb, int langid, ref Guid clsid,
                                   ref Guid profile, string klid, int timeoutMs, ref ImeResult outRes);

    [DllImport("user32.dll")] static extern uint SendInput(uint n, INPUT[] p, int cb);
    [DllImport("user32.dll")] static extern uint MapVirtualKey(uint code, uint mapType);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);
    [DllImport("user32.dll")] public static extern IntPtr GetKeyboardLayout(uint t);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern IntPtr SendMessageTimeoutW(IntPtr h, uint msg, IntPtr w, IntPtr l, uint flags, uint timeout, out IntPtr res);
    [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr h, uint msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint a, uint b, bool attach);
    [DllImport("user32.dll")] public static extern IntPtr SetFocus(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr SetActiveWindow(IntPtr h);
    [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr LoadLibraryW(string path);
    [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
    public static extern IntPtr GetProcAddress(IntPtr mod, string name);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr CreateWindowExW(uint ex, string cls, string title, uint style,
        int x, int y, int w, int h, IntPtr parent, IntPtr menu, IntPtr inst, IntPtr param);
    [DllImport("user32.dll")] public static extern bool DestroyWindow(IntPtr h);
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder sb, int n);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);

    static ApplyDel apply;
    static ApplyExDel applyEx;

    public static void LoadHook(string dll) {
        IntPtr mod = LoadLibraryW(dll);
        if (mod == IntPtr.Zero) throw new Exception("LoadLibrary(" + dll + ") failed " + Marshal.GetLastWin32Error());
        IntPtr fn = GetProcAddress(mod, "ImeSwitchApply");
        if (fn == IntPtr.Zero) throw new Exception("GetProcAddress(ImeSwitchApply) failed");
        apply = (ApplyDel)Marshal.GetDelegateForFunctionPointer(fn, typeof(ApplyDel));
        IntPtr fnEx = GetProcAddress(mod, "ImeSwitchApplyEx");
        if (fnEx == IntPtr.Zero) throw new Exception("GetProcAddress(ImeSwitchApplyEx) failed");
        applyEx = (ApplyExDel)Marshal.GetDelegateForFunctionPointer(fnEx, typeof(ApplyExDel));
    }

    public static int TestInvalidWindow() {
        Guid c = Guid.Empty, p = Guid.Empty;
        ImeResult res = new ImeResult();
        return applyEx(IntPtr.Zero, 3, 0x0409, ref c, ref p, "00000409", 50, ref res);
    }

    public static string TestSameThreadQuery() {
        IntPtr w = CreateWindowExW(0, "STATIC", "ime_test_probe", 0, 0, 0, 1, 1,
                                   IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
        if (w == IntPtr.Zero) return "create_failed";
        try {
            Guid c = Guid.Empty, p = Guid.Empty;
            ImeResult res = new ImeResult();
            int st = applyEx(w, 3, 0x0409, ref c, ref p, null, 100, ref res);
            return st + "|" + res.status + "|" + res.hr + "|" + res.activeHkl.ToInt64();
        } finally {
            DestroyWindow(w);
        }
    }

    public static string CrossProcLayout(IntPtr hwnd, int langid, string klid) {
        Guid c = Guid.Empty, p = Guid.Empty;
        ImeResult res = new ImeResult();
        var sw = Stopwatch.StartNew();
        int st = applyEx(hwnd, 2, langid, ref c, ref p, klid, 200, ref res);
        sw.Stop();
        uint pid;
        uint tid = GetWindowThreadProcessId(hwnd, out pid);
        long realHkl = GetKeyboardLayout(tid).ToInt64() & 0xFFFFFFFF;
        return st + "|" + res.activeLangid + "|" + (realHkl & 0xFFFF) + "|" + sw.ElapsedMilliseconds;
    }

    public static void Key(ushort vk, bool up) {
        INPUT[] a = new INPUT[1];
        a[0].type = 1;
        a[0].u.ki.wVk = vk;
        a[0].u.ki.wScan = (ushort)MapVirtualKey(vk, 0);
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

    public static ushort ForegroundLangId() {
        IntPtr h = GetForegroundWindow();
        if (h == IntPtr.Zero) return 0;
        uint pid;
        uint tid = GetWindowThreadProcessId(h, out pid);
        return (ushort)(GetKeyboardLayout(tid).ToInt64() & 0xFFFF);
    }

    public static int ForegroundProcessId() {
        IntPtr h = GetForegroundWindow();
        if (h == IntPtr.Zero) return 0;
        uint pid;
        GetWindowThreadProcessId(h, out pid);
        return (int)pid;
    }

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

    public static string QueryActive(IntPtr hwnd) {
        Guid c = Guid.Empty, p = Guid.Empty;
        ImeResult res = new ImeResult();
        int status = apply(hwnd, 3, 0x0804, ref c, ref p, 400, ref res);
        if (status != 0) return "status=" + status;
        return res.activeProfile.ToString().ToUpper();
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

    public static IntPtr FindVisibleWindowByTitle(int pid, string expectedTitle) {
        IntPtr found = IntPtr.Zero;
        EnumWindows(delegate(IntPtr h, IntPtr l) {
            uint p;
            GetWindowThreadProcessId(h, out p);
            if (p == (uint)pid && IsWindowVisible(h)) {
                var sb = new StringBuilder(256);
                GetWindowTextW(h, sb, sb.Capacity);
                if (sb.ToString() == expectedTitle) { found = h; return false; }
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }

    public static string WatchProcess(int pid, int watchMs, int timeoutMs) {
        IntPtr[] hwnds = WindowsOf(pid);
        if (hwnds.Length == 0) return "-1|0|0|0";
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

    public static bool ForceForeground(IntPtr hwnd) {
        ShowWindow(hwnd, 9);
        BringWindowToTop(hwnd);
        SetForegroundWindow(hwnd);
        if (GetForegroundWindow() == hwnd) return true;

        IntPtr fg = GetForegroundWindow();
        uint pidFg, pidTarget;
        uint tidFg = GetWindowThreadProcessId(fg, out pidFg);
        uint tidTarget = GetWindowThreadProcessId(hwnd, out pidTarget);
        uint me = GetCurrentThreadId();
        AttachThreadInput(me, tidFg, true);
        AttachThreadInput(me, tidTarget, true);
        SetActiveWindow(hwnd);
        SetFocus(hwnd);
        SetForegroundWindow(hwnd);
        AttachThreadInput(me, tidTarget, false);
        AttachThreadInput(me, tidFg, false);
        return GetForegroundWindow() == hwnd;
    }
}
"@

# --------------------------------------------------------------- setup
$script = Join-Path $PSScriptRoot "ime_switch.ahk"
$applyScript = Join-Path $PSScriptRoot "ime_switch_apply.ahk"
$tsfScript = Join-Path $PSScriptRoot "ime_switch_tsf.ahk"
$iniFile = Join-Path $PSScriptRoot "ime_switch.ini"

if (-not (Test-Path $script)) { throw "Missing $script" }
if (-not (Test-Path $HookDll)) { throw "Missing $HookDll - run native\build.ps1" }
[ImeTest]::LoadHook($HookDll)

$ahk = Find-AutoHotkey
Write-Host "AutoHotkey : $ahk"
Write-Host "Script     : $script"
Write-Host "Hook DLL   : $HookDll"

$failures = New-Object System.Collections.Generic.List[string]
function Assert($condition, $message) {
    if ($condition) { Write-Host ("  PASS  " + $message) -ForegroundColor Green }
    else { Write-Host ("  FAIL  " + $message) -ForegroundColor Red; $failures.Add($message) }
}

function Start-TestScript([string]$path) {
    $p = Start-Process $ahk -ArgumentList ('"' + $path + '"') -PassThru
    Start-Sleep -Milliseconds 1400
    if ($p.HasExited) { throw "AutoHotkey exited immediately (syntax error?) - run $path by hand to see it." }
    return $p
}

function Stop-TestScript($p) {
    if ($p -and -not $p.HasExited) { $p | Stop-Process -Force -ErrorAction SilentlyContinue }
}

# =============================================================== UNIT TESTS
Write-Host ""
Write-Host "U1 - native ime_hook64.dll exports, validation, and same-thread query"

$badWin = [ImeTest]::TestInvalidWindow()
Assert ($badWin -eq -1) ("ImeSwitchApplyEx rejects null HWND with IME_ERR_NO_WINDOW (-1, got " + $badWin + ")")

$sameRes = [ImeTest]::TestSameThreadQuery()
$sameParts = $sameRes.Split('|')
Write-Host ("  same-thread query: " + $sameRes)
Assert ($sameParts.Length -eq 4 -and [int]$sameParts[0] -eq 0 -and [int]$sameParts[1] -eq 0 -and [int64]$sameParts[3] -ne 0) `
    "ImeSwitchApplyEx completes same-thread query cleanly and reports active HKL"

Write-Host ""
Write-Host "U2/U3 - config parsing, multi-digit prefix logic, UTF-8 round-trip, and auto-discovery"

$unitTmp = Join-Path $env:TEMP ("ime_unit_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $unitTmp | Out-Null
try {
    $unitAhk = Join-Path $unitTmp "unit_checks.ahk"
    $unitOut = Join-Path $unitTmp "unit_out.txt"
    $customIni = Join-Path $unitTmp "custom.ini"
    $autoIni = Join-Path $unitTmp "auto.ini"

    $unitCode = @"
#Requires AutoHotkey v2.0
#NoTrayIcon
#Include $tsfScript

out := ""
Check(cond, name) {
    global out
    out .= (cond ? "PASS|" : "FAIL|") name "``n"
}

; U2a: Parse various slot formats
s1 := ParseSlotSpec("0409:00000409 | English (US)")
Check(IsObject(s1) && s1.kind = "layout" && s1.langid = 0x0409 && s1.klid = "00000409" && s1.label = "English (US)", "parse layout with label")

s2 := ParseSlotSpec("00000409")
Check(IsObject(s2) && s2.kind = "layout" && s2.langid = 0x0409 && s2.klid = "00000409" && s2.label != "", "parse shorthand KLID")

s3 := ParseSlotSpec("0804:{A3F4CDED-B1E9-41EE-9CA6-7B4D0DE6CB0A}{3D02CAB6-2B8E-4781-BA20-1C9267529467} | 小狼毫")
Check(IsObject(s3) && s3.kind = "tip" && s3.langid = 0x0804 && s3.label = "小狼毫", "parse TSF TIP with UTF-8 label")

s4 := ParseSlotSpec("0411:{D5A86FD5-5308-47EA-AD16-9C4EB160EC3C}{773EB24E-CA1D-4B1B-B420-FA985BB0B80D}")
Check(IsObject(s4) && s4.kind = "tip" && s4.langid = 0x0411 && s4.label != "", "parse Japanese TIP and auto-resolve name")

Check(ParseSlotSpec("not-a-valid-spec") = "", "reject malformed spec")

; U2b: INI parsing with arbitrary positive integers, comments, invalid keys, and UTF-8 round-trip
iniText := "
(
; comment line
[Settings]
FastTimeoutMs=150 ; inline comment
LayoutVerifyMs=60
ShowSwitchToast=1

[Slots]
0=0409:00000409 | invalid zero slot
-2=0409:00000409 | invalid negative slot
abc=0409:00000409 | invalid alpha slot
1=0409:00000409 | English
2=0804:{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}{FA550B04-5AD7-411F-A5AC-CA038EC515D7} | 微软拼音
10=0804:{A3F4CDED-B1E9-41EE-9CA6-7B4D0DE6CB0A}{3D02CAB6-2B8E-4781-BA20-1C9267529467} | 小狼毫
12=0411:{D5A86FD5-5308-47EA-AD16-9C4EB160EC3C}{773EB24E-CA1D-4B1B-B420-FA985BB0B80D} | 日本語
)"
f := FileOpen("$customIni", "w", "UTF-8-RAW")
f.Write(iniText)
f.Close()

cfg := LoadConfig("$customIni", false)
Check(cfg.slots.Count = 4 && !cfg.slots.Has(0), "load only valid positive integer slots (count=4)")
Check(cfg.fastTimeoutMs = 150 && cfg.layoutVerifyMs = 60 && cfg.showSwitchToast = true, "parse [Settings] values")
Check(cfg.hasMultiDigit = true && cfg.maxSlot = 12, "detect multi-digit slots (maxSlot=12)")
Check(cfg.slots[2].label = "微软拼音" && cfg.slots[10].label = "小狼毫" && cfg.slots[12].label = "日本語", "preserve UTF-8 labels on load")
Check(IsSlotPrefix(cfg.slots, "1") = true && IsSlotPrefix(cfg.slots, "2") = false && IsSlotPrefix(cfg.slots, "10") = false, "multi-digit prefix detection")

; Round-trip SaveConfig -> LoadConfig
SaveConfig(cfg, "$customIni")
cfg2 := LoadConfig("$customIni", false)
Check(cfg2.slots.Count = 4 && cfg2.slots[10].label = "小狼毫" && cfg2.slots[12].langid = 0x0411 && cfg2.showSwitchToast = true, "SaveConfig -> LoadConfig round-trip")

; U3: Auto-generate config when INI file does not exist
autoCfg := LoadConfig("$autoIni", true)
Check(FileExist("$autoIni") != "", "auto-create missing ime_switch.ini")
Check(autoCfg.slots.Count >= 1, "auto-discovered at least 1 Windows input method (got " autoCfg.slots.Count ")")
Check(autoCfg.hasMultiDigit = false, "single-digit mode when < 10 input methods")

fOut := FileOpen("$unitOut", "w", "UTF-8-RAW")
fOut.Write(out)
fOut.Close()
ExitApp 0
"@
    [System.IO.File]::WriteAllText($unitAhk, $unitCode, (New-Object System.Text.UTF8Encoding($false)))
    $p = Start-Process $ahk -ArgumentList @("/ErrorStdOut", ('"' + $unitAhk + '"')) -Wait -PassThru
    Assert ($p.ExitCode -eq 0) ("AHK unit test script exited cleanly (code=" + $p.ExitCode + ")")
    if (Test-Path $unitOut) {
        foreach ($line in Get-Content $unitOut -Encoding UTF8) {
            if ($line -match '^(PASS|FAIL)\|(.+)$') {
                Assert ($Matches[1] -eq "PASS") $Matches[2]
            }
        }
    } else {
        Assert $false "AHK unit test produced output file"
    }

    Write-Host ""
    Write-Host "U4 - ime_switch.ahk startup, live reload (IME_RELOAD_MSG), and responsiveness"

    $unitLog = Join-Path $unitTmp "resident.log"
    $liveIni = Join-Path $unitTmp "live.ini"
    Copy-Item $iniFile $liveIni
    $oldCfgEnv = $env:IME_SWITCH_CONFIG
    $oldLogEnv = $env:IME_SWITCH_LOG
    try {
        $env:IME_SWITCH_CONFIG = $liveIni
        $env:IME_SWITCH_LOG = $unitLog
        Get-Process AutoHotkey64, AutoHotkey32 -ErrorAction SilentlyContinue | Stop-Process -Force
        Start-Sleep -Milliseconds 300
        $resProc = Start-TestScript $script
        try {
            $wins = [ImeTest]::WindowsOf($resProc.Id)
            Assert ($wins.Length -gt 0) "resident ime_switch.ahk created script window"
            $log1 = if (Test-Path $unitLog) { Get-Content $unitLog -Raw } else { "" }
            Assert ($log1 -match 'config loaded: slots=4 maxSlot=4 multiDigit=0') "resident script loaded 4 single-digit slots"

            # Update INI to include a multi-digit slot (Win+12) and trigger live reload.
            Add-Content -Path $liveIni -Value "12=0409:00000409 | Extra English" -Encoding UTF8
            foreach ($w in $wins) {
                [void][ImeTest]::PostMessageW($w, 0x8052, [IntPtr]::Zero, [IntPtr]::Zero)
            }
            Start-Sleep -Milliseconds 500
            $log2 = if (Test-Path $unitLog) { Get-Content $unitLog -Raw } else { "" }
            Assert ($log2 -match 'config loaded: slots=5 maxSlot=12 multiDigit=1') "live reload via IME_RELOAD_MSG switched to 5 slots (maxSlot=12, multiDigit=1)"

            $pingRaw = [ImeTest]::WatchProcess($resProc.Id, 250, 1000)
            $pingParts = $pingRaw.Split('|')
            Assert ([int]$pingParts[2] -eq 0 -and [int]$pingParts[1] -le 100) ("resident script stays responsive after live reload (maxStall=" + $pingParts[1] + "ms)")
        } finally {
            Stop-TestScript $resProc
        }
    } finally {
        $env:IME_SWITCH_CONFIG = $oldCfgEnv
        $env:IME_SWITCH_LOG = $oldLogEnv
    }

    Write-Host ""
    Write-Host "U5 - ime_switch_apply.ahk argument validation and Win+0 config GUI"
    $wBad = Start-Process $ahk -ArgumentList @("/ErrorStdOut", ('"' + $applyScript + '"'), "unknown_cmd") -Wait -PassThru
    Assert ($wBad.ExitCode -eq 1) ("worker rejects unknown command cleanly (exit=" + $wBad.ExitCode + ")")
    $wBadSlot = Start-Process $ahk -ArgumentList @("/ErrorStdOut", ('"' + $applyScript + '"'), "slot", "999") -Wait -PassThru
    Assert ($wBadSlot.ExitCode -eq 1) ("worker rejects unconfigured slot cleanly (exit=" + $wBadSlot.ExitCode + ")")

    Write-Host ""
    Write-Host "U6 - cross-process DLL hook injection and Win+0 config GUI startup"
    $guiOut = Join-Path $unitTmp "gui_stdout.txt"
    $guiProc = Start-Process $ahk -ArgumentList @("/ErrorStdOut", ('"' + $applyScript + '"'), "config") -RedirectStandardOutput $guiOut -PassThru
    try {
        Start-Sleep -Milliseconds 1200
        Assert (-not $guiProc.HasExited) "Win+0 config GUI launches cleanly without syntax or runtime errors"
        $guiErr = if (Test-Path $guiOut) { (Get-Content $guiOut -Raw -ErrorAction SilentlyContinue) } else { "" }
        Assert ([string]::IsNullOrWhiteSpace($guiErr)) ("Win+0 config GUI produced no AHK errors" + $(if ($guiErr) { ": " + $guiErr.Trim() }))
        $guiHwnd = [ImeTest]::FindVisibleWindowByTitle($guiProc.Id, "IME Switcher - Win+X Configuration")
        Assert ($guiHwnd -ne [IntPtr]::Zero) "Win+0 config GUI opened visible window 'IME Switcher - Win+X Configuration'"
        if ($guiHwnd -ne [IntPtr]::Zero) {
            foreach ($pair in @(@(0x0804, "00000804"), @(0x0411, "00000411"), @(0x0409, "00000409"))) {
                $r = [ImeTest]::CrossProcLayout($guiHwnd, $pair[0], $pair[1]).Split('|')
                Write-Host ("  cross-proc layout 0x{0:X4}: st={1} reported=0x{2:X4} actual=0x{3:X4} {4}ms" -f $pair[0], $r[0], [int]$r[1], [int]$r[2], $r[3])
                Assert ([int]$r[0] -eq 0 -and [int]$r[1] -eq $pair[0] -and [int]$r[2] -eq $pair[0] -and [int]$r[3] -le $FastLimitMs) `
                    ("cross-process DLL switches layout to 0x{0:X4} within {1}ms (got {2}ms)" -f $pair[0], $FastLimitMs, $r[3])
            }
        }
    } finally {
        Stop-TestScript $guiProc
    }
} finally {
    Remove-Item $unitTmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($UnitOnly) {
    Write-Host ""
    if ($failures.Count -eq 0) {
        Write-Host "ALL UNIT CHECKS PASSED" -ForegroundColor Green
        exit 0
    }
    Write-Host ("UNIT FAILURES: " + $failures.Count) -ForegroundColor Red
    $failures | ForEach-Object { Write-Host ("  - " + $_) -ForegroundColor Red }
    exit 1
}

# Interactive input checks need a real input desktop. A locked workstation
# (LockApp owns the foreground window) makes every keystroke test meaningless.
$lockPid = 0
[void][ImeTest]::GetWindowThreadProcessId([ImeTest]::GetForegroundWindow(), [ref]$lockPid)
$lockName = (Get-Process -Id $lockPid -ErrorAction SilentlyContinue).ProcessName
if ($lockName -eq "LockApp") {
    Write-Host ""
    Write-Host "SKIP interactive checks: the desktop is locked. Unlock and rerun for P1-P8." -ForegroundColor Yellow
    exit 0
}

# ======================================================= INTERACTIVE E2E TESTS
$logFile = Join-Path $env:TEMP ("ime_switch_test_" + [guid]::NewGuid().ToString("N") + ".log")
$env:IME_SWITCH_LOG = $logFile
$env:IME_SWITCH_CONFIG = $iniFile

function Focus-Notepad($proc) {
    $shell = New-Object -ComObject WScript.Shell
    for ($i = 0; $i -lt 6; $i++) {
        [void]$shell.AppActivate($proc.Id)
        Start-Sleep -Milliseconds 300
        $fg = [ImeTest]::GetForegroundWindow()
        $fgPid = 0
        [void][ImeTest]::GetWindowThreadProcessId($fg, [ref]$fgPid)
        if ($fgPid -eq $proc.Id) { return $true }
    }
    return [ImeTest]::ForceForeground([IntPtr]$proc.MainWindowHandle)
}

Get-Process AutoHotkey64, AutoHotkey32 -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Milliseconds 400
Remove-Item $logFile -ErrorAction SilentlyContinue
$ahkProc = Start-TestScript $script

$notepad = Start-Process notepad -PassThru
Start-Sleep -Milliseconds 1000
if (-not (Focus-Notepad $notepad)) {
    Write-Host "WARNING: could not bring Notepad to the foreground; interactive results may be meaningless." -ForegroundColor Yellow
}
$script:ProbeTargetPid = $notepad.Id
Start-Sleep -Milliseconds 400

function Clear-Text {
    [ImeTest]::Key(0x1B, $false); [ImeTest]::Key(0x1B, $true)   # Esc cancels any active IME composition
    Start-Sleep -Milliseconds 60
    [ImeTest]::Combo(0x11, 0x41)   # Ctrl+A
    Start-Sleep -Milliseconds 120
    [ImeTest]::Key(0x2E, $false); [ImeTest]::Key(0x2E, $true)
    Start-Sleep -Milliseconds 150
}

function Read-Text {
    $sentinel = "__IME_PROBE_EMPTY__"
    Set-Clipboard -Value $sentinel
    [ImeTest]::Combo(0x11, 0x41)
    Start-Sleep -Milliseconds 120
    [ImeTest]::Combo(0x11, 0x43)   # Ctrl+C
    Start-Sleep -Milliseconds 300
    $clip = Get-Clipboard -Raw -ErrorAction SilentlyContinue
    if ($clip -eq $sentinel) { return "" }
    return $clip
}

function Type-Probe([string]$word) {
    # Never type into whatever window happens to be in front: the workstation
    # may be in use. Only the test's own Notepad window is a valid target.
    if ($script:ProbeTargetPid -and ([ImeTest]::ForegroundProcessId() -ne $script:ProbeTargetPid)) {
        [void](Focus-Notepad (Get-Process -Id $script:ProbeTargetPid -ErrorAction SilentlyContinue))
        if ([ImeTest]::ForegroundProcessId() -ne $script:ProbeTargetPid) {
            Write-Host "  SKIP typing: the test Notepad is not in the foreground" -ForegroundColor Yellow
            return "<not-foreground>"
        }
    }
    Clear-Text
    [ImeTest]::TypeWord($word)
    Start-Sleep -Milliseconds 250
    [ImeTest]::Key(0x20, $false); [ImeTest]::Key(0x20, $true)   # commit first candidate
    Start-Sleep -Milliseconds 450
    $text = Read-Text
    if ([string]::IsNullOrEmpty($text)) {
        # Double Pinyin (e.g. Microsoft Pinyin Xiaohe) splits "nihao" into
        # "ni ha" + "o", so the first Space only selects the first phrase and
        # leaves the remainder in composition until a second Space commits it.
        [ImeTest]::Key(0x20, $false); [ImeTest]::Key(0x20, $true)
        Start-Sleep -Milliseconds 350
        $text = Read-Text
    }
    Clear-Text
    return $text
}

function Type-Probe-Chinese([string]$word) {
    return (Type-Probe $word)
}

$explorerBefore = (Get-Process explorer -ErrorAction SilentlyContinue | Select-Object -First 1).Id

Write-Host ""
Write-Host "P1/P3 - language id and window responsiveness after each hotkey"

$results = @{}
foreach ($digit in 2, 3, 1, 4) {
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
Assert ($results[4].LangId -eq 0x0411) "Win+4 selects the Japanese keyboard layout (0x0411)"
foreach ($digit in 2, 3, 1, 4) {
    Assert ($results[$digit].Stall -le $FreezeLimitMs) ("Win+" + $digit + " never blocks the foreground window longer than " + $FreezeLimitMs + "ms (worst " + $results[$digit].Stall + "ms)")
}

Write-Host ""
Write-Host "P2 - Win+2, Win+3 and Win+4 activate their configured TSF profiles"

function Start-FreshNotepad {
    $np = Start-Process notepad -PassThru
    Start-Sleep -Milliseconds 1000
    [void](Focus-Notepad $np)
    Start-Sleep -Milliseconds 400
    $script:ProbeTargetPid = $np.Id
    return $np
}

$npTip = Start-FreshNotepad
[ImeTest]::WinDigit(0x32)   # Win+2 -> Microsoft Pinyin
Start-Sleep -Milliseconds 500
$fg = [ImeTest]::GetForegroundWindow()
$pinyinActive = [ImeTest]::QueryActive($fg)
Write-Host ("  after Win+2: active profile = " + $pinyinActive)

[ImeTest]::WinDigit(0x34)   # Win+4 -> Google Japanese Input
Start-Sleep -Milliseconds 500
$jpActive = [ImeTest]::QueryActive($fg)
Write-Host ("  after Win+4: active profile = " + $jpActive)

[ImeTest]::WinDigit(0x33)   # Win+3 -> Weasel
Start-Sleep -Milliseconds 500
$weaselActive = [ImeTest]::QueryActive($fg)
Write-Host ("  after Win+3: active profile = " + $weaselActive)

Assert ($pinyinActive -eq $PinyinProfile) "Win+2 activates Microsoft Pinyin in the target process"
Assert ($jpActive -eq $GoogleJpProfile) "Win+4 activates Google Japanese Input in the target process"
Assert ($weaselActive -eq $WeaselProfile) "Win+3 activates Weasel in the target process"
Assert ($pinyinActive -ne $weaselActive) "the two Chinese hotkeys really select different input methods"

$weaselLoaded = [ImeTest]::HasModule($npTip.Id, "weasel.dll")
$weaselText = Type-Probe-Chinese "nihao"
Assert ($weaselLoaded) "Win+3 loads Weasel's text service into the target process"
Assert ($weaselText -match '[\u4e00-\u9fff]') ("Win+3 is a working Chinese IME (got [" + $weaselText + "])")
if ($npTip -and -not $npTip.HasExited) { $npTip | Stop-Process -Force -ErrorAction SilentlyContinue }

Write-Host ""
Write-Host "P4 - Win+1 returns to plain English typing"

$npEnglish = Start-FreshNotepad
[ImeTest]::WinDigit(0x31)
Start-Sleep -Milliseconds 800
$englishText = Type-Probe "nihao"
Assert ($englishText -eq "nihao ") ("Win+1 types plain ASCII (got [" + $englishText + "])")
if ($npEnglish -and -not $npEnglish.HasExited) { $npEnglish | Stop-Process -Force -ErrorAction SilentlyContinue }

Write-Host ""
Write-Host "P8 - Win+2 restores Chinese mode after Microsoft Pinyin was left in English mode"

$npMode = Start-FreshNotepad
[ImeTest]::WinDigit(0x32)   # Win+2 -> Microsoft Pinyin
Start-Sleep -Milliseconds 1200
$modeFirst = Type-Probe "nihao"
Assert ($modeFirst -match '[\u4e00-\u9fff]') ("Microsoft Pinyin starts in Chinese input mode (got [" + $modeFirst + "])")

[ImeTest]::Key(0x10, $false); Start-Sleep -Milliseconds 80; [ImeTest]::Key(0x10, $true)
Start-Sleep -Milliseconds 600
$modeEnglish = Type-Probe "nihao"
Assert ($modeEnglish -eq "nihao ") ("Shift switches Microsoft Pinyin to English input mode (got [" + $modeEnglish + "])")

[ImeTest]::WinDigit(0x31)   # Win+1 -> English layout
Start-Sleep -Milliseconds 700
[ImeTest]::WinDigit(0x32)   # Win+2 -> Microsoft Pinyin again
Start-Sleep -Milliseconds 1800
$modeRestored = Type-Probe "nihao"
Assert ($modeRestored -match '[\u4e00-\u9fff]') ("Win+2 returns Microsoft Pinyin to Chinese input mode (got [" + $modeRestored + "])")
if ($npMode -and -not $npMode.HasExited) { $npMode | Stop-Process -Force -ErrorAction SilentlyContinue }

Write-Host ""
Write-Host "P6 - explorer.exe survives the switches"

$explorerAfter = (Get-Process explorer -ErrorAction SilentlyContinue | Select-Object -First 1).Id
Assert ($explorerBefore -eq $explorerAfter) ("explorer.exe pid unchanged (" + $explorerBefore + ")")

Write-Host ""
Write-Host "P7 - the fast in-thread path is used and stays within budget"

$logLines = if (Test-Path $logFile) { Get-Content $logFile } else { @() }
$fastLines = $logLines | Where-Object { $_ -match '\bstatus=0\b' -and $_ -match ' (\d+)ms$' }
$fallbackLines = $logLines | Where-Object { $_ -match 'falling back to worker' }
$latencies = @($fastLines | ForEach-Object { [int]([regex]::Match($_, ' (\d+)ms$').Groups[1].Value) })
Write-Host ("  fast switches=" + $fastLines.Count + " fallbacks=" + $fallbackLines.Count)
if ($latencies.Count -gt 0) {
    Write-Host ("  latency: min=" + ($latencies | Measure-Object -Minimum).Minimum +
                "ms max=" + ($latencies | Measure-Object -Maximum).Maximum + "ms")
}
Assert ($fastLines.Count -ge 3) "the TSF hotkeys used the in-thread fast path"
Assert ($fallbackLines.Count -eq 0) "no hotkey fell back to the session-wide worker"
if ($latencies.Count -gt 0) {
    Assert ((($latencies | Measure-Object -Maximum).Maximum) -le $FastLimitMs) ("every fast switch stayed within " + $FastLimitMs + "ms")
}

Write-Host ""
Write-Host "P5 - fallback path never blocks the hotkey script's own thread"

$tmp = Join-Path $env:TEMP ("ime_switch_test_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    Copy-Item $script $tmp
    Copy-Item $tsfScript $tmp
    Copy-Item $iniFile $tmp
    $workerSrc = Get-Content $applyScript -Raw
    $workerPatched = $workerSrc -replace 'Apply\(args\) \{', "Apply(args) {`r`n    Sleep $SlowWorkerMs"
    if ($workerPatched -eq $workerSrc) { throw "Could not patch the worker for the P5 delay test." }
    Set-Content -Path (Join-Path $tmp "ime_switch_apply.ahk") -Value $workerPatched -Encoding UTF8

    $env:IME_SWITCH_CONFIG = (Join-Path $tmp "ime_switch.ini")
    Stop-TestScript $ahkProc
    Start-Sleep -Milliseconds 300
    $slowProc = Start-TestScript (Join-Path $tmp "ime_switch.ahk")

    [void](Focus-Notepad $notepad)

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
    $env:IME_SWITCH_CONFIG = $iniFile
    $ahkProc = Start-TestScript $script
} finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

# --------------------------------------------------------------- teardown
if (-not $KeepOpen) {
    if ($notepad -and -not $notepad.HasExited) { $notepad | Stop-Process -Force -ErrorAction SilentlyContinue }
    Stop-TestScript $ahkProc
    if ($failures.Count -eq 0) {
        Remove-Item $logFile -ErrorAction SilentlyContinue
    } else {
        Write-Host ("  switcher log kept at " + $logFile) -ForegroundColor Yellow
    }
}

Write-Host ""
if ($failures.Count -eq 0) {
    Write-Host "ALL CHECKS PASSED" -ForegroundColor Green
    exit 0
}
Write-Host ("FAILURES: " + $failures.Count) -ForegroundColor Red
$failures | ForEach-Object { Write-Host ("  - " + $_) -ForegroundColor Red }
exit 1
