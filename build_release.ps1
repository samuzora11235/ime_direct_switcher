#Requires -Version 5.1
<#
    Build a portable release package for ime_switch.ahk.

    By default this script:
      1. Builds a stripped release bin/ime_hook64.dll via native/build.ps1
      2. Runs the unit & cross-process test suite (test_ime_switch.ps1 -UnitOnly)
      3. Stages a zero-install portable folder bundling AutoHotkey64.exe as
         ime_switch.exe (double-clicking ime_switch.exe runs ime_switch.ahk
         automatically without installing AutoHotkey on the target PC)
      4. Smoke-tests the staged portable package (startup, auto-generation of
         ime_switch.ini, and Win+0 configuration GUI launch)
      5. Produces a .zip archive and .sha256 checksum in dist/

    Usage:
        powershell -ExecutionPolicy Bypass -File build_release.ps1
        powershell -ExecutionPolicy Bypass -File build_release.ps1 -Version v1.0.0
        powershell -ExecutionPolicy Bypass -File build_release.ps1 -NoBundleAhk
        powershell -ExecutionPolicy Bypass -File build_release.ps1 -SkipBuild -SkipTests
#>

param(
    [string]$Version = "",
    [string]$OutDir = "",
    [string]$Gxx = "",
    [switch]$SkipBuild,
    [switch]$SkipTests,
    [switch]$NoBundleAhk,
    [switch]$IncludeLocalIni
)

$ErrorActionPreference = "Stop"

$toolsDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $OutDir) { $OutDir = Join-Path $toolsDir "dist" }

# ---------------------------------------------------------------- helpers
function Find-AutoHotkey64 {
    $candidates = @()
    foreach ($root in "HKLM:\Software\AutoHotkey", "HKCU:\Software\AutoHotkey") {
        if (Test-Path $root) {
            $dir = (Get-ItemProperty $root -ErrorAction SilentlyContinue).InstallDir
            if ($dir) { $candidates += (Join-Path $dir "v2\AutoHotkey64.exe") }
        }
    }
    $candidates += @(
        "$env:LOCALAPPDATA\Programs\AutoHotkey\v2\AutoHotkey64.exe",
        "$env:ProgramFiles\AutoHotkey\v2\AutoHotkey64.exe"
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path $c)) { return $c }
    }
    throw "AutoHotkey v2 (AutoHotkey64.exe) not found. Install AutoHotkey v2 or pass -NoBundleAhk."
}

function Resolve-Version([string]$explicit) {
    if ($explicit) {
        return ($explicit -replace '[^0-9A-Za-z._-]', '-')
    }
    $dateTag = Get-Date -Format "yyyyMMdd"
    $sha = ""
    try {
        $sha = (& git -C $toolsDir rev-parse --short HEAD 2>$null).Trim()
    } catch { }
    if ($sha) { return "v$dateTag-$sha" }
    return "v$dateTag"
}

function Get-GitCommit {
    try {
        $c = (& git -C $toolsDir rev-parse HEAD 2>$null).Trim()
        $dirty = (& git -C $toolsDir status --porcelain 2>$null)
        if ($dirty) { return "$c (dirty)" }
        return $c
    } catch {
        return "unknown"
    }
}

function Write-Utf8NoBom([string]$path, [string]$content) {
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($path, $content, $enc)
}

function Step([string]$title) {
    Write-Host ""
    Write-Host ("==> " + $title) -ForegroundColor Cyan
}

