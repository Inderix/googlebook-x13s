/*
 * ThinkPad X13s (sc8280xp / OV5675 + qcom-camss) Userspace Soft-ISP Daemon
 *
 * Bridges the ThinkPad X13s raw MIPI CSI-2 camera pipeline (qcom-camss + ov5675
 * RAW10 SGRBG10P via Linux Media Controller) to the x13s_vcam virtual V4L2
 * MJPEG device consumed by Android's External Camera Provider HAL.
 *
 * Design:
 *   - Sleeps via poll() on /dev/x13s_vcam_feed with 0% CPU and sensor powered
 *     down whenever no camera client is streaming.
 *   - On STREAMON, turns on the white camera privacy LED, dynamically walks
 *     the qcom-camss /dev/media* graph (ov5675 -> csiphy -> csid -> vfe_rdi
 *     -> video), configures 1296x972@30fps SGRBG10_1X10 / SGRBG10P, captures
 *     RAW10 frames, runs black-level subtraction + bilinear GRBG demosaic +
 *     Gray-World AWB + AE/AGC + sRGB gamma LUT + baseline YCbCr 4:2:0 JPEG
 *     encoding, and feeds frames to /dev/x13s_vcam_feed.
 *   - On STREAMOFF, cleanly stops CAMSS, powers down OV5675, and turns off
 *     the camera privacy LED.
 */

#include <algorithm>
#include <array>
#include <cerrno>
#include <cmath>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <linux/media.h>
#include <linux/v4l2-mediabus.h>
#include <linux/v4l2-subdev.h>
#include <linux/videodev2.h>
#include <poll.h>
#include <signal.h>
#include <string>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

#ifdef __ANDROID__
#include <android/log.h>
#endif

#ifndef MEDIA_BUS_FMT_SGRBG10_1X10
#define MEDIA_BUS_FMT_SGRBG10_1X10 0x300a
#endif
#ifndef V4L2_PIX_FMT_SGRBG10P
#define V4L2_PIX_FMT_SGRBG10P v4l2_fourcc('p', 'G', 'A', 'A')
#endif
#ifndef V4L2_PIX_FMT_SGRBG10
#define V4L2_PIX_FMT_SGRBG10 v4l2_fourcc('B', 'A', '1', '0')
#endif

namespace {

constexpr const char* kFeedDev = "/dev/x13s_vcam_feed";
constexpr const char* kCamLedPath = "/sys/class/leds/white:camera-indicator/brightness";
constexpr const char* kLogFilePath = "/dev/.gbos-overlay/cam-isp.log";

constexpr uint32_t kSensorW = 1296;
constexpr uint32_t kSensorH = 972;
constexpr uint32_t kBlackLevel10 = 64;
constexpr int kNumCamssBufs = 4;

struct x13s_vcam_state {
    uint32_t streaming;
    uint32_t width;
    uint32_t height;
    uint32_t state_seq;
};

#define X13S_VCAM_IOC_MAGIC 'X'
#define X13S_VCAM_IOC_GET_STATE _IOR(X13S_VCAM_IOC_MAGIC, 1, struct x13s_vcam_state)

volatile sig_atomic_t g_stop = 0;

void handle_signal(int) {
    g_stop = 1;
}

void log_msg(int prio, const char* fmt, ...) {
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);

#ifdef __ANDROID__
    __android_log_write(prio, "x13s_cam_isp", buf);
#else
    (void)prio;
    fprintf(stderr, "[x13s_cam_isp] %s\n", buf);
#endif
    FILE* f = fopen(kLogFilePath, "a");
    if (f) {
        fprintf(f, "%s\n", buf);
        fclose(f);
    }
}

#ifdef __ANDROID__
#define LOGI(...) log_msg(ANDROID_LOG_INFO, __VA_ARGS__)
#define LOGW(...) log_msg(ANDROID_LOG_WARN, __VA_ARGS__)
#define LOGE(...) log_msg(ANDROID_LOG_ERROR, __VA_ARGS__)
#else
#define LOGI(...) log_msg(4, __VA_ARGS__)
#define LOGW(...) log_msg(5, __VA_ARGS__)
#define LOGE(...) log_msg(6, __VA_ARGS__)
#endif

int xioctl(int fd, unsigned long req, void* arg) {
    int r;
    do {
        r = ioctl(fd, req, arg);
    } while (r == -1 && errno == EINTR);
    return r;
}

void set_camera_led(bool on) {
    int fd = open(kCamLedPath, O_WRONLY);
    if (fd >= 0) {
        const char* val = on ? "1\n" : "0\n";
        (void)write(fd, val, 2);
        close(fd);
    }
}

std::string resolve_char_devnode(uint32_t major_num, uint32_t minor_num) {
    char syspath[128];
    snprintf(syspath, sizeof(syspath), "/sys/dev/char/%u:%u/uevent", major_num, minor_num);
    FILE* f = fopen(syspath, "r");
    if (!f) return "";
    char line[256];
    std::string devname;
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, "DEVNAME=", 8) == 0) {
            char* nl = strchr(line + 8, '\n');
            if (nl) *nl = '\0';
            devname = std::string("/dev/") + (line + 8);
            break;
        }
    }
    fclose(f);
    return devname;
}

/* =========================================================================
 * Self-contained Baseline YCbCr 4:2:0 JPEG Encoder (ITU-T T.81 / Annex K)
 * ========================================================================= */
class FastJpegEncoder {
public:
    FastJpegEncoder() { init_tables(); }

    void encode_yuv420(const uint8_t* y_plane, const uint8_t* cb_plane, const uint8_t* cr_plane,
                       int w, int h, std::vector<uint8_t>& out) {
        out.clear();
        out.reserve(static_cast<size_t>(w) * static_cast<size_t>(h) / 4 + 4096);

        write_headers(w, h, out);

        bit_buf_ = 0;
        bit_cnt_ = 0;
        int dc_y = 0, dc_cb = 0, dc_cr = 0;

        int cw = w / 2;
        int ch = h / 2;

        float block[64];
        int qblk[64];

        for (int my = 0; my < h; my += 16) {
            for (int mx = 0; mx < w; mx += 16) {
                // 4 Luma 8x8 blocks (2x2)
                for (int by = 0; by < 2; ++by) {
                    for (int bx = 0; bx < 2; ++bx) {
                        int x0 = mx + bx * 8;
                        int y0 = my + by * 8;
                        for (int r = 0; r < 8; ++r) {
                            int yy = std::min(y0 + r, h - 1);
                            const uint8_t* row = y_plane + yy * w;
                            for (int c = 0; c < 8; ++c) {
                                int xx = std::min(x0 + c, w - 1);
                                block[r * 8 + c] = static_cast<float>(row[xx]) - 128.0f;
                            }
                        }
                        fdct_quant(block, q_lum_inv_, qblk);
                        encode_block(qblk, dc_y, huff_dc_lum_, huff_ac_lum_, out);
                    }
                }
                // Cb 8x8 block
                int cx0 = mx / 2;
                int cy0 = my / 2;
                for (int r = 0; r < 8; ++r) {
                    int yy = std::min(cy0 + r, ch - 1);
                    const uint8_t* row = cb_plane + yy * cw;
                    for (int c = 0; c < 8; ++c) {
                        int xx = std::min(cx0 + c, cw - 1);
                        block[r * 8 + c] = static_cast<float>(row[xx]) - 128.0f;
                    }
                }
                fdct_quant(block, q_chr_inv_, qblk);
                encode_block(qblk, dc_cb, huff_dc_chr_, huff_ac_chr_, out);

                // Cr 8x8 block
                for (int r = 0; r < 8; ++r) {
                    int yy = std::min(cy0 + r, ch - 1);
                    const uint8_t* row = cr_plane + yy * cw;
                    for (int c = 0; c < 8; ++c) {
                        int xx = std::min(cx0 + c, cw - 1);
                        block[r * 8 + c] = static_cast<float>(row[xx]) - 128.0f;
                    }
                }
                fdct_quant(block, q_chr_inv_, qblk);
                encode_block(qblk, dc_cr, huff_dc_chr_, huff_ac_chr_, out);
            }
        }

        flush_bits(out);
        out.push_back(0xFF);
        out.push_back(0xD9);  // EOI
    }

private:
    struct HuffCode {
        uint16_t code;
        uint8_t len;
    };

