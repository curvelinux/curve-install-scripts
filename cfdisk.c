/* SPDX-License-Identifier: 0BSD */
/*
 * cfdisk - interactive curses TUI disk partitioner for GPT and MBR disks.
 * Copyright (C) 2026 buhflipexplode <buhflipexplode@proton.me>
 */
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <linux/fs.h>
#include <ncurses.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <uuid/uuid.h>

#define CFDISK_VERSION "0.6.11"
#define MAX_GPT_PARTS 128
#define MAX_MBR_PARTS 4
#define MAX_ROWS 256
#define ALIGN_SECTORS 2048ULL

enum label_type {
	LBL_NONE = 0,
	LBL_GPT = 1,
	LBL_DOS = 2,
};

struct part_type_info {
	const char *name;
	uint8_t mbr_id;
	const char *gpt_uuid;
};

static const struct part_type_info PART_TYPES[] = {
	{ "EFI System",            0xEF, "C12A7328-F81F-11D2-BA4B-00A0C93EC93B" },
	{ "Linux filesystem",      0x83, "0FC63DAF-8483-4772-8E79-3D69D8477DE4" },
	{ "Linux swap",            0x82, "0657FD6D-A4AB-43C4-84E5-0933C84B4F4F" },
	{ "Linux root (x86-64)",   0x83, "4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709" },
	{ "BIOS boot",             0xEF, "21686148-6449-6E6F-744E-656564454649" },
	{ "Microsoft basic data",  0x07, "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7" },
	{ "Linux LVM",             0x8E, "E6D6D379-F507-44C2-A23C-238F2A3DF928" },
	{ "Linux RAID",            0xFD, "A19D880F-05FC-4D3B-A006-743F0F84911E" },
};
#define NUM_PART_TYPES (sizeof(PART_TYPES) / sizeof(PART_TYPES[0]))

struct part_entry {
	int used;
	int slot; /* 1-based partition number */
	uint64_t start;
	uint64_t end; /* inclusive */
	uint8_t mbr_type;
	uint8_t bootable;
	uint8_t gpt_type_guid[16]; /* mixed-endian on-disk GPT GUID */
	uint8_t gpt_part_guid[16];
	uint64_t gpt_attrs;
	char name[37];
};

struct ui_row {
	int is_free;
	int part_idx; /* index into disk.parts[] when !is_free */
	uint64_t start;
	uint64_t end;
};

struct disk_state {
	const char *path;
	int fd;
	uint64_t bytes;
	uint32_t sec_size;
	uint64_t total_sectors;
	uint64_t first_usable;
	uint64_t last_usable;
	enum label_type label;
	uint8_t gpt_disk_guid[16];
	uint32_t mbr_disk_id;
	struct part_entry parts[MAX_GPT_PARTS];
	int dirty;
};

/* --- Little-endian & CRC32 helpers --- */

static uint16_t rd_le16(const uint8_t *p)
{
	return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t rd_le32(const uint8_t *p)
{
	return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
	       ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t rd_le64(const uint8_t *p)
{
	return (uint64_t)rd_le32(p) | ((uint64_t)rd_le32(p + 4) << 32);
}

static void wr_le16(uint8_t *p, uint16_t v)
{
	p[0] = (uint8_t)(v & 0xFF);
	p[1] = (uint8_t)((v >> 8) & 0xFF);
}

static void wr_le32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)(v & 0xFF);
	p[1] = (uint8_t)((v >> 8) & 0xFF);
	p[2] = (uint8_t)((v >> 16) & 0xFF);
	p[3] = (uint8_t)((v >> 24) & 0xFF);
}

static void wr_le64(uint8_t *p, uint64_t v)
{
	wr_le32(p, (uint32_t)(v & 0xFFFFFFFFULL));
	wr_le32(p + 4, (uint32_t)(v >> 32));
}

static uint32_t crc32_calc(const void *data, size_t len)
{
	const uint8_t *p = (const uint8_t *)data;
	uint32_t crc = 0xFFFFFFFFU;

	for (size_t i = 0; i < len; i++) {
		crc ^= p[i];
		for (int b = 0; b < 8; b++)
			crc = (crc >> 1) ^ (0xEDB88320U & (-(crc & 1U)));
	}
	return ~crc;
}

/* Convert standard RFC4122 UUID string to mixed-endian GPT GUID bytes */
static void uuid_str_to_gpt(const char *str, uint8_t out[16])
{
	uuid_t u;

	if (uuid_parse(str, u) != 0) {
		memset(out, 0, 16);
		return;
	}
	/* GPT stores first 3 fields little-endian, last 8 bytes big-endian */
	out[0] = u[3]; out[1] = u[2]; out[2] = u[1]; out[3] = u[0];
	out[4] = u[5]; out[5] = u[4];
	out[6] = u[7]; out[7] = u[6];
	memcpy(out + 8, u + 8, 8);
}

static void gpt_to_uuid_str(const uint8_t in[16], char out[37])
{
	uuid_t u;

	u[0] = in[3]; u[1] = in[2]; u[2] = in[1]; u[3] = in[0];
	u[4] = in[5]; u[5] = in[4];
	u[6] = in[7]; u[7] = in[6];
	memcpy(u + 8, in + 8, 8);
	uuid_unparse_upper(u, out);
}

static void gen_gpt_guid(uint8_t out[16])
{
	uuid_t u;
	char s[37];

	uuid_generate_random(u);
	uuid_unparse(u, s);
	uuid_str_to_gpt(s, out);
}

