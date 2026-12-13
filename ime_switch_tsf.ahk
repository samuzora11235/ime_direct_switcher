; Shared Text Services Framework (TSF), native hook, and config helpers.
;
; Included by ime_switch.ahk (the resident hotkey script) and by
; ime_switch_apply.ahk (the short-lived fallback worker and Win+0 manager).
;
; Two ways to switch input profiles, fast and slow:
;
;   Fast (default):
;     * Plain keyboard layouts (when no TIP shares that langid) are switched by
;       posting WM_INPUTLANGCHANGEREQUEST to the focused window, then verified
;       off the hotkey path and escalated to ime_hook64.dll if ignored.
;     * TSF text services (Microsoft Pinyin, Weasel, Google Japanese Input, etc.)
;       and layouts sharing a langid with a TIP are switched by bin/ime_hook64.dll,
;       which injects a thread-local hook into the focused window's own thread
;       and calls ActivateProfile with TF_IPPMF_FORPROCESS (~10-20ms, one process).
;
;   Slow (fallback):
;     ActivateTip / ActivateKeyboard call ActivateProfile with TF_IPPMF_FORSESSION
;     from ime_switch_apply.ahk (a separate process) so the resident hotkey
;     script (which serves desktop-wide keyboard/mouse hooks) never blocks.
;
; Slot configuration lives in ime_switch.ini (overridable via IME_SWITCH_CONFIG).
; Each entry under [Slots] maps a positive integer X (Win+X) to either:
;   * Plain keyboard layout: <langid>:<klid>                e.g. 0409:00000409
;   * TSF text service:      <langid>:<clsid><profileGuid>  e.g. 0804:{...}{...}
; with an optional display label after `|`.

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

ACTIVATE_FLAGS := TF_IPPMF_FORSESSION | TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE

; Verbs understood by bin/ime_hook64.dll.
IME_VERB_TIP := 1
IME_VERB_LAYOUT := 2
IME_VERB_QUERY := 3
IME_VERB_ENSURE := 4
IME_VERB_PROBE := 5
IME_HOOK_DLL := A_ScriptDir "\bin\ime_hook64.dll"

; Private message posted by ime_switch_apply.ahk to tell the resident
; ime_switch.ahk to reload ime_switch.ini immediately after saving.
IME_RELOAD_MSG := 0x8052

; Fast path: switch the input profile inside the focused window's own thread.
class ImeHook {
    static dll := 0
    static pApplyEx := 0
    static pApply := 0
    static res := 0

    static Init() {
        if this.pApplyEx || this.pApply
            return true
        if !FileExist(IME_HOOK_DLL)
            return false
        this.dll := DllCall("LoadLibraryW", "WStr", IME_HOOK_DLL, "Ptr")
        if !this.dll
            return false
        this.pApplyEx := DllCall("GetProcAddress", "Ptr", this.dll, "AStr", "ImeSwitchApplyEx", "Ptr")
        this.pApply := DllCall("GetProcAddress", "Ptr", this.dll, "AStr", "ImeSwitchApply", "Ptr")
        if !this.pApplyEx && !this.pApply
            return false
        ; ImeResult: status (0), hr (4), activeType (8), activeLangid (12),
        ; activeHkl (16), activeClsid (24), activeProfile (40),
        ; ensureMode (56), imeConv (60), tsfConv (64), immOpen (68),
        ; tsfOpen (72); 80 bytes on x64.
        this.res := Buffer(80, 0)
        return true
    }