    static constexpr uint8_t kZigZag[64] = {
         0,  1,  8, 16,  9,  2,  3, 10,
        17, 24, 32, 25, 18, 11,  4,  5,
        12, 19, 26, 33, 40, 48, 41, 34,
        27, 20, 13,  6,  7, 14, 21, 28,
        35, 42, 49, 56, 57, 50, 43, 36,
        29, 22, 15, 23, 30, 37, 44, 51,
        58, 59, 52, 45, 38, 31, 39, 46,
        53, 60, 61, 54, 47, 55, 62, 63,
    };

    // Standard ITU-T T.81 Annex K quantization tables scaled for ~Q80
    static constexpr uint8_t kBaseLumQ[64] = {
        16, 11, 10, 16, 24,  40,  51,  61,
        12, 12, 14, 19, 26,  58,  60,  55,
        14, 13, 16, 24, 40,  57,  69,  56,
        14, 17, 22, 29, 51,  87,  80,  62,
        18, 22, 37, 56, 68, 109, 103,  77,
        24, 35, 55, 64, 81, 104, 113,  92,
        49, 64, 78, 87,103, 121, 120, 101,
        72, 92, 95, 98,112, 100, 103,  99,
    };

    static constexpr uint8_t kBaseChrQ[64] = {
        17, 18, 24, 47, 99, 99, 99, 99,
        18, 21, 26, 66, 99, 99, 99, 99,
        24, 26, 56, 99, 99, 99, 99, 99,
        47, 66, 99, 99, 99, 99, 99, 99,
        99, 99, 99, 99, 99, 99, 99, 99,
        99, 99, 99, 99, 99, 99, 99, 99,
        99, 99, 99, 99, 99, 99, 99, 99,
        99, 99, 99, 99, 99, 99, 99, 99,
    };

    // Standard ITU-T T.81 Annex K Huffman tables
    static constexpr uint8_t kDcLumBits[16] = {0,1,5,1,1,1,1,1,1,0,0,0,0,0,0,0};
    static constexpr uint8_t kDcLumVals[12] = {0,1,2,3,4,5,6,7,8,9,10,11};

    static constexpr uint8_t kDcChrBits[16] = {0,3,1,1,1,1,1,1,1,1,1,0,0,0,0,0};
    static constexpr uint8_t kDcChrVals[12] = {0,1,2,3,4,5,6,7,8,9,10,11};

    static constexpr uint8_t kAcLumBits[16] = {0,2,1,3,3,2,4,3,5,5,4,4,0,0,1,0x7d};
    static constexpr uint8_t kAcLumVals[162] = {
        0x01,0x02,0x03,0x00,0x04,0x11,0x05,0x12,0x21,0x31,0x41,0x06,0x13,0x51,0x61,0x07,
        0x22,0x71,0x14,0x32,0x81,0x91,0xa1,0x08,0x23,0x42,0xb1,0xc1,0x15,0x52,0xd1,0xf0,
        0x24,0x33,0x62,0x72,0x82,0x09,0x0a,0x16,0x17,0x18,0x19,0x1a,0x25,0x26,0x27,0x28,
        0x29,0x2a,0x34,0x35,0x36,0x37,0x38,0x39,0x3a,0x43,0x44,0x45,0x46,0x47,0x48,0x49,
        0x4a,0x53,0x54,0x55,0x56,0x57,0x58,0x59,0x5a,0x63,0x64,0x65,0x66,0x67,0x68,0x69,
        0x6a,0x73,0x74,0x75,0x76,0x77,0x78,0x79,0x7a,0x83,0x84,0x85,0x86,0x87,0x88,0x89,
        0x8a,0x92,0x93,0x94,0x95,0x96,0x97,0x98,0x99,0x9a,0xa2,0xa3,0xa4,0xa5,0xa6,0xa7,
        0xa8,0xa9,0xaa,0xb2,0xb3,0xb4,0xb5,0xb6,0xb7,0xb8,0xb9,0xba,0xc2,0xc3,0xc4,0xc5,
        0xc6,0xc7,0xc8,0xc9,0xca,0xd2,0xd3,0xd4,0xd5,0xd6,0xd7,0xd8,0xd9,0xda,0xe1,0xe2,
        0xe3,0xe4,0xe5,0xe6,0xe7,0xe8,0xe9,0xea,0xf1,0xf2,0xf3,0xf4,0xf5,0xf6,0xf7,0xf8,
        0xf9,0xfa,
    };

    static constexpr uint8_t kAcChrBits[16] = {0,2,1,2,4,4,3,4,7,5,4,4,0,1,2,0x77};
    static constexpr uint8_t kAcChrVals[162] = {
        0x00,0x01,0x02,0x03,0x11,0x04,0x05,0x21,0x31,0x06,0x12,0x41,0x51,0x07,0x61,0x71,
        0x13,0x22,0x32,0x81,0x08,0x14,0x42,0x91,0xa1,0xb1,0xc1,0x09,0x23,0x33,0x52,0xf0,
        0x15,0x62,0x72,0xd1,0x0a,0x16,0x24,0x34,0xe1,0x25,0xf1,0x17,0x18,0x19,0x1a,0x26,
        0x27,0x28,0x29,0x2a,0x35,0x36,0x37,0x38,0x39,0x3a,0x43,0x44,0x45,0x46,0x47,0x48,
        0x49,0x4a,0x53,0x54,0x55,0x56,0x57,0x58,0x59,0x5a,0x63,0x64,0x65,0x66,0x67,0x68,
        0x69,0x6a,0x73,0x74,0x75,0x76,0x77,0x78,0x79,0x7a,0x82,0x83,0x84,0x85,0x86,0x87,
        0x88,0x89,0x8a,0x92,0x93,0x94,0x95,0x96,0x97,0x98,0x99,0x9a,0xa2,0xa3,0xa4,0xa5,
        0xa6,0xa7,0xa8,0xa9,0xaa,0xb2,0xb3,0xb4,0xb5,0xb6,0xb7,0xb8,0xb9,0xba,0xc2,0xc3,
        0xc4,0xc5,0xc6,0xc7,0xc8,0xc9,0xca,0xd2,0xd3,0xd4,0xd5,0xd6,0xd7,0xd8,0xd9,0xda,
        0xe2,0xe3,0xe4,0xe5,0xe6,0xe7,0xe8,0xe9,0xea,0xf2,0xf3,0xf4,0xf5,0xf6,0xf7,0xf8,
        0xf9,0xfa,
    };

    uint8_t q_lum_[64]{};
    uint8_t q_chr_[64]{};
    float q_lum_inv_[64]{};
    float q_chr_inv_[64]{};
    HuffCode huff_dc_lum_[16]{};
    HuffCode huff_dc_chr_[16]{};
    HuffCode huff_ac_lum_[256]{};
    HuffCode huff_ac_chr_[256]{};
    uint32_t bit_buf_ = 0;
    int bit_cnt_ = 0;

    static void build_huff(const uint8_t bits[16], const uint8_t* vals, HuffCode* tbl) {
        uint16_t code = 0;
        int idx = 0;
        for (int len = 1; len <= 16; ++len) {
            for (int i = 0; i < bits[len - 1]; ++i) {
                uint8_t sym = vals[idx++];
                tbl[sym] = {code, static_cast<uint8_t>(len)};
                code++;
            }
            code <<= 1;
        }
    }

    void init_tables() {
        // Quality ~80 -> scale factor = 40% of standard Q50 tables
        static constexpr float kAansf[8] = {
            1.0f, 1.387039845f, 1.306562965f, 1.175875602f,
            1.0f, 0.785694958f, 0.541196100f, 0.275899379f,
        };
        for (int i = 0; i < 64; ++i) {
            int ql = (kBaseLumQ[i] * 40 + 50) / 100;
            int qc = (kBaseChrQ[i] * 40 + 50) / 100;
            q_lum_[i] = static_cast<uint8_t>(std::clamp(ql, 1, 255));
            q_chr_[i] = static_cast<uint8_t>(std::clamp(qc, 1, 255));
        }
        for (int r = 0; r < 8; ++r) {
            for (int c = 0; c < 8; ++c) {
                float sf = 8.0f * kAansf[r] * kAansf[c];
                q_lum_inv_[r * 8 + c] = 1.0f / (sf * q_lum_[r * 8 + c]);
                q_chr_inv_[r * 8 + c] = 1.0f / (sf * q_chr_[r * 8 + c]);
            }
        }
        build_huff(kDcLumBits, kDcLumVals, huff_dc_lum_);
        build_huff(kDcChrBits, kDcChrVals, huff_dc_chr_);
        build_huff(kAcLumBits, kAcLumVals, huff_ac_lum_);
        build_huff(kAcChrBits, kAcChrVals, huff_ac_chr_);
    }

