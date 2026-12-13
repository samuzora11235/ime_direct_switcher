/*
 * ime_hook.dll - run TSF input-method activation inside the foreground
 * window's own thread.
 *
 * Why this exists
 * ---------------
 * ITfInputProcessorProfileMgr::ActivateProfile with TF_IPPMF_FORSESSION
 * notifies every TSF client on the desktop. A busy Chromium/Electron window or
 * explorer.exe then has to rebuild its input context: switching takes ~600ms
 * and can make explorer.exe restart. TF_IPPMF_FORPROCESS only affects the
 * calling process, but TSF requires the caller to run in the thread that owns
 * the input focus.
 *
 * So this DLL is injected into the target process as a thread-local hook. The
 * hook procedure sees a private message, does the activation there with
 * TF_IPPMF_FORPROCESS, and reports the resulting active profile back through
 * shared memory. Only the one process is touched.
 *
 * Entry points for callers (ime_switch.ahk):
 *
 *     LONG ImeSwitchApplyEx(HWND hwnd, int verb, int langid,
 *                           const GUID *clsid, const GUID *profile,
 *                           LPCWSTR klid, int timeoutMs, ImeResult *out);
 *
 *     LONG ImeSwitchApply(HWND hwnd, int verb, int langid,
 *                         const GUID *clsid, const GUID *profile,
 *                         int timeoutMs, ImeResult *out);
 *
 * Returns 0 on success (out->hr holds the TSF result), or one of the negative
 * IME_ERR_* codes when the request could not be delivered.
 *
 * Build: native/build.ps1
 */

#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0601
#endif

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <imm.h>
#include <msctf.h>
#include <sddl.h>
#include <msctf.h>
#include <string.h>

#define IME_SWITCH_MSG       (WM_APP + 0x51)
#define IME_SWITCH_SHMAP     L"Local\\JD_Q78A_IME_SWITCH_V2"

/* mingw's msctf.h omits these; values from the Windows SDK. */
#ifndef TF_IPPMF_FORPROCESS
#define TF_IPPMF_FORPROCESS                   0x10000000
#endif
#ifndef TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE
#define TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE 0x00000004
#endif
#ifndef TF_IPP_FLAG_ENABLED
#define TF_IPP_FLAG_ENABLED                   0x00000002
#endif
#ifndef KLF_NOTELLSHELL
#define KLF_NOTELLSHELL                       0x00000080
#endif
#ifndef IMC_SETCONVERSIONMODE
#define IMC_SETCONVERSIONMODE                 0x0002
#endif
#ifndef IMC_SETOPENSTATUS
#define IMC_SETOPENSTATUS                     0x0006
#endif
#ifndef IME_CMODE_SYMBOL
#define IME_CMODE_SYMBOL                      0x0400
#endif

static const GUID kCatKeyboard =
    { 0x34745C63, 0xB2F0, 0x4784, { 0x8B, 0x67, 0x5E, 0x12, 0xC8, 0x70, 0x1A, 0x31 } };

/* Verbs. */
#define IME_VERB_TIP     1
#define IME_VERB_LAYOUT  2
#define IME_VERB_QUERY   3
#define IME_VERB_ENSURE  4
#define IME_VERB_PROBE   5

/* Transport status codes returned by ImeSwitchApply / ImeSwitchApplyEx. */
#define IME_ERR_NO_WINDOW   (-1)
#define IME_ERR_HOOK        (-2)
#define IME_ERR_NO_RESPONSE (-3)
#define IME_ERR_MAP         (-4)
#define IME_ERR_BITNESS     (-5)

/* Result handed back to the caller. Offsets are part of the ABI used by
 * tools/ime_switch.ahk and tools/test_ime_switch.ps1:
 *   0 status, 4 hr, 8 activeType, 12 activeLangid,
 *   16 activeHkl, 24 activeClsid, 40 activeProfile. */
typedef struct {
    LONG      status;
    LONG      hr;
    LONG      activeType;
    LONG      activeLangid;
    LONG_PTR  activeHkl;
    GUID      activeClsid;
    GUID      activeProfile;
    LONG      ensureMode;   /* 1 = native mode confirmed, -1 = unknown   */
    LONG      imeConv;      /* IMM conversion status (-1 = unavailable)  */
    LONG      tsfConv;      /* TSF conversion compartment (-1 = unset)   */
    LONG      immOpen;      /* IMM open status (-1 = unavailable)        */
    LONG      tsfOpen;      /* TSF open/close compartment (-1 = unset)   */
} ImeResult;

