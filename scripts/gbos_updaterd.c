/*
 * gbos_updaterd.c — Privileged On-Device Self-Updater Daemon for Googlebook OS (ThinkPad X13s)
 *
 * Runs as root via Android init (gbos_x13s_boot.rc), listens on Unix domain socket
 * /dev/socket/gbos_updater, authenticates peer (org.gbos.x13s.updater or root/shell),
 * and orchestrates scripts/gbos_updater_build.sh inside a lightweight Alpine aarch64
 * assembly environment on /data/gbos-updater/.
 */

#define _GNU_SOURCE
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#ifdef __ANDROID__
#include <android/log.h>
#define LOG_TAG "gbos_updaterd"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)
#else
#define LOGI(...) do { fprintf(stderr, "[gbos_updaterd] " __VA_ARGS__); fprintf(stderr, "\n"); } while (0)
#define LOGW(...) LOGI(__VA_ARGS__)
#define LOGE(...) LOGI(__VA_ARGS__)
#endif

#define SOCKET_PATH      "/dev/socket/gbos_updater"
#define UPDATER_ROOT     "/data/gbos-updater"
#define LOG_PATH         "/data/gbos-updater/last-build.log"
#define QUARTZ_PATH      "/data/gbos-updater/quartz-recovery.zip"
#define ROOTFS_DIR       "/data/gbos-updater/rootfs"
#define ROOTFS_TAR_PATH  "/data/gbos-updater/alpine-minirootfs.tar.gz"
#define ROOTFS_MARKER    "/data/gbos-updater/rootfs/.gbos_rootfs_ready"
#define STAGED_MANIFEST  "/data/gbos-updater/staged/manifest.sh"
#define BUILD_INFO_PATH  "/postinstall/gbos-build-info.txt"
#define RESULT_PATH      "/postinstall/gbos-updater-result.txt"
#define PENDING_FLAG     "/postinstall/.gbos_pending_update"
#define TCBLAUNCH_PATH   "/postinstall/tcblaunch.exe"
#define WORKER_SCRIPT    "/dev/.gbos-overlay/gbos_updater_build.sh"
#define LICENSES_FILE    "/dev/.gbos-overlay/LICENSES/THIRD_PARTY_NOTICES.md"
#define WAKELOCK_NAME    "gbos_updater_build"

typedef enum {
    STATE_IDLE = 0,
    STATE_RUNNING,
    STATE_STAGED,
    STATE_ERROR,
} updater_state_t;

static volatile sig_atomic_t g_stop = 0;
static updater_state_t g_state = STATE_IDLE;
static int g_progress = 0;
static char g_stage_msg[256] = "Ready";
static char g_error_msg[256] = "";
static pid_t g_worker_pid = -1;
static int g_worker_pipe_fd = -1;
static int g_log_fd = -1;
static char g_pipe_buf[4096];
static size_t g_pipe_len = 0;

static void handle_signal(int sig) {
    (void)sig;
    g_stop = 1;
}

static const char *state_to_str(updater_state_t st) {
    switch (st) {
        case STATE_IDLE:    return "IDLE";
        case STATE_RUNNING: return "RUNNING";
        case STATE_STAGED:  return "STAGED";
        case STATE_ERROR:   return "ERROR";
    }
    return "IDLE";
}

static void acquire_wakelock(void) {
    int fd = open("/sys/power/wake_lock", O_WRONLY | O_CLOEXEC);
    if (fd >= 0) {
        ssize_t n = write(fd, WAKELOCK_NAME, strlen(WAKELOCK_NAME));
        (void)n;
        close(fd);
    }
}

static void release_wakelock(void) {
    int fd = open("/sys/power/wake_unlock", O_WRONLY | O_CLOEXEC);
    if (fd >= 0) {
        ssize_t n = write(fd, WAKELOCK_NAME, strlen(WAKELOCK_NAME));
        (void)n;
        close(fd);
    }
}