static const char *gpt_type_name(const uint8_t guid[16])
{
	char s[37];

	gpt_to_uuid_str(guid, s);
	for (size_t i = 0; i < NUM_PART_TYPES; i++) {
		if (!strcasecmp(s, PART_TYPES[i].gpt_uuid))
			return PART_TYPES[i].name;
	}
	return "Unknown";
}

static const char *mbr_type_name(uint8_t id)
{
	for (size_t i = 0; i < NUM_PART_TYPES; i++) {
		if (PART_TYPES[i].mbr_id == id)
			return PART_TYPES[i].name;
	}
	if (id == 0x05 || id == 0x0F) return "Extended";
	if (id == 0x0B || id == 0x0C) return "W95 FAT32";
	return "Unknown";
}

static void fmt_size(uint64_t bytes, char *buf, size_t sz)
{
	static const char *u = "BKMGTPE";
	int idx = 0;
	double v = (double)bytes;

	while (v >= 1024.0 && u[idx + 1]) {
		v /= 1024.0;
		idx++;
	}
	if (idx == 0) snprintf(buf, sz, "%" PRIu64 "B", bytes);
	else if (v >= 100.0) snprintf(buf, sz, "%.0f%c", v, u[idx]);
	else snprintf(buf, sz, "%.1f%c", v, u[idx]);
}

static void part_dev_name(const char *disk, int slot, char *buf, size_t sz)
{
	size_t len = strlen(disk);
	int need_p = (len > 0 && isdigit((unsigned char)disk[len - 1]));

	snprintf(buf, sz, "%s%s%d", disk, need_p ? "p" : "", slot);
}

/* --- Disk I/O & table parsing --- */

static int read_exact(int fd, uint64_t off, void *buf, size_t len)
{
	uint8_t *p = (uint8_t *)buf;
	size_t done = 0;

	while (done < len) {
		ssize_t n = pread(fd, p + done, len - done, (off_t)(off + done));
		if (n <= 0) return -1;
		done += (size_t)n;
	}
	return 0;
}

static int write_exact(int fd, uint64_t off, const void *buf, size_t len)
{
	const uint8_t *p = (const uint8_t *)buf;
	size_t done = 0;

	while (done < len) {
		ssize_t n = pwrite(fd, p + done, len - done, (off_t)(off + done));
		if (n <= 0) return -1;
		done += (size_t)n;
	}
	return 0;
}

static void init_empty_label(struct disk_state *d, enum label_type lbl)
{
	memset(d->parts, 0, sizeof(d->parts));
	d->label = lbl;
	if (lbl == LBL_GPT) {
		uint64_t entry_secs = (MAX_GPT_PARTS * 128ULL + d->sec_size - 1) / d->sec_size;
		d->first_usable = 2 + entry_secs;
		if (d->first_usable < ALIGN_SECTORS && d->total_sectors > ALIGN_SECTORS + entry_secs + 2)
			d->first_usable = 2 + entry_secs;
		d->last_usable = (d->total_sectors > entry_secs + 2) ?
				 (d->total_sectors - 2 - entry_secs) : d->first_usable;
		gen_gpt_guid(d->gpt_disk_guid);
	} else if (lbl == LBL_DOS) {
		d->first_usable = 1;
		d->last_usable = d->total_sectors > 1 ? d->total_sectors - 1 : 1;
		if (d->last_usable > 0xFFFFFFFFULL)
			d->last_usable = 0xFFFFFFFFULL;
		uuid_t u;
		uuid_generate_random(u);
		d->mbr_disk_id = rd_le32(u);
	}
	d->dirty = 1;
}

static int load_gpt(struct disk_state *d)
{
	uint8_t hdr[512];

	if (d->total_sectors < 68) return 0;
	if (read_exact(d->fd, d->sec_size, hdr, sizeof(hdr)) != 0) return 0;
	if (memcmp(hdr, "EFI PART", 8) != 0) return 0;

	uint32_t hdr_sz = rd_le32(hdr + 12);
	if (hdr_sz < 92 || hdr_sz > 512) return 0;
	uint32_t orig_crc = rd_le32(hdr + 16);
	uint8_t copy[512];
	memcpy(copy, hdr, hdr_sz);
	wr_le32(copy + 16, 0);
	if (crc32_calc(copy, hdr_sz) != orig_crc) return 0;

	uint64_t first_u = rd_le64(hdr + 40);
	uint64_t last_u = rd_le64(hdr + 48);
	uint64_t part_lba = rd_le64(hdr + 72);
	uint32_t num_entries = rd_le32(hdr + 80);
	uint32_t ent_size = rd_le32(hdr + 84);
	uint32_t arr_crc = rd_le32(hdr + 88);

	if (num_entries == 0 || num_entries > 1024 || ent_size < 128 || ent_size > 512)
		return 0;

	size_t arr_bytes = (size_t)num_entries * ent_size;
	uint8_t *arr = malloc(arr_bytes);
	if (!arr) return 0;
	if (read_exact(d->fd, part_lba * d->sec_size, arr, arr_bytes) != 0 ||
	    crc32_calc(arr, arr_bytes) != arr_crc) {
		free(arr);
		return 0;
	}

	memset(d->parts, 0, sizeof(d->parts));
	d->label = LBL_GPT;
	d->first_usable = first_u;
	d->last_usable = last_u;
	memcpy(d->gpt_disk_guid, hdr + 56, 16);

	uint32_t limit = num_entries < MAX_GPT_PARTS ? num_entries : MAX_GPT_PARTS;
	for (uint32_t i = 0; i < limit; i++) {
		const uint8_t *e = arr + (size_t)i * ent_size;
		int nonzero = 0;
		for (int k = 0; k < 16; k++)
			if (e[k] != 0) { nonzero = 1; break; }
		if (!nonzero) continue;

		struct part_entry *pe = &d->parts[i];
		pe->used = 1;
		pe->slot = (int)i + 1;
		memcpy(pe->gpt_type_guid, e, 16);
		memcpy(pe->gpt_part_guid, e + 16, 16);
		pe->start = rd_le64(e + 32);
		pe->end = rd_le64(e + 40);
		pe->gpt_attrs = rd_le64(e + 48);
		pe->bootable = (pe->gpt_attrs & (1ULL << 2)) ? 1 : 0;
		for (int c = 0; c < 36; c++) {
			uint16_t ch = rd_le16(e + 56 + c * 2);
			pe->name[c] = (ch < 128) ? (char)ch : '?';
			if (ch == 0) break;
		}
		pe->name[36] = 0;
	}
	free(arr);
	d->dirty = 0;
	return 1;
}

