/*
 * x13s_mk_gpt.c
 *
 * Self-contained UEFI/GPT partitioner for installing Googlebook OS onto the
 * Lenovo ThinkPad X13s internal NVMe SSD (or any target disk) from Stage 0.
 *
 * Creates the exact 6-partition Googlebook OS layout with fresh random Disk
 * and Partition GUIDs, valid Protective MBR, and valid Primary + Backup GPT
 * headers & CRC32s. Supports both 512-byte and 4096-byte logical sectors.
 *
 *   p1: esp      1024 MiB  (EFI System Partition: C12A7328-F81F-11D2-BA4B-00A0C93EC93B)
 *   p2: vbmeta_a    4 MiB  (Linux filesystem)
 *   p3: metadata   64 MiB  (Linux filesystem)
 *   p4: misc        4 MiB  (Linux filesystem)
 *   p5: super      <super_mib> MiB (default 12288 MiB = 12 GiB)
 *   p6: userdata   100% remaining disk space (1 MiB aligned)
 *
 * Usage: x13s_mk_gpt <block-device-or-image> [super_mib]
 */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <linux/blkpg.h>
#include <linux/fs.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>

#define NUM_GPT_ENTRIES 128U
#define ENTRY_SIZE      128U
#define MIB             (UINT64_C(1024) * UINT64_C(1024))

/* EFI System Partition GUID: C12A7328-F81F-11D2-BA4B-00A0C93EC93B (mixed-endian) */
static const uint8_t GUID_ESP[16] = {
    0x28, 0x73, 0x2A, 0xC1, 0x1F, 0xF8, 0xD2, 0x11,
    0xBA, 0x4B, 0x00, 0xA0, 0xC9, 0x3E, 0xC9, 0x3B
};

/* Linux Filesystem Data GUID: 0FC63DAF-8483-4772-8E79-3D69D8477DE4 (mixed-endian) */
static const uint8_t GUID_LINUX_FS[16] = {
    0xAF, 0x3D, 0xC6, 0x0F, 0x83, 0x84, 0x72, 0x47,
    0x8E, 0x79, 0x3D, 0x69, 0xD8, 0x47, 0x7D, 0xE4
};

struct __attribute__((packed)) gpt_header {
    char     signature[8];
    uint32_t revision;
    uint32_t header_size;
    uint32_t header_crc32;
    uint32_t reserved1;
    uint64_t current_lba;
    uint64_t alternate_lba;
    uint64_t first_usable_lba;
    uint64_t last_usable_lba;
    uint8_t  disk_guid[16];
    uint64_t partition_entry_lba;
    uint32_t num_partition_entries;
    uint32_t size_of_partition_entry;
    uint32_t partition_entry_array_crc32;
};

struct __attribute__((packed)) gpt_entry {
    uint8_t  type_guid[16];
    uint8_t  part_guid[16];
    uint64_t starting_lba;
    uint64_t ending_lba;
    uint64_t attributes;
    uint16_t name[36];
};

static uint32_t crc32_calc(const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    uint32_t crc = 0xFFFFFFFFU;
    for (size_t i = 0; i < len; i++) {
        crc ^= p[i];
        for (int b = 0; b < 8; b++)
            crc = (crc >> 1) ^ (0xEDB88320U & (uint32_t)(-(int32_t)(crc & 1U)));
    }
    return ~crc;
}

static int pwrite_full(int fd, const void *buf, size_t len, uint64_t off) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t done = 0;
    while (done < len) {
        ssize_t n = pwrite(fd, p + done, len - done, (off_t)(off + done));
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        done += (size_t)n;
    }
    return 0;
}

static void random_uuid_v4(uint8_t out[16]) {
    int rfd = open("/dev/urandom", O_RDONLY);
    ssize_t got = 0;
    if (rfd >= 0) {
        got = read(rfd, out, 16);
        close(rfd);
    }
    if (got != 16) {
        static uint64_t s = 0x9E3779B97F4A7C15ULL;
        for (int i = 0; i < 16; i++) {
            s ^= s >> 12; s ^= s << 25; s ^= s >> 27;
            out[i] = (uint8_t)((s * 0x2545F4914F6CDD1DULL) >> 56);
        }
    }
    /* RFC 4122 v4 bits (mixed-endian layout) */
    out[7] = (uint8_t)((out[7] & 0x0FU) | 0x40U);
    out[8] = (uint8_t)((out[8] & 0x3FU) | 0x80U);
}

