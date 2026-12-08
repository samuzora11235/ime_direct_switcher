# Build tools/bin/ime_hook64.dll from tools/native/ime_hook.cpp.
#
# Needs mingw-w64 g++ (tested with D:\msys64\mingw64). Override with
# -Gxx "C:\path\to\g++.exe".
param(
    [string]$Gxx = "D:\msys64\mingw64\bin\g++.exe",
    [switch]$Strip
)

$ErrorActionPreference = "Stop"

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$src = Join-Path $here "ime_hook.cpp"
$outDir = Join-Path (Split-Path -Parent $here) "bin"
$dll = Join-Path $outDir "ime_hook64.dll"

if (-not (Test-Path $Gxx)) { throw "g++ not found: $Gxx" }
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

$flags = @("-shared", "-O2", "-Wall", "-Wextra")
if ($Strip) { $flags += "-s" }

& $Gxx @flags -o $dll $src `
    -lole32 -loleaut32 -luuid -ladvapi32 -static-libgcc -static-libstdc++ 2>&1 |
    ForEach-Object { $_ }

if ($LASTEXITCODE -ne 0) { throw "build failed with exit code $LASTEXITCODE" }

Get-Item $dll | Select-Object Name, Length, LastWriteTime
