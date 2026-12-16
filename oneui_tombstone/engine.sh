#!/system/bin/sh
# =====================================================================
#  One UI 墓碑引擎（oneui_tombstone）
#  借鉴 ZenCore 的 per-pid 冻结组模型，纯 shell 实现、无二进制依赖。
#  适配：三星 One UI 9.0 / Android 17 (SDK 37) / cgroup v2 freezer。
# =====================================================================

MODDIR="$(dirname "$(readlink -f "$0" 2>/dev/null || echo "$0")")"
MODID="oneui_tombstone"
CONF="/data/adb/$MODID.conf"
[ -f "$CONF" ] || CONF="$MODDIR/tombstone.conf"
LOGDIR="$MODDIR/log"
LOGFILE="$LOGDIR/tombstone.log"
LOCKFILE="$MODDIR/tombstone.pid"
STATE_DIR="$MODDIR/.state"

SCAN_INTERVAL=4
MAXLOG=131072

# 配置默认值
C_LOG_LEVEL="info"
C_WHITELIST=""; C_FREEZEWHITELIST=""; C_NICE19=""; C_DEATHLIST=""; C_WAKELOCK=""
C_CACHED_ADJ=900; C_BG_ADJ=700; C_BG_RESTRICT=1; C_SCREEN_OFF_PAUSE=0

log_info()  { printf '[%s] %s\n' "$(date '+%m/%d %H:%M:%S')" "$*" >> "$LOGFILE" 2>/dev/null; }
log_debug() { case "$C_LOG_LEVEL" in debug|verbose|detail|d) log_info "[调试] $*" ;; esac; }

# ---------------------------------------------------------------------
# 配置读取（每次扫描都重读，WebUI 改配置无需重启即可生效）
# ---------------------------------------------------------------------
load_conf() {
    C_WHITELIST=""; C_FREEZEWHITELIST=""; C_NICE19=""; C_DEATHLIST=""; C_WAKELOCK=""
    C_CACHED_ADJ=900; C_BG_ADJ=700; C_BG_RESTRICT=1; C_SCREEN_OFF_PAUSE=0; C_LOG_LEVEL="info"
    [ -f "$CONF" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line="$(printf '%s' "$line" | tr -d '\r')"
        case "$line" in ''|'#'*) continue ;; esac
        case "$line" in *=*) ;; *) continue ;; esac
        key="${line%%=*}"; val="${line#*=}"
        case "$key" in
            whitelist)           C_WHITELIST="$val" ;;
            freeze_whitelist)    C_FREEZEWHITELIST="$val" ;;
            nice19)              C_NICE19="$val" ;;
            deathlist)           C_DEATHLIST="$val" ;;
            wake_lock_packages)  C_WAKELOCK="$val" ;;
            cached_min_adj)      C_CACHED_ADJ="$val" ;;
            background_min_adj)  C_BG_ADJ="$val" ;;
            background_restrict) C_BG_RESTRICT="$val" ;;
            screen_off_pause)    C_SCREEN_OFF_PAUSE="$val" ;;
            log_level)           C_LOG_LEVEL="$val" ;;
        esac
    done < "$CONF"
    case "$C_CACHED_ADJ" in ''|*[!0-9]*) C_CACHED_ADJ=900 ;; esac
    case "$C_BG_ADJ"     in ''|*[!0-9]*) C_BG_ADJ=700 ;; esac
    case "$C_BG_RESTRICT" in 1) ;; *) C_BG_RESTRICT=0 ;; esac
    case "$C_SCREEN_OFF_PAUSE" in 1) ;; *) C_SCREEN_OFF_PAUSE=0 ;; esac
    case "$C_LOG_LEVEL" in debug|verbose|detail|d|info|warn|error) ;; *) C_LOG_LEVEL="info" ;; esac
}