    // Fast AAN 8x8 forward DCT + quantization into zigzag order
    static void fdct_quant(float d[64], const float qinv[64], int out_zz[64]) {
        // Pass 1: rows
        for (int i = 0; i < 64; i += 8) {
            float t0 = d[i + 0] + d[i + 7], t7 = d[i + 0] - d[i + 7];
            float t1 = d[i + 1] + d[i + 6], t6 = d[i + 1] - d[i + 6];
            float t2 = d[i + 2] + d[i + 5], t5 = d[i + 2] - d[i + 5];
            float t3 = d[i + 3] + d[i + 4], t4 = d[i + 3] - d[i + 4];

            float t10 = t0 + t3, t13 = t0 - t3;
            float t11 = t1 + t2, t12 = t1 - t2;

            d[i + 0] = t10 + t11;
            d[i + 4] = t10 - t11;
            float z1 = (t12 + t13) * 0.707106781f;
            d[i + 2] = t13 + z1;
            d[i + 6] = t13 - z1;

            t10 = t4 + t5;
            t11 = t5 + t6;
            t12 = t6 + t7;
            float z5 = (t10 - t12) * 0.382683433f;
            float z2 = 0.541196100f * t10 + z5;
            float z4 = 1.306562965f * t12 + z5;
            float z3 = t11 * 0.707106781f;
            float z11 = t7 + z3, z13 = t7 - z3;

            d[i + 5] = z13 + z2;
            d[i + 3] = z13 - z2;
            d[i + 1] = z11 + z4;
            d[i + 7] = z11 - z4;
        }
        // Pass 2: columns
        for (int i = 0; i < 8; ++i) {
            float t0 = d[i + 0] + d[i + 56], t7 = d[i + 0] - d[i + 56];
            float t1 = d[i + 8] + d[i + 48], t6 = d[i + 8] - d[i + 48];
            float t2 = d[i + 16] + d[i + 40], t5 = d[i + 16] - d[i + 40];
            float t3 = d[i + 24] + d[i + 32], t4 = d[i + 24] - d[i + 32];

            float t10 = t0 + t3, t13 = t0 - t3;
            float t11 = t1 + t2, t12 = t1 - t2;

            d[i + 0] = t10 + t11;
            d[i + 32] = t10 - t11;
            float z1 = (t12 + t13) * 0.707106781f;
            d[i + 16] = t13 + z1;
            d[i + 48] = t13 - z1;

            t10 = t4 + t5;
            t11 = t5 + t6;
            t12 = t6 + t7;
            float z5 = (t10 - t12) * 0.382683433f;
            float z2 = 0.541196100f * t10 + z5;
            float z4 = 1.306562965f * t12 + z5;
            float z3 = t11 * 0.707106781f;
            float z11 = t7 + z3, z13 = t7 - z3;

            d[i + 40] = z13 + z2;
            d[i + 24] = z13 - z2;
            d[i + 8] = z11 + z4;
            d[i + 56] = z11 - z4;
        }
        for (int i = 0; i < 64; ++i) {
            int idx = kZigZag[i];
            float v = d[idx] * qinv[idx];
            out_zz[i] = static_cast<int>(v >= 0.0f ? (v + 0.5f) : (v - 0.5f));
        }
    }

    inline void put_bits(uint32_t val, int len, std::vector<uint8_t>& out) {
        bit_buf_ = (bit_buf_ << len) | (val & ((1u << len) - 1u));
        bit_cnt_ += len;
        while (bit_cnt_ >= 8) {
            bit_cnt_ -= 8;
            uint8_t b = static_cast<uint8_t>((bit_buf_ >> bit_cnt_) & 0xFF);
            out.push_back(b);
            if (b == 0xFF) out.push_back(0x00);
        }
    }

    inline void flush_bits(std::vector<uint8_t>& out) {
        if (bit_cnt_ > 0) {
            put_bits((1u << (8 - bit_cnt_)) - 1u, 8 - bit_cnt_, out);
        }
    }

    static inline int bit_size(int v) {
        int a = v < 0 ? -v : v;
        int n = 0;
        while (a > 0) {
            a >>= 1;
            ++n;
        }
        return n;
    }

    void encode_block(const int zz[64], int& prev_dc, const HuffCode* dc_tbl,
                      const HuffCode* ac_tbl, std::vector<uint8_t>& out) {
        int diff = zz[0] - prev_dc;
        prev_dc = zz[0];
        int s = bit_size(diff);
        put_bits(dc_tbl[s].code, dc_tbl[s].len, out);
        if (s > 0) {
            uint32_t bits = diff < 0 ? static_cast<uint32_t>(diff + ((1 << s) - 1)) : static_cast<uint32_t>(diff);
            put_bits(bits, s, out);
        }

        int last_nz = 63;
        while (last_nz > 0 && zz[last_nz] == 0) --last_nz;

        int run = 0;
        for (int i = 1; i <= last_nz; ++i) {
            int v = zz[i];
            if (v == 0) {
                ++run;
                if (run == 16) {
                    put_bits(ac_tbl[0xF0].code, ac_tbl[0xF0].len, out);  // ZRL
                    run = 0;
                }
            } else {
                int sz = bit_size(v);
                uint8_t sym = static_cast<uint8_t>((run << 4) | sz);
                put_bits(ac_tbl[sym].code, ac_tbl[sym].len, out);
                uint32_t bits = v < 0 ? static_cast<uint32_t>(v + ((1 << sz) - 1)) : static_cast<uint32_t>(v);
                put_bits(bits, sz, out);
                run = 0;
            }
        }
        if (last_nz < 63) {
            put_bits(ac_tbl[0x00].code, ac_tbl[0x00].len, out);  // EOB
        }
    }

    static void push_u16(std::vector<uint8_t>& out, uint16_t v) {
        out.push_back(static_cast<uint8_t>(v >> 8));
        out.push_back(static_cast<uint8_t>(v & 0xFF));
    }

    static void write_dqt(std::vector<uint8_t>& out, uint8_t id, const uint8_t q[64]) {
        out.push_back(0xFF); out.push_back(0xDB);
        push_u16(out, 67);
        out.push_back(id);
        for (int i = 0; i < 64; ++i) out.push_back(q[kZigZag[i]]);
    }

    static void write_dht(std::vector<uint8_t>& out, uint8_t info,
                          const uint8_t bits[16], const uint8_t* vals, int nvals) {
        out.push_back(0xFF); out.push_back(0xC4);
        push_u16(out, static_cast<uint16_t>(2 + 1 + 16 + nvals));
        out.push_back(info);
        out.insert(out.end(), bits, bits + 16);
        out.insert(out.end(), vals, vals + nvals);
    }

    void write_headers(int w, int h, std::vector<uint8_t>& out) {
        // SOI
        out.push_back(0xFF); out.push_back(0xD8);
        // APP0 JFIF
        static const uint8_t app0[] = {
            0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00,
            0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00
        };
        out.insert(out.end(), app0, app0 + sizeof(app0));

        write_dqt(out, 0, q_lum_);
        write_dqt(out, 1, q_chr_);

        // SOF0 (Baseline DCT, 8-bit, 3 components, 4:2:0)
        out.push_back(0xFF); out.push_back(0xC0);
        push_u16(out, 17);
        out.push_back(8);
        push_u16(out, static_cast<uint16_t>(h));
        push_u16(out, static_cast<uint16_t>(w));
        out.push_back(3);
        out.push_back(1); out.push_back(0x22); out.push_back(0);  // Y: 2x2, Q0
        out.push_back(2); out.push_back(0x11); out.push_back(1);  // Cb: 1x1, Q1
        out.push_back(3); out.push_back(0x11); out.push_back(1);  // Cr: 1x1, Q1

        write_dht(out, 0x00, kDcLumBits, kDcLumVals, 12);
        write_dht(out, 0x10, kAcLumBits, kAcLumVals, 162);
        write_dht(out, 0x01, kDcChrBits, kDcChrVals, 12);
        write_dht(out, 0x11, kAcChrBits, kAcChrVals, 162);

        // SOS
        out.push_back(0xFF); out.push_back(0xDA);
        push_u16(out, 12);
        out.push_back(3);
        out.push_back(1); out.push_back(0x00);
        out.push_back(2); out.push_back(0x11);
        out.push_back(3); out.push_back(0x11);
        out.push_back(0); out.push_back(63); out.push_back(0);
    }
};

