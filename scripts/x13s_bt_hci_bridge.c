/*
 * x13s_bt_hci_bridge.c
 *
 * Mainline Linux HCI_CHANNEL_USER (hci0) <-> H4 PTY bridge for Android's
 * AOSP IBluetoothHci/default service (android.hardware.bluetooth-service.cuttlefish).
 *
 * ThinkPad X13s (sc8280xp / WCN6855) initializes Bluetooth via mainline Linux's
 * hci_uart + btqca drivers (downloading qca/hpbtfw21.tlv + qca/hpnv21.b8c and
 * registering hci0). This bridge takes exclusive HCI_CHANNEL_USER control of hci0,
 * opens a raw PTY pair, spawns android.hardware.bluetooth-service.cuttlefish
 * with --serial <slave_pts>, and pumps complete H4 HCI packets bidirectionally.
 */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

#ifdef __ANDROID__
#include <android/log.h>
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, "x13s_bt_bridge", __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, "x13s_bt_bridge", __VA_ARGS__)
#else
#define LOGI(...) do { fprintf(stderr, "[x13s_bt_bridge] " __VA_ARGS__); fprintf(stderr, "\n"); } while (0)
#define LOGE(...) do { fprintf(stderr, "[x13s_bt_bridge] ERR: " __VA_ARGS__); fprintf(stderr, "\n"); } while (0)
#endif

/* Linux Bluetooth HCI definitions (self-contained so NDK needs no bluez headers) */
#ifndef AF_BLUETOOTH
#define AF_BLUETOOTH 31
#endif
#define BTPROTO_HCI 1
#define HCI_CHANNEL_USER 1
#define HCIDEVDOWN _IOW('H', 202, int)

struct sockaddr_hci {
    sa_family_t hci_family;
    unsigned short hci_dev;
    unsigned short hci_channel;
};

#define HCI_COMMAND_PKT 0x01
#define HCI_ACLDATA_PKT 0x02
#define HCI_SCODATA_PKT 0x03
#define HCI_EVENT_PKT   0x04
#define HCI_ISODATA_PKT 0x05

#define MAX_HCI_PKT (65536 + 16)
#define CF_BT_BIN "/dev/.gbos-overlay/bluetooth-service-cf"

static volatile sig_atomic_t g_stop = 0;
static pid_t g_child = -1;

static void handle_sig(int sig) {
    (void)sig;
    g_stop = 1;
    if (g_child > 0) {
        kill(g_child, SIGTERM);
    }
}

static int set_raw_tty(int fd) {
    struct termios t;
    if (tcgetattr(fd, &t) < 0)
        return -1;
    cfmakeraw(&t);
    t.c_cflag |= (CLOCAL | CREAD);
    t.c_cc[VMIN] = 1;
    t.c_cc[VTIME] = 0;
    return tcsetattr(fd, TCSANOW, &t);
}

static int write_all(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                struct pollfd pfd = { .fd = fd, .events = POLLOUT };
                poll(&pfd, 1, 1000);
                continue;
            }
            return -1;
        }
        off += (size_t)n;
    }
    return 0;
}

