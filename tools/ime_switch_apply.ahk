; Worker for ime_switch.ahk. Switches the session's input profile and exits.
;
; This file exists so that the blocking TSF call runs in its own process: the
; resident hotkey script must never block, because its main thread also serves
; the low-level keyboard and mouse hooks for the whole desktop.
;
; Started by ime_switch.ahk as:
;   AutoHotkey64.exe ime_switch_apply.ahk <target> [args]
;
;   pinyin                 activate Microsoft Pinyin
;   weasel                 activate Weasel
;   layout <klid> <langid> activate a plain keyboard layout, e.g. layout 00000409 0x0409
;   query <outfile>        write the active keyboard profile to <outfile>
;
; Exit codes: 0 success, 1 the switch failed, 2 unknown target.
;
; For diagnosis set IME_SWITCH_LOG to a file path; every call appends a line.

#Requires AutoHotkey v2.0
#SingleInstance Off
#NoTrayIcon

#Include ime_switch_tsf.ahk

Log(line) {
    path := EnvGet("IME_SWITCH_LOG")
    if (path != "")
        try FileAppend(FormatTime(A_Now, "yyyy-MM-dd HH:mm:ss") " " line "`n", path)
}

Apply(args) {
    if !args.Length
        return 2
    switch args[1] {
        case "pinyin":
            return ActivateTip(0x0804, PINYIN_CLSID, PINYIN_PROFILE)
        case "weasel":
            return ActivateTip(0x0804, WEASEL_CLSID, WEASEL_PROFILE)
        case "layout":
            if args.Length < 3
                return 2
            ActivateKeyboard(args[2], Integer(args[3]))
            return 0
        case "query":
            if args.Length < 2
                return 2
            ; Note: GetActiveProfile describes the calling thread, not the
            ; focused window, so this is only a rough diagnostic.
            FileAppend(DescribeProfile(ActiveProfile()) "`n", args[2])
            return 0
        case "list":
            MsgBox ProfileReport()
            return 0
        default:
            return 2
    }
}

Log("apply " A_Args[1] (A_Args.Length > 1 ? " " A_Args[2] : ""))
hr := Apply(A_Args)
Log(Format("apply {1} -> hr=0x{2:08X}", A_Args.Length ? A_Args[1] : "", hr & 0xFFFFFFFF))
; Let msctf finish the session-wide notification before this process goes away;
; the activation itself lives in the msctf session, not in us.
Sleep 100
ExitApp (hr = 0 || hr = 1) ? 0 : 1
