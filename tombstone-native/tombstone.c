/*
 * oneui_tombstone 原生墓碑引擎（C）
 *
 * 与 engine.sh 等价，但用原生代码替代 shell 的 /proc 轮询与 freezer 操作，
 * 减少每轮 fork/exec，性能与 ZapCore 同级。
 *
 * 编译（Android NDK，arm64）：
 *   aarch64-linux-android24-clang -O2 -s -Wall -o tombstone tombstone.c
 *
 * 依赖：仅 bionic libc，无第三方库。
 * 环境约束：Android 8+ / cgroup v2（v1 兜底兼容）。
 */

#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <stdarg.h>
#include <dirent.h>
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include <errno.h>
#include <time.h>
#include <sys/stat.h>
#include <sys/resource.h>

#define UNUSED(x) (void)(x)

#define PB 512     /* 路径缓冲 */
#define LB 65536   /* 名单/配置行缓冲 */

static char MODDIR[PB];
static char CONF[PB];
static char LOGFILE[PB];
static char PIDFILE[PB];
static char STATE_DIR[PB];

static char FZ_BASE[PB];
static char FZ_ROOT[256];
static int  FZ_MODE = 0;   /* 2 = cgroup v2, 1 = cgroup v1 */

/* 单实例校验：本引擎二进制在 /proc/PID/exe 中的特征串 */
static const char *SELF_MARK = "/oneui_tombstone/tombstone";

typedef struct {
    char whitelist[LB];
    char freeze_whitelist[LB];
    char nice19[LB];
    char deathlist[LB];
    char wakelock[LB];
    int  cached_adj;
    int  bg_adj;
    int  bg_restrict;
    int  screen_off_pause;
    char log_level[16];
} config_t;

static config_t CFG;
static volatile sig_atomic_t g_stop = 0;
static FILE *g_log = NULL;
static int g_debug = 0;

static void on_signal(int sig) { UNUSED(sig); g_stop = 1; }

/* ---------------- 日志 ---------------- */
static void vlog(const char *line) {
    if (!g_log) return;
    char t[32];
    time_t now = time(NULL);
    struct tm tm;
    localtime_r(&now, &tm);
    strftime(t, sizeof t, "%m/%d %H:%M:%S", &tm);
    fprintf(g_log, "[%s] %s\n", t, line);
    fflush(g_log);
}