/* =========================================================================
 * Soft-ISP: MIPI RAW10 SGRBG10P -> Bilinear Demosaic + AWB + Gamma + YUV420
 * ========================================================================= */
class SoftIsp {
public:
    SoftIsp() {
        for (int i = 0; i < 1024; ++i) {
            float x = static_cast<float>(i) / 1023.0f;
            // sRGB transfer curve
            float s = (x <= 0.0031308f) ? (12.92f * x) : (1.055f * std::pow(x, 1.0f / 2.2f) - 0.055f);
            gamma_lut_[i] = static_cast<uint8_t>(std::clamp(static_cast<int>(s * 255.0f + 0.5f), 0, 255));
        }
    }

    struct Stats {
        float mean_luma = 118.0f;
        float gain_r = 1.45f;
        float gain_b = 1.55f;
    };

    void reset_state() {
        awb_r_ = 1.45f;
        awb_b_ = 1.55f;
    }

    Stats process_raw10(const uint8_t* src, uint32_t bytesperline, bool packed_mipi,
                        int src_w, int src_h, int dst_w, int dst_h,
                        std::vector<uint8_t>& y_out,
                        std::vector<uint8_t>& cb_out,
                        std::vector<uint8_t>& cr_out) {
        raw16_.resize(static_cast<size_t>(src_w) * static_cast<size_t>(src_h));
        if (packed_mipi) {
            for (int y = 0; y < src_h; ++y) {
                const uint8_t* row = src + static_cast<size_t>(y) * bytesperline;
                uint16_t* dst = raw16_.data() + static_cast<size_t>(y) * src_w;
                for (int x = 0, b = 0; x + 3 < src_w; x += 4, b += 5) {
                    uint8_t lsb = row[b + 4];
                    int p0 = ((row[b + 0] << 2) | ((lsb >> 0) & 3)) - static_cast<int>(kBlackLevel10);
                    int p1 = ((row[b + 1] << 2) | ((lsb >> 2) & 3)) - static_cast<int>(kBlackLevel10);
                    int p2 = ((row[b + 2] << 2) | ((lsb >> 4) & 3)) - static_cast<int>(kBlackLevel10);
                    int p3 = ((row[b + 3] << 2) | ((lsb >> 6) & 3)) - static_cast<int>(kBlackLevel10);
                    dst[x + 0] = static_cast<uint16_t>(p0 > 0 ? p0 : 0);
                    dst[x + 1] = static_cast<uint16_t>(p1 > 0 ? p1 : 0);
                    dst[x + 2] = static_cast<uint16_t>(p2 > 0 ? p2 : 0);
                    dst[x + 3] = static_cast<uint16_t>(p3 > 0 ? p3 : 0);
                }
            }
        } else {
            for (int y = 0; y < src_h; ++y) {
                const uint16_t* row = reinterpret_cast<const uint16_t*>(src + static_cast<size_t>(y) * bytesperline);
                uint16_t* dst = raw16_.data() + static_cast<size_t>(y) * src_w;
                for (int x = 0; x < src_w; ++x) {
                    int p = static_cast<int>(row[x] & 0x3FF) - static_cast<int>(kBlackLevel10);
                    dst[x] = static_cast<uint16_t>(p > 0 ? p : 0);
                }
            }
        }

        y_out.resize(static_cast<size_t>(dst_w) * static_cast<size_t>(dst_h));
        int cw = dst_w / 2;
        int ch = dst_h / 2;
        cb_out.resize(static_cast<size_t>(cw) * static_cast<size_t>(ch));
        cr_out.resize(static_cast<size_t>(cw) * static_cast<size_t>(ch));

        // Normalize black-subtracted 10-bit range (0..959) to full 0..1023
        const int gR = static_cast<int>(awb_r_ * 273.0f);  // Q8 * (1023/959)
        const int gG = 273;
        const int gB = static_cast<int>(awb_b_ * 273.0f);

        uint64_t sum_r = 0, sum_g = 0, sum_b = 0;
        uint64_t sum_y = 0, cnt_y = 0;

        auto rgb_to_y = [](int r, int g, int b) -> uint8_t {
            int y = (77 * r + 150 * g + 29 * b + 128) >> 8;
            return static_cast<uint8_t>(std::clamp(y, 0, 255));
        };
        auto rgb_to_cb = [](int r, int g, int b) -> uint8_t {
            int cb = ((-43 * r - 85 * g + 128 * b + 128) >> 8) + 128;
            return static_cast<uint8_t>(std::clamp(cb, 0, 255));
        };
        auto rgb_to_cr = [](int r, int g, int b) -> uint8_t {
            int cr = ((128 * r - 107 * g - 21 * b + 128) >> 8) + 128;
            return static_cast<uint8_t>(std::clamp(cr, 0, 255));
        };

        auto apply_gain_gamma = [this](int val, int gain_q8) -> int {
            int v = (val * gain_q8) >> 8;
            if (v > 1023) v = 1023;
            return gamma_lut_[v];
        };

        if (dst_w * 2 <= src_w && dst_h * 2 <= src_h) {
            // 640x480 mode: 2x2 GRBG quad direct demosaic (center crop 1280x960)
            int x0 = ((src_w - dst_w * 2) / 2) & ~1;
            int y0 = ((src_h - dst_h * 2) / 2) & ~1;
            for (int dy = 0; dy < dst_h; ++dy) {
                int sy = y0 + dy * 2;
                const uint16_t* row0 = raw16_.data() + static_cast<size_t>(sy) * src_w;
                const uint16_t* row1 = row0 + src_w;
                for (int dx = 0; dx < dst_w; ++dx) {
                    int sx = x0 + dx * 2;
                    int g0 = row0[sx];
                    int r0 = row0[sx + 1];
                    int b0 = row1[sx];
                    int g1 = row1[sx + 1];
                    int g = (g0 + g1) >> 1;

                    if ((dy & 3) == 0 && (dx & 3) == 0) {
                        sum_r += r0;
                        sum_g += g;
                        sum_b += b0;
                    }
                    int R = apply_gain_gamma(r0, gR);
                    int G = apply_gain_gamma(g, gG);
                    int B = apply_gain_gamma(b0, gB);
                    uint8_t Y = rgb_to_y(R, G, B);
                    y_out[dy * dst_w + dx] = Y;
                    if ((dy & 1) == 0 && (dx & 1) == 0) {
                        int cidx = (dy >> 1) * cw + (dx >> 1);
                        cb_out[cidx] = rgb_to_cb(R, G, B);
                        cr_out[cidx] = rgb_to_cr(R, G, B);
                    }
                    if (dy >= dst_h / 4 && dy < (dst_h * 3) / 4 &&
                        dx >= dst_w / 4 && dx < (dst_w * 3) / 4) {
                        sum_y += Y;
                        ++cnt_y;
                    }
                }
            }
        } else {
            // 1280x720 mode: center crop with even GRBG parity + 3x3 bilinear demosaic
            int x0 = std::max(2, ((src_w - dst_w) / 2) & ~1);
            int y0 = std::max(2, ((src_h - dst_h) / 2) & ~1);
            const uint16_t* raw = raw16_.data();

            // Process 2x2 blocks so Cb/Cr are naturally averaged over each 2x2 quad
            for (int dy = 0; dy < dst_h; dy += 2) {
                int sy = y0 + dy;
                const uint16_t* rm1 = raw + static_cast<size_t>(sy - 1) * src_w;
                const uint16_t* r0  = raw + static_cast<size_t>(sy) * src_w;
                const uint16_t* r1  = raw + static_cast<size_t>(sy + 1) * src_w;
                const uint16_t* r2  = raw + static_cast<size_t>(sy + 2) * src_w;
                uint8_t* yrow0 = y_out.data() + static_cast<size_t>(dy) * dst_w;
                uint8_t* yrow1 = yrow0 + dst_w;
                uint8_t* cbrow = cb_out.data() + static_cast<size_t>(dy >> 1) * cw;
                uint8_t* crrow = cr_out.data() + static_cast<size_t>(dy >> 1) * cw;

                for (int dx = 0; dx < dst_w; dx += 2) {
                    int sx = x0 + dx;
                    // (sx, sy) = G (even row, even col)
                    int g_00 = r0[sx];
                    int r_00 = (r0[sx - 1] + r0[sx + 1]) >> 1;
                    int b_00 = (rm1[sx] + r1[sx]) >> 1;

                    // (sx+1, sy) = R (even row, odd col)
                    int r_01 = r0[sx + 1];
                    int g_01 = (r0[sx] + r0[sx + 2] + rm1[sx + 1] + r1[sx + 1]) >> 2;
                    int b_01 = (rm1[sx] + rm1[sx + 2] + r1[sx] + r1[sx + 2]) >> 2;

                    // (sx, sy+1) = B (odd row, even col)
                    int b_10 = r1[sx];
                    int g_10 = (r1[sx - 1] + r1[sx + 1] + r0[sx] + r2[sx]) >> 2;
                    int r_10 = (r0[sx - 1] + r0[sx + 1] + r2[sx - 1] + r2[sx + 1]) >> 2;

                    // (sx+1, sy+1) = G (odd row, odd col)
                    int g_11 = r1[sx + 1];
                    int b_11 = (r1[sx] + r1[sx + 2]) >> 1;
                    int r_11 = (r0[sx + 1] + r2[sx + 1]) >> 1;

                    if ((dy & 7) == 0 && (dx & 7) == 0) {
                        sum_r += r_01;
                        sum_g += (g_00 + g_11) >> 1;
                        sum_b += b_10;
                    }

                    int R00 = apply_gain_gamma(r_00, gR), G00 = apply_gain_gamma(g_00, gG), B00 = apply_gain_gamma(b_00, gB);
                    int R01 = apply_gain_gamma(r_01, gR), G01 = apply_gain_gamma(g_01, gG), B01 = apply_gain_gamma(b_01, gB);
                    int R10 = apply_gain_gamma(r_10, gR), G10 = apply_gain_gamma(g_10, gG), B10 = apply_gain_gamma(b_10, gB);
                    int R11 = apply_gain_gamma(r_11, gR), G11 = apply_gain_gamma(g_11, gG), B11 = apply_gain_gamma(b_11, gB);

                    uint8_t Y00 = rgb_to_y(R00, G00, B00);
                    uint8_t Y01 = rgb_to_y(R01, G01, B01);
                    uint8_t Y10 = rgb_to_y(R10, G10, B10);
                    uint8_t Y11 = rgb_to_y(R11, G11, B11);

                    yrow0[dx]     = Y00;
                    yrow0[dx + 1] = Y01;
                    yrow1[dx]     = Y10;
                    yrow1[dx + 1] = Y11;

                    int Ravg = (R00 + R01 + R10 + R11 + 2) >> 2;
                    int Gavg = (G00 + G01 + G10 + G11 + 2) >> 2;
                    int Bavg = (B00 + B01 + B10 + B11 + 2) >> 2;
                    cbrow[dx >> 1] = rgb_to_cb(Ravg, Gavg, Bavg);
                    crrow[dx >> 1] = rgb_to_cr(Ravg, Gavg, Bavg);

                    if (dy >= dst_h / 4 && dy < (dst_h * 3) / 4 &&
                        dx >= dst_w / 4 && dx < (dst_w * 3) / 4) {
                        sum_y += static_cast<uint64_t>(Y00) + Y01 + Y10 + Y11;
                        cnt_y += 4;
                    }
                }
            }
        }

        // Smooth Gray-World AWB update (ignoring very dark scenes)
        if (sum_g > 1000 && sum_r > 500 && sum_b > 500) {
            float target_r = std::clamp(static_cast<float>(sum_g) / static_cast<float>(sum_r), 0.9f, 2.3f);
            float target_b = std::clamp(static_cast<float>(sum_g) / static_cast<float>(sum_b), 0.9f, 2.5f);
            awb_r_ = awb_r_ * 0.92f + target_r * 0.08f;
            awb_b_ = awb_b_ * 0.92f + target_b * 0.08f;
        }

        Stats st;
        st.mean_luma = cnt_y ? static_cast<float>(sum_y) / static_cast<float>(cnt_y) : 118.0f;
        st.gain_r = awb_r_;
        st.gain_b = awb_b_;
        return st;
    }

private:
    std::vector<uint16_t> raw16_;
    uint8_t gamma_lut_[1024]{};
    float awb_r_ = 1.45f;
    float awb_b_ = 1.55f;
};

