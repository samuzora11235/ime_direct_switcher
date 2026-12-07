#Requires AutoHotkey v2.0
#SingleInstance Force

; JD_Q78A helper: map Win+1/2/3 to switch to specific keyboard layouts (IMEs).
;
; Windows reserves Win+1/2/3 for the taskbar, so this script must keep running
; (preferably as Administrator) to intercept those combinations.
;
; Step 1: run this script and press Win+0. It lists every loaded layout:
;         HKL, language ID, device/IME ID, and Windows display name.
;         Two Chinese IMEs usually share language 0x0804; use the high
;         16 bits of HKL plus the display name to tell them apart.
; Step 2: replace the placeholder HKL values below with your own.
; Step 3: reload the script.

WM_INPUTLANGCHANGEREQUEST := 0x0050
KL_NAMELENGTH := 9

SwitchLayout(hkl) {
    PostMessage(WM_INPUTLANGCHANGEREQUEST, 0, hkl, , "A")
}

Hex16(value) {
    return Format("{:04X}", value & 0xFFFF)
}

HexHkl(hkl) {
    return "0x" Format("{:08X}", hkl & 0xFFFFFFFF)
}

LayoutName(hkl) {
    nameBuf := Buffer(KL_NAMELENGTH * 2, 0)
    if DllCall("GetKeyboardLayoutNameW", "Ptr", nameBuf, "Int")
        return StrGet(nameBuf, "UTF-16")
    return "(unknown KLID)"
}

DisplayNameForHkl(hkl) {
    klid := LayoutName(hkl)
    key := "HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\Keyboard Layouts\" klid
    name := RegRead(key, "Layout Text", "")
    if name != ""
        return name
    name := RegRead(key, "Layout Display Name", "")
    if name != ""
        return name
    return "(no display name in registry)"
}

DescribeHkl(hkl) {
    langId := hkl & 0xFFFF
    deviceId := (hkl >> 16) & 0xFFFF
    return HexHkl(hkl)
        . "  lang=0x" Hex16(langId)
        . "  ime/device=0x" Hex16(deviceId)
        . "  " DisplayNameForHkl(hkl)
}

; Win+0 : list loaded layouts and highlight the one used by the active window.
#0:: {
    threadId := DllCall("GetWindowThreadProcessId", "Ptr", WinExist("A"), "Ptr", 0, "UInt")
    current := DllCall("GetKeyboardLayout", "UInt", threadId, "Ptr")

    count := DllCall("GetKeyboardLayoutList", "Int", 0, "Ptr", 0, "Int")
    if count <= 0 {
        MsgBox "GetKeyboardLayoutList returned no layouts."
        return
    }

    layouts := Buffer(count * A_PtrSize, 0)
    count := DllCall("GetKeyboardLayoutList", "Int", count, "Ptr", layouts, "Int")

    lines := "Active window HKL:`n  " DescribeHkl(current) "`n`nLoaded layouts on this PC:"
    Loop count {
        hkl := NumGet(layouts, (A_Index - 1) * A_PtrSize, "Ptr")
        marker := (hkl = current) ? " *" : "  "
        lines .= "`n" marker DescribeHkl(hkl)
    }
    lines .= "`n`n* = currently active"
    lines .= "`nChinese IMEs typically share lang=0x0804; compare ime/device and the display name."
    MsgBox lines
}

; Replace these placeholder values with the HKLs discovered via Win+0.
#1::SwitchLayout(0x04090409)  ; Example: English (US)
#2::SwitchLayout(0x08040804)  ; Example: Chinese (Simplified) — replace with one IME
#3::SwitchLayout(0xE0200804)  ; Example: another Chinese IME — replace with the other