static void logmsg(const char *fmt, ...) {
    char b[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(b, sizeof b, fmt, ap);
    va_end(ap);
    vlog(b);
}

static void logdbg(const char *fmt, ...) {
    if (!g_debug) return;
    char raw[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(raw, sizeof raw, fmt, ap);
    va_end(ap);
    char b[1080];
    snprintf(b, sizeof b, "[调试] %s", raw);
    vlog(b);
}

/* ---------------- 文件工具 ---------------- */
static int wr_str(const char *path, const char *s) {
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    size_t len = strlen(s);
    ssize_t w = write(fd, s, len);
    close(fd);
    return (w == (ssize_t)len) ? 0 : -1;
}

static int wr_int(const char *path, int v) {
    char b[32];
    snprintf(b, sizeof b, "%d", v);
    return wr_str(path, b);
}

static int rd_file(const char *path, char *buf, size_t n) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t r = read(fd, buf, n - 1);
    close(fd);
    if (r < 0) return -1;
    buf[r] = '\0';
    return 0;
}

static void trim_spaces(char *s) {
    char *p = s;
    while (*p == ' ' || *p == '\t') p++;
    if (p != s) memmove(s, p, strlen(p) + 1);
    size_t len = strlen(s);
    while (len > 0 && (s[len - 1] == ' ' || s[len - 1] == '\t')) s[--len] = '\0';
}

/* ---------------- 名单匹配 ---------------- */
static void strip_proc(char *dst, const char *src) {
    size_t n = strcspn(src, ":");
    if (n > PB - 1) n = PB - 1;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static int in_list(const char *pkg, const char *list) {
    static char tokbuf[LB];
    char base[PB], ebt[PB];
    if (!list || !*list) return 0;
    strip_proc(base, pkg);
    snprintf(tokbuf, sizeof tokbuf, "%s", list);
    char *save = NULL;
    for (char *tok = strtok_r(tokbuf, ",", &save); tok; tok = strtok_r(NULL, ",", &save)) {
        trim_spaces(tok);
        if (!*tok) continue;
        strip_proc(ebt, tok);
        if (strcmp(tok, pkg) == 0 || strcmp(tok, base) == 0 ||
            strcmp(ebt, base) == 0 || strcmp(ebt, pkg) == 0) {
            return 1;
        }
    }
    return 0;
}

/* ---------------- 配置读取 ---------------- */
static void config_reset(void) {
    CFG.whitelist[0] = 0;
    CFG.freeze_whitelist[0] = 0;
    CFG.nice19[0] = 0;
    CFG.deathlist[0] = 0;
    CFG.wakelock[0] = 0;
    CFG.cached_adj = 900;
    CFG.bg_adj = 700;
    CFG.bg_restrict = 1;
    CFG.screen_off_pause = 0;
    snprintf(CFG.log_level, sizeof CFG.log_level, "info");
}

static void config_load(void) {
    config_reset();
    FILE *f = fopen(CONF, "r");
    if (!f) return;
    static char line[LB];
    while (fgets(line, sizeof line, f)) {
        char *eq = strchr(line, '=');
        if (!eq) continue;
        *eq = '\0';
        char key_buf[PB];
        snprintf(key_buf, sizeof key_buf, "%s", line);
        trim_spaces(key_buf);
        if (!key_buf[0] || key_buf[0] == '#') continue;
        char *val = eq + 1;
        trim_spaces(val);
        /* 去掉尾部 \r \n（trim_spaces 已去掉尾空格，这里再去换行） */
        size_t vl = strlen(val);
        while (vl > 0 && (val[vl - 1] == '\n' || val[vl - 1] == '\r')) val[--vl] = '\0';

        if      (strcmp(key_buf, "whitelist") == 0)          snprintf(CFG.whitelist, sizeof CFG.whitelist, "%s", val);
        else if (strcmp(key_buf, "freeze_whitelist") == 0)   snprintf(CFG.freeze_whitelist, sizeof CFG.freeze_whitelist, "%s", val);
        else if (strcmp(key_buf, "nice19") == 0)             snprintf(CFG.nice19, sizeof CFG.nice19, "%s", val);
        else if (strcmp(key_buf, "deathlist") == 0)          snprintf(CFG.deathlist, sizeof CFG.deathlist, "%s", val);
        else if (strcmp(key_buf, "wake_lock_packages") == 0) snprintf(CFG.wakelock, sizeof CFG.wakelock, "%s", val);
        else if (strcmp(key_buf, "cached_min_adj") == 0)     { int n = atoi(val); if (n >= 0) CFG.cached_adj = n; }
        else if (strcmp(key_buf, "background_min_adj") == 0) { int n = atoi(val); if (n >= 0) CFG.bg_adj = n; }
        else if (strcmp(key_buf, "background_restrict") == 0){ CFG.bg_restrict = (strcmp(val, "1") == 0) ? 1 : 0; }
        else if (strcmp(key_buf, "screen_off_pause") == 0)   { CFG.screen_off_pause = (strcmp(val, "1") == 0) ? 1 : 0; }
        else if (strcmp(key_buf, "log_level") == 0)          snprintf(CFG.log_level, sizeof CFG.log_level, "%s", val);
    }
    fclose(f);
    if (CFG.cached_adj < 0) CFG.cached_adj = 900;
    if (CFG.bg_adj < 0) CFG.bg_adj = 700;
    g_debug = (strcmp(CFG.log_level, "debug") == 0 || strcmp(CFG.log_level, "verbose") == 0 ||
               strcmp(CFG.log_level, "detail") == 0 || strcmp(CFG.log_level, "d") == 0);
}

/* ---------------- freezer 探测 ---------------- */
static int freezer_detect(void) {
    const char *roots[] = { "/sys/fs/cgroup/freezer", "/sys/fs/cgroup", "/dev/freezer", NULL };
    char base[PB], p[PB], probe[PB];
    for (int i = 0; roots[i]; i++) {
        if (access(roots[i], W_OK) != 0) continue;
        snprintf(base, sizeof base, "%s/oneui_tombstone", roots[i]);
        if (mkdir(base, 0755) != 0 && errno != EEXIST) continue;

        /* cgroup v2：需要子组带 freezer 控制器（探测确认） */
        snprintf(p, sizeof p, "%s/cgroup.freeze", base);
        if (access(p, F_OK) == 0) {
            snprintf(p, sizeof p, "%s/cgroup.subtree_control", base);
            wr_str(p, "+freezer");
            snprintf(probe, sizeof probe, "%s/.probe", base);
            if (mkdir(probe, 0755) == 0) {
                snprintf(p, sizeof p, "%s/cgroup.freeze", probe);
                if (access(p, F_OK) == 0) {
                    rmdir(probe);
                    snprintf(FZ_BASE, sizeof FZ_BASE, "%s", base);
                    snprintf(FZ_ROOT, sizeof FZ_ROOT, "%s", roots[i]);
                    FZ_MODE = 2;
                    return 0;
                }
                rmdir(probe);
            }
        }

        /* cgroup v1 */
        snprintf(p, sizeof p, "%s/freezer.state", base);
        if (access(p, F_OK) == 0) {
            snprintf(FZ_BASE, sizeof FZ_BASE, "%s", base);
            snprintf(FZ_ROOT, sizeof FZ_ROOT, "%s", roots[i]);
            FZ_MODE = 1;
            return 0;
        }

        rmdir(base);
    }
    return -1;
}

/* ---------------- 进程工具 ---------------- */
static int pid_exe_app(int pid) {
    char path[64], buf[PB];
    snprintf(path, sizeof path, "/proc/%d/exe", pid);
    ssize_t r = readlink(path, buf, sizeof buf - 1);
    if (r < 0) return 0;
    buf[r] = '\0';
    return strstr(buf, "app_process") ? 1 : 0;
}

static int pid_uid(int pid, int *out) {
    char path[64], line[256];
    snprintf(path, sizeof path, "/proc/%d/status", pid);
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    int found = -1;
    while (fgets(line, sizeof line, f)) {
        if (strncmp(line, "Uid:", 4) == 0) {
            char *save = NULL;
            char *tok = strtok_r(line, " \t", &save);
            tok = strtok_r(NULL, " \t", &save);
            if (tok) { *out = atoi(tok); found = 0; }
            break;
        }
    }
    fclose(f);
    return found;
}

static int pid_adj(int pid, int *out) {
    char path[64], buf[64];
    snprintf(path, sizeof path, "/proc/%d/oom_score_adj", pid);
    if (rd_file(path, buf, sizeof buf) != 0) return -1;
    char *end = NULL;
    long v = strtol(buf, &end, 10);
    if (end == buf) return -1;
    *out = (int)v;
    return 0;
}

static int pid_cmdline0(int pid, char *out, size_t n) {
    char path[64], buf[1024];
    snprintf(path, sizeof path, "/proc/%d/cmdline", pid);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t r = read(fd, buf, sizeof buf - 1);
    close(fd);
    if (r <= 0) return -1;
    size_t len = 0;
    while (len < (size_t)r && buf[len] != '\0') len++;
    if (len == 0) return -1;
    if (len >= n) len = n - 1;
    memcpy(out, buf, len);
    out[len] = '\0';
    return 0;
}

static int pid_orig_cgroup(int pid, char *out, size_t n) {
    char path[64], line[1024];
    snprintf(path, sizeof path, "/proc/%d/cgroup", pid);
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    int found = -1;
    while (fgets(line, sizeof line, f)) {
        char *nl = strchr(line, '\n'); if (nl) *nl = '\0';
        const char *d = strstr(line, "::");
        if (!d) continue;
        const char *rel = d + 2;
        if (!*rel) continue;
        if (*rel == '/') snprintf(out, n, "/sys/fs/cgroup%s", rel);
        else             snprintf(out, n, "/sys/fs/cgroup/%s", rel);
        found = 0;
        break;
    }
    fclose(f);
    return found;
}

/* ---------------- 冻结 / 解冻 ---------------- */
static int freeze_pid(int pid) {
    char g[PB];
    snprintf(g, sizeof g, "%s/pid_%d", FZ_BASE, pid);
    struct stat st;
    if (stat(g, &st) == 0) return -1;         /* 已存在，视为已冻结 */
    if (mkdir(g, 0755) != 0) return -1;

    char orig[PB];
    orig[0] = '\0';
    if (FZ_MODE == 2) pid_orig_cgroup(pid, orig, sizeof orig);

    char p[PB + 64];
    snprintf(p, sizeof p, "%s/cgroup.procs", g);
    if (wr_int(p, pid) != 0) { rmdir(g); return -1; }

    int ok = 0;
    if (FZ_MODE == 2) { snprintf(p, sizeof p, "%s/cgroup.freeze", g); ok = (wr_str(p, "1") == 0); }
    else              { snprintf(p, sizeof p, "%s/freezer.state", g);  ok = (wr_str(p, "FROZEN") == 0); }

    if (!ok) {
        if (FZ_MODE == 2) { snprintf(p, sizeof p, "%s/cgroup.freeze", g); wr_str(p, "0"); }
        else              { snprintf(p, sizeof p, "%s/freezer.state", g);  wr_str(p, "THAWED"); }
        if (orig[0]) { snprintf(p, sizeof p, "%s/cgroup.procs", orig); wr_int(p, pid); }
        else         { snprintf(p, sizeof p, "%s/cgroup.procs", FZ_ROOT); wr_int(p, pid); }
        rmdir(g);
        return -1;
    }

    if (orig[0]) {
        mkdir(STATE_DIR, 0755);
        snprintf(p, sizeof p, "%s/orig_%d", STATE_DIR, pid);
        wr_str(p, orig);
    }
    int a = -1;
    pid_adj(pid, &a);
    logdbg("冻结 PID=%d adj=%d", pid, a);
    return 0;
}

static void thaw_pid(int pid) {
    char g[PB], p[PB + 64];
    snprintf(g, sizeof g, "%s/pid_%d", FZ_BASE, pid);
    struct stat st;
    if (stat(g, &st) != 0 || !S_ISDIR(st.st_mode)) return;

    if (FZ_MODE == 2) { snprintf(p, sizeof p, "%s/cgroup.freeze", g); wr_str(p, "0"); }
    else              { snprintf(p, sizeof p, "%s/freezer.state", g);  wr_str(p, "THAWED"); }

    char orig[PB];
    snprintf(p, sizeof p, "%s/orig_%d", STATE_DIR, pid);
    if (rd_file(p, orig, sizeof orig) == 0 && orig[0]) {
        snprintf(p, sizeof p, "%s/cgroup.procs", orig);
        wr_int(p, pid);
    } else if (FZ_ROOT[0]) {
        snprintf(p, sizeof p, "%s/cgroup.procs", FZ_ROOT);
        wr_int(p, pid);
    }
    snprintf(p, sizeof p, "%s/orig_%d", STATE_DIR, pid);
    unlink(p);
    rmdir(g);
    logdbg("解冻 PID=%d", pid);
}

static void thaw_all(void) {
    DIR *d = opendir(FZ_BASE);
    if (!d) return;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (strncmp(e->d_name, "pid_", 4) != 0) continue;
        int pid = atoi(e->d_name + 4);
        if (pid > 0) thaw_pid(pid);
    }
    closedir(d);
}

/* ---------------- 系统状态 ---------------- */
static int screen_awake(void) {
    FILE *f = popen("dumpsys power 2>/dev/null", "r");
    if (!f) return 1;
    char line[512];
    int awake = 1;
    while (fgets(line, sizeof line, f)) {
        if (strstr(line, "mWakefulnessRaw=") || strstr(line, "mWakefulness=")) {
            if (strstr(line, "Awake")) awake = 1;
            else if (strstr(line, "Asleep") || strstr(line, "Dozing") || strstr(line, "Dreaming")) awake = 0;
            break;
        }
    }
    pclose(f);
    return awake;
}

static void force_stop(const char *pkg) {
    char base[PB];
    strip_proc(base, pkg);
    char cmd[PB + 96];
    snprintf(cmd, sizeof cmd, "/system/bin/am force-stop --user 0 %s >/dev/null 2>&1", base);
    system(cmd);
}

static void apply_wakelock(int sleep) {
    if (!CFG.wakelock[0]) return;
    const char *mode = sleep ? "ignore" : "allow";
    static char tokbuf[LB];
    snprintf(tokbuf, sizeof tokbuf, "%s", CFG.wakelock);
    char *save = NULL;
    for (char *tok = strtok_r(tokbuf, ",", &save); tok; tok = strtok_r(NULL, ",", &save)) {
        trim_spaces(tok);
        if (!*tok) continue;
        char cmd[PB + 96];
        snprintf(cmd, sizeof cmd, "/system/bin/cmd appops set --user 0 %s WAKE_LOCK %s >/dev/null 2>&1", tok, mode);
        system(cmd);
    }
    logdbg("唤醒锁策略 %s → %s", sleep ? "sleep" : "awake", mode);
}

/* ---------------- 扫描 ---------------- */
static void scan_and_freeze(int freeze_adj) {
    DIR *d = opendir("/proc");
    if (!d) return;
    struct dirent *e;
    int count = 0;
    while ((e = readdir(d))) {
        const char *nm = e->d_name;
        if (!isdigit((unsigned char)nm[0])) continue;
        int pid = atoi(nm);
        if (pid <= 0 || pid == (int)getpid()) continue;

        char g[PB];
        snprintf(g, sizeof g, "%s/pid_%d", FZ_BASE, pid);
        struct stat st;
        if (stat(g, &st) == 0) continue;   /* 已冻结 */

        if (!pid_exe_app(pid)) continue;

        int uid;
        if (pid_uid(pid, &uid) != 0 || uid < 10000) continue;

        int adj;
        if (pid_adj(pid, &adj) != 0) continue;

        char pkg[PB];
        if (pid_cmdline0(pid, pkg, sizeof pkg) != 0) continue;
        if (!strchr(pkg, '.')) continue;

        if (in_list(pkg, CFG.whitelist)) continue;
        if (in_list(pkg, CFG.freeze_whitelist)) continue;
        if (in_list(pkg, CFG.nice19)) { setpriority(PRIO_PROCESS, pid, 19); continue; }
        if (in_list(pkg, CFG.deathlist)) { if (adj >= 100) force_stop(pkg); continue; }

        if (adj >= freeze_adj) {
            if (freeze_pid(pid) == 0) count++;
            if (count >= 300) break;
        }
    }
    closedir(d);
}

static void reap_frozen(int freeze_adj) {
    DIR *d = opendir(FZ_BASE);
    if (!d) return;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (strncmp(e->d_name, "pid_", 4) != 0) continue;
        int pid = atoi(e->d_name + 4);
        if (pid <= 0) continue;

        char path[64];
        snprintf(path, sizeof path, "/proc/%d", pid);
        struct stat st;
        if (stat(path, &st) != 0) { thaw_pid(pid); continue; }   /* 进程已死 */

        int adj;
        if (pid_adj(pid, &adj) != 0) continue;
        if (adj < freeze_adj) thaw_pid(pid);
    }
    closedir(d);
}