/* Shared between this process and the hooked thread. */
typedef struct {
    volatile LONG seq;      /* request id, bumped by the caller          */
    volatile LONG done;     /* set to seq by the hooked thread           */
    LONG  verb;             /* IME_VERB_*                                */
    LONG  langid;           /* target LANGID                             */
    GUID  clsid;            /* TIP CLSID (for IME_VERB_TIP)              */
    GUID  profile;          /* TIP profile GUID (for IME_VERB_TIP)       */
    WCHAR klid[16];         /* optional KLID string (for IME_VERB_LAYOUT)*/
    LONG  hr;               /* TSF HRESULT                               */
    LONG  ensureMode;       /* 1 = native IME mode confirmed (ENSURE)     */
    LONG  immConv;          /* IMM conversion status (-1 = unavailable)   */
    LONG  tsfConv;          /* TSF conversion compartment (-1 = unset)    */
    HWND  target;           /* focused control passed by the caller       */
    LONG  activeType;       /* TF_PROFILETYPE_*                          */
    LONG  activeLangid;     /* active LANGID                             */
    LONG  immOpen;          /* IMM open status (-1 = unavailable)        */
    LONG  tsfOpen;          /* TSF open/close compartment (-1 = unset)   */
    LONG_PTR activeHkl;     /* active HKL                                */
    GUID  activeClsid;      /* active TIP CLSID                          */
    GUID  activeProfile;    /* active TIP profile GUID                   */
} ImeShared;

static CRITICAL_SECTION gCallLock;
static BOOL gCallLockInit = FALSE;

/* Diagnostics captured by EnsureChineseMode(). */
static LONG gImmConv = -1;
static LONG gTsfConv = -1;
static LONG gImmOpen = -1;
static LONG gTsfOpen = -1;

/* ------------------------------------------------------------------ */
/* code that runs inside the target process                            */
/* ------------------------------------------------------------------ */

static HRESULT ActivateLayout(ITfInputProcessorProfileMgr *mgr, const ImeShared *sh)
{
    IEnumTfInputProcessorProfiles *en = NULL;
    TF_INPUTPROCESSORPROFILE p, fallback;
    BOOL haveFallback = FALSE;
    BOOL activated = FALSE;
    ULONG fetched = 0;
    HKL wantHkl = NULL;
    HKL matchedHkl = NULL;
    HRESULT hr = HRESULT_FROM_WIN32(ERROR_NOT_FOUND);

    if (sh->klid[0] != L'\0') {
        wantHkl = LoadKeyboardLayoutW(sh->klid, KLF_SUBSTITUTE_OK | KLF_NOTELLSHELL);
        if (wantHkl == NULL)
            wantHkl = LoadKeyboardLayoutW(sh->klid, 0);
    }

    if (SUCCEEDED(mgr->EnumProfiles((LANGID)sh->langid, &en)) && en != NULL) {
        while (en->Next(1, &p, &fetched) == S_OK && fetched == 1) {
            if (p.dwProfileType != TF_PROFILETYPE_KEYBOARDLAYOUT)
                continue;
            if (!(p.dwFlags & TF_IPP_FLAG_ENABLED))
                continue;

            if (wantHkl == NULL || p.hkl == wantHkl) {
                matchedHkl = p.hkl;
                hr = mgr->ActivateProfile(p.dwProfileType, p.langid, p.clsid,
                                          p.guidProfile, p.hkl,
                                          TF_IPPMF_FORPROCESS |
                                          TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE);
                activated = TRUE;
                break;
            }
            if (!haveFallback) {
                fallback = p;
                haveFallback = TRUE;
            }
        }
        en->Release();
    }

    if (!activated && haveFallback) {
        matchedHkl = fallback.hkl;
        hr = mgr->ActivateProfile(fallback.dwProfileType, fallback.langid,
                                  fallback.clsid, fallback.guidProfile,
                                  fallback.hkl,
                                  TF_IPPMF_FORPROCESS |
                                  TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE);
    }

    /* Windows 11 quirk: ActivateProfile for a plain keyboard layout can return
     * S_OK without updating the thread's HKL. Confirm and apply directly. */
    {
        HKL cur = GetKeyboardLayout(0);
        HKL applyHkl = (wantHkl != NULL) ? wantHkl : matchedHkl;
        BOOL ok = (wantHkl != NULL)
            ? (cur == wantHkl)
            : (LOWORD((UINT_PTR)cur) == (LANGID)sh->langid);

        if (!ok && applyHkl != NULL) {
            if (ActivateKeyboardLayout(applyHkl, 0) != NULL && FAILED(hr))
                hr = S_OK;
        }
    }

    return hr;
}