# Replace the primary PE icon group (#159, lang 0x0409) of a portable
# AutoHotkey64.exe copy with a multi-resolution .ico file so Windows Explorer
# and shortcuts display the custom app icon natively.
function Set-ExeMainIcon([string]$exePath, [string]$icoPath) {
    if (-not ("PeIconUpdater" -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Runtime.InteropServices;

public static class PeIconUpdater {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr BeginUpdateResourceW(string pFileName, bool bDeleteExistingResources);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool UpdateResourceW(IntPtr hUpdate, IntPtr lpType, IntPtr lpName, ushort wLanguage, byte[] lpData, uint cbData);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool EndUpdateResourceW(IntPtr hUpdate, bool fDiscard);

    public static void ReplaceGroup159(string exePath, string icoPath) {
        byte[] ico = File.ReadAllBytes(icoPath);
        if (ico.Length < 22) throw new Exception("Invalid ICO file");
        ushort type = BitConverter.ToUInt16(ico, 2);
        ushort count = BitConverter.ToUInt16(ico, 4);
        if (type != 1 || count == 0) throw new Exception("Unsupported ICO header");

        const ushort LANG_EN_US = 0x0409;
        const int BASE_ICON_ID = 101;
        IntPtr hUpd = BeginUpdateResourceW(exePath, false);
        if (hUpd == IntPtr.Zero)
            throw new Exception("BeginUpdateResourceW failed: " + Marshal.GetLastWin32Error());

        bool ok = false;
        try {
            using (var grp = new MemoryStream())
            using (var bw = new BinaryWriter(grp)) {
                bw.Write((ushort)0);
                bw.Write((ushort)1);
                bw.Write(count);

                for (int i = 0; i < count; i++) {
                    int off = 6 + i * 16;
                    byte w = ico[off + 0];
                    byte h = ico[off + 1];
                    byte colors = ico[off + 2];
                    byte reserved = ico[off + 3];
                    ushort planes = BitConverter.ToUInt16(ico, off + 4);
                    ushort bpp = BitConverter.ToUInt16(ico, off + 6);
                    uint bytesInRes = BitConverter.ToUInt32(ico, off + 8);
                    uint imgOffset = BitConverter.ToUInt32(ico, off + 12);

                    byte[] imgBytes = new byte[bytesInRes];
                    Buffer.BlockCopy(ico, (int)imgOffset, imgBytes, 0, (int)bytesInRes);
                    ushort iconId = (ushort)(BASE_ICON_ID + i);

                    if (!UpdateResourceW(hUpd, (IntPtr)3, (IntPtr)iconId, LANG_EN_US, imgBytes, bytesInRes))
                        throw new Exception("UpdateResourceW(RT_ICON) failed: " + Marshal.GetLastWin32Error());

                    bw.Write(w);
                    bw.Write(h);
                    bw.Write(colors);
                    bw.Write(reserved);
                    bw.Write(planes);
                    bw.Write(bpp);
                    bw.Write(bytesInRes);
                    bw.Write(iconId);
                }

                byte[] grpBytes = grp.ToArray();
                if (!UpdateResourceW(hUpd, (IntPtr)14, (IntPtr)159, LANG_EN_US, grpBytes, (uint)grpBytes.Length))
                    throw new Exception("UpdateResourceW(RT_GROUP_ICON) failed: " + Marshal.GetLastWin32Error());
            }
            ok = true;
        } finally {
            if (!EndUpdateResourceW(hUpd, !ok) && ok)
                throw new Exception("EndUpdateResourceW failed: " + Marshal.GetLastWin32Error());
        }
    }
}
"@
    }
    [PeIconUpdater]::ReplaceGroup159($exePath, $icoPath)
}

# ---------------------------------------------------------------- 1. build DLL
$ver = Resolve-Version $Version
$variant = if ($NoBundleAhk) { "script" } else { "win64-portable" }
$pkgName = "ime_switch-$ver-$variant"
$stageDir = Join-Path $OutDir $pkgName
$zipPath = Join-Path $OutDir ($pkgName + ".zip")
$shaPath = $zipPath + ".sha256"

Write-Host "Package : $pkgName"
Write-Host "Output  : $OutDir"

if (-not $SkipBuild) {
    Step "Building stripped release bin\ime_hook64.dll"
    $buildScript = Join-Path $toolsDir "native\build.ps1"
    $buildArgs = @{ Strip = $true }
    if ($Gxx) { $buildArgs.Gxx = $Gxx }
    & $buildScript @buildArgs
    if ($LASTEXITCODE -ne 0) { throw "Native DLL build failed." }
} else {
    Write-Host "Skipping DLL build (-SkipBuild)." -ForegroundColor Yellow
}

$dllPath = Join-Path $toolsDir "bin\ime_hook64.dll"
if (-not (Test-Path $dllPath)) { throw "Missing $dllPath" }

# ---------------------------------------------------------------- 2. unit tests
if (-not $SkipTests) {
    Step "Running unit & cross-process test suite"
    $testScript = Join-Path $toolsDir "test_ime_switch.ps1"
    & $testScript -UnitOnly
    if ($LASTEXITCODE -ne 0) { throw "Unit tests failed; aborting release build." }
} else {
    Write-Host "Skipping unit tests (-SkipTests)." -ForegroundColor Yellow
}

# ---------------------------------------------------------------- 3. stage files
Step "Staging release files into $stageDir"

$ahkExe = $null
$ahkVersion = "not bundled"
if (-not $NoBundleAhk) {
    $ahkExe = Find-AutoHotkey64
    $ahkVersion = (Get-Item $ahkExe).VersionInfo.ProductVersion
    Write-Host "Bundling AutoHotkey64.exe ($ahkVersion) as ime_switch.exe"
}

if (Test-Path $stageDir) { Remove-Item $stageDir -Recurse -Force }
New-Item -ItemType Directory -Force -Path (Join-Path $stageDir "bin") | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $stageDir "assets") | Out-Null