    ; Returns { status, hr, activeType, activeLangid, activeHkl, activeClsid, activeProfile }.
    ; status 0 means the request was delivered and hr is the TSF result;
    ; a negative status means the thread could not be reached at all.
    static Apply(hwnd, verb, langid, clsid := "", profile := "", timeoutMs := 120, klid := "") {
        if !this.Init()
            return { status: -100, hr: 0, activeType: -1, activeLangid: 0
                   , activeHkl: 0, activeClsid: "", activeProfile: ""
                   , ensureMode: 0, imeConv: -1, tsfConv: -1
                   , immOpen: -1, tsfOpen: -1 }
        clsidBuf := clsid != "" ? GuidBuf(clsid) : 0
        profileBuf := profile != "" ? GuidBuf(profile) : 0
        if this.pApplyEx {
            klidArg := klid != "" ? klid : 0
            status := DllCall(this.pApplyEx
                , "Ptr", hwnd, "Int", verb, "Int", langid
                , "Ptr", clsidBuf, "Ptr", profileBuf
                , klid != "" ? "WStr" : "Ptr", klidArg
                , "Int", timeoutMs, "Ptr", this.res, "Int")
        } else {
            status := DllCall(this.pApply
                , "Ptr", hwnd, "Int", verb, "Int", langid
                , "Ptr", clsidBuf, "Ptr", profileBuf
                , "Int", timeoutMs, "Ptr", this.res, "Int")
        }
        return {
            status: status,
            hr: NumGet(this.res, 4, "Int"),
            activeType: NumGet(this.res, 8, "Int"),
            activeLangid: NumGet(this.res, 12, "Int"),
            activeHkl: NumGet(this.res, 16, "Ptr"),
            activeClsid: GuidStr(this.res.Ptr + 24),
            activeProfile: GuidStr(this.res.Ptr + 40),
            ensureMode: NumGet(this.res, 56, "Int"),
            imeConv: NumGet(this.res, 60, "Int"),
            tsfConv: NumGet(this.res, 64, "Int"),
            immOpen: NumGet(this.res, 68, "Int"),
            tsfOpen: NumGet(this.res, 72, "Int")
        }
    }
}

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

; Load a keyboard layout handle without activating it on this thread or
; broadcasting to the shell.
LoadLayoutHandle(klid) {
    static cache := Map()
    key := StrUpper(Trim(klid))
    if cache.Has(key)
        return cache[key]
    ; KLF_SUBSTITUTE_OK (0x2) | KLF_NOTELLSHELL (0x80)
    hkl := DllCall("LoadKeyboardLayoutW", "WStr", key, "UInt", 0x82, "Ptr")
    if !hkl
        hkl := DllCall("LoadKeyboardLayoutW", "WStr", key, "UInt", 0, "Ptr")
    if hkl
        cache[key] := hkl
    return hkl
}

KeyboardName(klidOrLangId) {
    if IsInteger(klidOrLangId)
        klid := Format("{:08X}", klidOrLangId)
    else
        klid := StrUpper(Trim(String(klidOrLangId)))
    key := "HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\Keyboard Layouts\" klid
    name := ""
    try name := RegRead(key, "Layout Text")
    if name != ""
        return name
    langid := IsInteger(klidOrLangId) ? klidOrLangId : Integer("0x" SubStr(klid, -4))
    return "Keyboard 0x" Format("{:04X}", langid)
}

RegistryTipName(langid, clsid, profile) {
    langHex := Format("0x{:08X}", langid)
    base := "HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\CTF\TIP\" clsid "\LanguageProfile\" langHex "\" profile
    name := ""
    try name := RegRead(base, "Description")
    if name != ""
        return name
    ; Also check 32-bit view on 64-bit Windows for 32-bit-only TIP registrations.
    baseWow := "HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\Microsoft\CTF\TIP\" clsid "\LanguageProfile\" langHex "\" profile
    try name := RegRead(baseWow, "Description")
    return name
}

TipName(clsidPtr, langid, profilePtr) {
    clsid := GuidStr(clsidPtr)
    profile := GuidStr(profilePtr)
    regName := RegistryTipName(langid, clsid, profile)
    if regName != ""
        return regName
    if Tsf.profiles {
        bstr := 0
        ; ITfInputProcessorProfiles::GetLanguageProfileDescription is vtable index 12.
        hr := ComCall(12, Tsf.profiles, "Ptr", clsidPtr, "UShort", langid, "Ptr", profilePtr, "Ptr*", &bstr, "Int")
        if hr = 0 && bstr {
            name := StrGet(bstr, "UTF-16")
            DllCall("oleaut32\SysFreeString", "Ptr", bstr)
            if name != ""
                return name
        }
    }
    return "TSF TIP"
}

