#Requires AutoHotkey v2.0
#SingleInstance Force

; Map Win+<X> (X = 1, 2, 3, ...) to user-configured input methods.
;
; Configuration lives in ime_switch.ini (overridable via IME_SWITCH_CONFIG).
; If the INI file does not exist yet, it is auto-generated from the user's
; installed Windows input methods in order.
;
;   Win+0       Open the interactive slot manager / profile inspector GUI
;   Win+1..N    Switch immediately to configured slot 1..N (supports any
;               positive integer X; for X >= 10, hold Win and type the digits)
;
; How switching stays fast and non-blocking:
;   AutoHotkey serves desktop-wide keyboard/mouse hooks on this script's main
;   thread, so a slow hotkey handler freezes input everywhere. Every path below
;   is therefore either a single posted message or a bounded in-thread call into
;   bin/ime_hook64.dll:
;
;   * Plain keyboard layouts (when no TIP shares the same langid) are switched
;     by posting WM_INPUTLANGCHANGEREQUEST to the focused window (0ms). An async
;     timer verifies off the hotkey path and escalates to the DLL then worker.
;   * TSF text services (Microsoft Pinyin, Weasel, Google Japanese Input, etc.)
;     and layouts sharing a langid with a TIP are switched by bin/ime_hook64.dll,
;     which runs ActivateProfile inside the focused window's own thread with
;     TF_IPPMF_FORPROCESS (~10-20ms, touching only that process).
;   * If the target thread cannot be hooked (e.g. a 32-bit process from 64-bit
;     AHK), the hotkey falls back to ime_switch_apply.ahk in a separate process
;     so this script's main thread never blocks.
;
; Keep this script running (preferably as Administrator so Win+X works over
; elevated windows and overrides taskbar Win+1..9 shortcuts cleanly).

#Include ime_switch_tsf.ahk

ApplyScript := A_ScriptDir "\ime_switch_apply.ahk"
AppIconFile := A_ScriptDir "\assets\ime_switch.ico"

if FileExist(AppIconFile)
    try TraySetIcon(AppIconFile)

; Runtime state
gConfig := ""
gBoundHotkeys := []
gSwitchGen := 0
gInFlight := false
gPendingSlot := 0
gVerifyTimer := 0
gToastTimer := 0
gDigitBuf := ""
gChordTimer := 0

Log(line) {
    static path := EnvGet("IME_SWITCH_LOG")
    if (path != "")
        try FileAppend(FormatTime(A_Now, "yyyy-MM-dd HH:mm:ss") " " line "`n", path, "UTF-8-RAW")
}

ShowToast(text) {
    global gConfig, gToastTimer
    if !gConfig.showSwitchToast
        return
    if gToastTimer {
        SetTimer(gToastTimer, 0)
        gToastTimer := 0
    }
    ToolTip(text)
    gToastTimer := ClearToast
    SetTimer(gToastTimer, -700)
}

ClearToast() {
    global gToastTimer
    gToastTimer := 0
    ToolTip()
}

; Start the worker process and return immediately without waiting.
RunWorker(params) {
    global ApplyScript
    if A_IsCompiled {
        applyExe := A_ScriptDir "\ime_switch_apply.exe"
        if !FileExist(applyExe) {
            TrayTip("Missing " applyExe, "IME switch", 3)
            return
        }
        try Run('"' applyExe '" ' params, , , &pid)
        catch as e
            TrayTip("Cannot start IME worker: " e.Message, "IME switch", 3)
        return
    }
    if !FileExist(ApplyScript) {
        TrayTip("Missing " ApplyScript, "IME switch", 3)
        return
    }
    exe := A_AhkPath
    if !exe {
        TrayTip("Cannot find AutoHotkey.exe", "IME switch", 3)
        return
    }
    try Run('"' exe '" "' ApplyScript '" ' params, , , &pid)
    catch as e
        TrayTip("Cannot start IME worker: " e.Message, "IME switch", 3)
}

CancelVerifyTimer() {
    global gVerifyTimer
    if gVerifyTimer {
        SetTimer(gVerifyTimer, 0)
        gVerifyTimer := 0
    }
}