static void ensure_dir(const char *path, mode_t mode) {
    mkdir(path, mode);
    chmod(path, mode);
}

static bool write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t w = write(fd, p, len);
        if (w < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        p += w;
        len -= (size_t)w;
    }
    return true;
}

static void send_str(int fd, const char *s) {
    write_all(fd, s, strlen(s));
}

static void send_kv(int fd, const char *k, const char *v) {
    char line[640];
    int n = snprintf(line, sizeof(line), "%s=%s\n", k, v ? v : "");
    if (n > 0) {
        size_t len = (size_t)n >= sizeof(line) ? sizeof(line) - 1 : (size_t)n;
        write_all(fd, line, len);
    }
}

static bool read_single_line(const char *path, char *out, size_t out_sz) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    ssize_t r = read(fd, out, out_sz - 1);
    close(fd);
    if (r <= 0) return false;
    out[r] = '\0';
    char *nl = strpbrk(out, "\r\n");
    if (nl) *nl = '\0';
    return true;
}

static void read_kv_file_and_forward(int client_fd, const char *path, const char *prefix) {
    FILE *f = fopen(path, "re");
    if (!f) return;
    char line[512];
    while (fgets(line, sizeof(line), f)) {
        char *nl = strpbrk(line, "\r\n");
        if (nl) *nl = '\0';
        if (line[0] == '\0' || line[0] == '#') continue;
        char *eq = strchr(line, '=');
        if (!eq) continue;
        *eq = '\0';
        char key[128];
        if (prefix && prefix[0]) {
            snprintf(key, sizeof(key), "%s%s", prefix, line);
        } else {
            snprintf(key, sizeof(key), "%s", line);
        }
        send_kv(client_fd, key, eq + 1);
    }
    fclose(f);
}

static bool peer_authorized(int client_fd) {
    struct ucred cred;
    socklen_t len = sizeof(cred);
    if (getsockopt(client_fd, SOL_SOCKET, SO_PEERCRED, &cred, &len) != 0) {
        return false;
    }
    if (cred.uid == 0 || cred.uid == 1000 || cred.uid == 2000) {
        return true; /* root, system, adb shell */
    }
    char cmd_path[64];
    char cmdline[256];
    snprintf(cmd_path, sizeof(cmd_path), "/proc/%d/cmdline", (int)cred.pid);
    int fd = open(cmd_path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    ssize_t r = read(fd, cmdline, sizeof(cmdline) - 1);
    close(fd);
    if (r <= 0) return false;
    cmdline[r] = '\0';
    return strcmp(cmdline, "org.gbos.x13s.updater") == 0;
}

static bool is_safe_value(const char *s, bool allow_url) {
    if (!s || !s[0] || strlen(s) > 512) return false;
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        unsigned char c = *p;
        if (isalnum(c) || c == '.' || c == '_' || c == '-' || c == '/') continue;
        if (allow_url && (c == ':' || c == '?' || c == '=' || c == '&' || c == '%' || c == '+')) continue;
        return false;
    }
    return true;
}

static void refresh_staged_state(void) {
    if (g_worker_pid > 0) return;
    struct stat st_flag, st_man;
    if (stat(PENDING_FLAG, &st_flag) == 0 && stat(STAGED_MANIFEST, &st_man) == 0) {
        if (g_state != STATE_ERROR) {
            g_state = STATE_STAGED;
            g_progress = 100;
            snprintf(g_stage_msg, sizeof(g_stage_msg), "Update verified & ready to install on reboot");
        }
    } else if (g_state == STATE_STAGED) {
        g_state = STATE_IDLE;
        g_progress = 0;
        snprintf(g_stage_msg, sizeof(g_stage_msg), "Ready");
    }
}

