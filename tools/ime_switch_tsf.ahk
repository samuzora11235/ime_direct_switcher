; Shared Text Services Framework (TSF) helpers.
;
; Included by ime_switch.ahk (the resident hotkey script) and by
; ime_switch_apply.ahk (the short-lived worker that actually switches).
;
; Why the split matters:
;   ITfInputProcessorProfileMgr::ActivateProfile with TF_IPPMF_FORSESSION
;   notifies every thread on the desktop and blocks until they rebuild their
;   input context. A busy Chromium/Electron window can make that call take
;   seconds. AutoHotkey runs its low-level keyboard and mouse hooks on the
;   script's main thread, and a global hook that does not return freezes
;   *all* keyboard and mouse input on the desktop - every window looks hung.
;   So the blocking call must not run in the hotkey script at all: the hotkey
;   spawns ime_switch_apply.ahk, which blocks in its own process.
;
; Identification on this machine (Get-WinUserLanguageList InputMethodTips):
;   0409:00000409
;       English (US) keyboard
;   0804:{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}{FA550B04-5AD7-411F-A5AC-CA038EC515D7}
;       Microsoft Pinyin
;   0804:{A3F4CDED-B1E9-41EE-9CA6-7B4D0DE6CB0A}{3D02CAB6-2B8E-4781-BA20-1C9267529467}
;       Weasel
;
; Microsoft Pinyin and Weasel are TSF text services and both sit on the same
; Chinese keyboard layout, HKL 0x08040804, so GetKeyboardLayoutList shows a
; single Chinese row and the HKL cannot tell them apart. They are identified
; by TIP CLSID + profile GUID instead.

TF_PROFILETYPE_INPUTPROCESSOR := 1
TF_PROFILETYPE_KEYBOARDLAYOUT := 2
TF_IPPMF_FORPROCESS := 0x10000000
TF_IPPMF_FORSESSION := 0x20000000
TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE := 0x00000004
TF_IPP_FLAG_ACTIVE := 0x00000001
TF_IPP_FLAG_ENABLED := 0x00000002
GUID_TFCAT_TIP_KEYBOARD := "{34745C63-B2F0-4784-8B67-5E12C8701A31}"
CLSID_TF_InputProcessorProfiles := "{33C53A50-F456-4884-B049-85FD643ECFED}"
IID_ITfInputProcessorProfiles := "{1F02B6C5-7842-4EE6-8A0B-9A24183A95CA}"
IID_ITfInputProcessorProfileMgr := "{71C6E74C-0F28-11D8-A82A-00065B84435C}"

EN_US_KLID := "00000409"
PINYIN_CLSID := "{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}"
PINYIN_PROFILE := "{FA550B04-5AD7-411F-A5AC-CA038EC515D7}"
WEASEL_CLSID := "{A3F4CDED-B1E9-41EE-9CA6-7B4D0DE6CB0A}"
WEASEL_PROFILE := "{3D02CAB6-2B8E-4781-BA20-1C9267529467}"
JP_JP_KLID := "04110411"

KNOWN_NAMES := Map(
    StrUpper(PINYIN_CLSID PINYIN_PROFILE), "Microsoft Pinyin",
    StrUpper(WEASEL_CLSID WEASEL_PROFILE), "Weasel"
)

ACTIVATE_FLAGS := TF_IPPMF_FORSESSION | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE

class Tsf {
    static profiles := 0
    static mgr := 0

    static Init() {
        if this.mgr
            return
        this.profiles := ComObject(CLSID_TF_InputProcessorProfiles, IID_ITfInputProcessorProfiles)
        this.mgr := ComObjQuery(this.profiles, IID_ITfInputProcessorProfileMgr)
    }
}

GuidBuf(str) {
    buf := Buffer(16, 0)
    hr := DllCall("ole32\CLSIDFromString", "WStr", str, "Ptr", buf, "Int")
    if hr != 0
        throw Error("Invalid GUID: " str, , Format("0x{:08X}", hr & 0xFFFFFFFF))
    return buf
}