; Derive a KLID string (8 hex digits) from an HKL handle.
KlidFromHkl(hkl, langid := 0) {
    lang := langid ? (langid & 0xFFFF) : (hkl & 0xFFFF)
    hi := (hkl >> 16) & 0xFFFF
    ; Standard layouts store langid in both high and low words (e.g. 0x04090409 -> 00000409).
    if (hi = 0 || hi = lang)
        return Format("{:08X}", lang)
    ; Extended layout IDs (0xF0xx) map to Layout Id in the registry.
    if ((hi & 0xF000) = 0xF000) {
        wantId := Format("{:04X}", hi & 0x0FFF)
        try {
            loop reg, "HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\Keyboard Layouts", "K" {
                lid := ""
                try lid := RegRead(A_LoopRegKey "\" A_LoopRegName, "Layout Id")
                if (StrUpper(lid) = wantId)
                    return StrUpper(A_LoopRegName)
            }
        }
    }
    return Format("{:04X}{:04X}", hi, lang)
}

; Build a normalized slot object from a config value string.
; Accepted forms:
;   0409:00000409 [| label]
;   00000409 [| label]
;   0804:{CLSID}{PROFILE} [| label]
ParseSlotSpec(raw, fallbackLabel := "") {
    text := Trim(String(raw))
    if (text = "")
        return ""

    label := ""
    pipePos := InStr(text, "|")
    if (pipePos > 0) {
        specPart := Trim(SubStr(text, 1, pipePos - 1))
        label := Trim(SubStr(text, pipePos + 1))
    } else {
        specPart := text
    }

    ; Strip optional inline comment from specPart.
    semiPos := InStr(specPart, ";")
    if (semiPos > 0)
        specPart := Trim(SubStr(specPart, 1, semiPos - 1))
    if (specPart = "")
        return ""

    ; Form 1: TSF TIP  <langid>:<clsid><profile>
    if RegExMatch(specPart, "i)^([0-9A-F]{4}):(\{[0-9A-F-]{36}\})(\{[0-9A-F-]{36}\})$", &m) {
        langid := Integer("0x" m[1])
        clsid := StrUpper(m[2])
        profile := StrUpper(m[3])
        spec := Format("{:04X}:{}{}", langid, clsid, profile)
        if (label = "")
            label := fallbackLabel != "" ? fallbackLabel : RegistryTipName(langid, clsid, profile)
        if (label = "")
            label := Format("TIP 0x{:04X}", langid)
        return {
            kind: "tip",
            langid: langid,
            klid: "",
            clsid: clsid,
            profile: profile,
            spec: spec,
            label: label
        }
    }

    ; Form 2: Keyboard layout  <langid>:<klid>
    if RegExMatch(specPart, "i)^([0-9A-F]{4}):([0-9A-F]{8})$", &m) {
        langid := Integer("0x" m[1])
        klid := StrUpper(m[2])
        spec := Format("{:04X}:{}", langid, klid)
        if (label = "")
            label := fallbackLabel != "" ? fallbackLabel : KeyboardName(klid)
        return {
            kind: "layout",
            langid: langid,
            klid: klid,
            clsid: "",
            profile: "",
            spec: spec,
            label: label
        }
    }

    ; Form 3: Keyboard layout shorthand  <klid>
    if RegExMatch(specPart, "i)^([0-9A-F]{8})$", &m) {
        klid := StrUpper(m[1])
        langid := Integer("0x" SubStr(klid, 5, 4))
        spec := Format("{:04X}:{}", langid, klid)
        if (label = "")
            label := fallbackLabel != "" ? fallbackLabel : KeyboardName(klid)
        return {
            kind: "layout",
            langid: langid,
            klid: klid,
            clsid: "",
            profile: "",
            spec: spec,
            label: label
        }
    }

    return ""
}

; Discover enabled input methods in Windows' configured order from
; HKCU\Control Panel\International\User Profile.
DiscoverUserInputMethods() {
    items := []
    seen := Map()
    baseKey := "HKEY_CURRENT_USER\Control Panel\International\User Profile"

    langsRaw := ""
    try langsRaw := RegRead(baseKey, "Languages")
    langs := []
    if IsObject(langsRaw) {
        for _, l in langsRaw
            if Trim(l) != ""
                langs.Push(Trim(l))
    } else if (langsRaw != "") {
        for _, l in StrSplit(langsRaw, "`n", "`r")
            if Trim(l) != ""
                langs.Push(Trim(l))
    }

    for _, langTag in langs {
        subKey := baseKey "\" langTag
        entries := []
        try {
            loop reg, subKey, "V" {
                if (A_LoopRegType != "REG_DWORD")
                    continue
                parsed := ParseSlotSpec(A_LoopRegName)
                if !IsObject(parsed)
                    continue
                orderVal := 0
                try orderVal := Integer(RegRead())
                entries.Push({ order: orderVal, slot: parsed })
            }
        }
        ; Insertion sort by Windows order value within this language.
        loop entries.Length {
            i := A_Index
            if (i <= 1)
                continue
            cur := entries[i]
            j := i - 1
            while (j >= 1 && entries[j].order > cur.order) {
                entries[j + 1] := entries[j]
                j -= 1
            }
            entries[j + 1] := cur
        }
        for _, e in entries {
            if !seen.Has(e.slot.spec) {
                seen[e.slot.spec] := true
                items.Push(e.slot)
            }
        }
    }

    ; Fallback if User Profile registry is empty: read currently loaded HKLs.
    if (items.Length = 0) {
        count := DllCall("GetKeyboardLayoutList", "Int", 0, "Ptr", 0, "Int")
        if (count > 0) {
            buf := Buffer(count * A_PtrSize, 0)
            got := DllCall("GetKeyboardLayoutList", "Int", count, "Ptr", buf, "Int")
            loop got {
                hkl := NumGet(buf, (A_Index - 1) * A_PtrSize, "Ptr")
                langid := hkl & 0xFFFF
                klid := KlidFromHkl(hkl, langid)
                parsed := ParseSlotSpec(Format("{:04X}:{}", langid, klid))
                if IsObject(parsed) && !seen.Has(parsed.spec) {
                    seen[parsed.spec] := true
                    items.Push(parsed)
                }
            }
        }
    }

    return items
}

; Combine User Profile input methods with any additional enabled TSF profiles.
DiscoverAllAvailableProfiles() {
    items := DiscoverUserInputMethods()
    seen := Map()
    for _, it in items
        seen[it.spec] := true

    try {
        Tsf.Init()
        off := ProfileOff()
        enum := 0
        ComCall(6, Tsf.mgr, "UShort", 0, "Ptr*", &enum)
        if enum {
            enumObj := ComValue(0xD, enum)
            profile := Buffer(off.size, 0)
            loop {
                fetched := 0
                hr := ComCall(4, enumObj, "UInt", 1, "Ptr", profile, "UInt*", &fetched, "Int")
                if fetched = 0
                    break
                flags := NumGet(profile, off.dwFlags, "UInt")
                if (IsKeyboardProfile(profile) && (flags & TF_IPP_FLAG_ENABLED)) {
                    dwType := NumGet(profile, off.dwProfileType, "UInt")
                    langid := NumGet(profile, off.langid, "UShort")
                    if (dwType = TF_PROFILETYPE_INPUTPROCESSOR) {
                        clsid := GuidStr(profile.Ptr + off.clsid)
                        prof := GuidStr(profile.Ptr + off.guidProfile)
                        name := TipName(profile.Ptr + off.clsid, langid, profile.Ptr + off.guidProfile)
                        parsed := ParseSlotSpec(Format("{:04X}:{}{}", langid, clsid, prof), name)
                    } else {
                        hkl := NumGet(profile, off.hkl, "Ptr")
                        klid := KlidFromHkl(hkl, langid)
                        parsed := ParseSlotSpec(Format("{:04X}:{}", langid, klid))
                    }
                    if IsObject(parsed) && !seen.Has(parsed.spec) {
                        seen[parsed.spec] := true
                        items.Push(parsed)
                    }
                }
                if hr != 0
                    break
            }
        }
    }
    return items
}

ConfigPath() {
    envPath := EnvGet("IME_SWITCH_CONFIG")
    if (envPath != "")
        return envPath
    return A_ScriptDir "\ime_switch.ini"
}

SortedSlotNumbers(slotsMap) {
    nums := []
    for k, _ in slotsMap
        nums.Push(k)
    loop nums.Length {
        i := A_Index
        if (i <= 1)
            continue
        cur := nums[i]
        j := i - 1
        while (j >= 1 && nums[j] > cur) {
            nums[j + 1] := nums[j]
            j -= 1
        }
        nums[j + 1] := cur
    }
    return nums
}

; True if prefixStr is a strict prefix of at least one configured slot number
; (e.g. "1" when slot 10 or 12 is configured).
IsSlotPrefix(slotsMap, prefixStr) {
    pLen := StrLen(prefixStr)
    for k, _ in slotsMap {
        s := String(k)
        if (StrLen(s) > pLen && SubStr(s, 1, pLen) = prefixStr)
            return true
    }
    return false
}

DefaultConfig() {
    slots := Map()
    detected := DiscoverUserInputMethods()
    for idx, item in detected
        slots[idx] := item
    return BuildConfigObject(slots, 120, 80, false)
}

BuildConfigObject(slots, fastTimeoutMs, layoutVerifyMs, showSwitchToast) {
    maxSlot := 0
    tipLangIds := Map()
    for k, s in slots {
        if (k > maxSlot)
            maxSlot := k
        if (s.kind = "tip")
            tipLangIds[s.langid] := true
    }
    return {
        slots: slots,
        fastTimeoutMs: fastTimeoutMs,
        layoutVerifyMs: layoutVerifyMs,
        showSwitchToast: showSwitchToast,
        maxSlot: maxSlot,
        hasMultiDigit: (maxSlot >= 10),
        tipLangIds: tipLangIds
    }
}

SaveConfig(cfg, path := "") {
    if (path = "")
        path := ConfigPath()
    lines := ""
        . "; AutoHotkey v2 IME Switcher configuration`r`n"
        . "; Map Win+<X> (X = 1, 2, 3, ...) to any installed keyboard layout or TSF IME.`r`n"
        . ";`r`n"
        . "; Each entry under [Slots] has the form:`r`n"
        . ";   <X>=<spec> | <optional display label>`r`n"
        . ";`r`n"
        . "; Supported <spec> formats (standard Windows InputMethodTips):`r`n"
        . ";   Plain keyboard layout : <langid>:<klid>                (e.g. 0409:00000409)`r`n"
        . ";   TSF Text Service (IME): <langid>:<clsid><profileGuid>  (e.g. 0804:{...}{...})`r`n"
        . ";`r`n"
        . "; Press Win+0 to inspect installed input methods and edit slots in a GUI,`r`n"
        . "; or edit this file directly and click 'Reload Config' in the tray menu.`r`n"
        . "`r`n"
        . "[Settings]`r`n"
        . "FastTimeoutMs=" cfg.fastTimeoutMs "`r`n"
        . "LayoutVerifyMs=" cfg.layoutVerifyMs "`r`n"
        . "ShowSwitchToast=" (cfg.showSwitchToast ? 1 : 0) "`r`n"
        . "`r`n"
        . "[Slots]`r`n"

    for _, k in SortedSlotNumbers(cfg.slots) {
        s := cfg.slots[k]
        lines .= k "=" s.spec (s.label != "" ? (" | " s.label) : "") "`r`n"
    }

    f := FileOpen(path, "w", "UTF-8-RAW")
    f.Write(lines)
    f.Close()
}

; Load configuration from UTF-8 INI file. If missing and autoCreate is true,
; auto-generate from the user's installed Windows input methods.
LoadConfig(path := "", autoCreate := true) {
    if (path = "")
        path := ConfigPath()

    if !FileExist(path) {
        cfg := DefaultConfig()
        if autoCreate {
            try SaveConfig(cfg, path)
        }
        return cfg
    }

    fastTimeoutMs := 120
    layoutVerifyMs := 80
    showSwitchToast := false
    slots := Map()

    raw := FileRead(path, "UTF-8")
    ; Strip UTF-8 BOM if present.
    if (SubStr(raw, 1, 1) = Chr(0xFEFF))
        raw := SubStr(raw, 2)

    section := ""
    for _, line in StrSplit(raw, "`n", "`r") {
        t := Trim(line)
        if (t = "" || SubStr(t, 1, 1) = ";" || SubStr(t, 1, 1) = "#")
            continue
        if RegExMatch(t, "^\[([^\]]+)\]$", &sm) {
            section := StrLower(Trim(sm[1]))
            continue
        }
        eq := InStr(t, "=")
        if (eq <= 1)
            continue
        k := Trim(SubStr(t, 1, eq - 1))
        v := Trim(SubStr(t, eq + 1))

        if (section = "settings") {
            ; Strip inline comment for numeric settings.
            sc := InStr(v, ";")
            if (sc > 0)
                v := Trim(SubStr(v, 1, sc - 1))
            switch StrLower(k) {
                case "fasttimeoutms":
                    if IsInteger(v)
                        fastTimeoutMs := Max(20, Min(2000, Integer(v)))
                case "layoutverifyms":
                    if IsInteger(v)
                        layoutVerifyMs := Max(20, Min(1000, Integer(v)))
                case "showswitchtoast":
                    if IsInteger(v)
                        showSwitchToast := (Integer(v) != 0)
            }
        } else if (section = "slots") {
            if !RegExMatch(k, "^[1-9]\d*$")
                continue
            slotNum := Integer(k)
            parsed := ParseSlotSpec(v)
            if IsObject(parsed)
                slots[slotNum] := parsed
        }
    }

    return BuildConfigObject(slots, fastTimeoutMs, layoutVerifyMs, showSwitchToast)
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
        spec := Format("{:04X}:{}{}", langid, clsid, profile)
        return marker name "  [" enabled "]`n    spec=" spec
    }
    hkl := NumGet(buf, off.hkl, "Ptr")
    klid := KlidFromHkl(hkl, langid)
    spec := Format("{:04X}:{}", langid, klid)
    return marker KeyboardName(klid) "  [" enabled "]`n    spec=" spec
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

; Direct WM_IME_CONTROL helpers (SMTO_ABORTIFHUNG, bounded 20ms timeout).
; Much faster (<2ms) than a DLL hook injection and requires no keystrokes, so
; it can run immediately even while the Win key is still held down.
ImeControlSend(imeWnd, cmd, val := 0, timeoutMs := 20) {
    res := 0
    ok := DllCall("SendMessageTimeoutW"
        , "Ptr", imeWnd, "UInt", 0x0283, "Ptr", cmd, "Ptr", val
        , "UInt", 0x0002, "UInt", timeoutMs, "Ptr*", &res, "Ptr")
    return { ok: ok != 0, val: res }
}

; Ensure Chinese open + NATIVE|SYMBOL (0x401) directly via the default IME window.
; Returns true if confirmed Chinese (or fixed to Chinese), false if unavailable/failed.
EnsureChineseImeFast(hwnd) {
    if !hwnd
        return false
    imeWnd := DllCall("imm32\ImmGetDefaultIMEWnd", "Ptr", hwnd, "Ptr")
    if !imeWnd
        return false
    rOpen := ImeControlSend(imeWnd, 0x0005, 0)      ; IMC_GETOPENSTATUS
    if (rOpen.ok && rOpen.val = 0)
        ImeControlSend(imeWnd, 0x0006, 1)           ; IMC_SETOPENSTATUS = 1
    rConv := ImeControlSend(imeWnd, 0x0001, 0)      ; IMC_GETCONVERSIONMODE
    if !rConv.ok
        return false
    if !(rConv.val & 1) {
        want := rConv.val | 0x0401                  ; IME_CMODE_NATIVE | IME_CMODE_SYMBOL
        ImeControlSend(imeWnd, 0x0002, want)        ; IMC_SETCONVERSIONMODE
        rConv := ImeControlSend(imeWnd, 0x0001, 0)
    }
    return (rConv.ok && (rConv.val & 1) != 0)
}

; Reset Microsoft Pinyin back to Chinese mode *before* switching away from a
; Chinese layout.  Microsoft Pinyin snapshots its per-thread CN/EN state on
; deactivation; resetting it here (<2ms) makes the next Win+2 wake up directly
; in Chinese mode with 0ms post-switch delay.
ResetChineseImeBeforeLeave(hwnd) {
    if !hwnd
        return
    if ((CurrentThreadLangId() & 0x03FF) != 0x0004)
        return
    EnsureChineseImeFast(hwnd)
}

; Fast 15ms post-switch pass: catches Microsoft Pinyin's ~5-8ms asynchronous
; English-mode restoration if the user previously left it outside our hotkeys.
EnsureChineseImeFastPass(hwnd) {
    if !hwnd || ((CurrentThreadLangId() & 0x03FF) != 0x0004)
        return
    EnsureChineseImeFast(hwnd)
}

; 80ms safety fallback: runs full in-thread IME_VERB_ENSURE (plus Ctrl+Space /
; Shift fallback) only if the fast WM_IME_CONTROL pass did not confirm Chinese.
EnsureChineseImeMode(hwnd) {
    if !hwnd || ((CurrentThreadLangId() & 0x03FF) != 0x0004)
        return
    if EnsureChineseImeFast(hwnd)
        return

    r := ImeHook.Apply(hwnd, IME_VERB_ENSURE, 0x0804, "", "", 80)
    Log(Format("ensure chinese: status={} native={} imm={} tsf={} immOpen={} tsfOpen={}"
        , r.status, r.ensureMode, r.imeConv, r.tsfConv, r.immOpen, r.tsfOpen))
    if (r.status != 0 || r.ensureMode < 0 || r.ensureMode = 1)
        return

    ; Synthetic key fallback: wait until Win key is released so we never send Win+Shift.
    if (GetKeyState("LWin", "P") || GetKeyState("RWin", "P")) {
        SetTimer(EnsureChineseImeMode.Bind(hwnd), -50)
        return
    }
    open := (r.immOpen != 0 || r.tsfOpen != 0)
    if (!open) {
        Send "{Blind}^{Space}"
        Sleep 90
        r := ImeHook.Apply(hwnd, IME_VERB_PROBE, 0x0804, "", "", 80)
        if (r.status != 0 || r.ensureMode != 0)
            return
    }
    Log("  fallback: tapping LShift")
    Send "{LShift down}{LShift up}"
}

ScheduleChineseImeMode(hwnd) {
    if !hwnd
        return
    ; Two distinct function objects so AHK SetTimer does not deduplicate them:
    ;   15ms -> fast <2ms WM_IME_CONTROL pass (no DLL hook, no Win-key wait)
    ;   80ms -> safety fallback for slow apps or pure-TSF hosts
    SetTimer(EnsureChineseImeFastPass.Bind(hwnd), -15)
    SetTimer(EnsureChineseImeMode.Bind(hwnd), -80)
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

; Human-readable report of configured Win+X slots and installed profiles.
ProfileReport(cfg := "") {
    if !IsObject(cfg)
        cfg := LoadConfig(, false)

    lines := "Configured Win+X hotkeys (" ConfigPath() "):`n"
    if (cfg.slots.Count = 0) {
        lines .= "  (none configured)`n"
    } else {
        for _, k in SortedSlotNumbers(cfg.slots) {
            s := cfg.slots[k]
            lines .= Format("  Win+{} -> {}  [{}]`n    {}`n", k, s.label, s.kind, s.spec)
        }
    }

    try {
        Tsf.Init()
        off := ProfileOff()
        lines .= "`nActive TSF keyboard profile:`n" DescribeProfile(ActiveProfile()) "`n"
        lines .= "`nTSF keyboard profiles (ready for [Slots] in ime_switch.ini):`n"
        enum := 0
        ComCall(6, Tsf.mgr, "UShort", 0, "Ptr*", &enum)
        if enum {
            enumObj := ComValue(0xD, enum)
            profile := Buffer(off.size, 0)
            loop {
                fetched := 0
                hr := ComCall(4, enumObj, "UInt", 1, "Ptr", profile, "UInt*", &fetched, "Int")
                if fetched = 0
                    break
                if IsKeyboardProfile(profile)
                    lines .= DescribeProfile(profile) "`n"
                if hr != 0
                    break
            }
        }
    }

    lines .= "`nWindows User Profile input methods:`n"
    for idx, it in DiscoverUserInputMethods()
        lines .= Format("  {}. {}`n    {}`n", idx, it.label, it.spec)

    lines .= "`n* = currently active"
    return lines
}

; TSF fallback for keyboard layouts, used when the focused window ignores
; WM_INPUTLANGCHANGEREQUEST. Blocking for the same reason as ActivateTip.
ActivateKeyboard(klid, langid) {
    Tsf.Init()
    hkl := LoadLayoutHandle(klid)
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
    if (hkl && CurrentThreadHkl() != hkl)
        PostMessage(0x0050, 0, hkl, , "A")
    return hr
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

; Full HKL of the keyboard layout the foreground thread is using.
CurrentThreadHkl() {
    fg := DllCall("GetForegroundWindow", "Ptr")
    if !fg
        return 0
    tid := DllCall("GetWindowThreadProcessId", "Ptr", fg, "UInt*", &pid := 0, "UInt")
    return DllCall("GetKeyboardLayout", "UInt", tid, "Ptr")
}

; Language ID of the keyboard layout the foreground thread is using.
CurrentThreadLangId() {
    return CurrentThreadHkl() & 0xFFFF
}