static int load_mbr(struct disk_state *d)
{
	uint8_t mbr[512];

	if (read_exact(d->fd, 0, mbr, sizeof(mbr)) != 0) return 0;
	if (mbr[510] != 0x55 || mbr[511] != 0xAA) return 0;

	/* Ignore pure GPT protective MBR */
	if (mbr[446 + 4] == 0xEE) return 0;

	memset(d->parts, 0, sizeof(d->parts));
	d->label = LBL_DOS;
	d->first_usable = 1;
	d->last_usable = d->total_sectors > 1 ? d->total_sectors - 1 : 1;
	if (d->last_usable > 0xFFFFFFFFULL) d->last_usable = 0xFFFFFFFFULL;
	d->mbr_disk_id = rd_le32(mbr + 440);

	for (int i = 0; i < MAX_MBR_PARTS; i++) {
		const uint8_t *e = mbr + 446 + i * 16;
		uint8_t ptype = e[4];
		uint32_t lba = rd_le32(e + 8);
		uint32_t cnt = rd_le32(e + 12);
		if (ptype == 0 || cnt == 0) continue;

		struct part_entry *pe = &d->parts[i];
		pe->used = 1;
		pe->slot = i + 1;
		pe->bootable = (e[0] == 0x80) ? 1 : 0;
		pe->mbr_type = ptype;
		pe->start = lba;
		pe->end = (uint64_t)lba + cnt - 1;
	}
	d->dirty = 0;
	return 1;
}

static int write_gpt(struct disk_state *d)
{
	uint32_t sec = d->sec_size;
	uint64_t entry_secs = (MAX_GPT_PARTS * 128ULL + sec - 1) / sec;
	size_t arr_bytes = MAX_GPT_PARTS * 128ULL;
	uint8_t *arr = calloc(1, arr_bytes);
	uint8_t *secbuf = calloc(1, sec);
	if (!arr || !secbuf) {
		free(arr); free(secbuf);
		return -1;
	}

	for (int i = 0; i < MAX_GPT_PARTS; i++) {
		if (!d->parts[i].used) continue;
		struct part_entry *pe = &d->parts[i];
		uint8_t *e = arr + (size_t)i * 128;
		memcpy(e, pe->gpt_type_guid, 16);
		memcpy(e + 16, pe->gpt_part_guid, 16);
		wr_le64(e + 32, pe->start);
		wr_le64(e + 40, pe->end);
		uint64_t attrs = pe->gpt_attrs;
		if (pe->bootable) attrs |= (1ULL << 2);
		else attrs &= ~(1ULL << 2);
		wr_le64(e + 48, attrs);
		for (int c = 0; c < 36 && pe->name[c]; c++)
			wr_le16(e + 56 + c * 2, (uint16_t)(unsigned char)pe->name[c]);
	}

	uint32_t arr_crc = crc32_calc(arr, arr_bytes);
	uint64_t backup_lba = d->total_sectors - 1;
	uint64_t backup_arr_lba = backup_lba - entry_secs;

	/* Protective MBR at LBA 0 */
	memset(secbuf, 0, sec);
	secbuf[446 + 1] = 0x00; secbuf[446 + 2] = 0x02; secbuf[446 + 3] = 0x00;
	secbuf[446 + 4] = 0xEE;
	secbuf[446 + 5] = 0xFF; secbuf[446 + 6] = 0xFF; secbuf[446 + 7] = 0xFF;
	wr_le32(secbuf + 446 + 8, 1);
	uint32_t pmbr_sz = (d->total_sectors - 1 > 0xFFFFFFFFULL) ?
			   0xFFFFFFFFU : (uint32_t)(d->total_sectors - 1);
	wr_le32(secbuf + 446 + 12, pmbr_sz);
	secbuf[510] = 0x55; secbuf[511] = 0xAA;
	if (write_exact(d->fd, 0, secbuf, sec) != 0) goto err;

	/* Primary partition entry array at LBA 2 */
	if (write_exact(d->fd, 2ULL * sec, arr, arr_bytes) != 0) goto err;
	/* Backup partition entry array */
	if (write_exact(d->fd, backup_arr_lba * sec, arr, arr_bytes) != 0) goto err;

	/* Primary GPT header at LBA 1 */
	memset(secbuf, 0, sec);
	memcpy(secbuf, "EFI PART", 8);
	wr_le32(secbuf + 8, 0x00010000U);
	wr_le32(secbuf + 12, 92);
	wr_le64(secbuf + 24, 1);
	wr_le64(secbuf + 32, backup_lba);
	wr_le64(secbuf + 40, d->first_usable);
	wr_le64(secbuf + 48, d->last_usable);
	memcpy(secbuf + 56, d->gpt_disk_guid, 16);
	wr_le64(secbuf + 72, 2);
	wr_le32(secbuf + 80, MAX_GPT_PARTS);
	wr_le32(secbuf + 84, 128);
	wr_le32(secbuf + 88, arr_crc);
	wr_le32(secbuf + 16, crc32_calc(secbuf, 92));
	if (write_exact(d->fd, 1ULL * sec, secbuf, sec) != 0) goto err;

	/* Backup GPT header at last LBA */
	wr_le32(secbuf + 16, 0);
	wr_le64(secbuf + 24, backup_lba);
	wr_le64(secbuf + 32, 1);
	wr_le64(secbuf + 72, backup_arr_lba);
	wr_le32(secbuf + 16, crc32_calc(secbuf, 92));
	if (write_exact(d->fd, backup_lba * sec, secbuf, sec) != 0) goto err;

	fsync(d->fd);
	ioctl(d->fd, BLKRRPART);
	free(arr); free(secbuf);
	d->dirty = 0;
	return 0;
err:
	free(arr); free(secbuf);
	return -1;
}