# ---------------------------------------------------------------------
# freezer cgroup 探测：优先 cgroup v2，其次 v1
# ---------------------------------------------------------------------
FZ_BASE=""; FZ_MODE=""; FZ_ROOT=""
detect_freezer() {
    FZ_BASE=""; FZ_MODE=""; FZ_ROOT=""
    local r base probe
    for r in /sys/fs/cgroup/freezer /sys/fs/cgroup /dev/freezer; do
        [ -d "$r" ] && [ -w "$r" ] || continue
        base="$r/oneui_tombstone"
        mkdir -p "$base" 2>/dev/null && [ -d "$base" ] || continue
        # cgroup v2：并要求 pid_* 子组确实能带 freezer 控制器
        if [ -f "$base/cgroup.freeze" ]; then
            printf '%s\n' '+freezer' > "$base/cgroup.subtree_control" 2>/dev/null
            probe="$base/.probe"
            if mkdir "$probe" 2>/dev/null && [ -f "$probe/cgroup.freeze" ]; then
                rmdir "$probe" 2>/dev/null
                FZ_BASE="$base"; FZ_MODE="v2"; FZ_ROOT="$r"; return 0
            fi
            rmdir "$probe" 2>/dev/null
        fi
        # cgroup v1
        if [ -f "$base/freezer.state" ]; then
            FZ_BASE="$base"; FZ_MODE="v1"; FZ_ROOT="$r"; return 0
        fi
        rmdir "$base" 2>/dev/null
    done
    return 1
}

# 判定 PID 是否为本模块引擎进程
is_engine_pid() {
    local p="$1"
    case "$p" in ''|*[!0-9]*) return 1 ;; esac
    [ -d "/proc/$p" ] || return 1
    tr -d '\0' < "/proc/$p/cmdline" 2>/dev/null | grep -q 'engine.sh'
}

# ---------------------------------------------------------------------
# 进程工具
# ---------------------------------------------------------------------
z_get_uid() {
    local line=""
    while IFS= read -r line; do
        case "$line" in
            Uid:*) set -- $line; case "$2" in ''|*[!0-9]*) return 1 ;; esac; printf '%s' "$2"; return 0 ;;
        esac
    done < "/proc/$1/status" 2>/dev/null
    return 1
}

z_is_app() {
    local exe=""
    exe="$(readlink "/proc/$1/exe" 2>/dev/null)"
    case "$exe" in
        *app_process*) return 0 ;;
    esac
    return 1
}

z_get_pkg() {
    local arg=""
    IFS= read -r -d '' arg 2>/dev/null < "/proc/$1/cmdline" || return 1
    [ -n "$arg" ] || return 1
    printf '%s' "$arg"
}

# 列表匹配：entry 与 pkg（含去掉 :process 后缀）任一命中即返回 0
z_inlist() {
    local pkg="$1" base="${1%%:*}" list="$2" it itbase
    [ -n "$list" ] || return 1
    for it in $(printf '%s' "$list" | tr ',' ' '); do
        [ -n "$it" ] || continue
        itbase="${it%%:*}"
        if [ "$it" = "$pkg" ] || [ "$it" = "$base" ] || [ "$itbase" = "$base" ] || [ "$itbase" = "$pkg" ]; then
            return 0
        fi
    done
    return 1
}