/* =========================================================================
 * qcom-camss + OV5675 Media Controller Pipeline Session
 * ========================================================================= */
struct MediaEntityInfo {
    uint32_t id = 0;
    std::string name;
    uint32_t type = 0;
    uint32_t pads = 0;
    uint32_t links = 0;
    uint32_t major_num = 0;
    uint32_t minor_num = 0;
    std::string devnode;
};

struct CamssPipeline {
    int media_fd = -1;
    int sensor_fd = -1;
    int video_fd = -1;

    uint32_t bytesperline = 0;
    bool packed_mipi = true;

    struct MmapBuf {
        void* ptr = nullptr;
        size_t len = 0;
    };
    MmapBuf bufs[kNumCamssBufs];

    int32_t exp_min = 4, exp_max = 1900, exp_cur = 900;
    int32_t gain_min = 0x80, gain_max = 0x7c0, gain_cur = 0x100;
    bool has_exp = false, has_gain = false;

    void close_all() {
        if (video_fd >= 0) {
            enum v4l2_buf_type bt = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
            (void)xioctl(video_fd, VIDIOC_STREAMOFF, &bt);
            for (auto& b : bufs) {
                if (b.ptr && b.ptr != MAP_FAILED) {
                    munmap(b.ptr, b.len);
                }
                b.ptr = nullptr;
                b.len = 0;
            }
            close(video_fd);
            video_fd = -1;
        }
        if (sensor_fd >= 0) {
            close(sensor_fd);
            sensor_fd = -1;
        }
        if (media_fd >= 0) {
            close(media_fd);
            media_fd = -1;
        }
    }

    static bool enum_links(int mfd, const MediaEntityInfo& ent,
                           std::vector<media_link_desc>& out_links) {
        out_links.clear();
        if (ent.links == 0) return true;
        std::vector<media_pad_desc> pads(ent.pads);
        out_links.resize(ent.links);
        media_links_enum le{};
        le.entity = ent.id;
        le.pads = pads.data();
        le.links = out_links.data();
        if (xioctl(mfd, MEDIA_IOC_ENUM_LINKS, &le) < 0) {
            out_links.clear();
            return false;
        }
        return true;
    }

    static bool set_subdev_fmt(const std::string& devnode, uint32_t pad,
                               uint32_t w, uint32_t h, uint32_t code) {
        int fd = open(devnode.c_str(), O_RDWR);
        if (fd < 0) {
            LOGE("open(%s) failed: %s", devnode.c_str(), strerror(errno));
            return false;
        }
        v4l2_subdev_format fmt{};
        fmt.which = V4L2_SUBDEV_FORMAT_ACTIVE;
        fmt.pad = pad;
        fmt.format.width = w;
        fmt.format.height = h;
        fmt.format.code = code;
        fmt.format.field = V4L2_FIELD_NONE;
        int ret = xioctl(fd, VIDIOC_SUBDEV_S_FMT, &fmt);
        if (ret < 0) {
            LOGE("VIDIOC_SUBDEV_S_FMT(%s pad %u) failed: %s", devnode.c_str(), pad, strerror(errno));
            close(fd);
            return false;
        }
        LOGI("  subdev %s pad %u -> %ux%u code=0x%x",
             devnode.c_str(), pad, fmt.format.width, fmt.format.height, fmt.format.code);
        close(fd);
        return true;
    }