static void lba_to_chs(uint64_t lba, uint8_t chs[3])
{
	if (lba >= 1024ULL * 255ULL * 63ULL) {
		chs[0] = 0xFE; chs[1] = 0xFF; chs[2] = 0xFF;
		return;
	}
	uint32_t cyl = (uint32_t)(lba / (255 * 63));
	uint32_t rem = (uint32_t)(lba % (255 * 63));
	uint32_t head = rem / 63;
	uint32_t sec = (rem % 63) + 1;
	chs[0] = (uint8_t)head;
	chs[1] = (uint8_t)((sec & 0x3F) | ((cyl >> 2) & 0xC0));
	chs[2] = (uint8_t)(cyl & 0xFF);
}

static int write_mbr(struct disk_state *d)
{
	uint8_t mbr[512];

	if (read_exact(d->fd, 0, mbr, sizeof(mbr)) != 0)
		memset(mbr, 0, sizeof(mbr));
	memset(mbr + 446, 0, 64);
	wr_le32(mbr + 440, d->mbr_disk_id);
	for (int i = 0; i < MAX_MBR_PARTS; i++) {
		if (!d->parts[i].used) continue;
		struct part_entry *pe = &d->parts[i];
		uint8_t *e = mbr + 446 + i * 16;
		e[0] = pe->bootable ? 0x80 : 0x00;
		lba_to_chs(pe->start, e + 1);
		e[4] = pe->mbr_type;
		lba_to_chs(pe->end, e + 5);
		wr_le32(e + 8, (uint32_t)pe->start);
		wr_le32(e + 12, (uint32_t)(pe->end - pe->start + 1));
	}
	mbr[510] = 0x55;
	mbr[511] = 0xAA;
	if (write_exact(d->fd, 0, mbr, sizeof(mbr)) != 0) return -1;

	/* Zero out any old LBA 1 GPT signature so kernel sees MBR cleanly */
	if (d->total_sectors > 2) {
		uint8_t z[512];
		memset(z, 0, sizeof(z));
		write_exact(d->fd, d->sec_size, z, sizeof(z));
	}
	fsync(d->fd);
	ioctl(d->fd, BLKRRPART);
	d->dirty = 0;
	return 0;
}

static int write_table(struct disk_state *d)
{
	if (d->label == LBL_GPT) return write_gpt(d);
	if (d->label == LBL_DOS) return write_mbr(d);
	return -1;
}

/* --- Row layout & partition operations --- */

static int cmp_part_start(const void *a, const void *b)
{
	const struct part_entry *pa = *(const struct part_entry *const *)a;
	const struct part_entry *pb = *(const struct part_entry *const *)b;
	if (pa->start < pb->start) return -1;
	if (pa->start > pb->start) return 1;
	return 0;
}

static uint64_t align_up(uint64_t v, uint64_t align)
{
	return ((v + align - 1) / align) * align;
}

static int build_rows(const struct disk_state *d, struct ui_row *rows, int max_rows)
{
	const struct part_entry *sorted[MAX_GPT_PARTS];
	int nparts = 0, nrows = 0;
	int limit = (d->label == LBL_DOS) ? MAX_MBR_PARTS : MAX_GPT_PARTS;

	for (int i = 0; i < limit; i++) {
		if (d->parts[i].used) sorted[nparts++] = &d->parts[i];
	}
	qsort(sorted, (size_t)nparts, sizeof(*sorted), cmp_part_start);

	uint64_t cursor = d->first_usable;
	if (cursor < ALIGN_SECTORS && d->last_usable > ALIGN_SECTORS)
		cursor = ALIGN_SECTORS;

	for (int i = 0; i < nparts && nrows < max_rows; i++) {
		uint64_t a_cur = align_up(cursor, ALIGN_SECTORS);
		if (a_cur < sorted[i]->start && sorted[i]->start - a_cur >= 2048ULL && nrows < max_rows) {
			rows[nrows].is_free = 1;
			rows[nrows].part_idx = -1;
			rows[nrows].start = a_cur;
			rows[nrows].end = sorted[i]->start - 1;
			nrows++;
		}
		if (nrows < max_rows) {
			rows[nrows].is_free = 0;
			rows[nrows].part_idx = (int)(sorted[i] - d->parts);
			rows[nrows].start = sorted[i]->start;
			rows[nrows].end = sorted[i]->end;
			nrows++;
		}
		if (sorted[i]->end + 1 > cursor) cursor = sorted[i]->end + 1;
	}

	uint64_t tail = align_up(cursor, ALIGN_SECTORS);
	if (tail <= d->last_usable && d->last_usable - tail + 1 >= 2048ULL && nrows < max_rows) {
		rows[nrows].is_free = 1;
		rows[nrows].part_idx = -1;
		rows[nrows].start = tail;
		rows[nrows].end = d->last_usable;
		nrows++;
	}
	return nrows;
}