static HRESULT ActivateTipProfile(ITfInputProcessorProfileMgr *mgr, const ImeShared *sh)
{
    IEnumTfInputProcessorProfiles *en = NULL;
    TF_INPUTPROCESSORPROFILE p, disabledMatch;
    BOOL haveDisabled = FALSE;
    ULONG fetched = 0;
    HRESULT hr;

    hr = mgr->EnumProfiles((LANGID)sh->langid, &en);
    if (SUCCEEDED(hr) && en != NULL) {
        hr = HRESULT_FROM_WIN32(ERROR_NOT_FOUND);
        while (en->Next(1, &p, &fetched) == S_OK && fetched == 1) {
            if (p.dwProfileType == TF_PROFILETYPE_INPUTPROCESSOR
                && IsEqualGUID(p.clsid, sh->clsid)
                && IsEqualGUID(p.guidProfile, sh->profile)) {
                if (p.dwFlags & TF_IPP_FLAG_ENABLED) {
                    hr = mgr->ActivateProfile(p.dwProfileType, p.langid, p.clsid,
                                              p.guidProfile, p.hkl,
                                              TF_IPPMF_FORPROCESS |
                                              TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE);
                    en->Release();
                    return hr;
                }
                if (!haveDisabled) {
                    disabledMatch = p;
                    haveDisabled = TRUE;
                }
            }
        }
        en->Release();
    }

    if (haveDisabled) {
        return mgr->ActivateProfile(disabledMatch.dwProfileType,
                                    disabledMatch.langid,
                                    disabledMatch.clsid,
                                    disabledMatch.guidProfile,
                                    disabledMatch.hkl,
                                    TF_IPPMF_FORPROCESS |
                                    TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE);
    }

    /* Last resort: ask TSF directly in case EnumProfiles omitted the profile. */
    return mgr->ActivateProfile(TF_PROFILETYPE_INPUTPROCESSOR,
                                (LANGID)sh->langid,
                                sh->clsid,
                                sh->profile,
                                NULL,
                                TF_IPPMF_FORPROCESS |
                                TF_IPPMF_DONTCARECURRENTINPUTLANGUAGE);
}

static void FillActive(ITfInputProcessorProfileMgr *mgr, ImeShared *sh)
{
    TF_INPUTPROCESSORPROFILE a;
    HKL curHkl = GetKeyboardLayout(0);

    memset(&a, 0, sizeof(a));
    sh->activeType = -1;
    sh->activeLangid = curHkl != NULL ? (LONG)LOWORD((UINT_PTR)curHkl) : 0;
    sh->activeHkl = (LONG_PTR)curHkl;
    memset(&sh->activeClsid, 0, sizeof(GUID));
    memset(&sh->activeProfile, 0, sizeof(GUID));

    if (FAILED(mgr->GetActiveProfile(kCatKeyboard, &a)))
        return;

    sh->activeType = (LONG)a.dwProfileType;
    sh->activeLangid = (LONG)a.langid;
    if (a.hkl != NULL)
        sh->activeHkl = (LONG_PTR)a.hkl;
    sh->activeClsid = a.clsid;
    sh->activeProfile = a.guidProfile;

    /* If ActivateKeyboardLayout updated the thread HKL directly to the
     * requested language (Win11 quirk where GetActiveProfile stays stale),
     * report the live thread HKL/langid instead. */
    if (sh->verb == IME_VERB_LAYOUT && curHkl != NULL
        && LOWORD((UINT_PTR)curHkl) == (LANGID)sh->langid
        && a.langid != (LANGID)sh->langid) {
        sh->activeHkl = (LONG_PTR)curHkl;
        sh->activeLangid = (LONG)LOWORD((UINT_PTR)curHkl);
    }
}

/* Microsoft Pinyin's CN/EN mode lives in
 * GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION and its on/off state in
 * GUID_COMPARTMENT_KEYBOARD_OPENCLOSE. Both are thread-global TSF
 * compartments. MinGW's libuuid only exports the open/close GUID, so the
 * conversion GUID is spelled out here (see msctf.idl). */
static const GUID kCompartmentConversion =
    { 0xCCF05DD8, 0x4A87, 0x11D7, { 0xA6, 0xE2, 0x00, 0x06, 0x5B, 0x84, 0x43, 0x5C } };

/* Microsoft Pinyin's text service. It is the only input method here that
 * remembers a per-thread Chinese/English mode across an input-method switch,
 * so it is the only one that is normalised after activation. */
static const GUID kClsidMicrosoftPinyin =
    { 0x81D4E9C9, 0x1D3B, 0x41BC, { 0x9E, 0x6C, 0x4B, 0x40, 0xBF, 0x79, 0xE3, 0x5E } };