static void set_part_entry(struct gpt_entry *e, const uint8_t type_guid[16],
                           uint64_t start_lba, uint64_t end_lba, const char *ascii_name) {
    memset(e, 0, sizeof(*e));
    memcpy(e->type_guid, type_guid, 16);
    random_uuid_v4(e->part_guid);
    e->starting_lba = start_lba;
    e->ending_lba = end_lba;
    e->attributes = 0;
    uint16_t tmp_name[36];
    memset(tmp_name, 0, sizeof(tmp_name));
    for (size_t i = 0; ascii_name[i] != '\0' && i < 36; i++)
        tmp_name[i] = (uint16_t)(unsigned char)ascii_name[i];
    memcpy(e->name, tmp_name, sizeof(tmp_name));
}

int main(int argc, char **argv) {
    if (argc < 2 || argc > 3) {
        fprintf(stderr, "Usage: %s <block-device-or-image> [super_mib]\n", argv[0]);
        return 1;
    }

    const char *path = argv[1];
    uint64_t super_mib = 12288ULL;
    if (argc == 3) {
        char *endp = NULL;
        super_mib = strtoull(argv[2], &endp, 10);
        if (!endp || *endp != '\0' || super_mib < 4ULL) {
            fprintf(stderr, "x13s_mk_gpt: invalid super_mib '%s'\n", argv[2]);
            return 1;
        }
    }

    int fd = open(path, O_RDWR);
    if (fd < 0) {
        fprintf(stderr, "x13s_mk_gpt: open(%s): %s\n", path, strerror(errno));
        return 1;
    }

    struct stat st;
    if (fstat(fd, &st) != 0) {
        fprintf(stderr, "x13s_mk_gpt: fstat: %s\n", strerror(errno));
        close(fd);
        return 1;
    }

    uint64_t disk_bytes = 0;
    uint32_t lba_size = 512U;
    if (S_ISBLK(st.st_mode)) {
        if (ioctl(fd, BLKGETSIZE64, &disk_bytes) != 0) {
            fprintf(stderr, "x13s_mk_gpt: BLKGETSIZE64: %s\n", strerror(errno));
            close(fd);
            return 1;
        }
        int ss = 512;
        if (ioctl(fd, BLKSSZGET, &ss) == 0 && (ss == 512 || ss == 4096))
            lba_size = (uint32_t)ss;
    } else if (S_ISREG(st.st_mode)) {
        disk_bytes = (uint64_t)st.st_size;
        const char *env_ss = getenv("X13S_GPT_SECTOR_SIZE");
        if (env_ss && atoi(env_ss) == 4096)
            lba_size = 4096U;
    } else {
        fprintf(stderr, "x13s_mk_gpt: unsupported target type\n");
        close(fd);
        return 1;
    }

    uint64_t esp_mib = 1024ULL;
    uint64_t vbmeta_mib = 4ULL;
    uint64_t meta_mib = 64ULL;
    uint64_t misc_mib = 4ULL;
    if (getenv("X13S_GPT_TEST_SMALL")) {
        esp_mib = 8ULL;
        vbmeta_mib = 1ULL;
        meta_mib = 2ULL;
        misc_mib = 1ULL;
    }

    uint64_t min_bytes = (1ULL + esp_mib + vbmeta_mib + meta_mib + misc_mib + super_mib + 4ULL) * MIB;
    if (disk_bytes < min_bytes) {
        fprintf(stderr, "x13s_mk_gpt: target disk too small (%" PRIu64 " MiB < %" PRIu64 " MiB)\n",
                disk_bytes / MIB, min_bytes / MIB);
        close(fd);
        return 1;
    }

    uint64_t total_lbas = disk_bytes / lba_size;
    uint64_t lbas_per_mib = MIB / lba_size;
    size_t entries_bytes = (size_t)NUM_GPT_ENTRIES * (size_t)ENTRY_SIZE; /* 16384 bytes */
    uint64_t entries_lbas = (entries_bytes + lba_size - 1U) / lba_size;

    uint64_t first_usable = 2ULL + entries_lbas;
    uint64_t backup_hdr_lba = total_lbas - 1ULL;
    uint64_t backup_entries_lba = backup_hdr_lba - entries_lbas;
    uint64_t last_usable = backup_entries_lba - 1ULL;

    /* Lay out all 6 partitions on 1 MiB boundaries */
    uint64_t cur = lbas_per_mib; /* Start at 1 MiB */
    if (cur < first_usable) cur = first_usable;

    struct part_spec {
        const char *name;
        const uint8_t *type_guid;
        uint64_t start_lba;
        uint64_t end_lba;
    } specs[6];

    specs[0].name = "esp";      specs[0].type_guid = GUID_ESP;      specs[0].start_lba = cur; cur += esp_mib * lbas_per_mib;    specs[0].end_lba = cur - 1ULL;
    specs[1].name = "vbmeta_a"; specs[1].type_guid = GUID_LINUX_FS; specs[1].start_lba = cur; cur += vbmeta_mib * lbas_per_mib; specs[1].end_lba = cur - 1ULL;
    specs[2].name = "metadata"; specs[2].type_guid = GUID_LINUX_FS; specs[2].start_lba = cur; cur += meta_mib * lbas_per_mib;   specs[2].end_lba = cur - 1ULL;
    specs[3].name = "misc";     specs[3].type_guid = GUID_LINUX_FS; specs[3].start_lba = cur; cur += misc_mib * lbas_per_mib;   specs[3].end_lba = cur - 1ULL;
    specs[4].name = "super";    specs[4].type_guid = GUID_LINUX_FS; specs[4].start_lba = cur; cur += super_mib * lbas_per_mib;  specs[4].end_lba = cur - 1ULL;

    /* userdata fills 100% of remaining usable space, aligned down to 1 MiB boundary */
    uint64_t ud_end = ((last_usable + 1ULL) / lbas_per_mib) * lbas_per_mib - 1ULL;
    if (ud_end <= cur) ud_end = last_usable;
    specs[5].name = "userdata"; specs[5].type_guid = GUID_LINUX_FS; specs[5].start_lba = cur; specs[5].end_lba = ud_end;

    uint8_t *entries_buf = (uint8_t *)calloc(1, entries_lbas * lba_size);
    uint8_t *mbr_sec     = (uint8_t *)calloc(1, lba_size);
    uint8_t *prim_sec    = (uint8_t *)calloc(1, lba_size);
    uint8_t *back_sec    = (uint8_t *)calloc(1, lba_size);
    uint8_t *zero_buf    = (uint8_t *)calloc(1, 64 * 1024);
    if (!entries_buf || !mbr_sec || !prim_sec || !back_sec || !zero_buf) {
        fprintf(stderr, "x13s_mk_gpt: out of memory\n");
        close(fd);
        return 1;
    }

    struct gpt_entry *ents = (struct gpt_entry *)entries_buf;
    for (int i = 0; i < 6; i++)
        set_part_entry(&ents[i], specs[i].type_guid, specs[i].start_lba, specs[i].end_lba, specs[i].name);

    uint32_t entries_crc = crc32_calc(entries_buf, entries_bytes);

    /* Protective MBR (LBA 0) */
    mbr_sec[446 + 0] = 0x00;
    mbr_sec[446 + 1] = 0x00;
    mbr_sec[446 + 2] = 0x02;
    mbr_sec[446 + 3] = 0x00;
    mbr_sec[446 + 4] = 0xEE; /* GPT Protective MBR */
    mbr_sec[446 + 5] = 0xFF;
    mbr_sec[446 + 6] = 0xFF;
    mbr_sec[446 + 7] = 0xFF;
    uint32_t pmbr_start = 1U;
    uint64_t pmbr_sz64 = total_lbas - 1ULL;
    uint32_t pmbr_sz = (pmbr_sz64 > 0xFFFFFFFFULL) ? 0xFFFFFFFFU : (uint32_t)pmbr_sz64;
    memcpy(mbr_sec + 446 + 8,  &pmbr_start, 4);
    memcpy(mbr_sec + 446 + 12, &pmbr_sz,    4);
    mbr_sec[510] = 0x55;
    mbr_sec[511] = 0xAA;

    /* Primary GPT Header (LBA 1) */
    struct gpt_header hdr;
    memset(&hdr, 0, sizeof(hdr));
    memcpy(hdr.signature, "EFI PART", 8);
    hdr.revision = 0x00010000U;
    hdr.header_size = sizeof(hdr);
    hdr.current_lba = 1ULL;
    hdr.alternate_lba = backup_hdr_lba;
    hdr.first_usable_lba = first_usable;
    hdr.last_usable_lba = last_usable;
    random_uuid_v4(hdr.disk_guid);
    hdr.partition_entry_lba = 2ULL;
    hdr.num_partition_entries = NUM_GPT_ENTRIES;
    hdr.size_of_partition_entry = ENTRY_SIZE;
    hdr.partition_entry_array_crc32 = entries_crc;
    memcpy(prim_sec, &hdr, sizeof(hdr));
    hdr.header_crc32 = crc32_calc(prim_sec, hdr.header_size);
    memcpy(prim_sec, &hdr, sizeof(hdr));

    /* Backup GPT Header (last LBA) */
    struct gpt_header bhdr = hdr;
    bhdr.current_lba = backup_hdr_lba;
    bhdr.alternate_lba = 1ULL;
    bhdr.partition_entry_lba = backup_entries_lba;
    bhdr.header_crc32 = 0;
    memcpy(back_sec, &bhdr, sizeof(bhdr));
    bhdr.header_crc32 = crc32_calc(back_sec, bhdr.header_size);
    memcpy(back_sec, &bhdr, sizeof(bhdr));

    /* Wipe first 64 KiB of each new partition to clear stale filesystem signatures */
    for (int i = 0; i < 6; i++) {
        (void)pwrite_full(fd, zero_buf, 64 * 1024, specs[i].start_lba * lba_size);
    }

    /* Write PMBR, primary GPT, and backup GPT */
    if (pwrite_full(fd, mbr_sec, lba_size, 0) != 0 ||
        pwrite_full(fd, entries_buf, entries_lbas * lba_size, 2ULL * lba_size) != 0 ||
        pwrite_full(fd, prim_sec, lba_size, 1ULL * lba_size) != 0 ||
        pwrite_full(fd, entries_buf, entries_lbas * lba_size, backup_entries_lba * lba_size) != 0 ||
        pwrite_full(fd, back_sec, lba_size, backup_hdr_lba * lba_size) != 0) {
        fprintf(stderr, "x13s_mk_gpt: write failed: %s\n", strerror(errno));
        close(fd);
        return 1;
    }

    fsync(fd);

    /* Ask kernel to re-read the partition table */
    if (S_ISBLK(st.st_mode)) {
        if (ioctl(fd, BLKRRPART, 0) != 0) {
            fprintf(stderr, "x13s_mk_gpt: BLKRRPART warning: %s\n", strerror(errno));
        }
    }

    printf("x13s_mk_gpt: partitioned %s (%" PRIu64 " MiB, lba=%u):\n",
           path, disk_bytes / MIB, lba_size);
    for (int i = 0; i < 6; i++) {
        uint64_t pmib = ((specs[i].end_lba - specs[i].start_lba + 1ULL) * lba_size) / MIB;
        printf("  p%d %-10s start=%-10" PRIu64 " end=%-10" PRIu64 " (%" PRIu64 " MiB)\n",
               i + 1, specs[i].name, specs[i].start_lba, specs[i].end_lba, pmib);
    }

    free(entries_buf);
    free(mbr_sec);
    free(prim_sec);
    free(back_sec);
    free(zero_buf);
    close(fd);
    return 0;
}