CancelChordTimer() {
    global gChordTimer
    if gChordTimer {
        SetTimer(gChordTimer, 0)
        gChordTimer := 0
    }
}

; Entry point for every Win+<X> switch. Coalesces rapid switches and cancels any
; stale layout verification timer so an older switch can never overwrite a newer one.
RequestSlot(slotNum) {
    global gConfig, gSwitchGen, gInFlight, gPendingSlot
    if !gConfig.slots.Has(slotNum)
        return

    gSwitchGen += 1
    CancelVerifyTimer()

    if gInFlight {
        gPendingSlot := slotNum
        return
    }

    gInFlight := true
    try {
        curSlot := slotNum
        curGen := gSwitchGen
        loop {
            gPendingSlot := 0
            ExecuteSlot(curSlot, curGen)
            if !gPendingSlot
                break
            curSlot := gPendingSlot
            curGen := gSwitchGen
        }
    } finally {
        gInFlight := false
    }
}

ExecuteSlot(slotNum, gen) {
    global gConfig
    if !gConfig.slots.Has(slotNum)
        return
    slot := gConfig.slots[slotNum]
    if (slot.kind = "layout") {
        ; If a configured TIP shares this langid (e.g. Chinese US keyboard
        ; alongside Pinyin/Weasel), HKL alone cannot distinguish them: use the
        ; in-thread DLL directly so TSF deactivates the TIP cleanly.
        if gConfig.tipLangIds.Has(slot.langid)
            SwitchLayoutFast(slotNum, slot)
        else
            RequestLayout(gen, slotNum, slot)
    } else {
        SwitchTip(slotNum, slot)
    }
}

; Fast 0ms path for plain keyboard layouts: post WM_INPUTLANGCHANGEREQUEST to
; the focused window, then verify asynchronously off the hotkey path.
RequestLayout(gen, slotNum, slot) {
    global gConfig, gVerifyTimer
    hkl := LoadLayoutHandle(slot.klid)
    if !hkl
        return
    target := FocusWindow()
    if !target
        return
    ResetChineseImeBeforeLeave(target)
    PostMessage(0x0050, 0, hkl, , "ahk_id " target)
    ShowToast("Win+" slotNum ": " slot.label)
    gVerifyTimer := VerifyLayout.Bind(gen, slotNum, slot, hkl)
    SetTimer(gVerifyTimer, -gConfig.layoutVerifyMs)
}

; Escalation ladder for plain layouts: in-thread DLL, then fallback worker.
VerifyLayout(gen, slotNum, slot, hkl) {
    global gConfig, gSwitchGen, gVerifyTimer
    gVerifyTimer := 0
    if (gen != gSwitchGen)
        return
    curHkl := CurrentThreadHkl()
    if (curHkl = hkl)
        return
    target := FocusWindow()
    if target {
        t0 := A_TickCount
        r := ImeHook.Apply(target, IME_VERB_LAYOUT, slot.langid, "", "", gConfig.fastTimeoutMs, slot.klid)
        Log(Format("slot {1} ({2}): dll layout {3} status={4} hr=0x{5:08X} active=0x{6:04X} {7}ms"
            , slotNum, slot.label, slot.klid, r.status, r.hr & 0xFFFFFFFF, r.activeLangid, A_TickCount - t0))
        if (r.status = 0 && (r.hr = 0 || r.hr = 1)) {
            nowHkl := CurrentThreadHkl()
            if (nowHkl = hkl || (nowHkl & 0xFFFF) = slot.langid)
                return
        }
    }
    Log(Format("slot {1} ({2}): falling back to worker", slotNum, slot.label))
    RunWorker(Format("layout {} 0x{:04X}", slot.klid, slot.langid))
}

