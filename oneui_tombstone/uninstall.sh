#!/system/bin/sh
# =====================================================================
#  墓碑 One UI 9.0 版 —— 卸载脚本
# =====================================================================

ui_print "================================"
ui_print "   墓碑 One UI 9.0 版 卸载"
ui_print "================================"

MODID="oneui_tombstone"
[ -n "$MODPATH" ] || MODPATH="/data/adb/modules/$MODID"
CONF="/data/adb/$MODID.conf"

FAILED=0

# 三星探测
case "$(getprop ro.product.manufacturer 2>/dev/null | tr 'A-Z' 'a-z')" in
    samsung) ui_print "- 检测到三星设备（One UI $(getprop ro.build.version.oneui 2>/dev/null)）" ;;
esac

# 1) 停引擎与守护
ui_print "- 停止引擎与守护..."
PIDFILE="$MODPATH/tombstone.pid"
[ -f "$PIDFILE" ] && kill -TERM "$(cat "$PIDFILE" 2>/dev/null)" 2>/dev/null
# 找到并结束本模块 service.sh 守护
for d in /proc/[0-9]*; do
    pid="${d##*/}"
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    if tr -d '\0' < "$d/cmdline" 2>/dev/null | grep -q 'oneui_tombstone'; then
        kill -TERM "$pid" 2>/dev/null
    fi
done
sleep 2
for d in /proc/[0-9]*; do
    pid="${d##*/}"
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    if tr -d '\0' < "$d/cmdline" 2>/dev/null | grep -q 'oneui_tombstone'; then
        kill -KILL "$pid" 2>/dev/null
    fi
done

# 2) 解冻残留冻结组（引擎被强杀时的兜底）
ui_print "- 解冻残留冻结组..."
thaw_groups() {
    local ROOT GROUP pid orig n=0
    for ROOT in /sys/fs/cgroup/freezer /sys/fs/cgroup /dev/freezer; do
        [ -d "$ROOT/oneui_tombstone" ] || continue
        for GROUP in "$ROOT"/oneui_tombstone/pid_*; do
            [ -d "$GROUP" ] || continue
            pid="${GROUP##*pid_}"
            case "$pid" in ''|*[!0-9]*) continue ;; esac
            [ -w "$GROUP/cgroup.freeze" ] && printf '0\n' > "$GROUP/cgroup.freeze" 2>/dev/null
            [ -w "$GROUP/freezer.state" ] && printf 'THAWED\n' > "$GROUP/freezer.state" 2>/dev/null
            # 尽量把进程放回原组
            orig="$MODPATH/.state/orig_$pid"
            if [ -f "$orig" ] && [ -w "$(cat "$orig" 2>/dev/null)/cgroup.procs" ]; then
                printf '%s\n' "$pid" > "$(cat "$orig")/cgroup.procs" 2>/dev/null
            elif [ -w "$ROOT/cgroup.procs" ]; then
                printf '%s\n' "$pid" > "$ROOT/cgroup.procs" 2>/dev/null
            fi
            rmdir "$GROUP" 2>/dev/null
            n=$((n+1))
        done
    done
    [ "$n" -gt 0 ] && ui_print "  - 已解冻 $n 个残留冻结组"
}
thaw_groups

# 3) 恢复唤醒锁 AppOps（息屏后台限制名单）
ui_print "- 恢复唤醒锁权限..."
if [ -f "$CONF" ] && [ -x /system/bin/cmd ]; then
    WKLIST="$(grep -E '^[[:space:]]*wake_lock_packages[[:space:]]*=' "$CONF" 2>/dev/null | head -n1)"
    WKLIST="${WKLIST#*=}"
    for p in $(printf '%s' "$WKLIST" | tr ',' ' '); do
        [ -n "$p" ] || continue
        /system/bin/cmd appops set --user 0 "$p" WAKE_LOCK allow >/dev/null 2>&1
        ui_print "  - 已恢复: $p"
    done
fi

# 4) 清理配置、状态与模块目录
ui_print "- 清理文件..."
rm -rf "$MODPATH/.state" 2>/dev/null

for TARGET in "$CONF" \
    "/data/adb/modules/$MODID" \
    "/data/adb/modules_update/$MODID" \
    "/data/adb/ksu/modules/$MODID" \
    "/data/adb/ksu/modules_update/$MODID" \
    "/data/adb/apatch/modules/$MODID" \
    "/data/adb/apatch/modules_update/$MODID" \
    "$MODPATH"; do
    [ -e "$TARGET" ] || [ -L "$TARGET" ] || continue
    rm -rf "$TARGET" 2>/dev/null
    if [ -e "$TARGET" ] || [ -L "$TARGET" ]; then
        ui_print "! 未能删除: $TARGET"
        FAILED=1
    fi
done

ui_print ""
if [ "$FAILED" -eq 0 ]; then
    ui_print "================================"
    ui_print "   墓碑 One UI 9.0 版 卸载完成"
    ui_print "================================"
else
    ui_print "================================"
    ui_print "   卸载未完全完成，建议重启后复查"
    ui_print "================================"
    exit 1
fi