static BOOL IsMicrosoftPinyin(const ImeShared *sh)
{
    return (sh->activeLangid & 0x03FF) == 0x0004
           && memcmp(&sh->activeClsid, &kClsidMicrosoftPinyin, sizeof(GUID)) == 0;
}

/* Resolve the control that really owns the keyboard focus on this thread. */
static HWND ResolveFocus(HWND hwnd)
{
    HWND focused = GetFocus();
    if (focused != NULL)
        return focused;
    if (hwnd != NULL && IsWindow(hwnd))
        return hwnd;
    return NULL;
}

static void ReadOrWriteCompartment(TfClientId clientId,
                                   ITfCompartmentMgr *compartments,
                                   REFGUID guid, BOOL force, LONG forceValue,
                                   LONG *observed)
{
    ITfCompartment *compartment = NULL;
    VARIANT value;

    *observed = -1;
    if (compartments == NULL
        || FAILED(compartments->GetCompartment(guid, &compartment))
        || compartment == NULL)
        return;

    VariantInit(&value);
    if (SUCCEEDED(compartment->GetValue(&value))) {
        if (value.vt == VT_I4) {
            if (force && ((LONG)value.lVal & forceValue) != forceValue) {
                value.lVal = (LONG)value.lVal | forceValue;
                if (SUCCEEDED(compartment->SetValue(clientId, &value)))
                    *observed = (LONG)value.lVal;
                else
                    *observed = (LONG)value.lVal & ~forceValue;
            } else {
                *observed = (LONG)value.lVal;
            }
        } else if (force && value.vt == VT_EMPTY) {
            value.vt = VT_I4;
            value.lVal = forceValue;
            if (SUCCEEDED(compartment->SetValue(clientId, &value)))
                *observed = (LONG)value.lVal;
        }
    }
    VariantClear(&value);
    compartment->Release();
}

/* Read (and optionally force) the TSF input mode of this thread.
 *
 * Never call ITfThreadMgr::Deactivate unless this call activated it: when the
 * host application already owns the thread manager, Deactivate would tear TSF
 * down for the whole thread and make the IME stop processing keystrokes. */
static void AccessTsfCompartments(BOOL forceNative, BOOL forceOpen)
{
    ITfThreadMgr *threadMgr = NULL;

    gTsfConv = -1;
    gTsfOpen = -1;

    if (FAILED(CoCreateInstance(CLSID_TF_ThreadMgr, NULL, CLSCTX_INPROC_SERVER,
                                IID_ITfThreadMgr, (void **)&threadMgr))
        || threadMgr == NULL)
        return;

    TfClientId clientId = 0;
    BOOL activated = (threadMgr->Activate(&clientId) == S_OK);
    ITfCompartmentMgr *compartments = NULL;
    if (SUCCEEDED(threadMgr->GetGlobalCompartment(&compartments))
        && compartments != NULL) {
        ReadOrWriteCompartment(clientId, compartments, kCompartmentConversion,
                               forceNative, 0x1, &gTsfConv);
        ReadOrWriteCompartment(clientId, compartments,
                               GUID_COMPARTMENT_KEYBOARD_OPENCLOSE,
                               forceOpen, 0x1, &gTsfOpen);
        compartments->Release();
    }
    if (activated)
        threadMgr->Deactivate();
    threadMgr->Release();
}

/* Read the IME state in the focused window's own thread without changing it.
 * IMM is authoritative for classic IMEs; for Microsoft Pinyin the TSF
 * conversion/open-close compartments are the real state. Returns 1 for native
 * (Chinese), 0 for alphanumeric or closed, -1 when the active input method
 * keeps no such state. */
static LONG ProbeImeMode(HWND hwnd)
{
    HWND focus = ResolveFocus(hwnd);
    LONG native = -1;

    gImmConv = -1;
    gTsfConv = -1;
    gImmOpen = -1;
    gTsfOpen = -1;

    if (focus != NULL) {
        HIMC imc = ImmGetContext(focus);
        if (imc != NULL) {
            DWORD conversion = 0, sentence = 0;
            gImmOpen = ImmGetOpenStatus(imc) ? 1 : 0;
            if (ImmGetConversionStatus(imc, &conversion, &sentence)) {
                gImmConv = (LONG)conversion;
                native = (conversion & IME_CMODE_NATIVE) ? 1 : 0;
            }
            ImmReleaseContext(focus, imc);
        }
    }

    AccessTsfCompartments(FALSE, FALSE);

    if (native < 0 && gTsfConv >= 0)
        native = (gTsfConv & 0x1) ? 1 : 0;
    if (native > 0) {
        LONG open = gTsfOpen >= 0 ? gTsfOpen : gImmOpen;
        if (open == 0)
            native = 0;     /* a closed IME types plain ASCII */
    }

    return native;
}