static void handle_status(int fd) {
    refresh_staged_state();
    char buf[128];

    send_kv(fd, "STATE", state_to_str(g_state));
    snprintf(buf, sizeof(buf), "%d", g_progress);
    send_kv(fd, "PROGRESS", buf);
    send_kv(fd, "STAGE_MSG", g_stage_msg);
    if (g_error_msg[0]) send_kv(fd, "ERROR_MSG", g_error_msg);

    read_kv_file_and_forward(fd, BUILD_INFO_PATH, "CUR_");
    read_kv_file_and_forward(fd, RESULT_PATH, "LAST_");
    read_kv_file_and_forward(fd, STAGED_MANIFEST, "");

    struct stat st;
    send_kv(fd, "PENDING_UPDATE", (stat(PENDING_FLAG, &st) == 0) ? "1" : "0");
    send_kv(fd, "HAS_TCBLAUNCH", (stat(TCBLAUNCH_PATH, &st) == 0) ? "1" : "0");
    send_kv(fd, "HAS_ROOTFS", (stat(ROOTFS_MARKER, &st) == 0) ? "1" : "0");
    if (stat(QUARTZ_PATH, &st) == 0 && st.st_size > 0) {
        send_kv(fd, "CACHED_QUARTZ", "1");
        snprintf(buf, sizeof(buf), "%lld", (long long)st.st_size);
        send_kv(fd, "CACHED_QUARTZ_BYTES", buf);
    } else {
        send_kv(fd, "CACHED_QUARTZ", "0");
        send_kv(fd, "CACHED_QUARTZ_BYTES", "0");
    }

    struct statvfs vfs;
    if (statvfs("/data", &vfs) == 0) {
        unsigned long long free_mib = ((unsigned long long)vfs.f_bavail * (unsigned long long)vfs.f_frsize) / (1024ULL * 1024ULL);
        snprintf(buf, sizeof(buf), "%llu", free_mib);
        send_kv(fd, "DATA_FREE_MIB", buf);
    }

    char val[64];
    if (read_single_line("/sys/class/power_supply/qcom-battmgr-bat/capacity", val, sizeof(val))) {
        send_kv(fd, "BATTERY_PCT", val);
    }
    int ac = 0;
    if (read_single_line("/sys/class/power_supply/qcom-battmgr-ac/online", val, sizeof(val)) && val[0] == '1') ac = 1;
    if (read_single_line("/sys/class/power_supply/qcom-battmgr-usb/online", val, sizeof(val)) && val[0] == '1') ac = 1;
    send_kv(fd, "AC_ONLINE", ac ? "1" : "0");

    send_str(fd, "END\n");
}