static int find_free_slot(const struct disk_state *d)
{
	int limit = (d->label == LBL_DOS) ? MAX_MBR_PARTS : MAX_GPT_PARTS;
	for (int i = 0; i < limit; i++) {
		if (!d->parts[i].used) return i;
	}
	return -1;
}

static int parse_size_sectors(const char *str, uint64_t max_secs, uint32_t sec_size, uint64_t *out)
{
	while (*str && isspace((unsigned char)*str)) str++;
	if (*str == '+') str++;
	if (!*str) {
		*out = max_secs;
		return 0;
	}
	char *end = NULL;
	double val = strtod(str, &end);
	if (end == str || val <= 0.0) return -1;

	while (*end && isspace((unsigned char)*end)) end++;
	uint64_t secs = 0;
	if (*end == '%') {
		if (val > 100.0) val = 100.0;
		secs = (uint64_t)((val / 100.0) * (double)max_secs);
	} else if (*end == 0 || *end == 's' || *end == 'S') {
		secs = (uint64_t)val;
	} else {
		double mult = 1.0;
		switch (toupper((unsigned char)*end)) {
		case 'B': mult = 1.0; break;
		case 'K': mult = 1024.0; break;
		case 'M': mult = 1024.0 * 1024.0; break;
		case 'G': mult = 1024.0 * 1024.0 * 1024.0; break;
		case 'T': mult = 1024.0 * 1024.0 * 1024.0 * 1024.0; break;
		default: return -1;
		}
		secs = (uint64_t)((val * mult) / (double)sec_size);
	}
	if (secs == 0) secs = 1;
	if (secs > max_secs) secs = max_secs;
	*out = secs;
	return 0;
}

static int add_partition(struct disk_state *d, uint64_t fstart, uint64_t fend,
                         uint64_t secs, size_t type_idx)
{
	int slot = find_free_slot(d);
	if (slot < 0) return -1;
	if (fstart + secs - 1 > fend) secs = fend - fstart + 1;

	struct part_entry *pe = &d->parts[slot];
	memset(pe, 0, sizeof(*pe));
	pe->used = 1;
	pe->slot = slot + 1;
	pe->start = fstart;
	pe->end = fstart + secs - 1;
	pe->mbr_type = PART_TYPES[type_idx].mbr_id;
	uuid_str_to_gpt(PART_TYPES[type_idx].gpt_uuid, pe->gpt_type_guid);
	gen_gpt_guid(pe->gpt_part_guid);
	d->dirty = 1;
	return slot;
}

static void print_table_stdout(const struct disk_state *d)
{
	char szbuf[32], devbuf[128];
	fmt_size(d->bytes, szbuf, sizeof(szbuf));
	printf("Disk %s: %s, %" PRIu64 " sectors, label %s\n",
	       d->path, szbuf, d->total_sectors,
	       d->label == LBL_GPT ? "gpt" : (d->label == LBL_DOS ? "dos" : "none"));
	if (d->label == LBL_NONE) return;

	printf("%-18s %-4s %12s %12s %12s %8s %s\n",
	       "Device", "Boot", "Start", "End", "Sectors", "Size", "Type");
	struct ui_row rows[MAX_ROWS];
	int nrows = build_rows(d, rows, MAX_ROWS);
	for (int i = 0; i < nrows; i++) {
		uint64_t secs = rows[i].end - rows[i].start + 1;
		fmt_size(secs * d->sec_size, szbuf, sizeof(szbuf));
		if (rows[i].is_free) {
			printf("%-18s %-4s %12" PRIu64 " %12" PRIu64 " %12" PRIu64 " %8s %s\n",
			       "Free space", "", rows[i].start, rows[i].end, secs, szbuf, "");
		} else {
			const struct part_entry *pe = &d->parts[rows[i].part_idx];
			part_dev_name(d->path, pe->slot, devbuf, sizeof(devbuf));
			const char *tname = (d->label == LBL_GPT) ?
				gpt_type_name(pe->gpt_type_guid) : mbr_type_name(pe->mbr_type);
			printf("%-18s %-4s %12" PRIu64 " %12" PRIu64 " %12" PRIu64 " %8s %s\n",
			       devbuf, pe->bootable ? "*" : "", pe->start, pe->end, secs, szbuf, tname);
		}
	}
}