static int open_hci_user_channel(unsigned short dev_id) {
    int ctrl_fd = socket(AF_BLUETOOTH, SOCK_RAW | SOCK_CLOEXEC, BTPROTO_HCI);
    if (ctrl_fd < 0) {
        LOGE("socket(AF_BLUETOOTH) failed: %s", strerror(errno));
        return -1;
    }

    int hci_fd = -1;
    for (int attempt = 0; attempt < 60 && !g_stop; attempt++) {
        /* Ensure hci0 is DOWN before binding HCI_CHANNEL_USER */
        if (ioctl(ctrl_fd, HCIDEVDOWN, (unsigned long)dev_id) < 0 &&
            errno != EALREADY && errno != ENODEV) {
            LOGI("HCIDEVDOWN(hci%u) attempt %d: %s", dev_id, attempt, strerror(errno));
        }

        hci_fd = socket(AF_BLUETOOTH, SOCK_RAW | SOCK_CLOEXEC, BTPROTO_HCI);
        if (hci_fd < 0) {
            LOGE("socket(HCI_CHANNEL_USER) failed: %s", strerror(errno));
            break;
        }

        struct sockaddr_hci addr;
        memset(&addr, 0, sizeof(addr));
        addr.hci_family = AF_BLUETOOTH;
        addr.hci_dev = dev_id;
        addr.hci_channel = HCI_CHANNEL_USER;

        if (bind(hci_fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
            LOGI("Bound HCI_CHANNEL_USER on hci%u (attempt %d)", dev_id, attempt + 1);
            close(ctrl_fd);
            return hci_fd;
        }

        int err = errno;
        close(hci_fd);
        hci_fd = -1;
        if (attempt == 0 || (attempt % 10) == 9) {
            LOGI("Waiting for hci%u HCI_CHANNEL_USER bind (attempt %d): %s",
                 dev_id, attempt + 1, strerror(err));
        }
        usleep(250000);
    }

    close(ctrl_fd);
    return -1;
}

/* Returns expected total H4 packet length, 0 if more header bytes needed, -1 on invalid type */
static ssize_t h4_expected_len(const uint8_t *buf, size_t have) {
    if (have < 1)
        return 0;
    switch (buf[0]) {
    case HCI_COMMAND_PKT:
        if (have < 4) return 0;
        return 4 + (ssize_t)buf[3];
    case HCI_ACLDATA_PKT:
        if (have < 5) return 0;
        return 5 + (ssize_t)((uint16_t)buf[3] | ((uint16_t)buf[4] << 8));
    case HCI_SCODATA_PKT:
        if (have < 4) return 0;
        return 4 + (ssize_t)buf[3];
    case HCI_EVENT_PKT:
        if (have < 3) return 0;
        return 3 + (ssize_t)buf[2];
    case HCI_ISODATA_PKT:
        if (have < 5) return 0;
        return 5 + (ssize_t)(((uint16_t)buf[3] | ((uint16_t)buf[4] << 8)) & 0x3fff);
    default:
        return -1;
    }
}

int main(int argc, char **argv) {
    (void)argc;
    (void)argv;

    signal(SIGTERM, handle_sig);
    signal(SIGINT, handle_sig);
    signal(SIGPIPE, SIG_IGN);

    LOGI("Starting ThinkPad X13s Linux HCI <-> Android Bluetooth AIDL bridge");

    int hci_fd = open_hci_user_channel(0);
    if (hci_fd < 0) {
        LOGE("Failed to bind HCI_CHANNEL_USER on hci0; exiting");
        return 1;
    }

    int master_fd = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (master_fd < 0) {
        LOGE("posix_openpt failed: %s", strerror(errno));
        close(hci_fd);
        return 1;
    }
    if (grantpt(master_fd) < 0 || unlockpt(master_fd) < 0) {
        LOGE("grantpt/unlockpt failed: %s", strerror(errno));
        close(master_fd);
        close(hci_fd);
        return 1;
    }

    char slave_name[128];
    if (ptsname_r(master_fd, slave_name, sizeof(slave_name)) != 0) {
        LOGE("ptsname_r failed: %s", strerror(errno));
        close(master_fd);
        close(hci_fd);
        return 1;
    }

    chmod(slave_name, 0660);
    set_raw_tty(master_fd);

    /* Hold a keepalive fd on the slave PTY so toggle off/on never causes master POLLHUP */
    int slave_keepalive_fd = open(slave_name, O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (slave_keepalive_fd >= 0) {
        set_raw_tty(slave_keepalive_fd);
    }

    LOGI("Allocated raw H4 PTY %s -> spawning %s", slave_name, CF_BT_BIN);

    pid_t pid = fork();
    if (pid < 0) {
        LOGE("fork failed: %s", strerror(errno));
        close(master_fd);
        close(hci_fd);
        return 1;
    }
    if (pid == 0) {
        char *child_argv[] = {
            (char *)"android.hardware.bluetooth-service.cuttlefish",
            (char *)"--serial",
            slave_name,
            NULL
        };
        execv(CF_BT_BIN, child_argv);
        LOGE("execv(%s) failed: %s", CF_BT_BIN, strerror(errno));
        _exit(127);
    }
    g_child = pid;

    static uint8_t hci_rx[MAX_HCI_PKT];
    static uint8_t pty_rx[MAX_HCI_PKT];
    size_t pty_len = 0;
    uint32_t tx_pkts = 0, rx_pkts = 0;

    while (!g_stop) {
        int status = 0;
        if (waitpid(g_child, &status, WNOHANG) == g_child) {
            LOGE("bluetooth-service-cf exited (status=0x%x); exiting bridge for init restart", status);
            break;
        }

        struct pollfd pfds[2];
        pfds[0].fd = hci_fd;
        pfds[0].events = POLLIN;
        pfds[1].fd = master_fd;
        pfds[1].events = POLLIN;

        int ret = poll(pfds, 2, 1000);
        if (ret < 0) {
            if (errno == EINTR)
                continue;
            LOGE("poll error: %s", strerror(errno));
            break;
        }
        if (ret == 0)
            continue;

        /* 1. Controller (hci0) -> Android BT HAL (PTY) */
        if (pfds[0].revents & POLLIN) {
            ssize_t n = read(hci_fd, hci_rx, sizeof(hci_rx));
            if (n > 0) {
                if (rx_pkts < 8) {
                    LOGI("HCI<-ctrl pkt #%u type=0x%02x len=%zd b1=0x%02x b2=0x%02x",
                         rx_pkts + 1, hci_rx[0], n,
                         n > 1 ? hci_rx[1] : 0, n > 2 ? hci_rx[2] : 0);
                }
                rx_pkts++;
                if (write_all(master_fd, hci_rx, (size_t)n) < 0) {
                    LOGE("write(pty) failed: %s", strerror(errno));
                    break;
                }
            } else if (n < 0 && errno != EINTR && errno != EAGAIN) {
                LOGE("read(hci0) failed: %s", strerror(errno));
                break;
            }
        }
        if (pfds[0].revents & (POLLERR | POLLHUP | POLLNVAL)) {
            LOGE("hci0 socket hangup/error (revents=0x%x)", pfds[0].revents);
            break;
        }

        /* 2. Android BT HAL (PTY) -> Controller (hci0), H4 packet framed */
        if (pfds[1].revents & POLLIN) {
            if (pty_len >= sizeof(pty_rx)) {
                LOGE("PTY H4 buffer overflow, resetting");
                pty_len = 0;
            }
            ssize_t n = read(master_fd, pty_rx + pty_len, sizeof(pty_rx) - pty_len);
            if (n > 0) {
                pty_len += (size_t)n;
                size_t pos = 0;
                while (pos < pty_len) {
                    ssize_t need = h4_expected_len(pty_rx + pos, pty_len - pos);
                    if (need < 0) {
                        LOGE("Invalid H4 packet type 0x%02x, skipping byte", pty_rx[pos]);
                        pos++;
                        continue;
                    }
                    if (need == 0 || (size_t)need > (pty_len - pos)) {
                        break; /* wait for rest of packet */
                    }
                    if (tx_pkts < 8) {
                        LOGI("HCI->ctrl pkt #%u type=0x%02x len=%zd b1=0x%02x b2=0x%02x",
                             tx_pkts + 1, pty_rx[pos], need,
                             need > 1 ? pty_rx[pos + 1] : 0,
                             need > 2 ? pty_rx[pos + 2] : 0);
                    }
                    tx_pkts++;
                    if (write_all(hci_fd, pty_rx + pos, (size_t)need) < 0) {
                        LOGE("write(hci0) failed (type=0x%02x len=%zd): %s",
                             pty_rx[pos], need, strerror(errno));
                        g_stop = 1;
                        break;
                    }
                    pos += (size_t)need;
                }
                if (pos > 0) {
                    memmove(pty_rx, pty_rx + pos, pty_len - pos);
                    pty_len -= pos;
                }
            } else if (n < 0 && errno != EINTR && errno != EAGAIN && errno != EIO) {
                LOGE("read(pty) failed: %s", strerror(errno));
                break;
            }
        }
    }

    if (g_child > 0) {
        kill(g_child, SIGTERM);
        waitpid(g_child, NULL, 0);
    }
    if (slave_keepalive_fd >= 0) close(slave_keepalive_fd);
    close(master_fd);
    close(hci_fd);
    return 0;
}
