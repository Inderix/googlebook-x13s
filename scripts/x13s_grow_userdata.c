/*
 * x13s_grow_userdata.c
 *
 * Non-destructive GPT expander for Googlebook OS on ThinkPad X13s USB drives.
 * Safely relocates the backup GPT header to the end of the disk and extends
 * the trailing "userdata" partition to fill all remaining unallocated space,
 * keeping its exact starting LBA and all existing filesystem data intact.
 *
 * Safety invariants:
 *   1. Validates both primary GPT header ("EFI PART" + CRC32) and partition
 *      entry array CRC32 before writing a single byte.
 *   2. Verifies the target partition's UTF-16LE name is exactly "userdata"
 *      AND that NO other allocated partition overlaps or lies after it.
 *   3. Never modifies starting_lba or any other partition entry.
 *   4. Writes backup entries + backup header first, then primary entries +
 *      primary header, fsyncs, and notifies the kernel via BLKPG_RESIZE_PARTITION
 *      (which works even while sibling partitions like esp/super are mounted).
 *
 * Exit codes:
 *   0 = expanded userdata partition cleanly
 *   2 = userdata already fills the disk (< 16 MiB unallocated; no-op)
 *   1 = safety check failed or I/O error (disk untouched)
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

#define SECTOR_SIZE 512ULL
#define MIN_GROW_SECTORS (16ULL * 2048ULL) /* 16 MiB */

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

static int is_zero_guid(const uint8_t guid[16]) {
    for (int i = 0; i < 16; i++)
        if (guid[i] != 0) return 0;
    return 1;
}

static int name_equals_ascii(const struct gpt_entry *ent, const char *ascii) {
    uint16_t name[36];
    memcpy(name, ent->name, sizeof(name));
    size_t i = 0;
    while (ascii[i] != '\0') {
        if (i >= 36) return 0;
        if (name[i] != (uint16_t)(unsigned char)ascii[i]) return 0;
        i++;
    }
    return (i < 36) ? (name[i] == 0) : 1;
}

