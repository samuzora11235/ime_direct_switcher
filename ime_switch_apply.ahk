; Worker and interactive manager for ime_switch.ahk.
;
; Runs in a short-lived separate process so blocking TSF calls (TF_IPPMF_FORSESSION),
; profile enumeration, and the Win+0 configuration GUI never block the resident
; hotkey script's main thread (which serves desktop-wide keyboard/mouse hooks).
;
; Usage:
;   AutoHotkey64.exe ime_switch_apply.ahk <command> [args...]
;
;   tip <langid> <clsid> <profile>   activate any TSF text service
;   layout <klid> <langid>           activate any plain keyboard layout
;   slot <N>                         activate configured slot N from ime_switch.ini
;   query <outfile>                  write the active keyboard profile to <outfile>
;   list                             show full TSF & Windows profile report
;   config [parentHwnd]              open interactive Win+X slot editor GUI
;
; Exit codes: 0 success, 1 activation failed, 2 invalid arguments.
;
; Set IME_SWITCH_LOG to a file path for diagnostics.

#Requires AutoHotkey v2.0
#SingleInstance Off
#NoTrayIcon

#Include ime_switch_tsf.ahk

Log(line) {
    path := EnvGet("IME_SWITCH_LOG")
    if (path != "")
        try FileAppend(FormatTime(A_Now, "yyyy-MM-dd HH:mm:ss") " " line "`n", path, "UTF-8-RAW")
}

Apply(args) {
    if !args.Length
        return 2
    switch StrLower(args[1]) {
        case "tip":
            if args.Length < 4
                return 2
            return ActivateTip(Integer(args[2]), args[3], args[4])
        case "layout":
            if args.Length < 3
                return 2
            return ActivateKeyboard(args[2], Integer(args[3]))
        case "slot":
            if args.Length < 2 || !RegExMatch(args[2], "^[1-9]\d*$")
                return 2
            cfg := LoadConfig(, false)
            slotNum := Integer(args[2])
            if !cfg.slots.Has(slotNum)
                return 2
            s := cfg.slots[slotNum]
            if (s.kind = "layout")
                return ActivateKeyboard(s.klid, s.langid)
            return ActivateTip(s.langid, s.clsid, s.profile)
        case "query":
            if args.Length < 2
                return 2
            FileAppend(DescribeProfile(ActiveProfile()) "`n", args[2], "UTF-8-RAW")
            return 0
        case "list":
            MsgBox(ProfileReport(), "IME Switcher - Profiles")
            return 0
        default:
            return 2
    }
}

