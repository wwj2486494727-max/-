#!/bin/sh
# =====================================================================
#  编译 oneui_tombstone 原生墓碑引擎（交叉编译到 Android arm64）
#  用法： sh build.sh
#  产物： tombstone（arm64 ELF），并自动注入到 ../oneui_tombstone/tombstone
# =====================================================================
set -e

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/tombstone.c"
OUT="$HERE/tombstone"
MODDIR="$(cd "$HERE/../oneui_tombstone" 2>/dev/null && pwd || true)"

find_clang() {
    if [ -n "${CC:-}" ] && command -v "$CC" >/dev/null 2>&1; then
        printf '%s\n' "$CC"; return 0
    fi
    for c in aarch64-linux-android24-clang aarch64-linux-android21-clang aarch64-linux-android-clang; do
        command -v "$c" >/dev/null 2>&1 && { printf '%s\n' "$c"; return 0; }
    done
    # 指向某个具体 NDK 版本的目录
    for ndk in "$ANDROID_NDK_HOME" "$ANDROID_NDK_ROOT"; do
        [ -n "$ndk" ] || continue
        for pb in "$ndk"/toolchains/llvm/prebuilt/*/bin; do
            [ -x "$pb/aarch64-linux-android24-clang" ] && { printf '%s\n' "$pb/aarch64-linux-android24-clang"; return 0; }
        done
    done
    # NDK 容器目录（里面是各版本）
    for cont in "$ANDROID_SDK_HOME/ndk" "$HOME/Android/Sdk/ndk" "$HOME/Library/Android/sdk/ndk"; do
        [ -d "$cont" ] || continue
        for v in "$cont"/*; do
            for pb in "$v"/toolchains/llvm/prebuilt/*/bin; do
                [ -x "$pb/aarch64-linux-android24-clang" ] && { printf '%s\n' "$pb/aarch64-linux-android24-clang"; return 0; }
            done
        done
    done
    return 1
}

CLANG="$(find_clang)" || {
    echo "!! 找不到 aarch64-linux-android24-clang"
    echo "   请先安装 Android NDK，并设置 ANDROID_NDK_HOME 或把 clang 加进 PATH"
    exit 1
}
echo "编译器: $CLANG"

"$CLANG" -O2 -s -Wall -o "$OUT" "$SRC"
echo "编译完成: $OUT"

if [ -n "$MODDIR" ] && [ -d "$MODDIR" ]; then
    cp -f "$OUT" "$MODDIR/tombstone"
    chmod 0755 "$MODDIR/tombstone"
    echo "已注入模块: $MODDIR/tombstone"
fi

echo ""
echo "下一步：把 $MODDIR 目录重新打成 zip 刷入即可（service.sh 会优先使用原生引擎）。"
echo "打包命令（在模块目录上级执行）："
echo "  cd \"$(dirname "$MODDIR")\" && zip -r oneui_tombstone_v1.1.0.zip oneui_tombstone"