static LONG EnsureChineseMode(HWND hwnd)
{
    HWND focus = ResolveFocus(hwnd);
    LONG native = 0;

    gImmConv = -1;
    gTsfConv = -1;
    gImmOpen = -1;
    gTsfOpen = -1;

    /* Classic IMM + WM_IME_CONTROL: Microsoft Pinyin synchronizes its real
     * CN/EN state through the default IME window / IMM context.  Setting
     * IMC_SETOPENSTATUS and IMC_SETCONVERSIONMODE (NATIVE | SYMBOL = 0x401)
     * idempotently forces Chinese mode without toggling an already-Chinese
     * IME back to English. */
    if (focus != NULL) {
        HIMC imc = ImmGetContext(focus);
        HWND imeWnd = ImmGetDefaultIMEWnd(focus);
        if (imc != NULL) {
            DWORD conversion = 0, sentence = 0;
            BOOL wasOpen = ImmGetOpenStatus(imc);
            if (!wasOpen) {
                ImmSetOpenStatus(imc, TRUE);
                if (imeWnd != NULL)
                    SendMessageW(imeWnd, WM_IME_CONTROL, IMC_SETOPENSTATUS, 1);
            }
            if (ImmGetConversionStatus(imc, &conversion, &sentence)) {
                if (!(conversion & IME_CMODE_NATIVE)) {
                    DWORD want = conversion | IME_CMODE_NATIVE | IME_CMODE_SYMBOL;
                    ImmSetConversionStatus(imc, want, sentence);
                    if (imeWnd != NULL)
                        SendMessageW(imeWnd, WM_IME_CONTROL,
                                     IMC_SETCONVERSIONMODE, (LPARAM)want);
                }
                if (ImmGetConversionStatus(imc, &conversion, &sentence))
                    gImmConv = (LONG)conversion;
            }
            gImmOpen = ImmGetOpenStatus(imc) ? 1 : 0;
            if (gImmConv >= 0 && (gImmConv & IME_CMODE_NATIVE) && gImmOpen != 0)
                native = 1;
            ImmReleaseContext(focus, imc);
        } else if (imeWnd != NULL) {
            SendMessageW(imeWnd, WM_IME_CONTROL, IMC_SETOPENSTATUS, 1);
            SendMessageW(imeWnd, WM_IME_CONTROL, IMC_SETCONVERSIONMODE,
                         (LPARAM)(IME_CMODE_NATIVE | IME_CMODE_SYMBOL));
        }
    }

    /* TSF compartments, for pure-TSF hosts that ignore their IMM context.
     * Only trust TSF conversion to confirm native mode when IMM is
     * unavailable: for Microsoft Pinyin the TSF conversion compartment stays
     * 1 even in English mode. */
    AccessTsfCompartments(TRUE, TRUE);
    if (gImmConv < 0 && gTsfConv >= 0 && (gTsfConv & 0x1) && gTsfOpen != 0)
        native = 1;

    return native;
}

static void Serve(ImeShared *sh)
{
    ITfInputProcessorProfileMgr *mgr = NULL;
    HRESULT co = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    HRESULT hr = E_FAIL;

    if (SUCCEEDED(CoCreateInstance(CLSID_TF_InputProcessorProfiles, NULL,
                                   CLSCTX_INPROC_SERVER,
                                   IID_ITfInputProcessorProfileMgr,
                                   (void **)&mgr)) && mgr != NULL) {
        if (sh->verb == IME_VERB_LAYOUT)
            hr = ActivateLayout(mgr, sh);
        else if (sh->verb == IME_VERB_TIP)
            hr = ActivateTipProfile(mgr, sh);
        else
            hr = S_OK;
        FillActive(mgr, sh);
        mgr->Release();
    }

    sh->ensureMode = -1;
    if (sh->verb == IME_VERB_PROBE)
        sh->ensureMode = IsMicrosoftPinyin(sh) ? ProbeImeMode(sh->target) : -1;
    else if (sh->verb == IME_VERB_ENSURE)
        sh->ensureMode = IsMicrosoftPinyin(sh) ? EnsureChineseMode(sh->target) : -1;
    else if (sh->verb == IME_VERB_TIP && IsMicrosoftPinyin(sh)
             && (hr == S_OK || hr == S_FALSE))
        sh->ensureMode = EnsureChineseMode(sh->target);
    sh->immConv = gImmConv;
    sh->tsfConv = gTsfConv;
    sh->immOpen = gImmOpen;
    sh->tsfOpen = gTsfOpen;

    if (co == S_OK || co == S_FALSE)
        CoUninitialize();

    sh->hr = (LONG)hr;
}

