# HANDOFF — Win+2 切回微软拼音时强制中文输入

> 交接时间：2026-12-14
> 仓库：`H:\Hacking\ime_direct_switcher`
> 未提交改动：`native/ime_hook.cpp`、`bin/ime_hook64.dll`、`ime_switch_tsf.ahk`、`ime_switch.ahk`、`test_ime_switch.ps1`
> 最后一次提交：`e968c85 Normalize Chinese IME mode only when it is wrong`

---

## 1. 目标（需求原文）

按 `Win+2` 切到微软拼音后，必须**直接就是中文输入**，哪怕用户此前按过 Shift 让它变成英文、再用 `Win+1` 切到英文键盘、然后 `Win+2` 切回来。

判定标准不是"程序觉得自己切了"，而是**真的能打出汉字**——测试用 `Type-Probe` 实际键入 `nihao`，输出必须命中 `[\u4e00-\u9fff]`。

约束：

- 只跑针对性测试（`test_ime_switch.ps1` 的交互回归 + `-UnitOnly`），不跑全量。
- 不涉及数据库，无需 migration。
- 每个阶段：更新 `TODO.md`（完成项移到 `# DONE` 并加 datetime）、git 提交。
- 交互测试期间用户需离键鼠约 2 分钟。

---

## 2. 当前状态（一句话）

**P8 仍然 FAIL。** 其余全部通过（U1–U6、P1–P7）。两次尝试的"聪明方案"都被日志证伪，根因已收窄到一句话：

> 微软拼音真实的 CN/EN 状态只存在于 TIP 内部，**IMM 与 TSF conversion compartment 都观察不到它**；IMM 在每次激活时被 Windows 重置成 `0x401`，TSF conversion compartment 则恒为 `1`。

---

## 3. 测试设施（先看这里，再改代码）

### 构建 DLL

```powershell
& 'D:\msys64\mingw64\bin\g++.exe' -shared -O2 -Wall -Wextra `
  -o bin\ime_hook64.dll native\ime_hook.cpp `
  -lole32 -loleaut32 -luuid -ladvapi32 -limm32 -static-libgcc -static-libstdc++
```

### 跑测试

```powershell
powershell -ExecutionPolicy Bypass -File test_ime_switch.ps1 -UnitOnly   # 单元子集
powershell -ExecutionPolicy Bypass -File test_ime_switch.ps1            # 交互回归（需桌面解锁）
```

测试会自行启动/杀掉 AHK，日志落在 `$env:TEMP\ime_switch_test_<guid>.log`（脚本失败时会打印路径）。
桌面锁定时交互段整体 SKIP。

### P8 用例（`test_ime_switch.ps1:703-722`）

```
Win+2           -> 1200ms -> Type-Probe "nihao"   期望中文   <- 断言1，失败
Shift           ->  600ms -> Type-Probe "nihao"   期望英文   <- 通过
Win+1           ->  700ms
Win+2           -> 1800ms -> Type-Probe "nihao"   期望中文   <- 断言2，失败
```

两个失败断言都拿到 `[nihao ]`（纯 ASCII），即整个过程微软拼音一直停在英文。

### 配置（`ime_switch.ini`）

- slot 1 = 英文键盘 (0x0409)
- slot 2 = 微软拼音 `{FA550B04-5AD7-411F-A5AC-CA038EC515D7}` / CLSID `{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}`
- slot 3 = Weasel `{3D02CAB6-...}`
- slot 4 = Google 日语 `{773EB24E-...}`

---

## 4. 代码结构

### `native/ime_hook.cpp`（注入到目标进程线程运行的 DLL）

关键符号：

| 符号 | 作用 |
| --- | --- |
| `ImeShared` / `ImeResult` | 跨进程共享结构；`ImeResult` 现为 **80 字节** |
| `ImeResult` 字段偏移 | `ensureMode`=56, `imeConv`=60, `tsfConv`=64, `immOpen`=68, `tsfOpen`=72 |
| `IsMicrosoftPinyin(sh)` | `langid&0x3FF==0x0004` 且 CLSID 匹配 |
| `ResolveFocus(hwnd)` | 优先 `GetFocus()`，否则用传入 `hwnd` |
| `ProbeImeMode()` | 只读探测：IMM 优先，TSF 兜底；返回 1/0/-1 |
| `EnsureChineseMode()` | 写 IMM：`ImmSetOpenStatus(TRUE)`、缺 NATIVE 时 `ImmSetConversionStatus(...\|IME_CMODE_NATIVE)`；TSF 现在**只强制 open/close，不强制 conversion** |
| `AccessTsfCompartments(forceNative, forceOpen)` | 读写线程全局 compartment；注意只有自己 `Activate` 成功才 `Deactivate` |
| verb 常量 | `IME_VERB_LAYOUT=1`, `IME_VERB_TIP=2`, `IME_VERB_ENSURE=4`, `IME_VERB_PROBE=5` |