static void handle_import_quartz(int fd, const char *src_path) {
    if (g_worker_pid > 0) {
        send_str(fd, "ERR Build is currently running\n");
        return;
    }
    if (!src_path || !src_path[0] || strstr(src_path, "..") != NULL) {
        send_str(fd, "ERR Invalid source path\n");
        return;
    }
    if (strncmp(src_path, "/data/user/", 11) != 0 &&
        strncmp(src_path, "/data/data/", 11) != 0 &&
        strncmp(src_path, "/sdcard/", 8) != 0 &&
        strncmp(src_path, "/storage/", 9) != 0) {
        send_str(fd, "ERR Source path outside allowed user storage\n");
        return;
    }

    int in_fd = open(src_path, O_RDONLY | O_CLOEXEC);
    if (in_fd < 0) {
        char msg[256];
        snprintf(msg, sizeof(msg), "ERR Cannot open %s: %s\n", src_path, strerror(errno));
        send_str(fd, msg);
        return;
    }

    uint8_t magic[4] = {0};
    if (read(in_fd, magic, 4) != 4 || magic[0] != 'P' || magic[1] != 'K' || magic[2] != 0x03 || magic[3] != 0x04) {
        close(in_fd);
        send_str(fd, "ERR Selected file is not a valid ZIP archive\n");
        return;
    }
    lseek(in_fd, 0, SEEK_SET);

    ensure_dir(UPDATER_ROOT, 0755);
    const char *tmp_path = UPDATER_ROOT "/quartz-recovery.zip.part";
    int out_fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (out_fd < 0) {
        close(in_fd);
        send_str(fd, "ERR Cannot create target file on /data/gbos-updater\n");
        return;
    }

    uint8_t *buf = malloc(4 * 1024 * 1024);
    if (!buf) {
        close(in_fd);
        close(out_fd);
        unlink(tmp_path);
        send_str(fd, "ERR Out of memory\n");
        return;
    }

    unsigned long long total = 0;
    bool ok = true;
    for (;;) {
        ssize_t r = read(in_fd, buf, 4 * 1024 * 1024);
        if (r < 0) {
            if (errno == EINTR) continue;
            ok = false;
            break;
        }
        if (r == 0) break;
        if (!write_all(out_fd, buf, (size_t)r)) {
            ok = false;
            break;
        }
        total += (unsigned long long)r;
    }
    free(buf);
    close(in_fd);
    if (ok) fsync(out_fd);
    close(out_fd);

    if (!ok || rename(tmp_path, QUARTZ_PATH) != 0) {
        unlink(tmp_path);
        send_str(fd, "ERR Failed copying quartz recovery zip\n");
        return;
    }

    /* Remove temporary copy inside app private dir to avoid keeping duplicate 3+ GiB zip */
    if (strncmp(src_path, "/data/user/", 11) == 0 || strncmp(src_path, "/data/data/", 11) == 0) {
        unlink(src_path);
    }

    char reply[128];
    snprintf(reply, sizeof(reply), "OK %llu\n", total);
    send_str(fd, reply);
    LOGI("Imported quartz recovery zip (%llu bytes) -> %s", total, QUARTZ_PATH);
}

static void handle_import_rootfs(int fd, const char *src_path) {
    if (g_worker_pid > 0) {
        send_str(fd, "ERR Build is currently running\n");
        return;
    }
    if (!src_path || !src_path[0] || strstr(src_path, "..") != NULL ||
        (strncmp(src_path, "/data/user/", 11) != 0 && strncmp(src_path, "/data/data/", 11) != 0)) {
        send_str(fd, "ERR Invalid rootfs archive source path\n");
        return;
    }
    int in_fd = open(src_path, O_RDONLY | O_CLOEXEC);
    if (in_fd < 0) {
        send_str(fd, "ERR Cannot open rootfs archive\n");
        return;
    }
    uint8_t magic[2] = {0};
    if (read(in_fd, magic, 2) != 2 || magic[0] != 0x1f || magic[1] != 0x8b) {
        close(in_fd);
        send_str(fd, "ERR Rootfs archive is not a valid gzip tarball\n");
        return;
    }
    lseek(in_fd, 0, SEEK_SET);
    ensure_dir(UPDATER_ROOT, 0755);
    const char *tmp_path = ROOTFS_TAR_PATH ".part";
    int out_fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (out_fd < 0) {
        close(in_fd);
        send_str(fd, "ERR Cannot create rootfs archive destination\n");
        return;
    }
    uint8_t buf[65536];
    bool ok = true;
    unsigned long long total = 0;
    for (;;) {
        ssize_t r = read(in_fd, buf, sizeof(buf));
        if (r < 0) { if (errno == EINTR) continue; ok = false; break; }
        if (r == 0) break;
        if (!write_all(out_fd, buf, (size_t)r)) { ok = false; break; }
        total += (unsigned long long)r;
    }
    close(in_fd);
    if (ok) fsync(out_fd);
    close(out_fd);
    if (!ok || rename(tmp_path, ROOTFS_TAR_PATH) != 0) {
        unlink(tmp_path);
        send_str(fd, "ERR Failed importing rootfs archive\n");
        return;
    }
    unlink(src_path);
    char reply[128];
    snprintf(reply, sizeof(reply), "OK %llu\n", total);
    send_str(fd, reply);
    LOGI("Imported Alpine aarch64 minirootfs (%llu bytes) -> %s", total, ROOTFS_TAR_PATH);
}