/* Scriptable batch mode via --script "cmd;cmd;..." for automated testing */
static int run_script(struct disk_state *d, const char *script)
{
	char *copy = strdup(script);
	char *save = NULL, *cmd;
	int rc = 0;

	if (!copy) return 1;
	for (cmd = strtok_r(copy, ";\n", &save); cmd; cmd = strtok_r(NULL, ";\n", &save)) {
		while (*cmd && isspace((unsigned char)*cmd)) cmd++;
		if (!*cmd) continue;
		if (!strcmp(cmd, "label gpt")) {
			init_empty_label(d, LBL_GPT);
		} else if (!strcmp(cmd, "label dos") || !strcmp(cmd, "label mbr")) {
			init_empty_label(d, LBL_DOS);
		} else if (!strncmp(cmd, "new ", 4)) {
			char szarg[64] = "", targ[64] = "linux";
			sscanf(cmd + 4, "%63s %63s", szarg, targ);
			struct ui_row rows[MAX_ROWS];
			int nr = build_rows(d, rows, MAX_ROWS), fi = -1;
			for (int i = 0; i < nr; i++) {
				if (rows[i].is_free) { fi = i; break; }
			}
			if (fi < 0) { fprintf(stderr, "cfdisk: no free space\n"); rc = 1; break; }
			uint64_t secs = 0;
			if (parse_size_sectors(szarg, rows[fi].end - rows[fi].start + 1,
					       d->sec_size, &secs) != 0) {
				fprintf(stderr, "cfdisk: invalid size %s\n", szarg);
				rc = 1; break;
			}
			size_t tidx = 1; /* Linux filesystem */
			if (!strcasecmp(targ, "efi")) tidx = 0;
			else if (!strcasecmp(targ, "swap")) tidx = 2;
			else if (!strcasecmp(targ, "root")) tidx = 3;
			else if (!strcasecmp(targ, "bios")) tidx = 4;
			else if (!strcasecmp(targ, "ntfs") || !strcasecmp(targ, "basic")) tidx = 5;
			if (add_partition(d, rows[fi].start, rows[fi].end, secs, tidx) < 0) {
				fprintf(stderr, "cfdisk: partition table full\n");
				rc = 1; break;
			}
		} else if (!strncmp(cmd, "boot ", 5)) {
			int slot = atoi(cmd + 5);
			if (slot >= 1 && slot <= MAX_GPT_PARTS && d->parts[slot - 1].used) {
				d->parts[slot - 1].bootable ^= 1;
				d->dirty = 1;
			}
		} else if (!strncmp(cmd, "del ", 4)) {
			int slot = atoi(cmd + 4);
			if (slot >= 1 && slot <= MAX_GPT_PARTS && d->parts[slot - 1].used) {
				memset(&d->parts[slot - 1], 0, sizeof(d->parts[slot - 1]));
				d->dirty = 1;
			}
		} else if (!strcmp(cmd, "write")) {
			if (write_table(d) != 0) {
				fprintf(stderr, "cfdisk: write failed: %s\n", strerror(errno));
				rc = 1; break;
			}
		} else if (!strcmp(cmd, "print")) {
			print_table_stdout(d);
		} else {
			fprintf(stderr, "cfdisk: unknown script command: %s\n", cmd);
			rc = 1; break;
		}
	}
	free(copy);
	return rc;
}

/* --- Interactive ncurses TUI --- */

static int prompt_line(const char *prompt, const char *initial, char *out, size_t outsz)
{
	int y = LINES - 2;
	size_t len = strlen(initial);
	if (len >= outsz) len = outsz - 1;
	memcpy(out, initial, len);
	out[len] = 0;

	curs_set(1);
	for (;;) {
		move(y, 0);
		clrtoeol();
		mvprintw(y, 2, "%s%s", prompt, out);
		refresh();
		int ch = getch();
		if (ch == '\n' || ch == '\r' || ch == KEY_ENTER) {
			curs_set(0);
			return 0;
		}
		if (ch == 27) { /* ESC */
			curs_set(0);
			return -1;
		}
		if (ch == KEY_BACKSPACE || ch == 127 || ch == '\b') {
			if (len > 0) out[--len] = 0;
		} else if (isprint(ch) && len + 1 < outsz) {
			out[len++] = (char)ch;
			out[len] = 0;
		}
	}
}

static int select_label_tui(struct disk_state *d)
{
	int sel = 0;
	const char *opts[2] = { "gpt  (GUID Partition Table - UEFI / modern disks)",
				"dos  (MBR Partition Table - Legacy BIOS)" };
	for (;;) {
		erase();
		attron(A_BOLD);
		mvprintw(1, 2, "Curve Linux cfdisk %s - Select Label Type", CFDISK_VERSION);
		attroff(A_BOLD);
		mvprintw(3, 2, "Device %s does not contain a recognized partition table.", d->path);
		mvprintw(4, 2, "Choose a partition table type (Enter to select, q to quit):");
		for (int i = 0; i < 2; i++) {
			if (i == sel) attron(A_REVERSE);
			mvprintw(6 + i, 4, " %s ", opts[i]);
			if (i == sel) attroff(A_REVERSE);
		}
		refresh();
		int ch = getch();
		if (ch == KEY_UP || ch == 'k') sel = (sel + 1) % 2;
		else if (ch == KEY_DOWN || ch == 'j') sel = (sel + 1) % 2;
		else if (ch == 'q' || ch == 27) return -1;
		else if (ch == '\n' || ch == '\r' || ch == KEY_ENTER) {
			init_empty_label(d, sel == 0 ? LBL_GPT : LBL_DOS);
			return 0;
		}
	}
}

static int select_type_tui(int cur_idx)
{
	int sel = (cur_idx >= 0 && (size_t)cur_idx < NUM_PART_TYPES) ? cur_idx : 1;

	for (;;) {
		erase();
		attron(A_BOLD);
		mvprintw(1, 2, "Select Partition Type (Enter to apply, ESC/q to cancel)");
		attroff(A_BOLD);
		for (size_t i = 0; i < NUM_PART_TYPES; i++) {
			if ((int)i == sel) attron(A_REVERSE);
			mvprintw(3 + (int)i, 4, " %-22s  [MBR 0x%02X | GPT %s] ",
				 PART_TYPES[i].name, PART_TYPES[i].mbr_id, PART_TYPES[i].gpt_uuid);
			if ((int)i == sel) attroff(A_REVERSE);
		}
		refresh();
		int ch = getch();
		if (ch == KEY_UP || ch == 'k') sel = (sel + (int)NUM_PART_TYPES - 1) % (int)NUM_PART_TYPES;
		else if (ch == KEY_DOWN || ch == 'j') sel = (sel + 1) % (int)NUM_PART_TYPES;
		else if (ch == 'q' || ch == 27) return -1;
		else if (ch == '\n' || ch == '\r' || ch == KEY_ENTER) return sel;
	}
}

