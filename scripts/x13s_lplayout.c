/*
 * x13s_lplayout.c
 *
 * Self-contained Android Dynamic Partition (LP metadata) reader and EROFS
 * superblock fingerprinter for ThinkPad X13s Googlebook OS Stage-0 init.
 *
 * Purpose:
 *   1. Reads live LP metadata directly from any 'super' block device/image so
 *      Stage-0 never breaks when an updated initramfs boots an existing NVMe
 *      'super' partition whose vendor_a offset differs from a newer build.
 *   2. With -v / --fingerprint, also reads each partition's 128-byte EROFS
 *      superblock (CRC32C, block count, build_time) in milliseconds so the
 *      non-destructive NVMe updater can tell whether 'super' actually changed.
 *
 * Usage:
 *   x13s_lplayout <super-device-or-image>
 *     Outputs lines:  <name> <start_sector> <num_sectors>
 *
 *   x13s_lplayout -v <super-device-or-image>
 *     Outputs lines:  <name> start=<sec> sectors=<cnt> erofs_crc=<hex> blocks=<n>
 */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define LP_GEOMETRY_MAGIC   0x616c4467U
#define LP_METADATA_MAGIC   0x414c5030U
#define LP_TARGET_LINEAR    0U
#define EROFS_SUPER_MAGIC   0xE0F5E1E2U

static uint16_t rd16(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t rd32(const uint8_t *p) {
    return (uint32_t)p[0] |
           ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) |
           ((uint32_t)p[3] << 24);
}

static uint64_t rd64(const uint8_t *p) {
    return (uint64_t)rd32(p) | ((uint64_t)rd32(p + 4) << 32);
}

static int pread_full(int fd, void *buf, size_t len, uint64_t off) {
    uint8_t *p = (uint8_t *)buf;
    size_t done = 0;
    while (done < len) {
        ssize_t n = pread(fd, p + done, len - done, (off_t)(off + done));
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        done += (size_t)n;
    }
    return 0;
}

struct lp_part {
    char     name[37];
    uint64_t start_sec;
    uint64_t num_sec;
    int      valid;
};