static void HandleRequest(void)
{
    HANDLE map = OpenFileMappingW(FILE_MAP_READ | FILE_MAP_WRITE, FALSE,
                                  IME_SWITCH_SHMAP);
    if (map == NULL)
        return;

    ImeShared *sh = (ImeShared *)MapViewOfFile(map, FILE_MAP_READ | FILE_MAP_WRITE,
                                               0, 0, sizeof(ImeShared));
    if (sh != NULL) {
        LONG seq = InterlockedCompareExchange(&sh->seq, 0, 0);
        if (InterlockedCompareExchange(&sh->done, 0, 0) != seq) {
            Serve(sh);
            InterlockedExchange(&sh->done, seq);
        }
        UnmapViewOfFile(sh);
    }
    CloseHandle(map);
}

/* WH_GETMESSAGE: lParam is a MSG. */
static void HandleGetMessage(LPARAM lParam)
{
    const MSG *msg = (const MSG *)lParam;
    if (msg != NULL && msg->message == IME_SWITCH_MSG)
        HandleRequest();
}

/* WH_CALLWNDPROC: lParam is a CWPSTRUCT. */
static void HandleCallWndProc(LPARAM lParam)
{
    const CWPSTRUCT *cwp = (const CWPSTRUCT *)lParam;
    if (cwp != NULL && cwp->message == IME_SWITCH_MSG)
        HandleRequest();
}

extern "C" __declspec(dllexport)
LRESULT CALLBACK ImeSwitchGetMessageProc(int nCode, WPARAM wParam, LPARAM lParam)
{
    if (nCode >= 0)
        HandleGetMessage(lParam);
    return CallNextHookEx(NULL, nCode, wParam, lParam);
}

extern "C" __declspec(dllexport)
LRESULT CALLBACK ImeSwitchCallWndProc(int nCode, WPARAM wParam, LPARAM lParam)
{
    if (nCode >= 0)
        HandleCallWndProc(lParam);
    return CallNextHookEx(NULL, nCode, wParam, lParam);
}

BOOL APIENTRY DllMain(HINSTANCE inst, DWORD reason, LPVOID reserved)
{
    if (reason == DLL_PROCESS_ATTACH) {
        DisableThreadLibraryCalls(inst);
        InitializeCriticalSection(&gCallLock);
        gCallLockInit = TRUE;
    } else if (reason == DLL_PROCESS_DETACH && reserved == NULL && gCallLockInit) {
        DeleteCriticalSection(&gCallLock);
        gCallLockInit = FALSE;
    }
    return TRUE;
}

/* ------------------------------------------------------------------ */
/* code that runs in the caller                                        */
/* ------------------------------------------------------------------ */

typedef struct {
    HWND *items;
    int count;
    int capacity;
} WindowList;

static BOOL CALLBACK CollectThreadWindow(HWND hwnd, LPARAM param)
{
    WindowList *list = (WindowList *)param;
    int i;

    for (i = 0; i < list->count; i++)
        if (list->items[i] == hwnd)
            return TRUE;

    if (list->count < list->capacity)
        list->items[list->count++] = hwnd;
    return list->count < list->capacity;
}

static BOOL IsSameBitness(HWND hwnd)
{
    DWORD pid = 0;
    HANDLE proc;
    BOOL targetWow64 = FALSE, selfWow64 = FALSE;

    GetWindowThreadProcessId(hwnd, &pid);
    if (pid == 0)
        return FALSE;

    proc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (proc == NULL)
        return TRUE;   /* cannot tell; try anyway */

    IsWow64Process(proc, &targetWow64);
    CloseHandle(proc);
    IsWow64Process(GetCurrentProcess(), &selfWow64);
    return targetWow64 == selfWow64;
}

static HMODULE SelfModule(void)
{
    HMODULE mod = NULL;
    GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                       GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                       (LPCWSTR)(void *)&ImeSwitchGetMessageProc, &mod);
    return mod;
}

/* Create shared memory accessible by Medium-IL, Low-IL and AppContainer target
 * processes even when the caller (ime_switch.ahk) runs elevated as Admin. */