    void query_sensor_controls() {
        v4l2_queryctrl qc{};
        qc.id = V4L2_CID_EXPOSURE;
        if (xioctl(sensor_fd, VIDIOC_QUERYCTRL, &qc) == 0) {
            has_exp = true;
            exp_min = qc.minimum;
            exp_max = qc.maximum;
            exp_cur = std::clamp(exp_max / 2, exp_min, exp_max);
            v4l2_control c{V4L2_CID_EXPOSURE, exp_cur};
            (void)xioctl(sensor_fd, VIDIOC_S_CTRL, &c);
            LOGI("OV5675 exposure range [%d..%d], init=%d", exp_min, exp_max, exp_cur);
        }
        memset(&qc, 0, sizeof(qc));
        qc.id = V4L2_CID_ANALOGUE_GAIN;
        if (xioctl(sensor_fd, VIDIOC_QUERYCTRL, &qc) == 0) {
            has_gain = true;
            gain_min = qc.minimum;
            gain_max = qc.maximum;
            gain_cur = std::clamp(gain_min * 2, gain_min, gain_max);
            v4l2_control c{V4L2_CID_ANALOGUE_GAIN, gain_cur};
            (void)xioctl(sensor_fd, VIDIOC_S_CTRL, &c);
            LOGI("OV5675 analogue_gain range [%d..%d], init=%d", gain_min, gain_max, gain_cur);
        }
    }

    void update_ae(float mean_luma) {
        if (!has_exp && !has_gain) return;
        constexpr float kTarget = 118.0f;
        constexpr float kDeadband = 14.0f;
        if (std::fabs(mean_luma - kTarget) < kDeadband) return;

        float ratio = kTarget / std::max(mean_luma, 8.0f);
        // Smooth damped adjustment to prevent oscillation
        float factor = 1.0f + (ratio - 1.0f) * 0.35f;
        factor = std::clamp(factor, 0.70f, 1.45f);

        float cur_total = static_cast<float>(std::max(exp_cur, 1)) *
                          (static_cast<float>(std::max(gain_cur, gain_min)) / static_cast<float>(std::max(gain_min, 1)));
        float new_total = cur_total * factor;

        int32_t new_exp = exp_cur;
        int32_t new_gain = gain_cur;
        if (new_total <= static_cast<float>(exp_max)) {
            new_exp = std::clamp(static_cast<int32_t>(new_total + 0.5f), exp_min, exp_max);
            new_gain = gain_min;
        } else {
            new_exp = exp_max;
            float g_mult = new_total / static_cast<float>(std::max(exp_max, 1));
            new_gain = std::clamp(static_cast<int32_t>(g_mult * static_cast<float>(gain_min) + 0.5f),
                                  gain_min, gain_max);
        }

        if (has_exp && new_exp != exp_cur) {
            v4l2_control c{V4L2_CID_EXPOSURE, new_exp};
            if (xioctl(sensor_fd, VIDIOC_S_CTRL, &c) == 0) exp_cur = new_exp;
        }
        if (has_gain && new_gain != gain_cur) {
            v4l2_control c{V4L2_CID_ANALOGUE_GAIN, new_gain};
            if (xioctl(sensor_fd, VIDIOC_S_CTRL, &c) == 0) gain_cur = new_gain;
        }
    }

