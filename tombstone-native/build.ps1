# =====================================================================
#  编译 oneui_tombstone 原生墓碑引擎（Windows 版 Android NDK）
#  用法： powershell -ExecutionPolicy Bypass -File build.ps1
# =====================================================================
$ErrorActionPreference = "Stop"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$src  = Join-Path $here "tombstone.c"
$out  = Join-Path $here "tombstone"
$moddir = Join-Path (Split-Path -Parent $here) "oneui_tombstone"

function Find-Clang([string[]]$names) {
    foreach ($n in $names) {
        $c = Get-Command $n -ErrorAction SilentlyContinue
        if ($c) { return $c.Source }
    }
    $bases = @($env:ANDROID_NDK_HOME, $env:ANDROID_NDK_ROOT,
               "$env:LOCALAPPDATA\Android\Sdk\ndk",
               "$env:ANDROID_HOME\ndk", "$env:ANDROID_SDK_HOME\ndk")
    foreach ($b in $bases) {
        if (-not $b) { continue }
        # 直接指向某版本 NDK
        if (Test-Path "$b\toolchains\llvm\prebuilt") {
            Get-ChildItem "$b\toolchains\llvm\prebuilt" -Directory | ForEach-Object {
                foreach ($suffix in @('.cmd','.exe','')) {
                    $c = "$($_.FullName)\bin\aarch64-linux-android24-clang$suffix"
                    if (Test-Path $c) { return $c }
                }
            }
        }
        # 指向 ndk 容器目录
        elseif (Test-Path $b) {
            Get-ChildItem $b -Directory -ErrorAction SilentlyContinue | ForEach-Object {
                Get-ChildItem "$($_.FullName)\toolchains\llvm\prebuilt" -Directory -ErrorAction SilentlyContinue | ForEach-Object {
                    foreach ($suffix in @('.cmd','.exe','')) {
                        $c = "$($_.FullName)\bin\aarch64-linux-android24-clang$suffix"
                        if (Test-Path $c) { return $c }
                    }
                }
            }
        }
    }
    return $null
}

$clang = Find-Clang @('aarch64-linux-android24-clang','aarch64-linux-android21-clang','aarch64-linux-android-clang')
if (-not $clang) {
    Write-Host "!! 找不到 aarch64-linux-android24-clang(.cmd/.exe)" -ForegroundColor Red
    Write-Host "   请安装 Windows 版 Android NDK，并设置 ANDROID_NDK_HOME 加入 PATH" -ForegroundColor Red
    exit 1
}
Write-Host "编译器: $clang"

& $clang -O2 -s -Wall -o $out $src
if ($LASTEXITCODE -ne 0) { throw "编译失败" }
Write-Host "编译完成: $out"

if (Test-Path $moddir) {
    Copy-Item $out (Join-Path $moddir "tombstone") -Force
    Write-Host "已注入模块: $moddir\tombstone"
}
Write-Host ""
Write-Host "下一步：把 $moddir 目录打成 zip 刷入即可（service.sh 会优先使用原生引擎）。"