static HANDLE CreateSharedMapping(void)
{
    static const LPCWSTR kSddls[] = {
        L"D:(A;;GA;;;AU)(A;;GA;;;AC)S:(ML;;NW;;;LW)",
        L"D:(A;;GA;;;AU)S:(ML;;NW;;;LW)"
    };
    PSECURITY_DESCRIPTOR sd = NULL;
    SECURITY_ATTRIBUTES sa;
    HANDLE map;
    int i;

    for (i = 0; i < 2; i++) {
        if (ConvertStringSecurityDescriptorToSecurityDescriptorW(
                kSddls[i], SDDL_REVISION_1, &sd, NULL)) {
            sa.nLength = sizeof(sa);
            sa.lpSecurityDescriptor = sd;
            sa.bInheritHandle = FALSE;
            map = CreateFileMappingW(INVALID_HANDLE_VALUE, &sa, PAGE_READWRITE,
                                     0, (DWORD)sizeof(ImeShared),
                                     IME_SWITCH_SHMAP);
            LocalFree(sd);
            if (map != NULL)
                return map;
        }
    }

    return CreateFileMappingW(INVALID_HANDLE_VALUE, NULL, PAGE_READWRITE, 0,
                              (DWORD)sizeof(ImeShared), IME_SWITCH_SHMAP);
}

static DWORD WaitForDone(ImeShared *sh, LONG seq, DWORD budgetMs)
{
    DWORD start = GetTickCount();
    for (;;) {
        if (InterlockedCompareExchange(&sh->done, 0, 0) == seq)
            return GetTickCount() - start;
        if ((DWORD)(GetTickCount() - start) >= budgetMs)
            return (DWORD)-1;
        Sleep(1);
    }
}

/* Post the private message so a WH_GETMESSAGE hook in the target thread runs. */
static BOOL TriggerByPost(HMODULE mod, ImeShared *sh, LONG seq, HWND hwnd,
                          DWORD budgetMs)
{
    HHOOK hook = SetWindowsHookExW(WH_GETMESSAGE, ImeSwitchGetMessageProc, mod,
                                   GetWindowThreadProcessId(hwnd, NULL));
    BOOL fired = FALSE;

    if (hook == NULL)
        return FALSE;

    if (PostMessageW(hwnd, IME_SWITCH_MSG, 0, 0))
        fired = (WaitForDone(sh, seq, budgetMs) != (DWORD)-1);

    UnhookWindowsHookEx(hook);
    return fired;
}

/* Send instead of post: reaches threads whose CoreMessaging dispatcher never
 * hands posted WM_APP messages to a window procedure (WinUI / XAML islands). */
static BOOL TriggerBySend(HMODULE mod, ImeShared *sh, LONG seq, HWND hwnd,
                          DWORD budgetMs)
{
    HHOOK hook = SetWindowsHookExW(WH_CALLWNDPROC, ImeSwitchCallWndProc, mod,
                                   GetWindowThreadProcessId(hwnd, NULL));
    BOOL fired = FALSE;
    DWORD_PTR result = 0;

    if (hook == NULL)
        return FALSE;

    SendMessageTimeoutW(hwnd, IME_SWITCH_MSG, 0, 0, SMTO_ABORTIFHUNG | SMTO_BLOCK,
                        budgetMs, &result);
    fired = (InterlockedCompareExchange(&sh->done, 0, 0) == seq);

    UnhookWindowsHookEx(hook);
    return fired;
}

static void CopyKlid(WCHAR dst[16], LPCWSTR klid)
{
    int i = 0;
    if (klid != NULL) {
        while (i < 15 && klid[i] != L'\0') {
            dst[i] = klid[i];
            i++;
        }
    }
    dst[i] = L'\0';
}

static LONG ReadResult(const ImeShared *sh, ImeResult *out)
{
    if (out != NULL) {
        out->status = 0;
        out->hr = sh->hr;
        out->activeType = sh->activeType;
        out->activeLangid = sh->activeLangid;
        out->activeHkl = sh->activeHkl;
        out->activeClsid = sh->activeClsid;
        out->activeProfile = sh->activeProfile;
        out->ensureMode = sh->ensureMode;
        out->imeConv = sh->immConv;
        out->tsfConv = sh->tsfConv;
        out->immOpen = sh->immOpen;
        out->tsfOpen = sh->tsfOpen;
    }
    return 0;
}