static int run_tui(struct disk_state *d)
{
	static const char *ACTIONS[] = { "New", "Delete", "Type", "Bootable", "Write", "Quit" };
	const int nactions = 6;
	int cur_row = 0, cur_act = 0;
	char status[160] = "Use Up/Down to select partition, Left/Right for action, Enter to run (or n/d/t/b/W/q).";

	initscr();
	cbreak();
	noecho();
	keypad(stdscr, TRUE);
	curs_set(0);

	if (d->label == LBL_NONE) {
		if (select_label_tui(d) != 0) {
			endwin();
			return 0;
		}
		snprintf(status, sizeof(status), "Created new %s label in memory (not written yet).",
			 d->label == LBL_GPT ? "GPT" : "MBR");
	}

	for (;;) {
		struct ui_row rows[MAX_ROWS];
		int nrows = build_rows(d, rows, MAX_ROWS);
		if (nrows == 0) cur_row = 0;
		else if (cur_row >= nrows) cur_row = nrows - 1;

		char szbuf[32], devbuf[128];
		fmt_size(d->bytes, szbuf, sizeof(szbuf));

		erase();
		attron(A_BOLD);
		mvprintw(0, 2, "Disk: %s  Size: %s (%" PRIu64 " sectors)  Label: %s%s",
			 d->path, szbuf, d->total_sectors,
			 d->label == LBL_GPT ? "gpt" : "dos",
			 d->dirty ? " [modified]" : "");
		attroff(A_BOLD);

		attron(A_UNDERLINE);
		mvprintw(2, 2, "%-16s %-4s %11s %11s %11s %8s  %-22s",
			 "Device", "Boot", "Start", "End", "Sectors", "Size", "Type");
		attroff(A_UNDERLINE);

		int max_vis = LINES - 7;
		if (max_vis < 1) max_vis = 1;
		int start_i = 0;
		if (cur_row >= max_vis) start_i = cur_row - max_vis + 1;

		for (int i = start_i; i < nrows && (i - start_i) < max_vis; i++) {
			int y = 3 + (i - start_i);
			uint64_t secs = rows[i].end - rows[i].start + 1;
			fmt_size(secs * d->sec_size, szbuf, sizeof(szbuf));
			if (i == cur_row) attron(A_REVERSE);
			if (rows[i].is_free) {
				mvprintw(y, 2, "%-16s %-4s %11" PRIu64 " %11" PRIu64 " %11" PRIu64 " %8s  %-22s",
					 "Free space", "", rows[i].start, rows[i].end, secs, szbuf, "");
			} else {
				const struct part_entry *pe = &d->parts[rows[i].part_idx];
				part_dev_name(d->path, pe->slot, devbuf, sizeof(devbuf));
				const char *tname = (d->label == LBL_GPT) ?
					gpt_type_name(pe->gpt_type_guid) : mbr_type_name(pe->mbr_type);
				mvprintw(y, 2, "%-16s %-4s %11" PRIu64 " %11" PRIu64 " %11" PRIu64 " %8s  %-22s",
					 devbuf, pe->bootable ? "*" : "", pe->start, pe->end, secs, szbuf, tname);
			}
			if (i == cur_row) attroff(A_REVERSE);
		}

		/* Action bar */
		int ay = LINES - 3;
		int x = 2;
		for (int a = 0; a < nactions; a++) {
			if (a == cur_act) attron(A_REVERSE);
			mvprintw(ay, x, "[ %s ]", ACTIONS[a]);
			if (a == cur_act) attroff(A_REVERSE);
			x += (int)strlen(ACTIONS[a]) + 6;
		}
		mvprintw(LINES - 1, 2, "%.*s", COLS - 4, status);
		refresh();

		int ch = getch();
		int do_act = -1;
		if (ch == KEY_UP || ch == 'k') { if (cur_row > 0) cur_row--; }
		else if (ch == KEY_DOWN || ch == 'j') { if (cur_row + 1 < nrows) cur_row++; }
		else if (ch == KEY_LEFT || ch == 'h') { cur_act = (cur_act + nactions - 1) % nactions; }
		else if (ch == KEY_RIGHT || ch == 'l' || ch == '\t') { cur_act = (cur_act + 1) % nactions; }
		else if (ch == 'n') do_act = 0;
		else if (ch == 'd') do_act = 1;
		else if (ch == 't') do_act = 2;
		else if (ch == 'b') do_act = 3;
		else if (ch == 'W') do_act = 4;
		else if (ch == 'q') do_act = 5;
		else if (ch == '\n' || ch == '\r' || ch == KEY_ENTER) do_act = cur_act;

		if (do_act == 0 && nrows > 0) { /* New */
			if (!rows[cur_row].is_free) {
				snprintf(status, sizeof(status), "Select a Free space row to create a new partition.");
			} else {
				uint64_t avail = rows[cur_row].end - rows[cur_row].start + 1;
				char defsz[32], inp[64];
				fmt_size(avail * d->sec_size, defsz, sizeof(defsz));
				if (prompt_line("Partition size (e.g. 512M, 20G, 100%): ", defsz, inp, sizeof(inp)) == 0) {
					uint64_t secs = 0;
					if (parse_size_sectors(inp, avail, d->sec_size, &secs) == 0) {
						if (add_partition(d, rows[cur_row].start, rows[cur_row].end, secs, 1) >= 0)
							snprintf(status, sizeof(status), "Created new Linux filesystem partition.");
						else
							snprintf(status, sizeof(status), "Partition table is full.");
					} else {
						snprintf(status, sizeof(status), "Invalid size specification: %s", inp);
					}
				}
			}
		} else if (do_act == 1 && nrows > 0) { /* Delete */
			if (rows[cur_row].is_free) {
				snprintf(status, sizeof(status), "Cannot delete Free space.");
			} else {
				int idx = rows[cur_row].part_idx;
				memset(&d->parts[idx], 0, sizeof(d->parts[idx]));
				d->dirty = 1;
				snprintf(status, sizeof(status), "Deleted partition %d.", idx + 1);
			}
		} else if (do_act == 2 && nrows > 0) { /* Type */
			if (rows[cur_row].is_free) {
				snprintf(status, sizeof(status), "Select an existing partition to change type.");
			} else {
				struct part_entry *pe = &d->parts[rows[cur_row].part_idx];
				int picked = select_type_tui(1);
				if (picked >= 0) {
					pe->mbr_type = PART_TYPES[picked].mbr_id;
					uuid_str_to_gpt(PART_TYPES[picked].gpt_uuid, pe->gpt_type_guid);
					d->dirty = 1;
					snprintf(status, sizeof(status), "Changed partition %d type to %s.",
						 pe->slot, PART_TYPES[picked].name);
				}
			}
		} else if (do_act == 3 && nrows > 0) { /* Bootable */
			if (rows[cur_row].is_free) {
				snprintf(status, sizeof(status), "Select an existing partition to toggle bootable flag.");
			} else {
				struct part_entry *pe = &d->parts[rows[cur_row].part_idx];
				pe->bootable ^= 1;
				d->dirty = 1;
				snprintf(status, sizeof(status), "Partition %d bootable flag %s.",
					 pe->slot, pe->bootable ? "enabled" : "disabled");
			}
		} else if (do_act == 4) { /* Write */
			char ans[32];
			if (prompt_line("Write partition table to disk? Type 'yes': ", "", ans, sizeof(ans)) == 0 &&
			    !strcmp(ans, "yes")) {
				if (write_table(d) == 0)
					snprintf(status, sizeof(status), "Partition table written to %s.", d->path);
				else
					snprintf(status, sizeof(status), "ERROR writing partition table: %s", strerror(errno));
			} else {
				snprintf(status, sizeof(status), "Write cancelled.");
			}
		} else if (do_act == 5) { /* Quit */
			break;
		}
	}

	endwin();
	return 0;
}