# v2：记录进程当前 cgroup 目录（冻结前调用，用于解冻还原）
z_orig_path() {
    local pid="$1" line="" rel=""
    while IFS= read -r line; do
        case "$line" in
            *"::"*)
                rel="${line##*::}"
                [ -n "$rel" ] || continue
                case "$rel" in /*) ;; *) rel="/$rel" ;; esac
                printf '/sys/fs/cgroup%s\n' "$rel"
                return 0
                ;;
        esac
    done < "/proc/$pid/cgroup" 2>/dev/null
    return 1
}

# ---------------------------------------------------------------------
# 冻结 / 解冻
# ---------------------------------------------------------------------
z_freeze() {
    local pid="$1" g="$FZ_BASE/pid_$pid" orig=""
    [ -d "$g" ] && return 0
    if [ "$FZ_MODE" = "v2" ]; then
        orig="$(z_orig_path "$pid")"
        case "$orig" in *"/oneui_tombstone/"*) return 1 ;; esac
    fi
    mkdir -p "$g" 2>/dev/null || return 1
    printf '%s\n' "$pid" > "$g/cgroup.procs" 2>/dev/null || { rmdir "$g" 2>/dev/null; return 1; }
    case "$FZ_MODE" in
        v2) printf '1\n'      > "$g/cgroup.freeze"  2>/dev/null || { printf '0\n' > "$g/cgroup.freeze" 2>/dev/null; rmdir "$g" 2>/dev/null; return 1; } ;;
        v1) printf 'FROZEN\n' > "$g/freezer.state"   2>/dev/null || { printf 'THAWED\n' > "$g/freezer.state" 2>/dev/null; rmdir "$g" 2>/dev/null; return 1; } ;;
    esac
    if [ -n "$orig" ]; then
        mkdir -p "$STATE_DIR" 2>/dev/null
        printf '%s\n' "$orig" > "$STATE_DIR/orig_$pid" 2>/dev/null
    fi
    log_debug "冻结 PID=$pid adj=$(cat "/proc/$pid/oom_score_adj" 2>/dev/null)"
    return 0
}

z_thaw() {
    local pid="$1" g="$FZ_BASE/pid_$pid" orig=""
    [ -d "$g" ] || return 0
    case "$FZ_MODE" in
        v2) printf '0\n'      > "$g/cgroup.freeze" 2>/dev/null ;;
        v1) printf 'THAWED\n' > "$g/freezer.state" 2>/dev/null ;;
    esac
    orig="$(cat "$STATE_DIR/orig_$pid" 2>/dev/null)"
    if [ -n "$orig" ] && [ -d "${orig%/cgroup.procs}" ] && [ -w "$orig/cgroup.procs" ]; then
        printf '%s\n' "$pid" > "$orig/cgroup.procs" 2>/dev/null
    elif [ -n "$FZ_ROOT" ] && [ -w "$FZ_ROOT/cgroup.procs" ]; then
        printf '%s\n' "$pid" > "$FZ_ROOT/cgroup.procs" 2>/dev/null
    fi
    rm -f "$STATE_DIR/orig_$pid" 2>/dev/null
    rmdir "$g" 2>/dev/null
    log_debug "解冻 PID=$pid"
}

z_thaw_all() {
    local g pid
    for g in "$FZ_BASE"/pid_*; do
        [ -d "$g" ] || continue
        pid="${g##*pid_}"
        case "$pid" in ''|*[!0-9]*) continue ;; esac
        z_thaw "$pid"
    done
    rm -rf "$STATE_DIR" 2>/dev/null
}

# ---------------------------------------------------------------------
# 系统状态
# ---------------------------------------------------------------------
screen_state() {
    local line=""
    line="$(dumpsys power 2>/dev/null | grep -m1 'mWakefulnessRaw=')"
    [ -z "$line" ] && line="$(dumpsys power 2>/dev/null | grep -m1 'mWakefulness=')"
    case "$line" in
        *"Awake"*) echo "awake" ;;
        *"Asleep"*|*"Dozing"*|*"Dreaming"*) echo "sleep" ;;
        *) echo "awake" ;;
    esac
}

apply_wakelock_policy() {
    local state="$1" p mode
    [ -n "$C_WAKELOCK" ] || return 0
    case "$state" in
        sleep) mode="ignore" ;;
        *)     mode="allow" ;;
    esac
    for p in $(printf '%s' "$C_WAKELOCK" | tr ',' ' '); do
        [ -n "$p" ] || continue
        /system/bin/cmd appops set --user 0 "$p" WAKE_LOCK "$mode" >/dev/null 2>&1
    done
    log_debug "唤醒锁策略 $state → $mode"
}

# ---------------------------------------------------------------------
# 扫描与队列循环
# ---------------------------------------------------------------------
rotate_log() {
    local size=""
    size="$(wc -c < "$LOGFILE" 2>/dev/null)"
    case "$size" in ''|*[!0-9]*) return ;; esac
    if [ "$size" -gt "$MAXLOG" ]; then
        tail -c "$MAXLOG" "$LOGFILE" > "$LOGFILE.tmp" 2>/dev/null && mv -f "$LOGFILE.tmp" "$LOGFILE" 2>/dev/null
    fi
}

FROZEN_COUNT() {
    local n=0 g
    for g in "$FZ_BASE"/pid_*; do [ -d "$g" ] && n=$((n+1)); done
    printf '%s' "$n"
}

scan_and_freeze() {
    local d pid uid adj pkg freeze_adj="$C_CACHED_ADJ" count=0
    [ "$C_BG_RESTRICT" = "1" ] && freeze_adj="$C_BG_ADJ"
    if [ "$C_CACHED_ADJ" -lt "$freeze_adj" ] 2>/dev/null; then freeze_adj="$C_CACHED_ADJ"; fi
    for d in /proc/[0-9]*; do
        pid="${d##*/}"
        case "$pid" in ''|*[!0-9]*) continue ;; esac
        [ "$pid" = "$$" ] && continue
        [ -d "$FZ_BASE/pid_$pid" ] && continue
        z_is_app "$pid" || continue
        uid="$(z_get_uid "$pid")" || continue
        [ "$uid" -ge 10000 ] 2>/dev/null || continue
        adj="$(cat "/proc/$pid/oom_score_adj" 2>/dev/null)" || continue
        case "$adj" in ''|*[!0-9]*) continue ;; esac
        pkg="$(z_get_pkg "$pid")" || continue
        case "$pkg" in *.*) ;; *) continue ;; esac

        z_inlist "$pkg" "$C_WHITELIST"        && continue
        z_inlist "$pkg" "$C_FREEZEWHITELIST"  && continue

        if z_inlist "$pkg" "$C_NICE19"; then
            renice 19 "$pid" >/dev/null 2>&1 || renice -n 19 -p "$pid" >/dev/null 2>&1
            continue
        fi

        if z_inlist "$pkg" "$C_DEATHLIST"; then
            if [ "$adj" -ge 100 ] 2>/dev/null; then
                /system/bin/am force-stop --user 0 "${pkg%%:*}" >/dev/null 2>&1
            fi
            continue
        fi

        [ "$adj" -ge "$freeze_adj" ] 2>/dev/null || continue
        z_freeze "$pid" && count=$((count+1))
        if [ "$count" -ge 300 ]; then
            log_debug "本轮冻结已达上限(300)，跳过其余"
            break
        fi
    done
}