    bool open_and_start() {
        close_all();

        // 1. Locate qcom-camss /dev/media*
        char mpath[64];
        for (int i = 0; i < 8; ++i) {
            snprintf(mpath, sizeof(mpath), "/dev/media%d", i);
            int fd = open(mpath, O_RDWR);
            if (fd < 0) continue;
            media_device_info mdi{};
            if (xioctl(fd, MEDIA_IOC_DEVICE_INFO, &mdi) == 0 &&
                strcmp(mdi.driver, "qcom-camss") == 0) {
                media_fd = fd;
                LOGI("Found qcom-camss media controller at %s (%s)", mpath, mdi.model);
                break;
            }
            close(fd);
        }
        if (media_fd < 0) {
            LOGE("qcom-camss /dev/media* device not found!");
            return false;
        }

        // 2. Enumerate all entities
        std::vector<MediaEntityInfo> ents;
        media_entity_desc ed{};
        ed.id = MEDIA_ENT_ID_FLAG_NEXT;
        while (xioctl(media_fd, MEDIA_IOC_ENUM_ENTITIES, &ed) == 0) {
            MediaEntityInfo info;
            info.id = ed.id;
            info.name = ed.name;
            info.type = ed.type;
            info.pads = ed.pads;
            info.links = ed.links;
            info.major_num = ed.dev.major;
            info.minor_num = ed.dev.minor;
            if (info.major_num != 0) {
                info.devnode = resolve_char_devnode(info.major_num, info.minor_num);
            }
            ents.push_back(info);
            ed.id |= MEDIA_ENT_ID_FLAG_NEXT;
        }

        auto find_by_id = [&](uint32_t id) -> const MediaEntityInfo* {
            for (const auto& e : ents) {
                if (e.id == id) return &e;
            }
            return nullptr;
        };

        const MediaEntityInfo* sensor = nullptr;
        for (const auto& e : ents) {
            if (e.name.find("ov5675") != std::string::npos) {
                sensor = &e;
                break;
            }
        }
        if (!sensor || sensor->devnode.empty()) {
            LOGE("OV5675 sensor entity not found in qcom-camss media graph (check pm8008/ov5675 modules)!");
            close_all();
            return false;
        }
        LOGI("Sensor entity: %s (%s)", sensor->name.c_str(), sensor->devnode.c_str());

        // 3. Build candidate CSID -> matching VFE_RDI -> video pipelines.
        //    On sc8280xp (ThinkPad X13s), CSID4..7 + VFE_LITE0..3 (msm_vfe4..7_rdi0)
        //    run directly under TITAN_TOP_GDSC and stream OV5675 reliably without IFE0
        //    GDSC reset timeouts. Always match msm_csid<N> to msm_vfe<N>_rdi0!
        std::vector<media_link_desc> l_sensor, l_csiphy, l_csid, l_vfe;
        enum_links(media_fd, *sensor, l_sensor);
        const MediaEntityInfo* csiphy = nullptr;
        media_link_desc link_s_phy{};
        for (const auto& l : l_sensor) {
            const auto* dst = find_by_id(l.sink.entity);
            if (dst && dst->name.find("csiphy") != std::string::npos) {
                csiphy = dst;
                link_s_phy = l;
                break;
            }
        }
        if (!csiphy || csiphy->devnode.empty()) {
            LOGE("No msm_csiphy entity linked to %s", sensor->name.c_str());
            close_all();
            return false;
        }

        enum_links(media_fd, *csiphy, l_csiphy);
        struct Candidate {
            const MediaEntityInfo* csid;
            media_link_desc link_phy_csid;
            const MediaEntityInfo* vfe;
            media_link_desc link_csid_vfe;
            const MediaEntityInfo* vid;
            media_link_desc link_vfe_vid;
            int priority;
        };
        std::vector<Candidate> cands;
        for (const auto& l : l_csiphy) {
            const auto* c_ent = find_by_id(l.sink.entity);
            if (!c_ent || c_ent->devnode.empty()) continue;
            if (c_ent->name.rfind("msm_csid", 0) != 0) continue;
            std::string idx_str = c_ent->name.substr(8);
            int idx = atoi(idx_str.c_str());
            std::string want_vfe = "msm_vfe" + idx_str + "_rdi0";
            std::string want_vfe_pfx = "msm_vfe" + idx_str + "_rdi";

            enum_links(media_fd, *c_ent, l_csid);
            const MediaEntityInfo* v_ent = nullptr;
            media_link_desc l_cv{};
            for (const auto& lc : l_csid) {
                const auto* dst = find_by_id(lc.sink.entity);
                if (dst && dst->name == want_vfe) {
                    v_ent = dst;
                    l_cv = lc;
                    break;
                }
            }
            if (!v_ent) {
                for (const auto& lc : l_csid) {
                    const auto* dst = find_by_id(lc.sink.entity);
                    if (dst && dst->name.rfind(want_vfe_pfx, 0) == 0) {
                        v_ent = dst;
                        l_cv = lc;
                        break;
                    }
                }
            }
            if (!v_ent || v_ent->devnode.empty()) continue;

            enum_links(media_fd, *v_ent, l_vfe);
            const MediaEntityInfo* d_ent = nullptr;
            media_link_desc l_vv{};
            for (const auto& lv : l_vfe) {
                const auto* dst = find_by_id(lv.sink.entity);
                if (dst && dst->devnode.find("/dev/video") == 0) {
                    d_ent = dst;
                    l_vv = lv;
                    break;
                }
            }
            if (!d_ent) continue;

            // Prefer VFE_LITE (idx >= 4) first, then full VFE (0..3) as fallback
            int prio = (idx >= 4) ? (idx - 4) : (100 + idx);
            cands.push_back({c_ent, l, v_ent, l_cv, d_ent, l_vv, prio});
        }
        std::sort(cands.begin(), cands.end(),
                  [](const Candidate& a, const Candidate& b) { return a.priority < b.priority; });
        if (cands.empty()) {
            LOGE("No usable msm_csid -> msm_vfe*_rdi -> /dev/video* pipeline found");
            close_all();
            return false;
        }

        // 4. Try candidates in priority order (VFE_LITE first)
        for (const auto& cand : cands) {
            const MediaEntityInfo* csid = cand.csid;
            const MediaEntityInfo* vfe = cand.vfe;
            const MediaEntityInfo* vid = cand.vid;
            media_link_desc link_phy_csid = cand.link_phy_csid;
            media_link_desc link_csid_vfe = cand.link_csid_vfe;
            media_link_desc link_vfe_vid = cand.link_vfe_vid;

            LOGI("Pipeline: %s -> %s -> %s -> %s -> %s (%s)",
                 sensor->name.c_str(), csiphy->name.c_str(), csid->name.c_str(),
                 vfe->name.c_str(), vid->name.c_str(), vid->devnode.c_str());

            // Reset all mutable enabled links across the entire camss graph first
            for (const auto& e : ents) {
                std::vector<media_link_desc> ls;
                enum_links(media_fd, e, ls);
                for (auto l : ls) {
                    if ((l.flags & MEDIA_LNK_FL_ENABLED) && !(l.flags & MEDIA_LNK_FL_IMMUTABLE)) {
                        l.flags &= ~MEDIA_LNK_FL_ENABLED;
                        (void)xioctl(media_fd, MEDIA_IOC_SETUP_LINK, &l);
                    }
                }
            }

            bool link_ok = true;
            for (auto l : {link_s_phy, link_phy_csid, link_csid_vfe, link_vfe_vid}) {
                if (!(l.flags & MEDIA_LNK_FL_IMMUTABLE)) {
                    l.flags |= MEDIA_LNK_FL_ENABLED;
                    if (xioctl(media_fd, MEDIA_IOC_SETUP_LINK, &l) < 0) {
                        LOGE("MEDIA_IOC_SETUP_LINK(%u:%u -> %u:%u) failed: %s",
                             l.source.entity, l.source.index, l.sink.entity, l.sink.index, strerror(errno));
                        link_ok = false;
                        break;
                    }
                }
            }
            if (!link_ok) continue;

            // 5. Configure active media bus formats across every pad
            if (!set_subdev_fmt(sensor->devnode, link_s_phy.source.index, kSensorW, kSensorH, MEDIA_BUS_FMT_SGRBG10_1X10) ||
                !set_subdev_fmt(csiphy->devnode, link_s_phy.sink.index, kSensorW, kSensorH, MEDIA_BUS_FMT_SGRBG10_1X10) ||
                !set_subdev_fmt(csiphy->devnode, link_phy_csid.source.index, kSensorW, kSensorH, MEDIA_BUS_FMT_SGRBG10_1X10) ||
                !set_subdev_fmt(csid->devnode, link_phy_csid.sink.index, kSensorW, kSensorH, MEDIA_BUS_FMT_SGRBG10_1X10) ||
                !set_subdev_fmt(csid->devnode, link_csid_vfe.source.index, kSensorW, kSensorH, MEDIA_BUS_FMT_SGRBG10_1X10) ||
                !set_subdev_fmt(vfe->devnode, link_csid_vfe.sink.index, kSensorW, kSensorH, MEDIA_BUS_FMT_SGRBG10_1X10) ||
                !set_subdev_fmt(vfe->devnode, link_vfe_vid.source.index, kSensorW, kSensorH, MEDIA_BUS_FMT_SGRBG10_1X10)) {
                continue;
            }

            // 6. Open sensor subdev for AE/AGC controls
            if (sensor_fd >= 0) { close(sensor_fd); sensor_fd = -1; }
            sensor_fd = open(sensor->devnode.c_str(), O_RDWR);
            if (sensor_fd >= 0) {
                query_sensor_controls();
            }

            // 7. Open and configure VFE RDI capture video node (MPLANE)
            video_fd = open(vid->devnode.c_str(), O_RDWR | O_NONBLOCK);
            if (video_fd < 0) {
                LOGE("open(%s) failed: %s", vid->devnode.c_str(), strerror(errno));
                continue;
            }

            v4l2_format vfmt{};
            vfmt.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
            vfmt.fmt.pix_mp.width = kSensorW;
            vfmt.fmt.pix_mp.height = kSensorH;
            vfmt.fmt.pix_mp.pixelformat = V4L2_PIX_FMT_SGRBG10P;
            vfmt.fmt.pix_mp.field = V4L2_FIELD_NONE;
            vfmt.fmt.pix_mp.num_planes = 1;
            packed_mipi = true;
            if (xioctl(video_fd, VIDIOC_S_FMT, &vfmt) < 0) {
                LOGW("SGRBG10P failed (%s); retrying SGRBG10 unpacked", strerror(errno));
                vfmt.fmt.pix_mp.pixelformat = V4L2_PIX_FMT_SGRBG10;
                packed_mipi = false;
                if (xioctl(video_fd, VIDIOC_S_FMT, &vfmt) < 0) {
                    LOGE("VIDIOC_S_FMT(%s) failed: %s", vid->devnode.c_str(), strerror(errno));
                    close(video_fd); video_fd = -1;
                    continue;
                }
            }
            bytesperline = vfmt.fmt.pix_mp.plane_fmt[0].bytesperline;
            if (bytesperline == 0) {
                bytesperline = packed_mipi ? (kSensorW * 5) / 4 : kSensorW * 2;
            }
            LOGI("Video format active: %ux%u fourcc=0x%x bpl=%u size=%u",
                 vfmt.fmt.pix_mp.width, vfmt.fmt.pix_mp.height,
                 vfmt.fmt.pix_mp.pixelformat, bytesperline,
                 vfmt.fmt.pix_mp.plane_fmt[0].sizeimage);

            v4l2_requestbuffers req{};
            req.count = kNumCamssBufs;
            req.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
            req.memory = V4L2_MEMORY_MMAP;
            if (xioctl(video_fd, VIDIOC_REQBUFS, &req) < 0 || req.count < 2) {
                LOGE("VIDIOC_REQBUFS failed: %s", strerror(errno));
                close(video_fd); video_fd = -1;
                continue;
            }

            bool buf_ok = true;
            for (uint32_t i = 0; i < req.count && i < kNumCamssBufs; ++i) {
                v4l2_plane plane{};
                v4l2_buffer buf{};
                buf.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
                buf.memory = V4L2_MEMORY_MMAP;
                buf.index = i;
                buf.length = 1;
                buf.m.planes = &plane;
                if (xioctl(video_fd, VIDIOC_QUERYBUF, &buf) < 0) {
                    LOGE("VIDIOC_QUERYBUF(%u) failed: %s", i, strerror(errno));
                    buf_ok = false; break;
                }
                void* p = mmap(nullptr, plane.length, PROT_READ | PROT_WRITE, MAP_SHARED,
                               video_fd, plane.m.mem_offset);
                if (p == MAP_FAILED) {
                    LOGE("mmap(%u) failed: %s", i, strerror(errno));
                    buf_ok = false; break;
                }
                bufs[i] = {p, plane.length};
                if (xioctl(video_fd, VIDIOC_QBUF, &buf) < 0) {
                    LOGE("VIDIOC_QBUF(%u) failed: %s", i, strerror(errno));
                    buf_ok = false; break;
                }
            }
            if (!buf_ok) {
                for (auto& b : bufs) {
                    if (b.ptr && b.ptr != MAP_FAILED) munmap(b.ptr, b.len);
                    b.ptr = nullptr; b.len = 0;
                }
                close(video_fd); video_fd = -1;
                continue;
            }

            enum v4l2_buf_type bt = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
            if (xioctl(video_fd, VIDIOC_STREAMON, &bt) < 0) {
                LOGE("VIDIOC_STREAMON(%s) failed: %s", vid->devnode.c_str(), strerror(errno));
                for (auto& b : bufs) {
                    if (b.ptr && b.ptr != MAP_FAILED) munmap(b.ptr, b.len);
                    b.ptr = nullptr; b.len = 0;
                }
                close(video_fd); video_fd = -1;
                continue;
            }
            LOGI("qcom-camss + OV5675 streaming started cleanly on %s -> %s!",
                 csid->name.c_str(), vid->devnode.c_str());
            return true;
        }

        close_all();
        return false;
    }
};

}  // namespace