GuidStr(ptr) {
    buf := Buffer(80, 0)
    n := DllCall("ole32\StringFromGUID2", "Ptr", ptr, "Ptr", buf, "Int", 40, "Int")
    return n ? StrGet(buf, "UTF-16") : ""
}

; TF_INPUTPROCESSORPROFILE packing: pointer-sized HKL fields after the GUIDs.
ProfileOff() {
    static off := ""
    if IsObject(off)
        return off
    hklSub := 56
    dwCaps := hklSub + A_PtrSize
    hkl := dwCaps + 4
    if Mod(hkl, A_PtrSize)
        hkl += A_PtrSize - Mod(hkl, A_PtrSize)
    off := {
        dwProfileType: 0,
        langid: 4,
        clsid: 8,
        guidProfile: 24,
        catid: 40,
        hklSubstitute: hklSub,
        dwCaps: dwCaps,
        hkl: hkl,
        dwFlags: hkl + A_PtrSize,
        size: hkl + A_PtrSize + 8
    }
    return off
}

KeyboardName(langid) {
    klid := Format("{:08X}", langid)
    key := "HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\Keyboard Layouts\" klid
    name := ""
    try name := RegRead(key, "Layout Text")
    return name != "" ? name : ("Keyboard 0x" Format("{:04X}", langid))
}

TipName(clsidPtr, langid, profilePtr) {
    clsid := GuidStr(clsidPtr)
    profile := GuidStr(profilePtr)
    known := KNOWN_NAMES.Get(StrUpper(clsid profile), "")
    if known != ""
        return known
    bstr := 0
    ; ITfInputProcessorProfiles::GetLanguageProfileDescription is vtable index 12.
    hr := ComCall(12, Tsf.profiles, "Ptr", clsidPtr, "UShort", langid, "Ptr", profilePtr, "Ptr*", &bstr, "Int")
    if hr = 0 && bstr {
        name := StrGet(bstr, "UTF-16")
        DllCall("oleaut32\SysFreeString", "Ptr", bstr)
        if name != ""
            return name
    }
    return "TSF TIP"
}

DescribeProfile(buf) {
    off := ProfileOff()
    dwType := NumGet(buf, off.dwProfileType, "UInt")
    langid := NumGet(buf, off.langid, "UShort")
    flags := NumGet(buf, off.dwFlags, "UInt")
    marker := (flags & TF_IPP_FLAG_ACTIVE) ? "* " : "  "
    enabled := (flags & TF_IPP_FLAG_ENABLED) ? "enabled" : "disabled"
    if dwType = TF_PROFILETYPE_INPUTPROCESSOR {
        name := TipName(buf.Ptr + off.clsid, langid, buf.Ptr + off.guidProfile)
        clsid := GuidStr(buf.Ptr + off.clsid)
        profile := GuidStr(buf.Ptr + off.guidProfile)
        return marker name "  [" enabled "]`n    lang=0x" Format("{:04X}", langid)
            . "`n    " clsid profile
    }
    hkl := NumGet(buf, off.hkl, "Ptr")
    return marker KeyboardName(langid) "  [" enabled "]`n    lang=0x" Format("{:04X}", langid)
        . "  HKL=0x" Format("{:08X}", hkl & 0xFFFFFFFF)
}

IsKeyboardProfile(buf) {
    off := ProfileOff()
    dwType := NumGet(buf, off.dwProfileType, "UInt")
    if dwType = TF_PROFILETYPE_KEYBOARDLAYOUT
        return true
    return StrUpper(GuidStr(buf.Ptr + off.catid)) = StrUpper(GUID_TFCAT_TIP_KEYBOARD)
}

; Blocking: notifies every TSF client on the desktop. Call from the worker only.
; Returns the HRESULT from ActivateProfile (0 = S_OK, 1 = S_FALSE).
ActivateTip(langid, clsid, profile) {
    Tsf.Init()
    clsidBuf := GuidBuf(clsid)
    profileBuf := GuidBuf(profile)
    hr := ComCall(3, Tsf.mgr
        , "UInt", TF_PROFILETYPE_INPUTPROCESSOR
        , "UShort", langid
        , "Ptr", clsidBuf
        , "Ptr", profileBuf
        , "Ptr", 0
        , "UInt", ACTIVATE_FLAGS
        , "Int")
    if hr != 0 && hr != 1
        TrayTip("ActivateTip failed: 0x" Format("{:08X}", hr & 0xFFFFFFFF), "IME switch", 3)
    return hr
}