extern "C" __declspec(dllexport)
LONG ImeSwitchApplyEx(HWND hwnd, int verb, int langid, const GUID *clsid,
                      const GUID *profile, LPCWSTR klid, int timeoutMs,
                      ImeResult *out)
{
    HWND candidates[8];
    WindowList list = { candidates, 0, 8 };
    HANDLE map = NULL;
    ImeShared *sh = NULL;
    HMODULE mod;
    DWORD targetTid;
    LONG seq;
    LONG status = IME_ERR_NO_RESPONSE;
    DWORD perWindow, deadline;
    int i;

    if (out != NULL)
        memset(out, 0, sizeof(*out));

    if (hwnd == NULL || !IsWindow(hwnd)) {
        if (out != NULL) out->status = IME_ERR_NO_WINDOW;
        return IME_ERR_NO_WINDOW;
    }

    targetTid = GetWindowThreadProcessId(hwnd, NULL);
    if (targetTid == 0) {
        if (out != NULL) out->status = IME_ERR_NO_WINDOW;
        return IME_ERR_NO_WINDOW;
    }

    /* Same-thread fast path: no hook or shared memory needed. */
    if (targetTid == GetCurrentThreadId()) {
        ImeShared localSh;
        memset(&localSh, 0, sizeof(localSh));
        localSh.verb = verb;
        localSh.langid = langid;
        localSh.target = hwnd;
        if (clsid != NULL) localSh.clsid = *clsid;
        if (profile != NULL) localSh.profile = *profile;
        CopyKlid(localSh.klid, klid);
        Serve(&localSh);
        return ReadResult(&localSh, out);
    }

    if (!IsSameBitness(hwnd)) {
        if (out != NULL) out->status = IME_ERR_BITNESS;
        return IME_ERR_BITNESS;
    }

    if (timeoutMs < 20)
        timeoutMs = 20;

    if (gCallLockInit)
        EnterCriticalSection(&gCallLock);

    map = CreateSharedMapping();
    if (map == NULL) {
        status = IME_ERR_MAP;
        goto done;
    }

    sh = (ImeShared *)MapViewOfFile(map, FILE_MAP_READ | FILE_MAP_WRITE, 0, 0,
                                    sizeof(ImeShared));
    if (sh == NULL) {
        status = IME_ERR_MAP;
        goto done;
    }

    mod = SelfModule();
    if (mod == NULL) {
        status = IME_ERR_HOOK;
        goto done;
    }

    seq = InterlockedIncrement(&sh->seq);
    sh->verb = verb;
    sh->langid = langid;
    sh->target = hwnd;
    if (clsid != NULL)  sh->clsid = *clsid;   else memset(&sh->clsid, 0, sizeof(GUID));
    if (profile != NULL) sh->profile = *profile; else memset(&sh->profile, 0, sizeof(GUID));
    CopyKlid(sh->klid, klid);
    InterlockedExchange(&sh->done, seq - 1);

    /* Try the focused window first, then its root, then any other window on
     * the same thread: posted messages are not always delivered to the window
     * that actually has the focus (XAML islands live in a child window). */
    candidates[list.count++] = hwnd;
    {
        HWND root = GetAncestor(hwnd, GA_ROOT);
        if (root != NULL && root != hwnd && list.count < list.capacity)
            candidates[list.count++] = root;
    }
    EnumThreadWindows(targetTid, CollectThreadWindow, (LPARAM)&list);

    perWindow = (DWORD)timeoutMs / (DWORD)(list.count > 0 ? list.count + 2 : 3);
    if (perWindow < 15)
        perWindow = 15;

    deadline = GetTickCount() + (DWORD)timeoutMs;

    for (i = 0; i < list.count; i++) {
        if (TriggerByPost(mod, sh, seq, candidates[i], perWindow)) {
            status = ReadResult(sh, out);
            goto done;
        }
        if ((LONG)(deadline - GetTickCount()) <= 0)
            break;
    }

    /* Nothing answered a posted message; try a synchronous send instead. */
    for (i = 0; i < list.count; i++) {
        DWORD left = (LONG)(deadline - GetTickCount()) > 0
                   ? deadline - GetTickCount() : 30;
        if (TriggerBySend(mod, sh, seq, candidates[i], left)) {
            status = ReadResult(sh, out);
            goto done;
        }
        if ((LONG)(deadline - GetTickCount()) <= 0)
            break;
    }

done:
    if (sh != NULL)
        UnmapViewOfFile(sh);
    if (map != NULL)
        CloseHandle(map);
    if (gCallLockInit)
        LeaveCriticalSection(&gCallLock);

    if (out != NULL)
        out->status = status;
    return status;
}

extern "C" __declspec(dllexport)
LONG ImeSwitchApply(HWND hwnd, int verb, int langid, const GUID *clsid,
                    const GUID *profile, int timeoutMs, ImeResult *out)
{
    return ImeSwitchApplyEx(hwnd, verb, langid, clsid, profile, NULL, timeoutMs, out);
}
