#Requires AutoHotkey v2.0
#SingleInstance Force

; Map Win+1/2/3 to specific input methods on this PC.
;
; Win+0 lists TSF keyboard profiles and marks the active one.
; Win+1 English (US)
; Win+2 Microsoft Pinyin
; Win+3 Weasel
; Win+4 Japanese (if installed)
;
; How switching works now:
;   Nothing that can block runs on this script's main thread. AutoHotkey serves
;   its global keyboard and mouse hooks from that thread, so one slow call
;   makes every window on the desktop stop responding to input.
;
;   * Plain keyboard layouts (English, Japanese) are switched by posting
;     WM_INPUTLANGCHANGEREQUEST to the focused window. That only touches one
;     window and returns at once.
;   * TSF text services (Microsoft Pinyin, Weasel) are switched by a separate
;     short-lived process, ime_switch_apply.ahk. ActivateProfile with
;     TF_IPPMF_FORSESSION notifies every TSF client on the desktop and can
;     block for seconds when a Chromium/Electron window has to rebuild its
;     input context; that wait now happens in the worker process instead of
;     here. The worker also covers the fallback case where the focused window
;     ignores WM_INPUTLANGCHANGEREQUEST.
;
; Keep this script running (preferably as Administrator); Win+1/2/3 are
; reserved by the taskbar.

#Include ime_switch_tsf.ahk

ApplyScript := A_ScriptDir "\ime_switch_apply.ahk"

; Start the worker and return immediately. Run() does not wait for the process,
; so the hotkey handler finishes before any TSF work starts.
RunWorker(params) {
    global ApplyScript
    if !FileExist(ApplyScript) {
        TrayTip("Missing " ApplyScript, "IME switch", 3)
        return
    }
    exe := A_AhkPath
    if !exe {
        TrayTip("Cannot find AutoHotkey.exe (script is compiled?)", "IME switch", 3)
        return
    }
    try Run('"' exe '" "' ApplyScript '" ' params, , , &pid)
    catch as e
        TrayTip("Cannot start IME worker: " e.Message, "IME switch", 3)
}

; Post WM_INPUTLANGCHANGEREQUEST (0x0050) to the focused window: one window,
; no broadcast. Returns immediately.
RequestLayout(klid, langid) {
    hkl := DllCall("LoadKeyboardLayoutW", "WStr", klid, "UInt", 1, "Ptr")
    if !hkl
        return
    target := FocusWindow()
    if target
        PostMessage(0x0050, 0, hkl, , "ahk_id " target)
    ; Some apps ignore the message; check later, outside the hotkey path.
    SetTimer(VerifyLayout.Bind(langid, klid), -200)
}

VerifyLayout(langid, klid) {
    if (CurrentThreadLangId() = langid)
        return
    RunWorker("layout " klid " " Format("0x{:04X}", langid))
}

#0::RunWorker("list")

; Hotkey handlers only post a message or spawn the worker; they never wait.
#1::RequestLayout(EN_US_KLID, 0x0409)
#2::RunWorker("pinyin")
#3::RunWorker("weasel")
#4::RequestLayout(JP_JP_KLID, 0x0411)