int main(int argc, char **argv) {
    int verbose = 0;
    const char *path = NULL;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-v") == 0 || strcmp(argv[i], "--fingerprint") == 0) {
            verbose = 1;
        } else if (!path) {
            path = argv[i];
        } else {
            fprintf(stderr, "Usage: %s [-v] <super-device-or-image>\n", argv[0]);
            return 1;
        }
    }
    if (!path) {
        fprintf(stderr, "Usage: %s [-v] <super-device-or-image>\n", argv[0]);
        return 1;
    }

    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        fprintf(stderr, "x13s_lplayout: open(%s): %s\n", path, strerror(errno));
        return 1;
    }

    /* Locate LP geometry at primary (4096) or backup (8192) offset */
    uint8_t geo[64];
    int geo_ok = 0;
    uint32_t max_meta_size = 0;
    const uint64_t geo_offs[2] = { 4096ULL, 8192ULL };
    for (int i = 0; i < 2; i++) {
        if (pread_full(fd, geo, sizeof(geo), geo_offs[i]) == 0 &&
            rd32(geo + 0) == LP_GEOMETRY_MAGIC) {
            max_meta_size = rd32(geo + 40);
            geo_ok = 1;
            break;
        }
    }
    if (!geo_ok || max_meta_size < 256U || max_meta_size > (16U * 1024U * 1024U)) {
        fprintf(stderr, "x13s_lplayout: LP metadata geometry not found in %s\n", path);
        close(fd);
        return 1;
    }

    /* Primary LP metadata slot 0 starts at 12288 (0x3000) */
    uint8_t hdr[256];
    if (pread_full(fd, hdr, sizeof(hdr), 12288ULL) != 0 ||
        rd32(hdr + 0) != LP_METADATA_MAGIC) {
        fprintf(stderr, "x13s_lplayout: LP metadata header magic mismatch in %s\n", path);
        close(fd);
        return 1;
    }

    uint32_t hdr_size    = rd32(hdr + 8);
    uint32_t tables_size = rd32(hdr + 44);
    uint32_t p_off       = rd32(hdr + 80);
    uint32_t p_num       = rd32(hdr + 84);
    uint32_t p_esize     = rd32(hdr + 88);
    uint32_t e_off       = rd32(hdr + 92);
    uint32_t e_num       = rd32(hdr + 96);
    uint32_t e_esize     = rd32(hdr + 100);

    if (hdr_size < 128U || hdr_size > 4096U ||
        tables_size == 0U || tables_size > max_meta_size ||
        p_esize < 52U || e_esize < 24U) {
        fprintf(stderr, "x13s_lplayout: malformed LP header in %s\n", path);
        close(fd);
        return 1;
    }

    uint8_t *tables = (uint8_t *)malloc(tables_size);
    if (!tables) {
        fprintf(stderr, "x13s_lplayout: out of memory\n");
        close(fd);
        return 1;
    }
    if (pread_full(fd, tables, tables_size, 12288ULL + hdr_size) != 0) {
        fprintf(stderr, "x13s_lplayout: failed reading LP tables from %s\n", path);
        free(tables);
        close(fd);
        return 1;
    }

    static const char *const order[6] = {
        "system_a", "vendor_a", "product_a",
        "system_ext_a", "system_dlkm_a", "vendor_dlkm_a"
    };
    struct lp_part found[6];
    memset(found, 0, sizeof(found));

    for (uint32_t i = 0; i < p_num; i++) {
        uint64_t po = (uint64_t)p_off + (uint64_t)i * (uint64_t)p_esize;
        if (po + 52ULL > tables_size) break;

        char pname[37];
        memcpy(pname, tables + po, 36);
        pname[36] = '\0';

        uint32_t first_ext = rd32(tables + po + 40);
        uint32_t num_ext   = rd32(tables + po + 44);
        if (num_ext == 0U) continue;
        if (num_ext != 1U || first_ext >= e_num) continue;

        uint64_t eo = (uint64_t)e_off + (uint64_t)first_ext * (uint64_t)e_esize;
        if (eo + 24ULL > tables_size) continue;

        uint64_t num_sec     = rd64(tables + eo + 0);
        uint32_t target_type = rd32(tables + eo + 8);
        uint64_t target_data = rd64(tables + eo + 12);
        if (target_type != LP_TARGET_LINEAR || num_sec == 0ULL) continue;

        for (int k = 0; k < 6; k++) {
            if (strcmp(pname, order[k]) == 0) {
                snprintf(found[k].name, sizeof(found[k].name), "%s", pname);
                found[k].start_sec = target_data;
                found[k].num_sec   = num_sec;
                found[k].valid     = 1;
                break;
            }
        }
    }

    free(tables);

    if (!found[0].valid) {
        fprintf(stderr, "x13s_lplayout: system_a not found in %s\n", path);
        close(fd);
        return 1;
    }

    for (int k = 0; k < 6; k++) {
        if (!found[k].valid) continue;
        if (!verbose) {
            printf("%s %" PRIu64 " %" PRIu64 "\n",
                   found[k].name, found[k].start_sec, found[k].num_sec);
        } else {
            uint8_t sb[128];
            uint32_t magic = 0, crc = 0, blocks = 0;
            uint64_t btime = 0;
            uint16_t root_nid = 0;
            if (pread_full(fd, sb, sizeof(sb), found[k].start_sec * 512ULL + 1024ULL) == 0) {
                magic    = rd32(sb + 0);
                crc      = rd32(sb + 4);
                root_nid = rd16(sb + 14);
                btime    = rd64(sb + 24);
                blocks   = rd32(sb + 36);
            }
            if (magic == EROFS_SUPER_MAGIC) {
                printf("%s start=%" PRIu64 " sectors=%" PRIu64
                       " erofs_crc=%08x blocks=%u root=%u btime=%" PRIu64 "\n",
                       found[k].name, found[k].start_sec, found[k].num_sec,
                       crc, blocks, root_nid, btime);
            } else {
                printf("%s start=%" PRIu64 " sectors=%" PRIu64 " magic=%08x\n",
                       found[k].name, found[k].start_sec, found[k].num_sec, magic);
            }
        }
    }

    close(fd);
    return 0;
}