static void handle_start_update(int fd, char *args) {
    if (g_worker_pid > 0) {
        send_str(fd, "ERR Update build already in progress\n");
        return;
    }

    char mode[16] = "full";
    char tag[128] = "latest";
    char prebuilt_url[512] = "";
    char prebuilt_sha[128] = "";
    char repo_url[512] = "";

    char *saveptr = NULL;
    for (char *tok = strtok_r(args, " \t", &saveptr); tok; tok = strtok_r(NULL, " \t", &saveptr)) {
        if (strncmp(tok, "mode=", 5) == 0) snprintf(mode, sizeof(mode), "%s", tok + 5);
        else if (strncmp(tok, "tag=", 4) == 0) snprintf(tag, sizeof(tag), "%s", tok + 4);
        else if (strncmp(tok, "prebuilt_url=", 13) == 0) snprintf(prebuilt_url, sizeof(prebuilt_url), "%s", tok + 13);
        else if (strncmp(tok, "prebuilt_sha256=", 16) == 0) snprintf(prebuilt_sha, sizeof(prebuilt_sha), "%s", tok + 16);
        else if (strncmp(tok, "repo_url=", 9) == 0) snprintf(repo_url, sizeof(repo_url), "%s", tok + 9);
    }

    if (strcmp(mode, "full") != 0 && strcmp(mode, "fast") != 0) {
        send_str(fd, "ERR Invalid mode (expected full or fast)\n");
        return;
    }
    if (!is_safe_value(tag, false) ||
        !is_safe_value(prebuilt_url, true) || strncmp(prebuilt_url, "https://", 8) != 0 ||
        !is_safe_value(repo_url, true) || strncmp(repo_url, "https://", 8) != 0 ||
        (prebuilt_sha[0] && !is_safe_value(prebuilt_sha, false))) {
        send_str(fd, "ERR Invalid update parameters\n");
        return;
    }

    struct stat st;
    if (stat(QUARTZ_PATH, &st) != 0 || st.st_size < 1024 * 1024) {
        send_str(fd, "ERR Quartz recovery.zip has not been provided yet\n");
        return;
    }
    if (stat(WORKER_SCRIPT, &st) != 0) {
        send_str(fd, "ERR Missing updater worker script (" WORKER_SCRIPT ")\n");
        return;
    }

    ensure_dir(UPDATER_ROOT, 0755);
    int log_fd = open(LOG_PATH, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (log_fd < 0) {
        send_str(fd, "ERR Cannot create build log file\n");
        return;
    }

    int pfd[2];
    if (pipe2(pfd, O_CLOEXEC) != 0) {
        close(log_fd);
        send_str(fd, "ERR pipe2 failed\n");
        return;
    }

    pid_t pid = fork();
    if (pid < 0) {
        close(log_fd);
        close(pfd[0]);
        close(pfd[1]);
        send_str(fd, "ERR fork failed\n");
        return;
    }

    if (pid == 0) {
        setsid();
        dup2(pfd[1], STDOUT_FILENO);
        dup2(pfd[1], STDERR_FILENO);
        close(pfd[0]);
        close(pfd[1]);
        close(log_fd);

        setenv("GBOS_UPDATE_MODE", mode, 1);
        setenv("GBOS_RELEASE_TAG", tag, 1);
        setenv("GBOS_PREBUILT_URL", prebuilt_url, 1);
        setenv("GBOS_PREBUILT_SHA256", prebuilt_sha, 1);
        setenv("GBOS_REPO_URL", repo_url, 1);
        setenv("GBOS_QUARTZ_ZIP", QUARTZ_PATH, 1);
        setenv("PATH", "/system/bin:/system/xbin:/vendor/bin:/bin", 1);

        execl("/system/bin/sh", "sh", WORKER_SCRIPT, (char *)NULL);
        _exit(127);
    }

    close(pfd[1]);
    fcntl(pfd[0], F_SETFL, O_NONBLOCK);
    g_worker_pid = pid;
    g_worker_pipe_fd = pfd[0];
    g_log_fd = log_fd;
    g_pipe_len = 0;
    g_state = STATE_RUNNING;
    g_progress = 2;
    g_error_msg[0] = '\0';
    snprintf(g_stage_msg, sizeof(g_stage_msg), "Starting on-device update build...");
    acquire_wakelock();

    LOGI("Started update worker pid=%d mode=%s tag=%s", (int)pid, mode, tag);
    send_str(fd, "OK\n");
}

static void handle_logs(int fd, const char *arg) {
    off_t offset = 0;
    if (arg && arg[0]) {
        long long parsed = strtoll(arg, NULL, 10);
        if (parsed > 0) offset = (off_t)parsed;
    }
    int lfd = open(LOG_PATH, O_RDONLY | O_CLOEXEC);
    if (lfd < 0) {
        send_str(fd, "OFFSET=0\nEND_LOGS\n");
        return;
    }
    struct stat st;
    off_t file_sz = 0;
    if (fstat(lfd, &st) == 0) file_sz = st.st_size;
    if (offset > file_sz) offset = 0;
    lseek(lfd, offset, SEEK_SET);

    char hdr[64];
    snprintf(hdr, sizeof(hdr), "OFFSET=%lld\n", (long long)file_sz);
    send_str(fd, hdr);

    char buf[4096];
    ssize_t r;
    while ((r = read(lfd, buf, sizeof(buf))) > 0) {
        if (!write_all(fd, buf, (size_t)r)) break;
    }
    close(lfd);
    send_str(fd, "\nEND_LOGS\n");
}

static void handle_licenses(int fd) {
    int lfd = open(LICENSES_FILE, O_RDONLY | O_CLOEXEC);
    if (lfd >= 0) {
        char buf[4096];
        ssize_t r;
        while ((r = read(lfd, buf, sizeof(buf))) > 0) {
            if (!write_all(fd, buf, (size_t)r)) break;
        }
        close(lfd);
    } else {
        send_str(fd,
            "Googlebook OS for ThinkPad X13s — Open-Source Prebuilt Components\n\n"
            "- Linux 6.12 LTS Kernel & DTBs: GNU General Public License v2.0 (GPL-2.0-only)\n"
            "  Corresponding patched kernel source is published alongside each GitHub Release.\n"
            "- Mesa Turnip Vulkan Driver & libdrm: MIT License\n"
            "- googlebook-x13s Native HALs, Tools & GbosUpdater: https://github.com/Inderix/googlebook-x13s\n\n"
            "Proprietary Googlebook OS (quartz) recovery images are NEVER redistributed and\n"
            "are supplied locally by the device owner.\n");
    }
    send_str(fd, "\nEND_LICENSES\n");
}

static void handle_cancel(int fd) {
    if (g_worker_pid > 0) {
        kill(-g_worker_pid, SIGTERM);
        snprintf(g_stage_msg, sizeof(g_stage_msg), "Cancelling build...");
        LOGW("Sent SIGTERM to worker pgid %d", (int)g_worker_pid);
    }
    send_str(fd, "OK\n");
}

static void handle_clear_staged(int fd) {
    if (g_worker_pid > 0) {
        send_str(fd, "ERR Build is currently running\n");
        return;
    }
    unlink(PENDING_FLAG);
    g_state = STATE_IDLE;
    g_progress = 0;
    g_error_msg[0] = '\0';
    snprintf(g_stage_msg, sizeof(g_stage_msg), "Cleared staged update");
    send_str(fd, "OK\n");
}

static void handle_reboot_install(int fd) {
    if (g_worker_pid > 0) {
        send_str(fd, "ERR Build is still running\n");
        return;
    }
    struct stat st;
    if (stat(PENDING_FLAG, &st) != 0 || stat(STAGED_MANIFEST, &st) != 0) {
        send_str(fd, "ERR No verified update is staged\n");
        return;
    }
    send_str(fd, "OK\n");
    close(fd);
    sync();
    LOGI("Rebooting to apply staged Googlebook OS update in Stage-0...");
    if (fork() == 0) {
        execl("/system/bin/setprop", "setprop", "sys.powerctl", "reboot", (char *)NULL);
        _exit(1);
    }
    usleep(500000);
    if (fork() == 0) {
        execl("/system/bin/svc", "svc", "power", "reboot", (char *)NULL);
        _exit(1);
    }
}

static void process_worker_line(const char *line) {
    if (strncmp(line, "@@PROGRESS ", 11) == 0) {
        const char *p = line + 11;
        char *end = NULL;
        long pct = strtol(p, &end, 10);
        if (end && end != p) {
            if (pct < 0) pct = 0;
            if (pct > 100) pct = 100;
            g_progress = (int)pct;
            while (*end == ' ') end++;
            if (*end) {
                snprintf(g_stage_msg, sizeof(g_stage_msg), "%s", end);
            }
        }
    } else if (strncmp(line, "@@ERROR ", 8) == 0) {
        snprintf(g_error_msg, sizeof(g_error_msg), "%s", line + 8);
    }
}

static void drain_worker_pipe(void) {
    if (g_worker_pipe_fd < 0) return;
    char tmp[1024];
    for (;;) {
        ssize_t r = read(g_worker_pipe_fd, tmp, sizeof(tmp));
        if (r > 0) {
            if (g_log_fd >= 0) {
                write_all(g_log_fd, tmp, (size_t)r);
            }
            for (ssize_t i = 0; i < r; i++) {
                char c = tmp[i];
                if (c == '\n' || c == '\r') {
                    g_pipe_buf[g_pipe_len] = '\0';
                    if (g_pipe_len > 0) process_worker_line(g_pipe_buf);
                    g_pipe_len = 0;
                } else if (g_pipe_len + 1 < sizeof(g_pipe_buf)) {
                    g_pipe_buf[g_pipe_len++] = c;
                }
            }
        } else if (r == 0) {
            close(g_worker_pipe_fd);
            g_worker_pipe_fd = -1;
            break;
        } else {
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            if (errno == EINTR) continue;
            close(g_worker_pipe_fd);
            g_worker_pipe_fd = -1;
            break;
        }
    }
}

static void reap_worker_if_done(void) {
    if (g_worker_pid <= 0) return;
    int status = 0;
    pid_t res = waitpid(g_worker_pid, &status, WNOHANG);
    if (res != g_worker_pid) return;

    drain_worker_pipe();
    if (g_worker_pipe_fd >= 0) {
        close(g_worker_pipe_fd);
        g_worker_pipe_fd = -1;
    }
    if (g_log_fd >= 0) {
        fsync(g_log_fd);
        close(g_log_fd);
        g_log_fd = -1;
    }
    release_wakelock();
    g_worker_pid = -1;

    struct stat st;
    if (WIFEXITED(status) && WEXITSTATUS(status) == 0 &&
        stat(PENDING_FLAG, &st) == 0 && stat(STAGED_MANIFEST, &st) == 0) {
        g_state = STATE_STAGED;
        g_progress = 100;
        snprintf(g_stage_msg, sizeof(g_stage_msg), "Update verified & ready to install on reboot");
        LOGI("Worker finished successfully; update is staged for Stage-0.");
    } else {
        g_state = STATE_ERROR;
        if (!g_error_msg[0]) {
            snprintf(g_error_msg, sizeof(g_error_msg),
                     "Build failed (exit=%d). Check build log for details.",
                     WIFEXITED(status) ? WEXITSTATUS(status) : -1);
        }
        snprintf(g_stage_msg, sizeof(g_stage_msg), "%s", g_error_msg);
        LOGE("Worker failed: %s", g_error_msg);
    }
}

static void handle_client(int fd) {
    struct timeval tv = { .tv_sec = 30, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    if (!peer_authorized(fd)) {
        send_str(fd, "ERR Unauthorized peer\n");
        close(fd);
        return;
    }

    char line[2048];
    size_t pos = 0;
    while (pos + 1 < sizeof(line)) {
        char c;
        ssize_t r = read(fd, &c, 1);
        if (r <= 0) break;
        if (c == '\n') break;
        if (c != '\r') line[pos++] = c;
    }
    line[pos] = '\0';

    if (strcmp(line, "STATUS") == 0) {
        handle_status(fd);
    } else if (strncmp(line, "IMPORT_QUARTZ ", 14) == 0) {
        handle_import_quartz(fd, line + 14);
    } else if (strncmp(line, "IMPORT_ROOTFS ", 14) == 0) {
        handle_import_rootfs(fd, line + 14);
    } else if (strncmp(line, "START_UPDATE ", 13) == 0) {
        handle_start_update(fd, line + 13);
    } else if (strcmp(line, "LOGS") == 0) {
        handle_logs(fd, "");
    } else if (strncmp(line, "LOGS ", 5) == 0) {
        handle_logs(fd, line + 5);
    } else if (strcmp(line, "LICENSES") == 0) {
        handle_licenses(fd);
    } else if (strcmp(line, "CANCEL") == 0) {
        handle_cancel(fd);
    } else if (strcmp(line, "CLEAR_STAGED") == 0) {
        handle_clear_staged(fd);
    } else if (strcmp(line, "REBOOT_INSTALL") == 0) {
        handle_reboot_install(fd);
        return;
    } else {
        send_str(fd, "ERR Unknown command\n");
    }
    close(fd);
}

int main(void) {
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, handle_signal);
    signal(SIGINT, handle_signal);

    ensure_dir("/dev/socket", 0755);
    ensure_dir(UPDATER_ROOT, 0755);
    unlink(SOCKET_PATH);

    int srv = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (srv < 0) {
        LOGE("socket() failed: %s", strerror(errno));
        return 1;
    }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", SOCKET_PATH);

    if (bind(srv, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        LOGE("bind(%s) failed: %s", SOCKET_PATH, strerror(errno));
        close(srv);
        return 1;
    }
    chmod(SOCKET_PATH, 0666);

    if (listen(srv, 16) != 0) {
        LOGE("listen() failed: %s", strerror(errno));
        close(srv);
        return 1;
    }

    refresh_staged_state();
    LOGI("Listening on %s (state=%s)", SOCKET_PATH, state_to_str(g_state));

    while (!g_stop) {
        struct pollfd pfds[2];
        int nfds = 1;
        pfds[0].fd = srv;
        pfds[0].events = POLLIN;
        pfds[0].revents = 0;
        if (g_worker_pipe_fd >= 0) {
            pfds[1].fd = g_worker_pipe_fd;
            pfds[1].events = POLLIN | POLLHUP;
            pfds[1].revents = 0;
            nfds = 2;
        }

        int rc = poll(pfds, (nfds_t)nfds, 500);
        if (rc > 0) {
            if (nfds == 2 && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR))) {
                drain_worker_pipe();
            }
            if (pfds[0].revents & POLLIN) {
                int cfd = accept4(srv, NULL, NULL, SOCK_CLOEXEC);
                if (cfd >= 0) {
                    handle_client(cfd);
                }
            }
        }
        reap_worker_if_done();
    }

    if (g_worker_pid > 0) {
        kill(-g_worker_pid, SIGTERM);
    }
    release_wakelock();
    unlink(SOCKET_PATH);
    close(srv);
    return 0;
}
