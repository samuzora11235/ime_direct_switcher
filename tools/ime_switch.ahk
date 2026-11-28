#Requires AutoHotkey v2.0
#SingleInstance Force

; JD_Q78A helper: map Win+1/2/3 to switch to specific keyboard layouts (IMEs).
;
; Windows reserves Win+1/2/3 for the taskbar, so this script must keep running
; (preferably as Administrator) to intercept those combinations.
;
; Step 1: run this script, focus a window using the IME you want, press Win+0
;         and note the HKL value shown.
; Step 2: replace the placeholder HKL values below with your own.
; Step 3: reload the script.

; WM_INPUTLANGCHANGEREQUEST
WM_INPUTLANGCHANGEREQUEST := 0x0050

SwitchLayout(hkl) {
    ; Send the request to the active (foreground) window.
    PostMessage(WM_INPUTLANGCHANGEREQUEST, 0, hkl, , "A")
}

; Win+0 : show the HKL of the currently active keyboard layout.
#0:: {
    threadId := DllCall("GetWindowThreadProcessId", "Ptr", WinExist("A"), "Ptr", 0, "UInt")
    hkl := DllCall("GetKeyboardLayout", "UInt", threadId, "Ptr")
    MsgBox "Current HKL: 0x" Format("{:X}", hkl) "`n`nCopy this value into the Win+1/2/3 mappings below."
}

; Replace these placeholder values with the HKLs discovered via Win+0.
#1::SwitchLayout(0x04090409)  ; Example: English (US)
#2::SwitchLayout(0x08040804)  ; Example: Chinese (Simplified)
#3::SwitchLayout(0x04110411)  ; Example: Japanese
