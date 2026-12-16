#!/system/bin/sh
# =====================================================================
#  墓碑 One UI 9.0 版 —— 守护脚本
#  等待系统就绪后拉起引擎（优先原生 tombstone 二进制，兜底 shell engine.sh），
#  并在引擎异常退出时自动重启。
# =====================================================================

MODDIR="$(dirname "$(readlink -f "$0" 2>/dev/null || echo "$0")")"
MODID="oneui_tombstone"
BINARY="$MODDIR/tombstone"
ENGINE="$MODDIR/engine.sh"
PIDFILE="$MODDIR/tombstone.pid"
LOGDIR="$MODDIR/log"
LOGFILE="$LOGDIR/tombstone.log"

log_i() { printf '[%s] %s\n' "$(date '+%m/%d %H:%M:%S')" "$*" >> "$LOGFILE" 2>/dev/null; }

module_enabled() { [ -d "$MODDIR" ] && [ ! -e "$MODDIR/disable" ] && [ ! -e "$MODDIR/remove" ]; }
android_ready() {
    [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] || return 1
    case "$(getprop init.svc.bootanim 2>/dev/null)" in ''|stopped) return 0 ;; esac
    return 1
}

# 三星 One UI 9.0 启动更重，放宽稳定窗与总超时
SETTLE=40; TIMEOUT=240
case "$(getprop ro.product.manufacturer 2>/dev/null | tr 'A-Z' 'a-z')" in
    samsung) SETTLE=60; TIMEOUT=300 ;;
esac

waited=0
while ! android_ready; do
    module_enabled || exit 0
    sleep 5
    waited=$((waited+5))
    if [ "$waited" -ge "$TIMEOUT" ]; then break; fi
done

mkdir -p "$LOGDIR" 2>/dev/null

case "$(getprop ro.product.manufacturer 2>/dev/null | tr 'A-Z' 'a-z')" in
    samsung) log_i "[启动] 检测到三星设备（One UI $(getprop ro.build.version.oneui 2>/dev/null)），已启用 One UI 9.0 适配" ;;
esac

sleep "$SETTLE"
module_enabled || exit 0

if [ -x "$BINARY" ]; then
    log_i "[启动] 守护启动（PID=$$，引擎=原生 tombstone）"
else
    log_i "[启动] 守护启动（PID=$$，引擎=shell engine.sh）"
fi
echo -1000 > /proc/self/oom_score_adj 2>/dev/null

engine_alive() {
    local E=""
    E="$(cat "$PIDFILE" 2>/dev/null)"
    case "$E" in ''|*[!0-9]*) return 1 ;; esac
    [ -d "/proc/$E" ] || return 1
    # 原生引擎：核对 /proc/PID/exe 就是本二进制
    if [ -x "$BINARY" ] && [ "$(readlink "/proc/$E/exe" 2>/dev/null)" = "$BINARY" ]; then
        return 0
    fi
    # shell 引擎：核对 cmdline 含 engine.sh（防止 PID 复用误判）
    tr -d '\0' < "/proc/$E/cmdline" 2>/dev/null | grep -q 'engine.sh'
}

run_engine() {
    if [ -x /system/bin/setsid ]; then
        if [ -x "$BINARY" ]; then
            /system/bin/setsid "$BINARY" >> "$LOGFILE" 2>&1 < /dev/null &
        else
            /system/bin/setsid sh "$ENGINE" >> "$LOGFILE" 2>&1 < /dev/null &
        fi
    else
        if [ -x "$BINARY" ]; then
            "$BINARY" >> "$LOGFILE" 2>&1 < /dev/null &
        else
            sh "$ENGINE" >> "$LOGFILE" 2>&1 < /dev/null &
        fi
    fi
}

while :; do
    module_enabled || { log_i "[运行] 模块已停用或移除，守护退出"; exit 0; }

    if engine_alive; then
        sleep 10
        continue
    fi

    log_i "[启动] 拉取引擎"
    run_engine
    sleep 10
done