`Serve()` 在 `IME_VERB_TIP` 且目标是微软拼音且 `hr` 成功后会额外调用一次 `EnsureChineseMode()`。

### `ime_switch_tsf.ahk`

- `global gMsPinyinImm := -1`：切换**离开**微软拼音前捕获的状态缓存。
- `SaveMsPinyinImm(target)`：发 `IME_VERB_PROBE`，若 `ensureMode >= 0` 则存 `tsfConv`（当前版本；上一版存 `imeConv`）。在 `SwitchTip` / `SwitchLayoutFast` / `RequestLayout` 里**切换前**调用。
- `EnsureChineseImeMode(hwnd)`：400ms 后发 `IME_VERB_PROBE`，取 `imm := gMsPinyinImm`（缺省 `tsfConv`，再缺省 `imeConv`），`imm & 1` 为真则不打字，否则发一次 `LShift` tap。
- `ScheduleChineseImeMode(hwnd)`：单次 `SetTimer(..., -400)`。
  - **坑**：以前写 `for delay in [300, 800]` 两个 lambda，AHK 按代码地址去重，只有第一个 timer 生效。

### `ime_switch.ahk`

`SwitchTip` / `SwitchLayoutFast` / `RequestLayout` 在真正切换前调用 `SaveMsPinyinImm(target)`。

---

## 5. 已证伪的两个方案（重要，别重复踩）

### 方案 A：切换离开前保存 IMM 的 conversion 值

实现：`SaveMsPinyinImm` 存 `r.imeConv`。

结果（full10 日志）：

```
04:10:38 probe chinese: native=1 imm=1025 tsf=1 saved=1025
04:10:38   saved imm says chinese, no tap
```

`imm=1025` 判为中文 → 不打字 → 实际键入仍是 ASCII。

**为什么失败**：`saved` 大多时候是 `-1`（在 P1–P7 期间当前 IME 不是微软拼音，`SaveMsPinyinImm` 不会更新），于是走 fallback 用激活后的 probe，而 probe 的 IMM 正是被重置的 `0x401`。另外即使捕获到值，那次捕获也可能已经是重置后的假值。

### 方案 B：改成保存 TSF conversion compartment（当前 HEAD 上的代码）

实现：`SaveMsPinyinImm` 存 `r.tsfConv`；`EnsureChineseMode` 里 `AccessTsfCompartments(FALSE, TRUE)` 不再强制 conversion。

结果（full11 日志）：

```
06:36:13 probe chinese: native=1 imm=1025 tsf=1 immOpen=1 tsfOpen=1 saved=1
06:36:13   saved imm says chinese, no tap
...
06:36:20 probe chinese: native=0 imm=0 tsf=1 immOpen=1 tsfOpen=1 saved=1
06:36:20   saved imm says chinese, no tap        <- 实际是英文，误判为中文
```

**为什么失败**：`tsf=1` **恒为 1**——TSF 的 `GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION` 对微软拼音并不承载 CN/EN，把它当真相来源必然误判。能反映 Shift 翻转的只有 IMM，而 IMM 在激活瞬间会被重置成 `1025`。

### 结论

- IMM：Shift 会翻，但**激活瞬间被重置** → 激活后不可读。
- TSF conversion compartment：**恒为 1**，不随 Shift 变 → 完全不可用。
- 真实状态：只在 TIP 进程内部 → 外部 API 拿不到。

两次"读状态再决定是否 Shift"的路子都建立在不可观测的量上，必须换思路。

---

## 6. 下一步建议（按推荐度排序）

### 6.1 用"输入 + 读 composition"做真实探测（最可靠）

