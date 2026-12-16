#!/system/bin/sh
# =====================================================================
#  墓碑 One UI 9.0 版 —— 安装脚本
# =====================================================================

ui_print "================================"
ui_print "   墓碑 One UI 9.0 版 安装"
ui_print "================================"

# ---- 环境判定（KSU / APatch / Magisk，顺序不能乱）----
if [ "$KSU" = "true" ] || [ -n "$KSU_VER" ]; then
    INSTALLER="KernelSU"
elif [ -n "$APATCH_VER" ] || [ "$APATCH" = "true" ]; then
    INSTALLER="APatch"
elif [ -n "$MAGISK_VER" ]; then
    INSTALLER="Magisk"
else
    INSTALLER="未知"
fi
ui_print "- 安装环境: $INSTALLER"

# ---- 函数兜底 ----
if ! type set_perm >/dev/null 2>&1; then
    set_perm() { chown "$2:$3" "$1" 2>/dev/null; chmod "$4" "$1" 2>/dev/null; }
fi
if ! type set_perm_recursive >/dev/null 2>&1; then
    set_perm_recursive() {
        find "$1" -type d -exec chown "$2:$3" {} + 2>/dev/null
        find "$1" -type f -exec chown "$2:$3" {} + 2>/dev/null
        find "$1" -type d -exec chmod "$4" {} + 2>/dev/null
        find "$1" -type f -exec chmod "$5" {} + 2>/dev/null
    }
fi

SKIPUNZIP=1
[ -n "$MODPATH" ] || abort "! MODPATH 未设置，无法安装"

MODID="oneui_tombstone"
CONF_NAME="tombstone.conf"
DATA_CONF="/data/adb/$MODID.conf"

SDK=$(getprop ro.build.version.sdk 2>/dev/null)
[ -n "$SDK" ] && [ "$SDK" -lt 26 ] 2>/dev/null && \
    abort "! Android 8.0+ 才支持本模块"

# 三星 One UI 9.0 探测
case "$(getprop ro.product.manufacturer 2>/dev/null | tr 'A-Z' 'a-z')" in
    samsung)
        UI_VER="$(getprop ro.build.version.oneui 2>/dev/null)"
        ui_print "- 检测到三星设备（One UI ${UI_VER:-未知}）"
        ui_print "  - One UI 9.0 = Android 17 / SDK 37，使用 cgroup v2 freezer"
        ;;
    *)
        ui_print "- 提示：非三星设备也可用，但本版针对三星 One UI 9.0 优化"
        ;;
esac
if [ -n "$SDK" ] && [ "$SDK" -gt 37 ] 2>/dev/null; then
    ui_print "! 警告：当前 SDK=$SDK 高于目标(37)，功能可能受影响"
fi

# ---- 解压并发布 ----
PAYLOAD_FILES="module.prop service.sh engine.sh uninstall.sh tombstone.conf webroot/index.html"
cd "$MODPATH" || abort "! 无法进入安装目录"
for f in $PAYLOAD_FILES; do
    unzip -o "$ZIPFILE" "$f" -d "$MODPATH" >&2 || abort "! 解压失败: $f"
    [ -f "$MODPATH/$f" ] && [ -s "$MODPATH/$f" ] || abort "! 文件缺失或为空: $f"
done

# 权限
set_perm "$MODPATH" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/engine.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/module.prop" 0 0 0644
set_perm "$MODPATH/tombstone.conf" 0 0 0644
set_perm_recursive "$MODPATH/webroot" 0 0 0755 0644

# 原生引擎（可选）：包内带了就安装并优先使用，否则回退 shell
if unzip -o "$ZIPFILE" tombstone -d "$MODPATH" >/dev/null 2>&1 && [ -f "$MODPATH/tombstone" ] && [ -s "$MODPATH/tombstone" ]; then
    set_perm "$MODPATH/tombstone" 0 0 0755
    ui_print "- 已安装原生引擎 tombstone"
else
    rm -f "$MODPATH/tombstone" 2>/dev/null
    ui_print "- 使用 shell 引擎（如需原生引擎，参见 native/ 目录编译后重打包）"
fi

# 去除可能的 Windows 换行
sed -i 's/\r$//' "$MODPATH/$CONF_NAME" 2>/dev/null

# ---- 配置持久化：已有配置保留（升级不丢），首次安装复制默认 ----
if [ -f "$DATA_CONF" ]; then
    ui_print "- 保留已有配置: $DATA_CONF"
else
    cp -f "$MODPATH/$CONF_NAME" "$DATA_CONF" 2>/dev/null && chmod 0644 "$DATA_CONF" 2>/dev/null
    ui_print "- 首次安装，配置已写入: $DATA_CONF"
fi

mkdir -p "$MODPATH/log" 2>/dev/null
chmod 0755 "$MODPATH/log" 2>/dev/null

ui_print ""
ui_print "================================"
ui_print "   墓碑 One UI 9.0 版 安装完成"
ui_print "================================"
ui_print "- 配置: $DATA_CONF"
ui_print "- 日志: $MODPATH/log/tombstone.log"
ui_print "- 重启设备后生效（或到模块 WebUI 点『重启』）"