z_reap() {
    local g pid adj freeze_adj="$C_CACHED_ADJ"
    [ "$C_BG_RESTRICT" = "1" ] && freeze_adj="$C_BG_ADJ"
    if [ "$C_CACHED_ADJ" -lt "$freeze_adj" ] 2>/dev/null; then freeze_adj="$C_CACHED_ADJ"; fi
    for g in "$FZ_BASE"/pid_*; do
        [ -d "$g" ] || continue
        pid="${g##*pid_}"
        case "$pid" in ''|*[!0-9]*) continue ;; esac
        if [ ! -d "/proc/$pid" ]; then
            rmdir "$g" 2>/dev/null
            rm -f "$STATE_DIR/orig_$pid" 2>/dev/null
            continue
        fi
        adj="$(cat "/proc/$pid/oom_score_adj" 2>/dev/null)"
        case "$adj" in ''|*[!0-9]*) continue ;; esac
        # 回到前台/被系统提升（adj 低于冻结阈值）→ 解冻
        if [ "$adj" -lt "$freeze_adj" ] 2>/dev/null; then
            z_thaw "$pid"
        fi
    done
}

cleanup() {
    log_info "[运行] 引擎退出，解冻全部冻结进程"
    z_thaw_all
    rm -f "$LOCKFILE" 2>/dev/null
    exit 0
}

# ---------------------------------------------------------------------
# 主循环
# ---------------------------------------------------------------------
main() {
    mkdir -p "$LOGDIR" "$STATE_DIR" 2>/dev/null
    exec 2>>"$LOGFILE"
    load_conf

    # 单实例：已有引擎在跑则退出
    if [ -f "$LOCKFILE" ]; then
        OLD="$(cat "$LOCKFILE" 2>/dev/null)"
        if is_engine_pid "$OLD"; then
            log_info "[启动] 已有引擎运行（PID=$OLD），本实例退出"
            exit 0
        fi
    fi

    detect_freezer || {
        log_info "[错误] 未找到可用的 freezer cgroup（/sys/fs/cgroup/freezer 等），引擎无法启动"
        exit 1
    }
    printf '%s\n' "$$" > "$LOCKFILE" 2>/dev/null
    log_info "[启动] 引擎启动（PID=$$，freezer=$FZ_BASE，模式=$FZ_MODE）"
    case "$C_LOG_LEVEL" in debug|verbose|detail|d) log_info "[调试] 配置=$CONF、cached_min_adj=$C_CACHED_ADJ、background_min_adj=$C_BG_ADJ、background_restrict=$C_BG_RESTRICT" ;; esac

    trap cleanup TERM INT

    LAST_SCREEN=""
    while :; do
        load_conf
        # 模块停用/移除 → 退出
        if [ ! -d "$MODDIR" ] || [ -e "$MODDIR/disable" ] || [ -e "$MODDIR/remove" ]; then
            cleanup
        fi

        cur="$(screen_state)"
        if [ "$cur" != "$LAST_SCREEN" ]; then
            LAST_SCREEN="$cur"
            log_debug "[运行] 屏幕状态: $cur"
            apply_wakelock_policy "$cur"
        fi

        if [ "$C_SCREEN_OFF_PAUSE" = "1" ] && [ "$cur" = "sleep" ]; then
            z_thaw_all
        else
            scan_and_freeze
            z_reap
        fi

        rotate_log
        sleep "$SCAN_INTERVAL"
    done
}

main "$@"