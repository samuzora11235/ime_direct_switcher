<p align="center">
  <img src="assets/ime_switch.png" width="96" alt="IME Direct Switcher 图标" />
</p>

<p align="center">
  <a href="README.md">English</a> | <strong>简体中文</strong>
</p>

# IME Direct Switcher

基于 AutoHotkey v2 与轻量级原生 TSF Hook DLL 打造的 Windows 极速、无卡顿输入法直切工具。

将 **`Win+X`**（`X = 1, 2, 3, ...`）直接映射到任意用户自定义的键盘布局或 TSF 输入法 —— **约 10–20 ms** 一键直达，告别 `Win+Space` 逐个轮循，不再阻塞 Chromium/Electron 窗口，也不会引发 `explorer.exe` 重启。

## 快捷键

| 快捷键 | 功能 |
| --- | --- |
| `Win+0` | 打开图形化槽位管理与本机输入法检查窗口 |
| `Win+1`, `Win+2`, ... | 直接切换到 `ime_switch.ini` 中配置的第 `X` 号输入法 |

- **单数字模式（最大槽位 `1..9`）**：仅绑定已配置的按键，未使用的 `Win+1..9` 仍归 Windows 任务栏使用，按下即刻零延迟触发。
- **多数字模式（存在 `>= 10` 的槽位）**：按住 `Win` 连续输入数字即可（例如按住 `Win` 依次按 `1`、`0` 切换到 10 号槽位；非前缀数字仍按下立即生效，前缀数字在松开 `Win` 时自动触发）。
- 切换到中文 TSF 输入法时，会同时将其恢复为开启状态与中文（原生）输入模式，即使此前被 Shift 切到了英文模式。

## 快速上手

### 方式一：便携版发行包（免安装，推荐）

1. 在 Releases 页面下载并解压 `ime_switch-<version>-win64-portable.zip`。
2. 双击 **`ime_switch.exe`** 即可运行（已内置 AutoHotkey v2 运行时，无需在电脑上安装 AutoHotkey）。
3. 首次启动会自动扫描本机 Windows 已启用的输入法，按顺序生成默认 `ime_switch.ini`。
4. 按 **`Win+0`**（或右键托盘图标 → **Configure IME Slots...**）可视化增删、排序、修改 `Win+X` 槽位与显示名称，点击 **Save & Apply** 实时热重载生效。
5. *（可选）* 运行 `install_startup.ps1` 一键添加到 Windows 开机自启动（`uninstall_startup.ps1` 可一键移除）。

### 方式二：从源码运行

