// SPDX-License-Identifier: GPL-2.0+
/*
 * SEAVO CB-A01-A Android first-stage userdata GPT auto-expander.
 *
 * Installed as /init in the Android ramdisk, wrapping /init.real.
 * On first boot (in either direct whole-disk or RKdev-mapped eMMC layout),
 * if the last GPT partition on /dev/mmcblk0 is named "userdata" and does not
 * yet reach the end of the eMMC, this tool expands that single partition entry,
 * relocates the backup GPT to the end of the disk, notifies the kernel via
 * BLKPG_RESIZE_PARTITION, and immediately execs /init.real so Android fs_mgr
 * formats the full userdata capacity as F2FS.
 */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/blkpg.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef BLKGETSIZE64
#define BLKGETSIZE64 _IOR(0x12, 114, size_t)
#endif
#ifndef BLKRRPART
#define BLKRRPART _IO(0x12, 95)
#endif

#define SECTOR_SIZE 512ULL
#define GPT_ENTRIES_MAX 128
#define GPT_ENTRY_SIZE 128

struct __attribute__((packed)) gpt_header {
	uint8_t  signature[8];
	uint32_t revision;
	uint32_t header_size;
	uint32_t header_crc32;
	uint32_t reserved;
	uint64_t current_lba;
	uint64_t backup_lba;
	uint64_t first_usable_lba;
	uint64_t last_usable_lba;
	uint8_t  disk_guid[16];
	uint64_t entries_lba;
	uint32_t num_entries;
	uint32_t entry_size;
	uint32_t entries_crc32;
};

struct __attribute__((packed)) gpt_entry {
	uint8_t  type_guid[16];
	uint8_t  part_guid[16];
	uint64_t first_lba;
	uint64_t last_lba;
	uint64_t attrs;
	uint16_t name[36];
};

static void klog(const char *fmt, ...)
{
	int fd = open("/dev/kmsg", O_WRONLY | O_CLOEXEC);
	if (fd < 0)
		return;
	char buf[256];
	int n = snprintf(buf, sizeof(buf), "<6>seavo-grow-userdata: ");
	va_list ap;
	va_start(ap, fmt);
	n += vsnprintf(buf + n, sizeof(buf) - (size_t)n, fmt, ap);
	va_end(ap);
	if (n > 0) {
		if ((size_t)n >= sizeof(buf))
			n = (int)sizeof(buf) - 1;
		if (write(fd, buf, (size_t)n) < 0) {
			/* ignore kmsg write error */
		}
	}
	close(fd);
}

static uint32_t crc32_ieee(const void *data, size_t len)
{
	const uint8_t *p = (const uint8_t *)data;
	uint32_t crc = 0xffffffffU;
	for (size_t i = 0; i < len; i++) {
		crc ^= p[i];
		for (int b = 0; b < 8; b++)
			crc = (crc >> 1) ^ (0xedb88320U & (-(int32_t)(crc & 1U)));
	}
	return ~crc;
}

static int is_zero(const uint8_t *p, size_t n)
{
	for (size_t i = 0; i < n; i++)
		if (p[i] != 0)
			return 0;
	return 1;
}

static int name_equals_ascii(const uint16_t *u16, const char *ascii)
{
	size_t i = 0;
	for (; ascii[i] && i < 36; i++)
		if (u16[i] != (uint16_t)(uint8_t)ascii[i])
			return 0;
	return ascii[i] == '\0' && (i == 36 || u16[i] == 0);
}

static int pread_full(int fd, void *buf, size_t len, off_t off)
{
	uint8_t *p = (uint8_t *)buf;
	size_t done = 0;
	while (done < len) {
		ssize_t r = pread(fd, p + done, len - done, off + (off_t)done);
		if (r <= 0)
			return -1;
		done += (size_t)r;
	}
	return 0;
}

static int pwrite_full(int fd, const void *buf, size_t len, off_t off)
{
	const uint8_t *p = (const uint8_t *)buf;
	size_t done = 0;
	while (done < len) {
		ssize_t r = pwrite(fd, p + done, len - done, off + (off_t)done);
		if (r <= 0)
			return -1;
		done += (size_t)r;
	}
	return 0;
}