; Interactive GUI for viewing installed input methods and mapping Win+1..N.
ShowConfigGui(parentHwnd := 0) {
    cfg := LoadConfig()
    available := DiscoverAllAvailableProfiles()

    ; Working list of { slot: Integer, item: SlotObj } sorted by slot number.
    rows := []
    for _, k in SortedSlotNumbers(cfg.slots)
        rows.Push({ slot: k, item: cfg.slots[k] })

    g := Gui("+Resize +MinSize660x480", "IME Switcher - Win+X Configuration")
    iconPath := A_ScriptDir "\assets\ime_switch.ico"
    if FileExist(iconPath) {
        try {
            hIconSmall := DllCall("LoadImageW", "Ptr", 0, "WStr", iconPath, "UInt", 1, "Int", 16, "Int", 16, "UInt", 0x10, "Ptr")
            hIconBig := DllCall("LoadImageW", "Ptr", 0, "WStr", iconPath, "UInt", 1, "Int", 32, "Int", 32, "UInt", 0x10, "Ptr")
            if hIconSmall
                SendMessage(0x0080, 0, hIconSmall, , "ahk_id " g.Hwnd) ; WM_SETICON ICON_SMALL
            if hIconBig
                SendMessage(0x0080, 1, hIconBig, , "ahk_id " g.Hwnd)   ; WM_SETICON ICON_BIG
        }
    }
    g.SetFont("s9", "Segoe UI")

    g.AddText("xm ym", "Configured Win+X Hotkeys (X = positive integer 1, 2, 3, ...):")
    lvSlots := g.AddListView("xm y+6 w680 r8 -Multi Grid +LV0x20", ["Hotkey", "Label", "Type", "Spec"])
    lvSlots.ModifyCol(1, 70)
    lvSlots.ModifyCol(2, 190)
    lvSlots.ModifyCol(3, 65)
    lvSlots.ModifyCol(4, 345)

    btnUp := g.AddButton("xm y+6 w85", "Move Up")
    btnDown := g.AddButton("x+6 yp w85", "Move Down")
    btnEdit := g.AddButton("x+6 yp w115", "Edit Slot / Label")
    btnRemove := g.AddButton("x+6 yp w85", "Remove")
    btnReset := g.AddButton("x+6 yp w150", "Reset to Windows Order")
    btnReport := g.AddButton("x+6 yp w120", "Copy Profile Report")

    g.AddText("xm y+14", "Installed Input Methods on this PC (double-click or click Add to append):")
    lvAvail := g.AddListView("xm y+6 w680 r6 -Multi Grid +LV0x20", ["Label", "Type", "Spec"])
    lvAvail.ModifyCol(1, 210)
    lvAvail.ModifyCol(2, 65)
    lvAvail.ModifyCol(3, 395)

    for _, it in available
        lvAvail.Add("", it.label, it.kind, it.spec)

    btnAdd := g.AddButton("xm y+6 w130", "Add Selected to Slots")
    cbToast := g.AddCheckbox("x+20 yp+4" (cfg.showSwitchToast ? " Checked" : ""), "Show brief switch tooltip")
    g.AddText("x+18 yp", "DLL timeout (ms):")
    edTimeout := g.AddEdit("x+6 yp-3 w55 Number", String(cfg.fastTimeoutMs))

    btnSave := g.AddButton("xm y+14 w120 Default", "Save && Apply")
    btnCancel := g.AddButton("x+8 yp w90", "Close")
    txtStatus := g.AddText("x+14 yp+5 w450", "Config: " ConfigPath())

    SortRows() {
        loop rows.Length {
            i := A_Index
            if (i <= 1)
                continue
            cur := rows[i]
            j := i - 1
            while (j >= 1 && rows[j].slot > cur.slot) {
                rows[j + 1] := rows[j]
                j -= 1
            }
            rows[j + 1] := cur
        }
    }

    RefreshSlots(selectIdx := 0) {
        SortRows()
        lvSlots.Delete()
        for _, r in rows
            lvSlots.Add("", "Win+" r.slot, r.item.label, r.item.kind, r.item.spec)
        if (selectIdx >= 1 && selectIdx <= rows.Length)
            lvSlots.Modify(selectIdx, "Select Focus Vis")
    }

    NextFreeSlot() {
        used := Map()
        for _, r in rows
            used[r.slot] := true
        n := 1
        while used.Has(n)
            n += 1
        return n
    }

    AddAvailable(*) {
        idx := lvAvail.GetNext(0, "Focused")
        if (!idx || idx > available.Length)
            return
        it := available[idx]
        clone := ParseSlotSpec(it.spec, it.label)
        if !IsObject(clone)
            return
        n := NextFreeSlot()
        rows.Push({ slot: n, item: clone })
        RefreshSlots(rows.Length)
    }

    MoveRow(delta) {
        idx := lvSlots.GetNext(0, "Focused")
        target := idx + delta
        if (!idx || target < 1 || target > rows.Length)
            return
        ; Swap slot numbers so the two entries exchange Win+X bindings cleanly.
        tmpSlot := rows[idx].slot
        rows[idx].slot := rows[target].slot
        rows[target].slot := tmpSlot
        RefreshSlots(target)
    }

    EditSelected(*) {
        idx := lvSlots.GetNext(0, "Focused")
        if (!idx || idx > rows.Length)
            return
        r := rows[idx]
        resSlot := InputBox("Enter positive integer X for Win+X (e.g. 1, 2, 3, ...):", "Edit Hotkey Slot", "w320 h110", String(r.slot))
        if (resSlot.Result != "OK")
            return
        newSlotStr := Trim(resSlot.Value)
        if !RegExMatch(newSlotStr, "^[1-9]\d*$") {
            MsgBox("Slot must be a positive integer (>= 1).", "Invalid Slot", "Icon!")
            return
        }
        newSlot := Integer(newSlotStr)
        for i, other in rows {
            if (i != idx && other.slot = newSlot) {
                MsgBox("Win+" newSlot " is already assigned to " other.item.label ".", "Duplicate Slot", "Icon!")
                return
            }
        }
        resLabel := InputBox("Display label for Win+" newSlot ":", "Edit Label", "w360 h110", r.item.label)
        if (resLabel.Result != "OK")
            return
        r.slot := newSlot
        if (Trim(resLabel.Value) != "")
            r.item.label := Trim(resLabel.Value)
        RefreshSlots(idx)
    }

    RemoveSelected(*) {
        idx := lvSlots.GetNext(0, "Focused")
        if (!idx || idx > rows.Length)
            return
        rows.RemoveAt(idx)
        RefreshSlots(Min(idx, rows.Length))
    }

    ResetDefault(*) {
        rows := []
        for idx, it in DiscoverUserInputMethods()
            rows.Push({ slot: idx, item: it })
        RefreshSlots(rows.Length ? 1 : 0)
    }

    CopyReport(*) {
        A_Clipboard := ProfileReport()
        txtStatus.Text := "Copied profile report to clipboard."
    }

    SaveAndApply(*) {
        slotsMap := Map()
        for _, r in rows
            slotsMap[r.slot] := r.item
        timeoutVal := IsInteger(edTimeout.Value) ? Max(20, Min(2000, Integer(edTimeout.Value))) : 120
        newCfg := BuildConfigObject(slotsMap, timeoutVal, cfg.layoutVerifyMs, cbToast.Value != 0)
        SaveConfig(newCfg)
        if (parentHwnd) {
            try PostMessage(IME_RELOAD_MSG, 0, 0, , "ahk_id " parentHwnd)
        }
        txtStatus.Text := "Saved " slotsMap.Count " slot(s) and notified ime_switch.ahk."
    }

    btnUp.OnEvent("Click", (*) => MoveRow(-1))
    btnDown.OnEvent("Click", (*) => MoveRow(1))
    btnEdit.OnEvent("Click", EditSelected)
    lvSlots.OnEvent("DoubleClick", EditSelected)
    btnRemove.OnEvent("Click", RemoveSelected)
    btnReset.OnEvent("Click", ResetDefault)
    btnReport.OnEvent("Click", CopyReport)
    btnAdd.OnEvent("Click", AddAvailable)
    lvAvail.OnEvent("DoubleClick", AddAvailable)
    btnSave.OnEvent("Click", SaveAndApply)
    btnCancel.OnEvent("Click", (*) => ExitApp(0))
    g.OnEvent("Close", (*) => ExitApp(0))
    g.OnEvent("Escape", (*) => ExitApp(0))

    RefreshSlots(rows.Length ? 1 : 0)
    g.Show()
}

; Entry point
if (A_Args.Length >= 1 && StrLower(A_Args[1]) = "config") {
    parentHwnd := (A_Args.Length >= 2 && IsInteger(A_Args[2])) ? Integer(A_Args[2]) : 0
    ShowConfigGui(parentHwnd)
    return
}

arg1 := A_Args.Length >= 1 ? A_Args[1] : ""
arg2 := A_Args.Length >= 2 ? (" " A_Args[2]) : ""
Log("apply " arg1 arg2)
hr := Apply(A_Args)
Log(Format("apply {1} -> hr=0x{2:08X}", arg1, hr & 0xFFFFFFFF))
; Let msctf finish the session-wide notification before this process goes away;
; the activation itself lives in the msctf session, not in us.
Sleep 100
ExitApp (hr = 0 || hr = 1) ? 0 : 1