; Currently active keyboard profile, for diagnostics and tests.
ActiveProfile() {
    Tsf.Init()
    off := ProfileOff()
    buf := Buffer(off.size, 0)
    ; ITfInputProcessorProfileMgr::GetActiveProfile is vtable index 10.
    ComCall(10, Tsf.mgr, "Ptr", GuidBuf(GUID_TFCAT_TIP_KEYBOARD), "Ptr", buf, "Int")
    return buf
}

; Human-readable list of keyboard profiles and the active one. Used by Win+0;
; it runs in the worker because enumerating profiles is a TSF call too.
ProfileReport() {
    Tsf.Init()
    off := ProfileOff()
    lines := "Active TSF keyboard profile:`n" DescribeProfile(ActiveProfile())
    lines .= "`n`nWhy HKL is not enough: both Chinese IMEs share 0x08040804."
    lines .= "`nDistinguish them by TIP CLSID + profile GUID:`n"

    enum := 0
    ComCall(6, Tsf.mgr, "UShort", 0, "Ptr*", &enum)
    enumObj := ComValue(0xD, enum)
    profile := Buffer(off.size, 0)
    loop {
        fetched := 0
        ; IEnumTfInputProcessorProfiles::Next is vtable index 4.
        hr := ComCall(4, enumObj, "UInt", 1, "Ptr", profile, "UInt*", &fetched, "Int")
        if fetched = 0
            break
        if IsKeyboardProfile(profile)
            lines .= "`n" DescribeProfile(profile)
        if hr != 0
            break
    }
    lines .= "`n`n* = currently active"
    lines .= "`nWin+1 English   Win+2 Microsoft Pinyin   Win+3 Weasel"
    return lines
}

; TSF fallback for keyboard layouts, used when the focused window ignores
; WM_INPUTLANGCHANGEREQUEST. Blocking for the same reason as ActivateTip.
ActivateKeyboard(klid, langid) {
    Tsf.Init()
    hkl := DllCall("LoadKeyboardLayoutW", "WStr", klid, "UInt", 1, "Ptr")
    nullGuid := Buffer(16, 0)
    hr := ComCall(3, Tsf.mgr
        , "UInt", TF_PROFILETYPE_KEYBOARDLAYOUT
        , "UShort", langid
        , "Ptr", nullGuid
        , "Ptr", nullGuid
        , "Ptr", hkl
        , "UInt", ACTIVATE_FLAGS
        , "Int")
    ; Activation through TSF for keyboard layouts is flaky on Windows 11: it can
    ; report S_OK without changing anything. Always confirm with a message.
    if (CurrentThreadLangId() != langid)
        PostMessage(0x0050, 0, hkl, , "A")
}

; The window that currently has keyboard focus inside the foreground thread.
FocusWindow() {
    static GUITHREADINFO_SIZE := 8 + 6 * A_PtrSize + 16
    fg := DllCall("GetForegroundWindow", "Ptr")
    if !fg
        return 0
    tid := DllCall("GetWindowThreadProcessId", "Ptr", fg, "UInt*", &pid := 0, "UInt")
    gui := Buffer(GUITHREADINFO_SIZE, 0)
    NumPut("UInt", GUITHREADINFO_SIZE, gui, 0)
    if !DllCall("GetGUIThreadInfo", "UInt", tid, "Ptr", gui, "Int")
        return fg
    focus := NumGet(gui, 8 + A_PtrSize, "Ptr")
    return focus ? focus : fg
}

; Language ID of the keyboard layout the foreground thread is using.
CurrentThreadLangId() {
    fg := DllCall("GetForegroundWindow", "Ptr")
    if !fg
        return 0
    tid := DllCall("GetWindowThreadProcessId", "Ptr", fg, "UInt*", &pid := 0, "UInt")
    hkl := DllCall("GetKeyboardLayout", "UInt", tid, "Ptr")
    return hkl & 0xFFFF
}