# Core scripts, native hook DLL & app icon
foreach ($f in @("ime_switch.ahk", "ime_switch_tsf.ahk", "ime_switch_apply.ahk", "README.md", "README.zh.md")) {
    $srcFile = Join-Path $toolsDir $f
    if (Test-Path $srcFile) { Copy-Item $srcFile (Join-Path $stageDir $f) }
}
Copy-Item $dllPath (Join-Path $stageDir "bin\ime_hook64.dll")

$iconSrc = Join-Path $toolsDir "assets\ime_switch.ico"
if (Test-Path $iconSrc) {
    Copy-Item $iconSrc (Join-Path $stageDir "assets\ime_switch.ico")
}

# Portable AutoHotkey runtime (renaming AutoHotkey64.exe -> ime_switch.exe
# makes double-clicking ime_switch.exe launch ime_switch.ahk automatically).
if ($ahkExe) {
    $stagedExe = Join-Path $stageDir "ime_switch.exe"
    Copy-Item $ahkExe $stagedExe
    if (Test-Path $iconSrc) {
        Set-ExeMainIcon $stagedExe $iconSrc
        Write-Host "Embedded custom icon into ime_switch.exe"
    }
}

# Ship ime_switch.ini.example so first run auto-detects the target PC's IMEs;
# optionally include local ime_switch.ini if explicitly requested.
$localIni = Join-Path $toolsDir "ime_switch.ini"
if (Test-Path $localIni) {
    Copy-Item $localIni (Join-Path $stageDir "ime_switch.ini.example")
    if ($IncludeLocalIni) {
        Copy-Item $localIni (Join-Path $stageDir "ime_switch.ini")
    }
}

# Helper scripts to register / unregister Windows startup shortcut.
$installStartup = @'
#Requires -Version 5.1
# Add IME Switcher to the current user's Windows Startup folder.
$ErrorActionPreference = "Stop"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$exe = Join-Path $here "ime_switch.exe"
$ahk = Join-Path $here "ime_switch.ahk"
$target = if (Test-Path $exe) { $exe } else { $ahk }
$startup = [Environment]::GetFolderPath("Startup")
$lnkPath = Join-Path $startup "IME Switcher.lnk"

$wsh = New-Object -ComObject WScript.Shell
$sc = $wsh.CreateShortcut($lnkPath)
$sc.TargetPath = $target
$sc.WorkingDirectory = $here
$ico = Join-Path $here "assets\ime_switch.ico"
if (Test-Path $ico) { $sc.IconLocation = "$ico,0" }
$sc.Description = "Win+X Fast IME Switcher"
$sc.Save()

Write-Host "Installed startup shortcut: $lnkPath -> $target" -ForegroundColor Green
'@
Write-Utf8NoBom (Join-Path $stageDir "install_startup.ps1") $installStartup

$uninstallStartup = @'
#Requires -Version 5.1
# Remove IME Switcher from the current user's Windows Startup folder.
$startup = [Environment]::GetFolderPath("Startup")
$lnkPath = Join-Path $startup "IME Switcher.lnk"
if (Test-Path $lnkPath) {
    Remove-Item $lnkPath -Force
    Write-Host "Removed startup shortcut: $lnkPath" -ForegroundColor Green
} else {
    Write-Host "Startup shortcut not found: $lnkPath" -ForegroundColor Yellow
}
'@
Write-Utf8NoBom (Join-Path $stageDir "uninstall_startup.ps1") $uninstallStartup

# Build metadata
$dllHash = (Get-FileHash $dllPath -Algorithm SHA256).Hash
$versionTxt = @(
    "Product       : IME Switcher (Win+X)"
    "Version       : $ver"
    "Variant       : $variant"
    "Git Commit    : $(Get-GitCommit)"
    "Built At      : $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss K')"
    "AutoHotkey    : $ahkVersion"
    "DLL SHA256    : $dllHash"
) -join "`r`n"
Write-Utf8NoBom (Join-Path $stageDir "VERSION.txt") ($versionTxt + "`r`n")