/* ---------------- 主程序 ---------------- */
int main(int argc, char **argv) {
    UNUSED(argc);
    UNUSED(argv);

    /* 解析模块目录：从 self exe 推断，失败用默认 */
    char exe[PB];
    ssize_t r = readlink("/proc/self/exe", exe, sizeof exe - 1);
    if (r > 0) {
        exe[r] = '\0';
        char *slash = strrchr(exe, '/');
        if (slash) { *slash = '\0'; snprintf(MODDIR, sizeof MODDIR, "%s", exe); }
        else snprintf(MODDIR, sizeof MODDIR, "/data/adb/modules/oneui_tombstone");
    } else {
        snprintf(MODDIR, sizeof MODDIR, "/data/adb/modules/oneui_tombstone");
    }

    snprintf(LOGFILE, sizeof LOGFILE, "%s/log/tombstone.log", MODDIR);
    snprintf(PIDFILE, sizeof PIDFILE, "%s/tombstone.pid", MODDIR);
    snprintf(STATE_DIR, sizeof STATE_DIR, "%s/.state", MODDIR);
    snprintf(CONF, sizeof CONF, "/data/adb/oneui_tombstone.conf");
    if (access(CONF, R_OK) != 0) snprintf(CONF, sizeof CONF, "%s/tombstone.conf", MODDIR);

    char dirbuf[PB];
    snprintf(dirbuf, sizeof dirbuf, "%s/log", MODDIR);
    mkdir(dirbuf, 0755);
    mkdir(STATE_DIR, 0755);
    g_log = fopen(LOGFILE, "a");
    config_load();

    /* 单实例：pidfile 存在且其 exe 是本引擎二进制则退出 */
    {
        char buf[64];
        int old = -1;
        if (rd_file(PIDFILE, buf, sizeof buf) == 0) old = atoi(buf);
        if (old > 0) {
            char path[64], eb[PB];
            snprintf(path, sizeof path, "/proc/%d/exe", old);
            ssize_t er = readlink(path, eb, sizeof eb - 1);
            if (er > 0) {
                eb[er] = '\0';
                if (strstr(eb, SELF_MARK)) {
                    logmsg("已有引擎运行（PID=%d），本实例退出", old);
                    if (g_log) { fclose(g_log); g_log = NULL; }
                    return 0;
                }
            }
        }
    }

    wr_int(PIDFILE, (int)getpid());

    if (freezer_detect() != 0) {
        logmsg("[错误] 未找到可用的 freezer cgroup，引擎无法启动");
        if (g_log) { fclose(g_log); g_log = NULL; }
        unlink(PIDFILE);
        return 1;
    }

    logmsg("[启动] 引擎启动（PID=%d，freezer=%s，模式=v%d）", (int)getpid(), FZ_BASE, FZ_MODE);
    logdbg("配置=%s、cached_min_adj=%d、background_min_adj=%d、background_restrict=%d",
           CONF, CFG.cached_adj, CFG.bg_adj, CFG.bg_restrict);

    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_signal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);

    int last_screen = -1;
    for (;;) {
        if (g_stop) break;

        config_load();

        char p[PB], p2[PB];
        snprintf(p, sizeof p, "%s/disable", MODDIR);
        snprintf(p2, sizeof p2, "%s/remove", MODDIR);
        if (access(p, F_OK) == 0 || access(p2, F_OK) == 0 || access(MODDIR, F_OK) != 0) break;

        int awake = screen_awake();
        if (awake != last_screen) {
            last_screen = awake;
            logdbg("屏幕状态:%s", awake ? "awake" : "sleep");
            apply_wakelock(!awake);
        }

        int freeze_adj = CFG.bg_restrict ? CFG.bg_adj : CFG.cached_adj;
        if (CFG.cached_adj < freeze_adj) freeze_adj = CFG.cached_adj;

        if (CFG.screen_off_pause && !awake) {
            thaw_all();
        } else {
            scan_and_freeze(freeze_adj);
            reap_frozen(freeze_adj);
        }

        sleep(4);
    }

    logmsg("[运行] 引擎退出，解冻全部冻结进程");
    thaw_all();
    unlink(PIDFILE);
    if (g_log) { fclose(g_log); g_log = NULL; }
    return 0;
}