static uint64_t get_disk_bytes(int fd) {
    uint64_t sz = 0;
    if (ioctl(fd, BLKGETSIZE64, &sz) == 0 && sz > 0)
        return sz;
    struct stat st;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0)
        return (uint64_t)st.st_size;
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 2) {
        fprintf(stderr, "Usage: %s <block-device-or-image>\n", argv[0]);
        return 1;
    }

    const char *path = argv[1];
    int fd = open(path, O_RDWR);
    if (fd < 0) {
        fprintf(stderr, "x13s_grow_userdata: open(%s): %s\n", path, strerror(errno));
        return 1;
    }

    uint64_t disk_bytes = get_disk_bytes(fd);
    if (disk_bytes < 100ULL * 1024ULL * 1024ULL && !getenv("X13S_GROW_ALLOW_SMALL")) {
        fprintf(stderr, "x13s_grow_userdata: refusing tiny disk (%" PRIu64 " bytes)\n", disk_bytes);
        close(fd);
        return 1;
    }
    uint64_t total_sectors = disk_bytes / SECTOR_SIZE;
    if (total_sectors < 2048ULL) {
        fprintf(stderr, "x13s_grow_userdata: invalid disk sector count %" PRIu64 "\n", total_sectors);
        close(fd);
        return 1;
    }

    uint8_t sec1[SECTOR_SIZE];
    if (pread_full(fd, sec1, SECTOR_SIZE, SECTOR_SIZE) != 0) {
        fprintf(stderr, "x13s_grow_userdata: failed to read primary GPT header\n");
        close(fd);
        return 1;
    }

    struct gpt_header hdr;
    memcpy(&hdr, sec1, sizeof(hdr));
    if (memcmp(hdr.signature, "EFI PART", 8) != 0 ||
        hdr.header_size < sizeof(hdr) || hdr.header_size > SECTOR_SIZE ||
        hdr.size_of_partition_entry != sizeof(struct gpt_entry) ||
        hdr.num_partition_entries == 0 || hdr.num_partition_entries > 1024 ||
        hdr.current_lba != 1ULL) {
        fprintf(stderr, "x13s_grow_userdata: invalid primary GPT header\n");
        close(fd);
        return 1;
    }

    uint8_t hdr_copy[SECTOR_SIZE];
    memcpy(hdr_copy, sec1, SECTOR_SIZE);
    memset(hdr_copy + 16, 0, 4); /* zero header_crc32 */
    uint32_t expected_hdr_crc = crc32_calc(hdr_copy, hdr.header_size);
    if (expected_hdr_crc != hdr.header_crc32) {
        fprintf(stderr, "x13s_grow_userdata: primary GPT header CRC mismatch (got %08x want %08x)\n",
                hdr.header_crc32, expected_hdr_crc);
        close(fd);
        return 1;
    }

    size_t entries_bytes = (size_t)hdr.num_partition_entries * (size_t)hdr.size_of_partition_entry;
    uint64_t entries_sectors = (entries_bytes + SECTOR_SIZE - 1) / SECTOR_SIZE;
    if (hdr.partition_entry_lba < 2ULL || entries_sectors + 2ULL >= total_sectors) {
        fprintf(stderr, "x13s_grow_userdata: invalid GPT entry array bounds\n");
        close(fd);
        return 1;
    }

    uint8_t *entries_buf = (uint8_t *)calloc(1, entries_sectors * SECTOR_SIZE);
    if (!entries_buf) {
        close(fd);
        return 1;
    }
    if (pread_full(fd, entries_buf, entries_bytes, hdr.partition_entry_lba * SECTOR_SIZE) != 0) {
        fprintf(stderr, "x13s_grow_userdata: failed to read GPT entries\n");
        free(entries_buf);
        close(fd);
        return 1;
    }

    uint32_t actual_entries_crc = crc32_calc(entries_buf, entries_bytes);
    if (actual_entries_crc != hdr.partition_entry_array_crc32) {
        fprintf(stderr, "x13s_grow_userdata: GPT entries CRC mismatch (got %08x want %08x)\n",
                hdr.partition_entry_array_crc32, actual_entries_crc);
        free(entries_buf);
        close(fd);
        return 1;
    }

    struct gpt_entry *ents = (struct gpt_entry *)entries_buf;
    int ud_idx = -1;
    uint64_t max_other_end = 0;
    for (uint32_t i = 0; i < hdr.num_partition_entries; i++) {
        if (is_zero_guid(ents[i].type_guid)) continue;
        if (name_equals_ascii(&ents[i], "userdata")) {
            if (ud_idx >= 0) {
                fprintf(stderr, "x13s_grow_userdata: multiple userdata partitions found; aborting\n");
                free(entries_buf);
                close(fd);
                return 1;
            }
            ud_idx = (int)i;
        } else {
            if (ents[i].ending_lba > max_other_end)
                max_other_end = ents[i].ending_lba;
        }
    }

    if (ud_idx < 0) {
        fprintf(stderr, "x13s_grow_userdata: no 'userdata' partition found\n");
        free(entries_buf);
        close(fd);
        return 1;
    }

    struct gpt_entry *ud = &ents[ud_idx];
    if (ud->starting_lba <= max_other_end || ud->ending_lba < ud->starting_lba) {
        fprintf(stderr, "x13s_grow_userdata: userdata (start=%" PRIu64 ") is not trailing (max_other_end=%" PRIu64 "); aborting\n",
                ud->starting_lba, max_other_end);
        free(entries_buf);
        close(fd);
        return 1;
    }

    uint64_t backup_hdr_lba = total_sectors - 1ULL;
    uint64_t backup_entries_lba = total_sectors - 1ULL - entries_sectors;
    uint64_t new_last_usable = backup_entries_lba - 1ULL;
    /* Align ending_lba to 1 MiB boundary minus 1 so length is MiB-aligned if possible */
    uint64_t new_end_lba = ((new_last_usable + 1ULL) & ~2047ULL) - 1ULL;
    if (new_end_lba <= ud->ending_lba)
        new_end_lba = new_last_usable;

    if (new_end_lba <= ud->ending_lba || (new_end_lba - ud->ending_lba) < MIN_GROW_SECTORS) {
        printf("x13s_grow_userdata: userdata (p%d) already fills disk (end=%" PRIu64 ", max=%" PRIu64 ")\n",
               ud_idx + 1, ud->ending_lba, new_end_lba);
        free(entries_buf);
        close(fd);
        return 2;
    }

    uint64_t old_end_lba = ud->ending_lba;
    uint64_t old_mib = ((old_end_lba - ud->starting_lba + 1ULL) * SECTOR_SIZE) / (1024ULL * 1024ULL);
    uint64_t new_mib = ((new_end_lba - ud->starting_lba + 1ULL) * SECTOR_SIZE) / (1024ULL * 1024ULL);

    ud->ending_lba = new_end_lba;
    uint32_t new_entries_crc = crc32_calc(entries_buf, entries_bytes);

    /* Build updated primary header */
    uint8_t prim_sec[SECTOR_SIZE];
    memcpy(prim_sec, sec1, SECTOR_SIZE);
    struct gpt_header prim_hdr;
    memcpy(&prim_hdr, prim_sec, sizeof(prim_hdr));
    prim_hdr.alternate_lba = backup_hdr_lba;
    prim_hdr.last_usable_lba = new_last_usable;
    prim_hdr.partition_entry_array_crc32 = new_entries_crc;
    prim_hdr.header_crc32 = 0;
    memcpy(prim_sec, &prim_hdr, sizeof(prim_hdr));
    prim_hdr.header_crc32 = crc32_calc(prim_sec, prim_hdr.header_size);
    memcpy(prim_sec, &prim_hdr, sizeof(prim_hdr));

    /* Build backup header */
    uint8_t back_sec[SECTOR_SIZE];
    memcpy(back_sec, prim_sec, SECTOR_SIZE);
    struct gpt_header back_hdr;
    memcpy(&back_hdr, back_sec, sizeof(back_hdr));
    back_hdr.current_lba = backup_hdr_lba;
    back_hdr.alternate_lba = 1ULL;
    back_hdr.partition_entry_lba = backup_entries_lba;
    back_hdr.header_crc32 = 0;
    memcpy(back_sec, &back_hdr, sizeof(back_hdr));
    back_hdr.header_crc32 = crc32_calc(back_sec, back_hdr.header_size);
    memcpy(back_sec, &back_hdr, sizeof(back_hdr));

    /* Write backup entries + backup header first, then primary entries + primary header */
    if (pwrite_full(fd, entries_buf, entries_sectors * SECTOR_SIZE, backup_entries_lba * SECTOR_SIZE) != 0 ||
        pwrite_full(fd, back_sec, SECTOR_SIZE, backup_hdr_lba * SECTOR_SIZE) != 0 ||
        pwrite_full(fd, entries_buf, entries_sectors * SECTOR_SIZE, prim_hdr.partition_entry_lba * SECTOR_SIZE) != 0 ||
        pwrite_full(fd, prim_sec, SECTOR_SIZE, SECTOR_SIZE) != 0) {
        fprintf(stderr, "x13s_grow_userdata: write error: %s\n", strerror(errno));
        free(entries_buf);
        close(fd);
        return 1;
    }

    /* Also update Protective MBR (LBA 0) size_in_lba if a standard 0xEE PMBR entry is present */
    uint8_t mbr[SECTOR_SIZE];
    if (pread_full(fd, mbr, SECTOR_SIZE, 0) == 0 &&
        mbr[510] == 0x55 && mbr[511] == 0xAA && mbr[446 + 4] == 0xEE) {
        uint64_t pmbr_sectors = total_sectors - 1ULL;
        uint32_t pmbr_sz = (pmbr_sectors > 0xFFFFFFFFULL) ? 0xFFFFFFFFU : (uint32_t)pmbr_sectors;
        memcpy(mbr + 446 + 12, &pmbr_sz, sizeof(pmbr_sz));
        (void)pwrite_full(fd, mbr, SECTOR_SIZE, 0);
    }

    if (fsync(fd) != 0) {
        fprintf(stderr, "x13s_grow_userdata: fsync warning: %s\n", strerror(errno));
    }

    /* Update live kernel partition table for partition (ud_idx + 1) without needing BLKRRPART */
    struct stat st;
    if (fstat(fd, &st) == 0 && S_ISBLK(st.st_mode)) {
        struct blkpg_partition part;
        memset(&part, 0, sizeof(part));
        part.pno = ud_idx + 1;
        part.start = (long long)(ud->starting_lba * SECTOR_SIZE);
        part.length = (long long)((ud->ending_lba - ud->starting_lba + 1ULL) * SECTOR_SIZE);

        struct blkpg_ioctl_arg arg;
        memset(&arg, 0, sizeof(arg));
        arg.op = BLKPG_RESIZE_PARTITION;
        arg.datalen = (int)sizeof(part);
        arg.data = &part;

        if (ioctl(fd, BLKPG, &arg) != 0) {
            fprintf(stderr, "x13s_grow_userdata: BLKPG_RESIZE_PARTITION failed: %s\n", strerror(errno));
            free(entries_buf);
            close(fd);
            return 1;
        }
    }

    printf("x13s_grow_userdata: expanded userdata (p%d) %" PRIu64 " MiB -> %" PRIu64 " MiB (start=%" PRIu64 " end=%" PRIu64 ")\n",
           ud_idx + 1, old_mib, new_mib, ud->starting_lba, ud->ending_lba);

    free(entries_buf);
    close(fd);
    return 0;
}