# ---------------------------------------------------------------- 4. smoke test
if (-not $SkipTests) {
    Step "Smoke-testing staged release bundle"
    $smokeDir = Join-Path $env:TEMP ("ime_release_smoke_" + [guid]::NewGuid().ToString("N"))
    Copy-Item $stageDir $smokeDir -Recurse
    $smokeLog = Join-Path $smokeDir "smoke.log"
    $smokeGuiOut = Join-Path $smokeDir "gui_out.txt"
    $oldLog = $env:IME_SWITCH_LOG
    $oldCfg = $env:IME_SWITCH_CONFIG
    try {
        # Ensure first-run auto-generation is exercised cleanly.
        Remove-Item (Join-Path $smokeDir "ime_switch.ini") -ErrorAction SilentlyContinue
        $env:IME_SWITCH_LOG = $smokeLog
        $env:IME_SWITCH_CONFIG = ""

        if (-not $NoBundleAhk) {
            $launcher = Join-Path $smokeDir "ime_switch.exe"
            $p = Start-Process $launcher -WorkingDirectory $smokeDir -PassThru
        } else {
            $launcher = Find-AutoHotkey64
            $p = Start-Process $launcher -ArgumentList ('"' + (Join-Path $smokeDir "ime_switch.ahk") + '"') -WorkingDirectory $smokeDir -PassThru
        }
        try {
            Start-Sleep -Milliseconds 1400
            if ($p.HasExited) { throw "Staged ime_switch exited prematurely (code=$($p.ExitCode))" }
            $genIni = Join-Path $smokeDir "ime_switch.ini"
            if (-not (Test-Path $genIni)) { throw "Staged bundle did not auto-generate ime_switch.ini" }
            $logText = if (Test-Path $smokeLog) { Get-Content $smokeLog -Raw } else { "" }
            if ($logText -notmatch 'config loaded:') { throw "Staged bundle did not log config load" }
            Write-Host "  PASS  staged launcher started and auto-generated ime_switch.ini" -ForegroundColor Green

            # Also verify the bundled runtime can launch ime_switch_apply.ahk config GUI cleanly.
            $guiArgs = @("/ErrorStdOut", ('"' + (Join-Path $smokeDir "ime_switch_apply.ahk") + '"'), "config")
            $gp = Start-Process $launcher -ArgumentList $guiArgs -WorkingDirectory $smokeDir -RedirectStandardOutput $smokeGuiOut -PassThru
            try {
                Start-Sleep -Milliseconds 1200
                if ($gp.HasExited) { throw "Staged config GUI exited prematurely (code=$($gp.ExitCode))" }
                $guiErr = if (Test-Path $smokeGuiOut) { Get-Content $smokeGuiOut -Raw -ErrorAction SilentlyContinue } else { "" }
                if (-not [string]::IsNullOrWhiteSpace($guiErr)) { throw "Staged config GUI reported error: $guiErr" }
                Write-Host "  PASS  staged Win+0 config GUI launched cleanly" -ForegroundColor Green
            } finally {
                if ($gp -and -not $gp.HasExited) { $gp | Stop-Process -Force -ErrorAction SilentlyContinue }
            }
        } finally {
            if ($p -and -not $p.HasExited) { $p | Stop-Process -Force -ErrorAction SilentlyContinue }
        }
    } finally {
        $env:IME_SWITCH_LOG = $oldLog
        $env:IME_SWITCH_CONFIG = $oldCfg
        Start-Sleep -Milliseconds 200
        Remove-Item $smokeDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------- 5. archive
Step "Creating release archive and SHA256 checksum"

if (Test-Path $zipPath) { Remove-Item $zipPath -Force }
Compress-Archive -Path $stageDir -DestinationPath $zipPath -CompressionLevel Optimal

$zipInfo = Get-Item $zipPath
$zipHash = (Get-FileHash $zipPath -Algorithm SHA256).Hash
Write-Utf8NoBom $shaPath ("$zipHash *$($zipInfo.Name)`r`n")

Write-Host ""
Write-Host "RELEASE BUILD SUCCEEDED" -ForegroundColor Green
Write-Host ("  Archive  : " + $zipPath)
Write-Host ("  Size     : {0:N1} KB" -f ($zipInfo.Length / 1KB))
Write-Host ("  SHA256   : " + $zipHash)
Write-Host ("  Checksum : " + $shaPath)
Write-Host ("  Staged   : " + $stageDir)
Write-Host ""
Write-Host "Included files:"
Get-ChildItem -Path $stageDir -Recurse -File | ForEach-Object {
    $rel = $_.FullName.Substring($stageDir.Length + 1)
    Write-Host ("  {0,-28} {1,10:N0} bytes" -f $rel, $_.Length)
}