; Direct in-thread DLL activation for layouts sharing a langid with a TIP.
SwitchLayoutFast(slotNum, slot) {
    global gConfig
    target := FocusWindow()
    if !target
        return
    ResetChineseImeBeforeLeave(target)
    t0 := A_TickCount
    r := ImeHook.Apply(target, IME_VERB_LAYOUT, slot.langid, "", "", gConfig.fastTimeoutMs, slot.klid)
    elapsed := A_TickCount - t0
    ok := (r.status = 0 && (r.hr = 0 || r.hr = 1))
    Log(Format("slot {1} ({2}): dll layout {3} status={4} hr=0x{5:08X} active=0x{6:04X} {7}ms"
        , slotNum, slot.label, slot.klid, r.status, r.hr & 0xFFFFFFFF, r.activeLangid, elapsed))
    if ok {
        ShowToast("Win+" slotNum ": " slot.label)
        return
    }
    Log(Format("slot {1} ({2}): falling back to worker", slotNum, slot.label))
    RunWorker(Format("layout {} 0x{:04X}", slot.klid, slot.langid))
}

; Switch to any configured TSF text service in the focused window's own thread.
SwitchTip(slotNum, slot) {
    global gConfig
    target := FocusWindow()
    if !target
        return
    if ((slot.langid & 0x03FF) != 0x0004)
        ResetChineseImeBeforeLeave(target)
    t0 := A_TickCount
    r := ImeHook.Apply(target, IME_VERB_TIP, slot.langid, slot.clsid, slot.profile, gConfig.fastTimeoutMs)
    elapsed := A_TickCount - t0
    ok := (r.status = 0 && (r.hr = 0 || r.hr = 1))
    Log(Format("slot {1} ({2}): dll status={3} hr=0x{4:08X} active={5} {6}ms"
        , slotNum, slot.label, r.status, r.hr & 0xFFFFFFFF, r.activeProfile, elapsed))
    if ok {
        if ((slot.langid & 0x03FF) = 0x0004)
            ScheduleChineseImeMode(target)
        ShowToast("Win+" slotNum ": " slot.label)
        return
    }
    Log(Format("slot {1} ({2}): falling back to worker", slotNum, slot.label))
    if ((slot.langid & 0x03FF) = 0x0004)
        ScheduleChineseImeMode(target)
    RunWorker(Format("tip 0x{:04X} {} {}", slot.langid, slot.clsid, slot.profile))
}

; ---------------------------------------------------------------- hotkeys

OnWin0(_hk) {
    global gConfig, gDigitBuf
    if (gConfig.hasMultiDigit && gDigitBuf != "") {
        OnMultiDigit(0, _hk)
        return
    }
    RunWorker("config " A_ScriptHwnd)
}

OnSingleDigit(slotNum, _hk) {
    RequestSlot(slotNum)
}

; Multi-digit chord handler, used only when at least one configured slot >= 10.
; Digits that are NOT a prefix of any multi-digit slot still fire immediately.
OnMultiDigit(digit, _hk) {
    global gConfig, gDigitBuf, gChordTimer
    cand := gDigitBuf String(digit)
    CancelChordTimer()

    if IsSlotPrefix(gConfig.slots, cand) {
        gDigitBuf := cand
        gChordTimer := CommitDigitBuffer
        SetTimer(gChordTimer, -600)
        return
    }

    gDigitBuf := ""
    num := Integer(cand)
    if gConfig.slots.Has(num)
        RequestSlot(num)
}

CommitDigitBuffer() {
    global gConfig, gDigitBuf
    CancelChordTimer()
    if (gDigitBuf = "")
        return
    num := Integer(gDigitBuf)
    gDigitBuf := ""
    if gConfig.slots.Has(num)
        RequestSlot(num)
}

OnWinRelease(_hk) {
    global gDigitBuf
    if (gDigitBuf != "" && !GetKeyState("LWin", "P") && !GetKeyState("RWin", "P"))
        CommitDigitBuffer()
}

BindHotkey(keyName, callback) {
    global gBoundHotkeys
    Hotkey(keyName, callback, "On")
    gBoundHotkeys.Push(keyName)
}

UnbindAllHotkeys() {
    global gBoundHotkeys, gDigitBuf
    CancelChordTimer()
    gDigitBuf := ""
    for _, hk in gBoundHotkeys {
        try Hotkey(hk, "Off")
    }
    gBoundHotkeys := []
}