#ifdef X13S_CAM_ISP_SELFTEST
int main() {
    // Generate synthetic 1296x972 MIPI RAW10 SGRBG10P color-bar test frame
    const uint32_t bpl = (kSensorW * 5) / 4;
    std::vector<uint8_t> raw_packed(static_cast<size_t>(bpl) * kSensorH, 0);
    auto set_pixel10 = [&](int x, int y, uint16_t val10) {
        size_t off = static_cast<size_t>(y) * bpl + (x / 4) * 5;
        int lane = x & 3;
        raw_packed[off + lane] = static_cast<uint8_t>((val10 >> 2) & 0xFF);
        raw_packed[off + 4] |= static_cast<uint8_t>((val10 & 3) << (lane * 2));
    };
    for (int y = 0; y < static_cast<int>(kSensorH); ++y) {
        for (int x = 0; x < static_cast<int>(kSensorW); ++x) {
            int bar = (x * 4) / static_cast<int>(kSensorW);
            // Target R, G, B in 10-bit (with black level 64)
            uint16_t r = 64 + (bar == 0 ? 700 : (bar == 3 ? 600 : 120));
            uint16_t g = 64 + (bar == 1 ? 700 : (bar == 3 ? 600 : 120));
            uint16_t b = 64 + (bar == 2 ? 700 : (bar == 3 ? 600 : 120));
            uint16_t v = ((y & 1) == 0) ? (((x & 1) == 0) ? g : r)
                                        : (((x & 1) == 0) ? b : g);
            set_pixel10(x, y, v);
        }
    }

    SoftIsp isp;
    FastJpegEncoder enc;
    std::vector<uint8_t> y, cb, cr, jpg;
    for (auto [w, h] : std::array<std::pair<int, int>, 2>{{{1280, 720}, {640, 480}}}) {
        auto st = isp.process_raw10(raw_packed.data(), bpl, true, kSensorW, kSensorH, w, h, y, cb, cr);
        enc.encode_yuv420(y.data(), cb.data(), cr.data(), w, h, jpg);
        char fn[64];
        snprintf(fn, sizeof(fn), "/tmp/x13s_cam_selftest_%dx%d.jpg", w, h);
        FILE* f = fopen(fn, "wb");
        fwrite(jpg.data(), 1, jpg.size(), f);
        fclose(f);
        printf("Encoded %dx%d JPEG: %zu bytes (mean_luma=%.1f) -> %s\n",
               w, h, jpg.size(), st.mean_luma, fn);
    }
    return 0;
}
#else
int main() {
    signal(SIGTERM, handle_signal);
    signal(SIGINT, handle_signal);

    LOGI("=== ThinkPad X13s Soft-ISP Camera Daemon starting ===");

    int feed_fd = -1;
    for (int wait = 0; wait < 60 && !g_stop; ++wait) {
        feed_fd = open(kFeedDev, O_RDWR);
        if (feed_fd >= 0) break;
        sleep(1);
    }
    if (feed_fd < 0) {
        LOGE("Failed to open %s after 60s: %s", kFeedDev, strerror(errno));
        return 1;
    }
    LOGI("Connected to %s; entering idle wait for camera clients", kFeedDev);

    SoftIsp isp;
    FastJpegEncoder jpeg;
    std::vector<uint8_t> y_plane, cb_plane, cr_plane, jpg_buf;
    CamssPipeline pipe;

    while (!g_stop) {
        x13s_vcam_state st{};
        if (xioctl(feed_fd, X13S_VCAM_IOC_GET_STATE, &st) < 0) {
            usleep(200000);
            continue;
        }

        if (!st.streaming) {
            pollfd pfd{feed_fd, POLLIN, 0};
            (void)poll(&pfd, 1, -1);
            continue;
        }

        LOGI("Camera client requested stream ON (%ux%u)", st.width, st.height);
        isp.reset_state();

        if (access("/dev/.gbos-overlay/ir_active", F_OK) == 0) {
            usleep(100000);
            continue;
        }
        if (!pipe.open_and_start()) {
            LOGE("Failed to start qcom-camss/OV5675 pipeline; retrying in 2s");
            set_camera_led(false);
            sleep(2);
            continue;
        }
        set_camera_led(true);

        uint32_t frames = 0;
        while (!g_stop) {
            if (access("/dev/.gbos-overlay/ir_active", F_OK) == 0) {
                LOGI("IR Face HAL active; yielding msm_csiphy0 cleanly");
                break;
            }
            if (xioctl(feed_fd, X13S_VCAM_IOC_GET_STATE, &st) < 0 || !st.streaming) {
                LOGI("Camera client requested stream OFF after %u frames", frames);
                break;
            }

            pollfd pfd{pipe.video_fd, POLLIN, 0};
            int pr = poll(&pfd, 1, 250);
            if (pr <= 0) continue;

            v4l2_plane plane{};
            v4l2_buffer buf{};
            buf.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
            buf.memory = V4L2_MEMORY_MMAP;
            buf.length = 1;
            buf.m.planes = &plane;

            if (xioctl(pipe.video_fd, VIDIOC_DQBUF, &buf) < 0) {
                if (errno == EAGAIN) continue;
                LOGE("VIDIOC_DQBUF failed: %s", strerror(errno));
                break;
            }

            if (buf.index < kNumCamssBufs && pipe.bufs[buf.index].ptr) {
                int dst_w = (st.width == 640 && st.height == 480) ? 640 : 1280;
                int dst_h = (st.width == 640 && st.height == 480) ? 480 : 720;

                auto stats = isp.process_raw10(
                    static_cast<const uint8_t*>(pipe.bufs[buf.index].ptr),
                    pipe.bytesperline, pipe.packed_mipi,
                    kSensorW, kSensorH, dst_w, dst_h,
                    y_plane, cb_plane, cr_plane);

                jpeg.encode_yuv420(y_plane.data(), cb_plane.data(), cr_plane.data(),
                                   dst_w, dst_h, jpg_buf);

                if (!jpg_buf.empty()) {
                    (void)write(feed_fd, jpg_buf.data(), jpg_buf.size());
                }

                ++frames;
                if ((frames % 3) == 0) {
                    pipe.update_ae(stats.mean_luma);
                }
                if (frames == 1 || (frames % 150) == 0) {
                    LOGI("Frame #%u: %dx%d JPEG=%zu B luma=%.1f exp=%d gain=%d awb=(%.2f,%.2f)",
                         frames, dst_w, dst_h, jpg_buf.size(),
                         stats.mean_luma, pipe.exp_cur, pipe.gain_cur,
                         stats.gain_r, stats.gain_b);
                }
            }

            if (xioctl(pipe.video_fd, VIDIOC_QBUF, &buf) < 0) {
                LOGE("VIDIOC_QBUF failed: %s", strerror(errno));
                break;
            }
        }

        pipe.close_all();
        set_camera_led(false);
        LOGI("Camera pipeline closed cleanly; returning to idle sleep");
    }

    pipe.close_all();
    set_camera_led(false);
    close(feed_fd);
    return 0;
}
#endif
