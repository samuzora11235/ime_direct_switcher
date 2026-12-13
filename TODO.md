# TODO

# DONE

- [2026-12-14 07:13] 将 Win+2 切回微软拼音恢复中文的延迟从 350–500ms 降至 0ms 额外延迟（端到端 ~15ms）：离开中文输入法前通过 `WM_IME_CONTROL`（<2ms）预重置微软拼音为中文，使下次 Win+2 激活瞬间即为中文；同时保留 15ms 直发 `WM_IME_CONTROL`（无需等待 Win 键松开）与 80ms `IME_VERB_ENSURE` 兜底。
- [2026-12-14 07:04] 修复 Win+2 切回微软拼音强制中文输入（P8 全绿）：`EnsureChineseMode` 改为通过 IMM + `WM_IME_CONTROL`（`IMC_SETOPENSTATUS` / `IMC_SETCONVERSIONMODE` 写入 `IME_CMODE_NATIVE|IME_CMODE_SYMBOL`）幂等恢复中文并延迟 350ms 执行，移除无效的 `gMsPinyinImm` 缓存；同时修复 `test_ime_switch.ps1` 中 `Read-Text` 未清剪贴板导致误读旧值与双拼下 `nihao` 需二次空格上屏的问题。
- [2026-12-13 23:20] 切换到中文 TSF 输入法后先探测真实 IME 开关/中英文状态，仅在状态不正确时用 Ctrl+Space 或 Shift 纠正，避免英文状态残留与中文闪烁；交互 P8 已添加但需解锁桌面后验证。