BindHotkeys() {
    global gConfig
    UnbindAllHotkeys()

    BindHotkey("#0", OnWin0)

    if !gConfig.hasMultiDigit {
        ; Single-digit mode: bind only configured slots so unused Win+1..9 keys
        ; remain available to the Windows taskbar.
        for _, slotNum in SortedSlotNumbers(gConfig.slots)
            BindHotkey("#" slotNum, OnSingleDigit.Bind(slotNum))
    } else {
        ; Multi-digit mode (at least one slot >= 10): bind digits 1..9 and
        ; Win-up so pressing Win+1+0 switches to slot 10 while tapping Win+1
        ; switches to slot 1 on release (and non-prefix digits fire at once).
        loop 9
            BindHotkey("#" A_Index, OnMultiDigit.Bind(A_Index))
        BindHotkey("~LWin Up", OnWinRelease)
        BindHotkey("~RWin Up", OnWinRelease)
    }
}

; ---------------------------------------------------------------- tray & reload

BuildTrayMenu() {
    global gConfig
    A_TrayMenu.Delete()

    nums := SortedSlotNumbers(gConfig.slots)
    if (nums.Length = 0) {
        A_TrayMenu.Add("(No IME slots configured)", (*) => 0)
        A_TrayMenu.Disable("(No IME slots configured)")
    } else {
        for _, k in nums {
            itemText := Format("Win+{}  {}", k, gConfig.slots[k].label)
            A_TrayMenu.Add(itemText, (*) => 0)
            A_TrayMenu.Disable(itemText)
        }
    }

    A_TrayMenu.Add()
    A_TrayMenu.Add("Configure IME Slots... (Win+0)", (*) => RunWorker("config " A_ScriptHwnd))
    A_TrayMenu.Add("Show TSF Profile Report", (*) => RunWorker("list"))
    A_TrayMenu.Add("Edit ime_switch.ini", (*) => OpenConfigFile())
    A_TrayMenu.Add("Reload Config", (*) => ReloadConfig(true))
    if !A_IsAdmin {
        A_TrayMenu.Add()
        A_TrayMenu.Add("Restart as Administrator", (*) => RestartAsAdmin())
    }
    A_TrayMenu.Add()
    A_TrayMenu.Add("Exit", (*) => ExitApp())

    tip := "IME Switcher"
    for _, k in nums
        tip .= "`nWin+" k " " gConfig.slots[k].label
    if (StrLen(tip) > 125)
        tip := SubStr(tip, 1, 122) "..."
    A_IconTip := tip
}

OpenConfigFile() {
    path := ConfigPath()
    if !FileExist(path)
        SaveConfig(gConfig, path)
    try Run('notepad.exe "' path '"')
    catch as e
        TrayTip("Cannot open config: " e.Message, "IME switch", 3)
}

RestartAsAdmin() {
    try {
        if A_IsCompiled
            Run('*RunAs "' A_ScriptFullPath '" /restart')
        else
            Run('*RunAs "' A_AhkPath '" /restart "' A_ScriptFullPath '"')
        ExitApp()
    } catch as e {
        TrayTip("Elevation cancelled or failed: " e.Message, "IME switch", 3)
    }
}

PrewarmResources() {
    global gConfig
    ImeHook.Init()
    for _, s in gConfig.slots {
        if (s.kind = "layout")
            LoadLayoutHandle(s.klid)
    }
}

ReloadConfig(notify := false) {
    global gConfig
    gConfig := LoadConfig()
    PrewarmResources()
    BindHotkeys()
    BuildTrayMenu()
    Log(Format("config loaded: slots={} maxSlot={} multiDigit={} fastTimeout={}ms"
        , gConfig.slots.Count, gConfig.maxSlot, gConfig.hasMultiDigit ? 1 : 0, gConfig.fastTimeoutMs))
    if notify
        TrayTip("Loaded " gConfig.slots.Count " IME slot(s).", "IME switch", 1)
}

OnReloadMessage(wParam, lParam, msg, hwnd) {
    SetTimer(() => ReloadConfig(true), -10)
    return 1
}

OnMessage(IME_RELOAD_MSG, OnReloadMessage)
ReloadConfig(false)