在目标进程线程里（DLL 内，verb 层面）：

1. 发一个探测键（如 `VK_OEM_3` / `n`）到焦点窗口；
2. 用 `ImmGetCompositionString(imc, GCS_COMPSTR, ...)` 或在 TSF 侧用 `ITfContext` 读 composition，判断是否产生了被 IME 接管的组字；
3. 有组字 → 中文；直接落字符 → 英文（字符需撤掉，用 `EM_UNDO`/`WM_CHAR` 规避污染）。

风险：会短暂污染输入框，需要精确撤销；但对"真的能打汉字"这个需求是唯一直接证据。

### 6.2 强制 TIP 重新初始化到默认中文

思路：激活微软拼音后，先 `DeactivateProfile` 再 `ActivateProfile`（或 `ITfThreadMgr::Deactivate` 若本调用自己激活的），让 TIP 丢掉"记住的英文"，回到默认中文。注意现有注释警告：宿主已持有 thread manager 时不要 `Deactivate`，否则整个线程 TSF 被打掉、IME 不再收键。若要做，必须在**目标进程内**且能确认 `Activate` 返回 `S_OK`（自己拿到的）时才能 `Deactivate`。

### 6.3 写 document compartment 而非 global compartment

`AccessTsfCompartments` 现在写的是 `GetGlobalCompartment()`。微软拼音可能监听的是**文档级** compartment（`ITfContext::GetCompartment`，需先 `ITfDocumentMgr::GetTop`）。若 TIP 监听文档级并据此切换，写文档级会立即生效。这条改动最小、风险最低，值得先试：在 `EnsureChineseMode` 里拿到 top context 后，对 `GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION` 做 `SetValue(0x1)` 并观察是否立刻变中文。

### 6.4 接受"不可判定"，改为无条件纠正 + 可选回退

无条件发一次 Shift 会把中文打成英文，不可接受。除非先做 6.1 的真实探测来判定当前状态，否则不要走无条件 tap。

---

## 7. 注意事项 / 踩过的坑

1. **AHK `SetTimer` 去重**：`for delay in [300, 800]` 两个 lambda 代码地址相同，只有第一个触发。用单次 timer。
2. **AHK 变量名不能与函数名同名**，否则静默出错。
3. **不要 `Deactivate` 别人的 ITfThreadMgr**（见 `AccessTsfCompartments` 注释）。
4. **`ImeResult` 已从 72 字节扩到 80 字节**：AHK 的 `Buffer(80)` 和 PowerShell 的 `[ImeTest.ImeResult]` 结构体必须同步改，否则读越界。
5. 测试输出里的中文乱码是控制台编码问题，判定只认正则 `[\u4e00-\u9fff]`。
6. 交互测试会 `Stop-Process AutoHotkey*` 并重启 Notepad，测试前先保存工作。
7. 单元测试偶发 140ms > 120ms 的 layout 切换超时（full11 的 U6 曾出现一次），重跑即过，属抖动。

---

## 8. 文件清单

| 文件 | 状态 | 说明 |
| --- | --- | --- |
| `native/ime_hook.cpp` | 已改未提交 | probe/ensure、TSF compartment、80 字节 ABI |
| `bin/ime_hook64.dll` | 已改未提交 | 由上面的源文件构建，随代码一起提交 |
| `ime_switch_tsf.ahk` | 已改未提交 | `gMsPinyinImm`、`SaveMsPinyinImm`、`EnsureChineseImeMode` |
| `ime_switch.ahk` | 已改未提交 | 三处切换前调用 `SaveMsPinyinImm` |
| `test_ime_switch.ps1` | 已改未提交 | `ImeResult` 80 字节、P8 用例、`Type-Probe` |
| `ime_switch.ini` | 未改 | 4 个 slot 配置 |
| `TODO.md` | 未改 | 阶段跟踪；DONE 里有一条 2026-12-13 23:20 的记录 |

---

## 9. 交接时的验证基线

- `-UnitOnly`：全绿（偶发抖动除外）。
- 交互回归：U1–U6、P1–P7 全绿；**仅 P8 两条断言红**。
- 最新失败日志：`%TEMP%\ime_switch_test_a475d622669041c283faed7b70678466.log`
- 最新完整输出：`%TEMP%\opencode\ime_test_full11.txt`