static void usage(void)
{
	printf("usage: cfdisk [-z] [-p] [--script CMDS] <device>\n"
	       "\n"
	       "Interactive curses GPT/MBR disk partitioner for Curve Linux.\n"
	       "\n"
	       "Options:\n"
	       "  -z, --zero       Start with an empty in-memory partition table\n"
	       "  -p, --print      Print partition table to stdout and exit\n"
	       "  --script CMDS    Execute semicolon-separated partition commands non-interactively\n"
	       "  -h, --help       Display this help and exit\n"
	       "  -V, --version    Display version information and exit\n");
}

int main(int argc, char **argv)
{
	int zero_start = 0, print_only = 0;
	const char *script = NULL, *dev = NULL;

	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "-h") || !strcmp(argv[i], "--help")) {
			usage();
			return 0;
		} else if (!strcmp(argv[i], "-V") || !strcmp(argv[i], "--version")) {
			printf("cfdisk %s\n", CFDISK_VERSION);
			return 0;
		} else if (!strcmp(argv[i], "-z") || !strcmp(argv[i], "--zero")) {
			zero_start = 1;
		} else if (!strcmp(argv[i], "-p") || !strcmp(argv[i], "--print")) {
			print_only = 1;
		} else if (!strcmp(argv[i], "--script") && i + 1 < argc) {
			script = argv[++i];
		} else if (argv[i][0] == '-') {
			fprintf(stderr, "cfdisk: unknown option: %s\n", argv[i]);
			return 2;
		} else if (!dev) {
			dev = argv[i];
		} else {
			fprintf(stderr, "cfdisk: unexpected argument: %s\n", argv[i]);
			return 2;
		}
	}

	if (!dev) {
		fprintf(stderr, "cfdisk: missing disk device (try --help)\n");
		return 2;
	}

	struct disk_state d;
	memset(&d, 0, sizeof(d));
	d.path = dev;
	d.fd = open(dev, print_only ? O_RDONLY : O_RDWR);
	if (d.fd < 0) {
		fprintf(stderr, "cfdisk: cannot open %s: %s\n", dev, strerror(errno));
		return 1;
	}

	struct stat st;
	if (fstat(d.fd, &st) != 0) {
		fprintf(stderr, "cfdisk: stat %s failed: %s\n", dev, strerror(errno));
		close(d.fd);
		return 1;
	}
	d.sec_size = 512;
	if (S_ISBLK(st.st_mode)) {
		uint64_t bsz = 0;
		int ssz = 512;
		if (ioctl(d.fd, BLKGETSIZE64, &bsz) == 0) d.bytes = bsz;
		if (ioctl(d.fd, BLKSSZGET, &ssz) == 0 && ssz >= 512) d.sec_size = (uint32_t)ssz;
	} else {
		d.bytes = (uint64_t)st.st_size;
	}
	d.total_sectors = d.bytes / d.sec_size;
	if (d.total_sectors < 128) {
		fprintf(stderr, "cfdisk: %s is too small (%" PRIu64 " bytes)\n", dev, d.bytes);
		close(d.fd);
		return 1;
	}

	if (!zero_start) {
		if (!load_gpt(&d))
			load_mbr(&d);
	}

	int rc = 0;
	if (script) rc = run_script(&d, script);
	else if (print_only) print_table_stdout(&d);
	else rc = run_tui(&d);

	close(d.fd);
	return rc;
}