static void try_grow_userdata(void)
{
	int mounted_dev = 0;
	if (access("/dev/mmcblk0", F_OK) != 0) {
		mkdir("/dev", 0755);
		if (mount("devtmpfs", "/dev", "devtmpfs", 0, NULL) == 0)
			mounted_dev = 1;
	}

	int fd = -1;
	for (int tries = 0; tries < 30; tries++) {
		fd = open("/dev/mmcblk0", O_RDWR | O_CLOEXEC);
		if (fd >= 0)
			break;
		usleep(100000);
	}
	if (fd < 0) {
		klog("unable to open /dev/mmcblk0: errno=%d\n", errno);
		goto out_umount;
	}

	uint64_t disk_bytes = 0;
	if (ioctl(fd, BLKGETSIZE64, &disk_bytes) != 0 || disk_bytes < 64ULL * 1024 * 1024) {
		klog("invalid mmcblk0 size=%llu\n", (unsigned long long)disk_bytes);
		goto out_close;
	}
	uint64_t disk_sectors = disk_bytes / SECTOR_SIZE;

	uint8_t mbr[512];
	uint8_t hdr_sec[512];
	if (pread_full(fd, mbr, 512, 0) != 0 || pread_full(fd, hdr_sec, 512, 512) != 0) {
		klog("failed reading MBR/GPT header\n");
		goto out_close;
	}

	struct gpt_header hdr;
	memcpy(&hdr, hdr_sec, sizeof(hdr));
	if (memcmp(hdr.signature, "EFI PART", 8) != 0 ||
	    hdr.header_size < 92 || hdr.header_size > 512 ||
	    hdr.num_entries == 0 || hdr.num_entries > GPT_ENTRIES_MAX ||
	    hdr.entry_size != GPT_ENTRY_SIZE || hdr.entries_lba != 2) {
		klog("unsupported GPT header\n");
		goto out_close;
	}

	uint32_t saved_hcrc = hdr.header_crc32;
	hdr.header_crc32 = 0;
	memcpy(hdr_sec, &hdr, sizeof(hdr));
	if (crc32_ieee(hdr_sec, hdr.header_size) != saved_hcrc) {
		klog("primary GPT header CRC mismatch\n");
		goto out_close;
	}
	hdr.header_crc32 = saved_hcrc;

	size_t table_bytes = (size_t)hdr.num_entries * hdr.entry_size;
	struct gpt_entry entries[GPT_ENTRIES_MAX];
	if (pread_full(fd, entries, table_bytes, (off_t)(hdr.entries_lba * SECTOR_SIZE)) != 0) {
		klog("failed reading GPT entries\n");
		goto out_close;
	}
	if (crc32_ieee(entries, table_bytes) != hdr.entries_crc32) {
		klog("primary GPT entries CRC mismatch\n");
		goto out_close;
	}

	int last_idx = -1;
	uint64_t max_end = 0;
	for (uint32_t i = 0; i < hdr.num_entries; i++) {
		if (is_zero(entries[i].type_guid, 16))
			continue;
		if (entries[i].last_lba >= max_end) {
			max_end = entries[i].last_lba;
			last_idx = (int)i;
		}
	}
	uint16_t part_name[36];
	if (last_idx >= 0)
		memcpy(part_name, entries[last_idx].name, sizeof(part_name));
	if (last_idx < 0 || !name_equals_ascii(part_name, "userdata")) {
		klog("last GPT partition is not userdata (idx=%d), skipping\n", last_idx);
		goto out_close;
	}

	uint64_t table_sectors = (table_bytes + SECTOR_SIZE - 1) / SECTOR_SIZE;
	uint64_t new_backup_lba = disk_sectors - 1;
	uint64_t new_backup_entries_lba = new_backup_lba - table_sectors;
	uint64_t new_last_usable = new_backup_entries_lba - 1;
	/* Align userdata end down to 1 MiB (2048 sectors) boundary */
	uint64_t target_end = ((new_last_usable + 1) / 2048ULL) * 2048ULL - 1;
	if (target_end > new_last_usable)
		target_end = new_last_usable;

	if (entries[last_idx].last_lba >= target_end && hdr.backup_lba == new_backup_lba) {
		klog("userdata p%d already expanded (end=%llu)\n",
		     last_idx + 1, (unsigned long long)entries[last_idx].last_lba);
		goto out_close;
	}
	if (target_end <= entries[last_idx].first_lba) {
		klog("invalid target_end=%llu\n", (unsigned long long)target_end);
		goto out_close;
	}

	uint64_t old_end = entries[last_idx].last_lba;
	entries[last_idx].last_lba = target_end;

	uint32_t new_ecrc = crc32_ieee(entries, table_bytes);

	/* Update Primary GPT header */
	hdr.backup_lba = new_backup_lba;
	hdr.last_usable_lba = new_last_usable;
	hdr.entries_crc32 = new_ecrc;
	hdr.header_crc32 = 0;
	memset(hdr_sec, 0, sizeof(hdr_sec));
	memcpy(hdr_sec, &hdr, sizeof(hdr));
	hdr.header_crc32 = crc32_ieee(hdr_sec, hdr.header_size);
	memcpy(hdr_sec, &hdr, sizeof(hdr));

	/* Build Backup GPT header */
	struct gpt_header bak = hdr;
	bak.current_lba = new_backup_lba;
	bak.backup_lba = 1;
	bak.entries_lba = new_backup_entries_lba;
	bak.header_crc32 = 0;
	uint8_t bak_sec[512];
	memset(bak_sec, 0, sizeof(bak_sec));
	memcpy(bak_sec, &bak, sizeof(bak));
	bak.header_crc32 = crc32_ieee(bak_sec, bak.header_size);
	memcpy(bak_sec, &bak, sizeof(bak));

	/* Update Protective MBR sector count if protective */
	if (mbr[446 + 4] == 0xee) {
		uint32_t pmbr_secs = (disk_sectors - 1 > 0xffffffffULL)
					     ? 0xffffffffU
					     : (uint32_t)(disk_sectors - 1);
		memcpy(mbr + 446 + 12, &pmbr_secs, 4);
	}

	/* Write backup first, then primary, then PMBR */
	if (pwrite_full(fd, entries, table_bytes, (off_t)(new_backup_entries_lba * SECTOR_SIZE)) != 0 ||
	    pwrite_full(fd, bak_sec, 512, (off_t)(new_backup_lba * SECTOR_SIZE)) != 0 ||
	    pwrite_full(fd, entries, table_bytes, (off_t)(hdr.entries_lba * SECTOR_SIZE)) != 0 ||
	    pwrite_full(fd, hdr_sec, 512, 512) != 0 ||
	    pwrite_full(fd, mbr, 512, 0) != 0) {
		klog("failed writing expanded GPT\n");
		goto out_close;
	}
	fsync(fd);

	/* Inform kernel of resized userdata partition */
	struct blkpg_partition bpart;
	memset(&bpart, 0, sizeof(bpart));
	bpart.pno = last_idx + 1;
	bpart.start = (long long)(entries[last_idx].first_lba * SECTOR_SIZE);
	bpart.length = (long long)((target_end - entries[last_idx].first_lba + 1) * SECTOR_SIZE);
	struct blkpg_ioctl_arg barg;
	barg.op = BLKPG_RESIZE_PARTITION;
	barg.flags = 0;
	barg.datalen = sizeof(bpart);
	barg.data = &bpart;
	if (ioctl(fd, BLKPG, &barg) != 0) {
		klog("BLKPG_RESIZE_PARTITION p%d failed (errno=%d), trying BLKRRPART\n",
		     last_idx + 1, errno);
		(void)ioctl(fd, BLKRRPART, 0);
	}

	klog("expanded userdata p%d: %llu -> %llu sectors (%llu MiB)\n",
	     last_idx + 1,
	     (unsigned long long)(old_end - entries[last_idx].first_lba + 1),
	     (unsigned long long)(target_end - entries[last_idx].first_lba + 1),
	     (unsigned long long)(((target_end - entries[last_idx].first_lba + 1) * SECTOR_SIZE) >> 20));

out_close:
	close(fd);
out_umount:
	if (mounted_dev)
		umount2("/dev", MNT_DETACH);
}

int main(int argc, char **argv, char **envp)
{
	(void)argc;
	try_grow_userdata();
	execve("/init.real", argv, envp);
	klog("execve(/init.real) failed: errno=%d\n", errno);
	return 1;
}