需要预先安装 [AutoHotkey v2](https://www.autohotkey.com/)：

```powershell
AutoHotkey64.exe ime_switch.ahk
```

建议以**管理员身份**运行，以便在管理员权限窗口（如任务管理器、提权终端等）中正常触发 `Win+X` 并稳定接管任务栏快捷键；右键托盘菜单已内置 **Restart as Administrator** 一键提权选项。

## 配置文件（`ime_switch.ini`）

既可以通过 `Win+0` 图形界面修改，也可以直接用任意 UTF-8 编辑器编辑后在托盘菜单点击 **Reload Config** 立即生效：

```ini
[Settings]
FastTimeoutMs=120
LayoutVerifyMs=80
ShowSwitchToast=0

[Slots]
1=0409:00000409 | English (US)
2=0804:{81D4E9C9-1D3B-41BC-9E6C-4B40BF79E35E}{FA550B04-5AD7-411F-A5AC-CA038EC515D7} | Microsoft Pinyin
3=0804:{A3F4CDED-B1E9-41EE-9CA6-7B4D0DE6CB0A}{3D02CAB6-2B8E-4781-BA20-1C9267529467} | Weasel
4=0411:{D5A86FD5-5308-47EA-AD16-9C4EB160EC3C}{773EB24E-CA1D-4B1B-B420-FA985BB0B80D} | Google Japanese Input
```

`[Slots]` 中每一项采用 Windows 标准的 `InputMethodTips` 格式：

- **普通键盘布局**：`<langid>:<klid>`（如 `0409:00000409`），也支持简写 `<klid>`
- **TSF 文本服务（输入法）**：`<langid>:<clsid><profileGuid>`（可精确区分共享同一 HKL `0x08040804` 的微软拼音与小狼毫等）
- 竖线 `|` 后为可选自定义显示名称（完整支持 UTF-8 中日文名称）

支持的环境变量：
- `IME_SWITCH_CONFIG` — 指定自定义的 `ime_switch.ini` 路径
- `IME_SWITCH_LOG` — 指定日志输出路径，记录每次切换的耗时与 `HRESULT`

## 实现原理

直接调用 `ITfInputProcessorProfileMgr::ActivateProfile(..., TF_IPPMF_FORSESSION)` 会向整个桌面的所有 TSF 客户端广播并阻塞等待它们重建输入上下文；一旦后台有繁忙的 Chromium/Electron 窗口就会卡顿数百毫秒乃至导致 `explorer.exe` 重启，若在 AutoHotkey 主线程中调用更会冻结整个桌面的键鼠钩子。

本项目通过以下分层架构同时实现毫秒级切换与全桌面稳定不卡顿（包含管理员权限运行下对普通权限与 UWP/AppContainer 窗口的兼容）：

- `ime_switch.ahk` — 常驻热键主脚本。动态注册已配置的 `Win+X` 槽位，快速连按时自动合并请求并取消过期的布局校验定时器，主线程永不阻塞。
- `native/ime_hook.cpp` → `bin/ime_hook64.dll` — 原生线程内 Hook DLL（支持 `WH_GETMESSAGE` 与面向 WinUI/XAML Islands 的 `WH_CALLWNDPROC` 回退）。在当前焦点窗口所属线程内部执行 `ActivateProfile(..., TF_IPPMF_FORPROCESS)`（约 10–20 ms，仅影响当前进程）；共享内存配置低完整性级别与 AppContainer 可访问的安全描述符，并支持按精确 KLID 切换及 Win11 布局兜底。构建脚本为 `native\build.ps1`。
- `ime_switch_tsf.ahk` — 共享 TSF / Hook 封装、Windows `User Profile` 注册表 + TSF 输入法自动发现，以及 UTF-8 INI 配置读写模块。
- `ime_switch_apply.ahk` — 独立短生命周期子进程，负责 32 位等无法 Hook 进程时的异步兜底切换（`tip` / `layout` / `slot`）、完整输入法报告（`list`）以及 `Win+0` 图形配置界面（`config`）。

## 运行测试

离线单元测试与跨进程 Hook 集成测试（任意会话均可安全运行）：

```powershell
powershell -ExecutionPolicy Bypass -File test_ime_switch.ps1 -UnitOnly
```

完整交互式桌面端到端测试（需在已登录的交互式桌面会话中运行）：

```powershell
powershell -ExecutionPolicy Bypass -File test_ime_switch.ps1
```

## 构建发行包

一键构建免安装便携版发行包（自动裁剪 `bin\ime_hook64.dll`、运行单元测试与打包后冒烟测试、将 `assets\ime_switch.ico` 写入便携版 `ime_switch.exe` 主图标，并在 `dist\` 下输出 `.zip` 与 `.sha256` 校验文件）：

```powershell
powershell -ExecutionPolicy Bypass -File build_release.ps1
powershell -ExecutionPolicy Bypass -File build_release.ps1 -Version v1.0.0
```

常用参数：
- `-NoBundleAhk` — 仅打包脚本与 DLL（不内置 `AutoHotkey64.exe`，体积更小）
- `-IncludeLocalIni` — 将本机当前的 `ime_switch.ini` 一并打包（默认仅附带 `ime_switch.ini.example`）
- `-SkipBuild` / `-SkipTests` — 复用已有 DLL 或跳过测试
