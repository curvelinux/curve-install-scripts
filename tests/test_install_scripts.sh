#!/bin/sh
# SPDX-License-Identifier: 0BSD
# Copyright (C) 2026 by buhflipexplode <buhflipexplode@proton.me>
#
# Test suite for curvestrap, curve-chroot, and genfstab.

set -eu

REPO_DIR=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cis-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT INT TERM

PASS=0
FAIL=0

pass() {
	PASS=$((PASS + 1))
	printf 'PASS: %s\n' "$1"
}

fail() {
	FAIL=$((FAIL + 1))
	printf 'FAIL: %s\n' "$1" >&2
}

assert_contains() {
	_hay=$1
	_needle=$2
	_label=$3
	case "$_hay" in
	*"$_needle"*) pass "$_label" ;;
	*)
		fail "$_label (expected substring: $_needle)"
		printf '  actual:\n%s\n' "$_hay" >&2
		;;
	esac
}

assert_not_contains() {
	_hay=$1
	_needle=$2
	_label=$3
	case "$_hay" in
	*"$_needle"*)
		fail "$_label (unexpected substring: $_needle)"
		printf '  actual:\n%s\n' "$_hay" >&2
		;;
	*) pass "$_label" ;;
	esac
}

# ---- 1. CLI help/version/error tests ----

for tool in curvestrap curve-chroot genfstab curve-boot mkinitramfs sv-enable sv-disable repoc-extra cfdisk; do
	out=$("$REPO_DIR/$tool" --version)
	assert_contains "$out" "$tool 0.6.14" "$tool --version"
	out=$("$REPO_DIR/$tool" -V)
	assert_contains "$out" "$tool 0.6.14" "$tool -V"
	out=$("$REPO_DIR/$tool" --help)
	assert_contains "$out" "usage: $tool" "$tool --help"
	out=$("$REPO_DIR/$tool" -h)
	assert_contains "$out" "usage: $tool" "$tool -h"
	if "$REPO_DIR/$tool" --no-such-option >/dev/null 2>&1; then
		fail "$tool rejects unknown long option"
	else
		pass "$tool rejects unknown long option"
	fi
	if "$REPO_DIR/$tool" -Z >/dev/null 2>&1; then
		fail "$tool rejects unknown short option"
	else
		pass "$tool rejects unknown short option"
	fi
done

# ---- 2. genfstab tests ----

MOCKBIN="$TMP/mockbin"
mkdir -p "$MOCKBIN"

cat > "$MOCKBIN/blkid" <<'EOF'
#!/bin/sh
tag=""
dev=""
while [ $# -gt 0 ]; do
	case "$1" in
	-s) tag=$2; shift 2 ;;
	-o) shift 2 ;;
	*) dev=$1; shift ;;
	esac
done
case "$dev:$tag" in
/dev/vda1:UUID) printf '11111111-2222-3333-4444-555555555555\n' ;;
/dev/vda1:LABEL) printf 'curve-root\n' ;;
/dev/vda1:PARTUUID) printf 'aaaa0001-01\n' ;;
/dev/vda1:PARTLABEL) printf 'root-part\n' ;;
/dev/vda2:UUID) printf '66666666-7777-8888-9999-aaaaaaaaaaaa\n' ;;
/dev/vda2:LABEL) printf 'curve-swap\n' ;;
/dev/vdb1:UUID) printf 'BBBB-CCCC\n' ;;
/dev/vdb1:LABEL) printf 'EFI SYSTEM\n' ;;
/dev/vdc1:UUID) printf 'dddddddd-eeee-ffff-0000-111111111111\n' ;;
/dev/vdd1:UUID) ;; # intentionally empty to test fallback
/dev/vde1:UUID) printf 'eeeeeeee-ffff-0000-1111-222222222222\n' ;;
/dev/vde1:LABEL) printf 'curve-kfs\n' ;;
esac
EOF
chmod 0755 "$MOCKBIN/blkid"

MOCK_ROOT="$TMP/mnt"
mkdir -p "$MOCK_ROOT"

MOUNTINFO="$TMP/mountinfo"
cat > "$MOUNTINFO" <<EOF
20 1 8:0 / / rw,relatime shared:1 - ext4 /dev/sda1 rw
21 20 0:4 / /proc rw,nosuid,nodev,noexec,relatime - proc proc rw
30 20 254:1 / ${MOCK_ROOT} rw,relatime shared:2 - ext4 /dev/vda1 rw,seclabel
31 30 254:17 / ${MOCK_ROOT}/boot rw,relatime - vfat /dev/vdb1 rw,fmask=0022,dmask=0022
32 30 0:30 /@data ${MOCK_ROOT}/data rw,relatime - btrfs /dev/vdc1 rw,space_cache=v2,subvolid=258,subvol=/@data
33 30 254:49 / ${MOCK_ROOT}/my\040dir rw,relatime - ext4 /dev/vdd1 rw
34 30 254:1 /var/cache ${MOCK_ROOT}/srv/cache rw,relatime - ext4 /dev/vda1 rw
35 30 0:5 / ${MOCK_ROOT}/proc rw,nosuid,nodev,noexec - proc proc rw
36 30 0:6 / ${MOCK_ROOT}/tmp rw,nosuid,nodev - tmpfs tmpfs rw
37 30 0:7 / ${MOCK_ROOT}/ovl rw - overlay overlay rw,lowerdir=/a,upperdir=/b,workdir=/c
38 30 254:1 / ${MOCK_ROOT}extra rw,relatime - ext4 /dev/vda9 rw
39 30 254:65 / ${MOCK_ROOT}/home rw,relatime - kestrel /dev/vde1 rw
EOF

SWAPS="$TMP/swaps"
cat > "$SWAPS" <<EOF
Filename				Type		Size		Used		Priority
/dev/vda2                               partition	131068		0		-2
${MOCK_ROOT}/swapfile                   file		65536		0		-3
/host-swapfile                          file		65536		0		-4
${MOCK_ROOT}/gone\040swap (deleted)     file		4096		0		-5
EOF

out=$(PATH="$MOCKBIN:$PATH" GENFSTAB_MOUNTINFO="$MOUNTINFO" GENFSTAB_SWAPS="$SWAPS" \
	"$REPO_DIR/genfstab" -U "$MOCK_ROOT")

assert_contains "$out" "# /dev/vda1" "genfstab -U root comment"
assert_contains "$out" "UUID=11111111-2222-3333-4444-555555555555	/	ext4	rw,relatime	0 1" "genfstab -U root entry passno 1 and seclabel stripped"
assert_contains "$out" "UUID=BBBB-CCCC	/boot	vfat	rw,relatime,fmask=0022,dmask=0022	0 2" "genfstab -U boot vfat passno 2"
assert_contains "$out" "UUID=dddddddd-eeee-ffff-0000-111111111111	/data	btrfs	rw,relatime,space_cache=v2,subvol=/@data	0 0" "genfstab -U btrfs subvol passno 0 and subvolid stripped"
assert_contains "$out" "/dev/vdd1	/my\040dir	ext4	rw,relatime	0 2" "genfstab -U fallback to dev and space-escaped mountpoint"
assert_contains "$out" "UUID=eeeeeeee-ffff-0000-1111-222222222222	/home	kestrel	rw,relatime	0 2" "genfstab -U kestrel non-root passno 2"
assert_contains "$out" "/var/cache	/srv/cache	none	defaults,bind	0 0" "genfstab -U bind mount"
assert_contains "$out" "# /dev/vda2" "genfstab -U swap partition comment"
assert_contains "$out" "UUID=66666666-7777-8888-9999-aaaaaaaaaaaa	none	swap	defaults	0 0" "genfstab -U swap partition entry"
assert_contains "$out" "/swapfile	none	swap	defaults	0 0" "genfstab -U swapfile inside root stripped"
assert_not_contains "$out" "/host-swapfile" "genfstab -U excludes host swapfile"
assert_not_contains "$out" "gone" "genfstab -U excludes deleted swap"
assert_not_contains "$out" "seclabel" "genfstab -U strips seclabel"
assert_not_contains "$out" "subvolid=" "genfstab -U strips subvolid"
assert_not_contains "$out" "/proc" "genfstab -p excludes proc"
assert_not_contains "$out" "tmpfs" "genfstab -p excludes tmpfs"
assert_not_contains "$out" "overlay" "genfstab -p excludes non-block overlay"
assert_not_contains "$out" "/dev/vda9" "genfstab strictly matches root boundary"

# KestrelFS root passno 1 test
KFS_MOUNTINFO="$TMP/kfs-mountinfo"
cat > "$KFS_MOUNTINFO" <<EOF
30 20 254:65 / ${MOCK_ROOT} rw,relatime - kestrel /dev/vde1 rw
EOF
out_kfs=$(PATH="$MOCKBIN:$PATH" GENFSTAB_MOUNTINFO="$KFS_MOUNTINFO" GENFSTAB_SWAPS="$TMP/no-swaps" \
	"$REPO_DIR/genfstab" -U "$MOCK_ROOT")
assert_contains "$out_kfs" "UUID=eeeeeeee-ffff-0000-1111-222222222222	/	kestrel	rw,relatime	0 1" "genfstab -U kestrel root passno 1"

# -L test (label with space encoding)
out_l=$(PATH="$MOCKBIN:$PATH" GENFSTAB_MOUNTINFO="$MOUNTINFO" GENFSTAB_SWAPS="$SWAPS" \
	"$REPO_DIR/genfstab" -L "$MOCK_ROOT")
assert_contains "$out_l" "LABEL=curve-root	/	ext4" "genfstab -L root label"
assert_contains "$out_l" "LABEL=EFI\040SYSTEM	/boot	vfat" "genfstab -L encodes space in label"
assert_contains "$out_l" "LABEL=curve-swap	none	swap" "genfstab -L swap label"

# -t PARTUUID and PARTLABEL
out_pu=$(PATH="$MOCKBIN:$PATH" GENFSTAB_MOUNTINFO="$MOUNTINFO" GENFSTAB_SWAPS="$SWAPS" \
	"$REPO_DIR/genfstab" -t PARTUUID "$MOCK_ROOT")
assert_contains "$out_pu" "PARTUUID=aaaa0001-01	/	ext4" "genfstab -t PARTUUID"
out_pl=$(PATH="$MOCKBIN:$PATH" GENFSTAB_MOUNTINFO="$MOUNTINFO" GENFSTAB_SWAPS="$SWAPS" \
	"$REPO_DIR/genfstab" -t PARTLABEL "$MOCK_ROOT")
assert_contains "$out_pl" "PARTLABEL=root-part	/	ext4" "genfstab -t PARTLABEL"

# -P includes pseudofilesystems
out_p=$(PATH="$MOCKBIN:$PATH" GENFSTAB_MOUNTINFO="$MOUNTINFO" GENFSTAB_SWAPS="$SWAPS" \
	"$REPO_DIR/genfstab" -P "$MOCK_ROOT")
assert_contains "$out_p" "proc	/proc	proc	rw,nosuid,nodev,noexec	0 0" "genfstab -P includes proc"
assert_contains "$out_p" "tmpfs	/tmp	tmpfs	rw,nosuid,nodev	0 0" "genfstab -P includes tmpfs"

# -f filter test (both target-relative and root-prefixed)
out_f=$(PATH="$MOCKBIN:$PATH" GENFSTAB_MOUNTINFO="$MOUNTINFO" GENFSTAB_SWAPS="$SWAPS" \
	"$REPO_DIR/genfstab" -U -f /boot "$MOCK_ROOT")
assert_contains "$out_f" "/boot" "genfstab -f /boot includes /boot"
assert_not_contains "$out_f" "	/	ext4" "genfstab -f /boot excludes /"
assert_not_contains "$out_f" "swap" "genfstab -f /boot excludes unrelated swap"

out_f2=$(PATH="$MOCKBIN:$PATH" GENFSTAB_MOUNTINFO="$MOUNTINFO" GENFSTAB_SWAPS="$SWAPS" \
	"$REPO_DIR/genfstab" -U -f "${MOCK_ROOT}/data" "$MOCK_ROOT")
assert_contains "$out_f2" "/data" "genfstab -f <root>/data includes /data"
assert_not_contains "$out_f2" "/boot" "genfstab -f <root>/data excludes /boot"

if GENFSTAB_MOUNTINFO="$MOUNTINFO" "$REPO_DIR/genfstab" -t INVALID "$MOCK_ROOT" >/dev/null 2>&1; then
	fail "genfstab rejects invalid -t tag"
else
	pass "genfstab rejects invalid -t tag"
fi

# ---- 3. curvestrap unit tests with mock repoc/repoc-key ----

CS_LOG="$TMP/repoc.log"
CS_KEY_LOG="$TMP/repoc-key.log"
CS_MOCK="$TMP/cs-mockbin"
mkdir -p "$CS_MOCK"

cat > "$CS_MOCK/repoc" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$CS_LOG"
for _a in "\$@"; do
	if [ "\$_prev_si" = "1" ]; then
		case "\$_a" in
		curve-install-scripts)
			[ "\${MOCK_HAS_CIS:-1}" = "1" ] && exit 0
			exit 1
			;;
		kestrelfs)
			[ "\${MOCK_HAS_KFS:-1}" = "1" ] && exit 0
			exit 1
			;;
		*)
			exit 0
			;;
		esac
	fi
	if [ "\$_a" = "-Si" ]; then
		_prev_si=1
	else
		_prev_si=0
	fi
done
# Simulate filesystem package creating /etc/resolv.conf when installing filesystem
_root=""
_prev=""
for _a in "\$@"; do
	if [ "\$_prev" = "--root" ]; then
		_root=\$_a
	fi
	if [ "\$_a" = "filesystem" ] && [ -n "\$_root" ]; then
		mkdir -p "\$_root/etc"
		printf '# pkg filesystem resolv.conf\n' > "\$_root/etc/resolv.conf"
	fi
	_prev=\$_a
done
exit 0
EOF

cat > "$CS_MOCK/repoc-key" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$CS_KEY_LOG"
_root="/"
_prev=""
for _a in "\$@"; do
	if [ "\$_prev" = "-r" ]; then
		_root=\$_a
	fi
	_prev=\$_a
done
mkdir -p "\${_root%/}/etc/repoc.d/keyrings"
: > "\${_root%/}/etc/repoc.d/keyrings/curve.pub"
: > "\${_root%/}/etc/repoc.d/keyrings/curve-trusted"
: > "\${_root%/}/etc/repoc.d/keyrings/curve-revoked"
exit 0
EOF
chmod 0755 "$CS_MOCK/repoc" "$CS_MOCK/repoc-key"

CUSTOM_CONF="$TMP/iso-repoc.conf"
cat > "$CUSTOM_CONF" <<'EOF'
[options]
RootDir = /
DBPath = /var/lib/repoc
CacheDir = /var/cache/repoc/pkg
Architecture = x86_64
SigLevel = Required

[core]
Server = file:///mnt/iso/repo/$arch
EOF

# Test 3a: curvestrap -N -K -C <custom> <newroot> base linux
ROOT1="$TMP/root1"
mkdir -p "$ROOT1"
: > "$CS_LOG"
: > "$CS_KEY_LOG"
PATH="$CS_MOCK:$PATH" MOCK_HAS_CIS=1 MOCK_HAS_KFS=1 "$REPO_DIR/curvestrap" -N -K -C "$CUSTOM_CONF" "$ROOT1" base linux

repoc_calls=$(cat "$CS_LOG")
key_calls=$(cat "$CS_KEY_LOG")
assert_contains "$repoc_calls" "--root $ROOT1 -b $ROOT1/var/lib/repoc --cachedir $ROOT1/var/cache/repoc/pkg" "curvestrap passes --root, -b, and target cachedir"
assert_contains "$repoc_calls" "-Sy" "curvestrap refreshes sync DB"
assert_contains "$repoc_calls" "--noconfirm -S filesystem lovelibc" "curvestrap expands base with filesystem first"
assert_contains "$repoc_calls" "oksh oksh-completion" "curvestrap base includes oksh-completion"
assert_contains "$repoc_calls" "opendoas" "curvestrap base includes opendoas"
assert_contains "$repoc_calls" "less ee mandoc" "curvestrap base includes ee default text editor"
assert_contains "$repoc_calls" "kestrelfs curve-install-scripts linux" "curvestrap includes kestrelfs, curve-install-scripts, and extra pkgs"
assert_contains "$key_calls" "--init -r $ROOT1" "curvestrap -K runs repoc-key --init"

target_conf=$(cat "$ROOT1/etc/repoc.conf")
assert_contains "$target_conf" "https://huggingface.co/datasets/curvelinux/curve-bin/resolve/main/packages/\$arch" "curvestrap default writes clean standalone repoc.conf"
assert_not_contains "$target_conf" "file:///mnt/iso" "curvestrap default does not leak live-ISO file:// URL"

# Verify target resolv.conf was NOT clobbered since filesystem created it
target_resolv=$(cat "$ROOT1/etc/resolv.conf")
assert_contains "$target_resolv" "# pkg filesystem resolv.conf" "curvestrap preserves target resolv.conf created by filesystem"

# Check directory modes
tmp_mode=$(stat -c '%a' "$ROOT1/tmp")
root_mode=$(stat -c '%a' "$ROOT1/root")
[ "$tmp_mode" = "1777" ] && pass "curvestrap tmp mode 1777" || fail "curvestrap tmp mode 1777 (got $tmp_mode)"
[ "$root_mode" = "750" ] && pass "curvestrap root mode 0750" || fail "curvestrap root mode 0750 (got $root_mode)"

# Test 3b: curvestrap -N -G -P -c -D -i -C <custom> <newroot> oksh (without curve-install-scripts in DB)
ROOT2="$TMP/root2"
mkdir -p "$ROOT2"
: > "$CS_LOG"
: > "$CS_KEY_LOG"
PATH="$CS_MOCK:$PATH" MOCK_HAS_CIS=0 MOCK_HAS_KFS=0 "$REPO_DIR/curvestrap" -NGPcDi -C "$CUSTOM_CONF" "$ROOT2" base

repoc_calls2=$(cat "$CS_LOG")
key_calls2=$(cat "$CS_KEY_LOG")
assert_contains "$repoc_calls2" "--cachedir /var/cache/repoc/pkg" "curvestrap -c uses host cache"
assert_contains "$repoc_calls2" "-dd -S filesystem" "curvestrap -D passes -dd and -i omits --noconfirm"
assert_not_contains "$repoc_calls2" "--noconfirm" "curvestrap -i omits --noconfirm"
assert_not_contains "$repoc_calls2" "curve-install-scripts -S" "curvestrap omits curve-install-scripts if absent from sync DB"
assert_not_contains "$repoc_calls2" "orsync curve-install-scripts" "curvestrap base omits curve-install-scripts when unavailable"
assert_not_contains "$repoc_calls2" "orsync kestrelfs" "curvestrap base omits kestrelfs when unavailable"
[ -z "$key_calls2" ] && pass "curvestrap -G skips repoc-key" || fail "curvestrap -G skips repoc-key"

target_conf2=$(cat "$ROOT2/etc/repoc.conf")
assert_contains "$target_conf2" "file:///mnt/iso/repo/\$arch" "curvestrap -P copies host config verbatim"

# Test 3c: curvestrap -N -M -U <newroot> <pkgfile>
ROOT3="$TMP/root3"
mkdir -p "$ROOT3"
FAKE_PKG="$TMP/demo-1.0-1-any.pkg.tar.zst"
: > "$FAKE_PKG"
: > "$CS_LOG"
PATH="$CS_MOCK:$PATH" "$REPO_DIR/curvestrap" -N -G -M -U -C "$CUSTOM_CONF" "$ROOT3" "$FAKE_PKG"
repoc_calls3=$(cat "$CS_LOG")
assert_contains "$repoc_calls3" "--noconfirm -U $FAKE_PKG" "curvestrap -U runs repoc -U"
assert_not_contains "$repoc_calls3" "-Sy" "curvestrap -U does not run -Sy"
[ ! -e "$ROOT3/etc/repoc.conf" ] && pass "curvestrap -M does not write repoc.conf" || fail "curvestrap -M does not write repoc.conf"
if [ -s /etc/resolv.conf ]; then
	[ -s "$ROOT3/etc/resolv.conf" ] && pass "curvestrap copies host resolv.conf when target lacks one" || fail "curvestrap copies host resolv.conf when target lacks one"
fi

# Test 3d: curvestrap base-devel and gui/desktop aliases
ROOT4="$TMP/root4"
mkdir -p "$ROOT4"
: > "$CS_LOG"
PATH="$CS_MOCK:$PATH" MOCK_HAS_CIS=1 MOCK_HAS_KFS=1 "$REPO_DIR/curvestrap" -N -G -M -C "$CUSTOM_CONF" "$ROOT4" base base-devel gui
repoc_calls4=$(cat "$CS_LOG")
assert_contains "$repoc_calls4" "clang" "curvestrap base-devel includes clang"
assert_contains "$repoc_calls4" "libretls" "curvestrap base includes libretls"
assert_contains "$repoc_calls4" "openntpd" "curvestrap base includes openntpd"
assert_contains "$repoc_calls4" "lldb" "curvestrap base-devel includes lldb"
assert_contains "$repoc_calls4" "cmake" "curvestrap base-devel includes cmake"
assert_contains "$repoc_calls4" "bmake" "curvestrap base-devel includes bmake"
assert_contains "$repoc_calls4" "curvewm" "curvestrap gui includes curvewm"
assert_contains "$repoc_calls4" "curve-shell" "curvestrap gui includes curve-shell"
assert_contains "$repoc_calls4" "curve-themes" "curvestrap gui includes curve-themes"
assert_contains "$repoc_calls4" "frost-icon-theme" "curvestrap gui includes frost-icon-theme"
assert_contains "$repoc_calls4" "ee" "curvestrap gui includes ee"
assert_contains "$repoc_calls4" "pebble-fonts" "curvestrap gui includes pebble-fonts"
assert_contains "$(cat "$ROOT4/etc/default/useradd")" "SHELL=/bin/oksh" "curvestrap defaults new desktop users to /bin/oksh"
assert_contains "$repoc_calls4" "yserver" "curvestrap gui includes yserver"
assert_contains "$repoc_calls4" "seatd" "curvestrap gui includes seatd"
assert_contains "$repoc_calls4" "dbus" "curvestrap gui includes dbus"
assert_contains "$repoc_calls4" "wpa_supplicant" "curvestrap gui includes wpa_supplicant"
assert_contains "$repoc_calls4" "curvenet" "curvestrap gui includes curvenet"

# Conflicting flags
if "$REPO_DIR/curvestrap" -G -K "$ROOT1" >/dev/null 2>&1; then
	fail "curvestrap rejects -G -K"
else
	pass "curvestrap rejects -G -K"
fi
if "$REPO_DIR/curvestrap" -M -P "$ROOT1" >/dev/null 2>&1; then
	fail "curvestrap rejects -M -P"
else
	pass "curvestrap rejects -M -P"
fi

# ---- 4. curve-chroot unit tests ----

CR_LOG="$TMP/chroot.log"
CR_MOCK="$TMP/cr-mockbin"
mkdir -p "$CR_MOCK"

cat > "$CR_MOCK/chroot" <<EOF
#!/bin/sh
printf '%s\n' "\$*" > "$CR_LOG"
exit 0
EOF
chmod 0755 "$CR_MOCK/chroot"

CR_ROOT="$TMP/cr-root"
mkdir -p "$CR_ROOT/etc"
printf 'original-resolv\n' > "$CR_ROOT/etc/resolv.conf"

PATH="$CR_MOCK:$PATH" "$REPO_DIR/curve-chroot" "$CR_ROOT"
cr_call=$(cat "$CR_LOG")
assert_contains "$cr_call" "$CR_ROOT /bin/sh" "curve-chroot defaults to /bin/sh"
resolv_after=$(cat "$CR_ROOT/etc/resolv.conf")
assert_contains "$resolv_after" "original-resolv" "curve-chroot restores original resolv.conf on exit"

PATH="$CR_MOCK:$PATH" "$REPO_DIR/curve-chroot" -u nobody:users "$CR_ROOT" /usr/bin/id -a
cr_call_u=$(cat "$CR_LOG")
assert_contains "$cr_call_u" "$CR_ROOT /bin/sh -c" "curve-chroot -u invokes user-switch helper inside chroot"
assert_contains "$cr_call_u" "nobody:users /usr/bin/id -a" "curve-chroot -u passes user:group and command args"

if "$REPO_DIR/curve-chroot" "$TMP/does-not-exist" >/dev/null 2>&1; then
	fail "curve-chroot rejects non-existent directory"
else
	pass "curve-chroot rejects non-existent directory"
fi

# ---- 5. sv-enable / sv-disable unit tests ----

SV_ROOT="$TMP/svroot"
mkdir -p "$SV_ROOT/etc/sv/dhcpcd" "$SV_ROOT/etc/sv/seatd"
printf '#!/bin/sh\nexec dhcpcd -B\n' > "$SV_ROOT/etc/sv/dhcpcd/run"
printf '#!/bin/sh\nexec seatd\n' > "$SV_ROOT/etc/sv/seatd/run"
chmod 0755 "$SV_ROOT/etc/sv/dhcpcd/run" "$SV_ROOT/etc/sv/seatd/run"

"$REPO_DIR/sv-enable" -r "$SV_ROOT" dhcpcd seatd >/dev/null
[ -L "$SV_ROOT/etc/runit/runsvdir/default/dhcpcd" ] && pass "sv-enable creates dhcpcd symlink" || fail "sv-enable creates dhcpcd symlink"
[ -L "$SV_ROOT/etc/runit/runsvdir/default/seatd" ] && pass "sv-enable creates seatd symlink" || fail "sv-enable creates seatd symlink"
sv_list=$("$REPO_DIR/sv-enable" -r "$SV_ROOT" -l)
assert_contains "$sv_list" "dhcpcd" "sv-enable -l lists dhcpcd"
assert_contains "$sv_list" "seatd" "sv-enable -l lists seatd"
"$REPO_DIR/sv-disable" -r "$SV_ROOT" seatd >/dev/null
[ ! -e "$SV_ROOT/etc/runit/runsvdir/default/seatd" ] && [ ! -L "$SV_ROOT/etc/runit/runsvdir/default/seatd" ] && pass "sv-disable removes seatd symlink" || fail "sv-disable removes seatd symlink"
if "$REPO_DIR/sv-enable" -r "$SV_ROOT" nonexistent >/dev/null 2>&1; then
	fail "sv-enable rejects missing service"
else
	pass "sv-enable rejects missing service"
fi

# ---- 6. cfdisk GPT & MBR tests ----

CF_IMG="$TMP/disk.img"
truncate -s 64M "$CF_IMG"
"$REPO_DIR/cfdisk" --script "label gpt; new 16M efi; new 100% linux; write" "$CF_IMG"
cf_gpt=$("$REPO_DIR/cfdisk" -p "$CF_IMG")
assert_contains "$cf_gpt" "label gpt" "cfdisk writes valid GPT label"
assert_contains "$cf_gpt" "EFI System" "cfdisk creates GPT EFI System partition"
assert_contains "$cf_gpt" "Linux filesystem" "cfdisk creates GPT Linux filesystem partition"

"$REPO_DIR/cfdisk" --script "label dos; new 16M efi; boot 1; new 100% linux; write" "$CF_IMG"
cf_mbr=$("$REPO_DIR/cfdisk" -p "$CF_IMG")
assert_contains "$cf_mbr" "label dos" "cfdisk writes valid MBR label"
assert_contains "$cf_mbr" "*" "cfdisk sets MBR bootable flag"
assert_contains "$cf_mbr" "Linux filesystem" "cfdisk creates MBR Linux partition"

# ---- 7. curve-boot UEFI, BIOS & initramfs tests ----

CB_ROOT="$TMP/cbroot"
CB_EFI="$TMP/cbefi"
CB_EV="$TMP/efivars"
CB_SYS="$TMP/sysblock"
CB_BIN="$TMP/cbbin"
mkdir -p "$CB_ROOT/boot" "$CB_ROOT/usr/share/limine" "$CB_EFI/EFI/GRUB" "$CB_EV" "$CB_SYS/nvme0n1p1" "$CB_BIN"
printf 'FAKEKERNEL' > "$CB_ROOT/boot/vmlinuz-6.16.1-curve"
printf 'FAKEEFI' > "$CB_ROOT/usr/share/limine/BOOTX64.EFI"
printf 'FAKEBIOS' > "$CB_ROOT/usr/share/limine/limine-bios.sys"
printf 'HOSTGRUB' > "$CB_EFI/EFI/GRUB/grubx64.efi"
printf '1\n' > "$CB_SYS/nvme0n1p1/partition"
printf '2048\n' > "$CB_SYS/nvme0n1p1/start"
printf '204800\n' > "$CB_SYS/nvme0n1p1/size"
printf 'PARTUUID=12345678-1234-5678-9abc-def012345678\n' > "$CB_SYS/nvme0n1p1/uevent"

CB_MI="$TMP/cb-mountinfo"
cat > "$CB_MI" <<EOF
30 20 259:1 / ${CB_ROOT} rw,relatime - kestrel /dev/nvme1n1p2 rw
31 20 259:2 / ${CB_EFI} rw,relatime - vfat /dev/nvme0n1p1 rw
EOF

cat > "$CB_BIN/limine" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" > "${CB_LIMINE_LOG}"
exit 0
EOF
chmod 0755 "$CB_BIN/limine"

CURVE_BOOT_HELPER="$REPO_DIR/curve-boot-helper" \
CURVE_BOOT_MOUNTINFO="$CB_MI" \
CURVE_BOOT_EFIVARS="$CB_EV" \
CURVE_BOOT_SYSBLOCK="$CB_SYS" \
"$REPO_DIR/curve-boot" install --root "$CB_ROOT" --efi-directory "$CB_EFI" \
	--bootloader-id Curve --root-uuid 11111111-2222-3333-4444-555555555555 \
	--root-fstype kestrel >/dev/null

[ -f "$CB_EFI/EFI/Curve/BOOTX64.EFI" ] && pass "curve-boot installs Limine BOOTX64.EFI" || fail "curve-boot installs Limine BOOTX64.EFI"
[ -s "$CB_EFI/EFI/Curve/initramfs-6.16.1-curve.img" ] && pass "curve-boot generates initramfs in EFI dir" || fail "curve-boot generates initramfs in EFI dir"
[ -f "$CB_EFI/EFI/GRUB/grubx64.efi" ] && pass "curve-boot preserves existing host GRUB EFI" || fail "curve-boot preserves existing host GRUB EFI"
cb_lconf=$(cat "$CB_EFI/EFI/Curve/limine.conf")
assert_contains "$cb_lconf" "root=UUID=11111111-2222-3333-4444-555555555555 rootfstype=kestrel rw" "curve-boot writes KestrelFS UUID cmdline"
[ -s "$CB_EV/Boot0000-8be4df61-93ca-11d2-aa0d-00e098032b8c" ] && pass "curve-boot writes UEFI Boot0000 efivar" || fail "curve-boot writes UEFI Boot0000 efivar"
[ -s "$CB_EV/BootOrder-8be4df61-93ca-11d2-aa0d-00e098032b8c" ] && pass "curve-boot writes UEFI BootOrder efivar" || fail "curve-boot writes UEFI BootOrder efivar"

CB_LIMINE_LOG="$TMP/limine.log"
export CB_LIMINE_LOG
PATH="$CB_BIN:$PATH" \
CURVE_BOOT_HELPER="$REPO_DIR/curve-boot-helper" \
CURVE_BOOT_MOUNTINFO="$CB_MI" \
"$REPO_DIR/curve-boot" install --root "$CB_ROOT" --boot-directory "$CB_ROOT/boot" \
	--bios /dev/fakebios --root-uuid 11111111-2222-3333-4444-555555555555 \
	--root-fstype kestrel >/dev/null 2>&1
[ -f "$CB_ROOT/boot/limine/limine-bios.sys" ] && pass "curve-boot --bios installs limine-bios.sys" || fail "curve-boot --bios installs limine-bios.sys"
cb_blog=$(cat "$CB_LIMINE_LOG")
assert_contains "$cb_blog" "bios-install /dev/fakebios" "curve-boot --bios invokes limine bios-install"

# ---- 7b. mkinitramfs -P (MODULES/FILES) & curve-boot update/status tests ----

MK_ROOT="$TMP/mkroot"
MK_EFI="$TMP/mkefi"
mkdir -p "$MK_ROOT/boot" "$MK_ROOT/etc/default" "$MK_ROOT/etc/modprobe.d" \
	"$MK_ROOT/usr/lib/modules/6.16.1/extramodules" \
	"$MK_ROOT/usr/lib/modules/6.16.1/kernel/drivers/gpu/drm" \
	"$MK_ROOT/usr/lib/firmware/nvidia/580.196.07" \
	"$MK_ROOT/usr/share/limine" \
	"$MK_EFI/EFI/curve" "$MK_EFI/EFI/GRUB"
printf 'FAKEKERNEL' > "$MK_ROOT/boot/vmlinuz-6.16.1-curve"
printf 'FAKEEFI' > "$MK_ROOT/usr/share/limine/BOOTX64.EFI"
printf 'HOSTGRUB_UNTOUCHED' > "$MK_EFI/EFI/GRUB/grubx64.efi"
printf 'FAKE_NV' > "$MK_ROOT/usr/lib/modules/6.16.1/extramodules/nvidia.ko"
printf 'FAKE_NVM' > "$MK_ROOT/usr/lib/modules/6.16.1/extramodules/nvidia-modeset.ko"
printf 'FAKE_NVD' > "$MK_ROOT/usr/lib/modules/6.16.1/extramodules/nvidia-drm.ko"
printf 'FAKE_TTM' > "$MK_ROOT/usr/lib/modules/6.16.1/kernel/drivers/gpu/drm/drm_ttm_helper.ko"
printf 'FAKE_GSP' > "$MK_ROOT/usr/lib/firmware/nvidia/580.196.07/gsp_ga10x.bin"
printf 'CUSTOM_DATA' > "$MK_ROOT/etc/custom.dat"
printf 'options nvidia_drm modeset=1 fbdev=1\n' > "$MK_ROOT/etc/modprobe.d/nvidia.conf"
cat > "$MK_ROOT/usr/lib/modules/6.16.1/modules.dep" <<'EOF'
extramodules/nvidia-drm.ko: extramodules/nvidia-modeset.ko kernel/drivers/gpu/drm/drm_ttm_helper.ko
extramodules/nvidia-modeset.ko: extramodules/nvidia.ko
extramodules/nvidia.ko:
kernel/drivers/gpu/drm/drm_ttm_helper.ko:
EOF
cat > "$MK_ROOT/etc/mkinitramfs.conf" <<'EOF'
MODULES="nvidia_drm"
FILES="/etc/custom.dat"
COMPRESSION="none"
EOF
cat > "$MK_ROOT/etc/fstab" <<'EOF'
UUID=99999999-8888-7777-6666-555555555555 / kestrel rw,relatime 0 1
EOF
cat > "$MK_ROOT/etc/default/curve-boot" <<EOF
EFI_DIR="$MK_EFI"
BOOTLOADER_ID="Curve"
CMDLINE_EXTRA="nvidia_drm.modeset=1 nvidia_drm.fbdev=1"
EOF

CURVE_BOOT_HELPER="$REPO_DIR/curve-boot-helper" \
	"$REPO_DIR/mkinitramfs" -P --root "$MK_ROOT" >/dev/null 2>&1
[ -s "$MK_ROOT/boot/initramfs-6.16.1-curve.img" ] && pass "mkinitramfs -P creates /boot/initramfs-6.16.1-curve.img" || fail "mkinitramfs -P creates /boot/initramfs-6.16.1-curve.img"
tr '\0' '\n' < "$MK_ROOT/boot/initramfs-6.16.1-curve.img" > "$TMP/mk-cpio.txt"
if grep -q "nvidia-drm.ko" "$TMP/mk-cpio.txt" && \
   grep -q "drm_ttm_helper.ko" "$TMP/mk-cpio.txt" && \
   grep -q "gsp_ga10x.bin" "$TMP/mk-cpio.txt" && \
   grep -q "custom.dat" "$TMP/mk-cpio.txt"; then
	pass "mkinitramfs bundles MODULES deps, nvidia firmware, and FILES"
else
	fail "mkinitramfs bundles MODULES deps, nvidia firmware, and FILES"
fi

# Verify curve-boot update auto-detects lowercase EFI/curve, preserves GRUB, and writes CMDLINE_EXTRA
CURVE_BOOT_HELPER="$REPO_DIR/curve-boot-helper" \
CURVE_BOOT_MOUNTINFO="$TMP/empty-mi" \
	"$REPO_DIR/curve-boot" update --root "$MK_ROOT" >/dev/null 2>&1
[ -f "$MK_EFI/EFI/curve/limine.conf" ] && pass "curve-boot update auto-detects existing EFI/curve case" || fail "curve-boot update auto-detects existing EFI/curve case"
[ ! -d "$MK_EFI/EFI/Curve" ] && pass "curve-boot update does not create duplicate EFI/Curve" || fail "curve-boot update does not create duplicate EFI/Curve"
[ "$(cat "$MK_EFI/EFI/GRUB/grubx64.efi")" = "HOSTGRUB_UNTOUCHED" ] && pass "curve-boot update leaves EFI/GRUB untouched" || fail "curve-boot update leaves EFI/GRUB untouched"
mk_lconf=$(cat "$MK_EFI/EFI/curve/limine.conf")
assert_contains "$mk_lconf" "UUID=99999999-8888-7777-6666-555555555555 rootfstype=kestrel rw nvidia_drm.modeset=1 nvidia_drm.fbdev=1" "curve-boot update writes fstab UUID and CMDLINE_EXTRA"
assert_contains "$mk_lconf" "path: boot():/EFI/curve/vmlinuz-6.16.1-curve" "curve-boot update writes matching EFI/curve path"

mk_status=$(CURVE_BOOT_MOUNTINFO="$TMP/empty-mi" "$REPO_DIR/curve-boot" status --root "$MK_ROOT")
assert_contains "$mk_status" "UUID=99999999-8888-7777-6666-555555555555" "curve-boot status reports root UUID"
assert_contains "$mk_status" "Bootloader ID  : curve" "curve-boot status reports auto-detected bootloader ID"
assert_contains "$mk_status" "nvidia_drm.modeset=1 nvidia_drm.fbdev=1" "curve-boot status reports CMDLINE_EXTRA"
assert_contains "$mk_lconf" "nvidia_drm.modeset=1 nvidia_drm.fbdev=1 nvidia.NVreg_PreserveVideoMemoryAllocations=0" "curve-boot update appends NVreg_PreserveVideoMemoryAllocations=0 when NVIDIA modeset=1 is active"

# ---- 7c. curve-boot early microcode (amd-ucode.img / intel-ucode.img) & NVIDIA cmdline preservation tests ----

printf 'FAKE_AMD_UCODE_CPIO' > "$MK_ROOT/boot/amd-ucode.img"
CURVE_BOOT_HELPER="$REPO_DIR/curve-boot-helper" \
CURVE_BOOT_MOUNTINFO="$TMP/empty-mi" \
	"$REPO_DIR/curve-boot" update --root "$MK_ROOT" >/dev/null 2>&1

[ -s "$MK_EFI/EFI/curve/amd-ucode.img" ] && pass "curve-boot update copies amd-ucode.img to EFI/curve" || fail "curve-boot update copies amd-ucode.img to EFI/curve"
[ ! -e "$MK_EFI/EFI/curve/intel-ucode.img" ] && pass "curve-boot update omits absent intel-ucode.img" || fail "curve-boot update omits absent intel-ucode.img"
mk_uc_lconf=$(cat "$MK_EFI/EFI/curve/limine.conf")
assert_contains "$mk_uc_lconf" "module_path: boot():/EFI/curve/amd-ucode.img" "limine.conf emits amd-ucode.img module_path"

# Verify amd-ucode.img module_path strictly precedes initramfs module_path in BOTH boot entries
_uc_order_ok=$(awk '
	/^[[:space:]]*module_path:[[:space:]]*boot\(\):\/EFI\/curve\/amd-ucode\.img$/ { uc++; last="uc" }
	/^[[:space:]]*module_path:[[:space:]]*boot\(\):\/EFI\/curve\/initramfs-6\.16\.1-curve\.img$/ {
		if (last == "uc") ok++
		initrd++
		last="initrd"
	}
	END { print (uc == 2 && initrd == 2 && ok == 2) ? "yes" : "no" }
' "$MK_EFI/EFI/curve/limine.conf")
[ "$_uc_order_ok" = "yes" ] && pass "amd-ucode.img module_path precedes initramfs in both UEFI entries" || fail "amd-ucode.img module_path precedes initramfs in both UEFI entries"

# Test both amd-ucode.img and intel-ucode.img + empty CMDLINE_EXTRA preserving NVIDIA cmdline from existing limine.conf
printf 'FAKE_INTEL_UCODE_CPIO' > "$MK_ROOT/boot/intel-ucode.img"
cat > "$MK_ROOT/etc/default/curve-boot" <<EOF
EFI_DIR="$MK_EFI"
BOOTLOADER_ID="curve"
CMDLINE_EXTRA=""
EOF
cat > "$MK_EFI/EFI/curve/limine.conf" <<'EOF'
timeout: 3

/Curve Linux (vmlinuz-6.16.1-curve)
    protocol: linux
    path: boot():/EFI/curve/vmlinuz-6.16.1-curve
    module_path: boot():/EFI/curve/initramfs-6.16.1-curve.img
    cmdline: root=UUID=99999999-8888-7777-6666-555555555555 rootfstype=kestrel rw console=tty0 nvidia_drm.modeset=1 nvidia.NVreg_PreserveVideoMemoryAllocations=1
EOF
cp -f "$MK_EFI/EFI/curve/limine.conf" "$MK_EFI/limine.conf"

CURVE_BOOT_HELPER="$REPO_DIR/curve-boot-helper" \
CURVE_BOOT_MOUNTINFO="$TMP/empty-mi" \
	"$REPO_DIR/curve-boot" update --root "$MK_ROOT" >/dev/null 2>&1

[ -s "$MK_EFI/EFI/curve/amd-ucode.img" ] && [ -s "$MK_EFI/EFI/curve/intel-ucode.img" ] && \
	pass "curve-boot update copies both amd-ucode.img and intel-ucode.img" || \
	fail "curve-boot update copies both amd-ucode.img and intel-ucode.img"

mk_both_lconf=$(cat "$MK_EFI/EFI/curve/limine.conf")
assert_contains "$mk_both_lconf" "console=tty0 nvidia_drm.modeset=1 nvidia_drm.fbdev=1 nvidia.NVreg_PreserveVideoMemoryAllocations=0" "curve-boot migrates stale NVreg_PreserveVideoMemoryAllocations=1 to =0 and completes fbdev=1"
assert_not_contains "$mk_both_lconf" "NVreg_PreserveVideoMemoryAllocations=1" "curve-boot removes stale NVreg_PreserveVideoMemoryAllocations=1"
mk_root_lconf=$(cat "$MK_EFI/limine.conf")
assert_contains "$mk_root_lconf" "nvidia.NVreg_PreserveVideoMemoryAllocations=0" "curve-boot syncs root-level ESP limine.conf when present"
assert_not_contains "$mk_root_lconf" "NVreg_PreserveVideoMemoryAllocations=1" "root-level ESP limine.conf drops stale NVreg_PreserveVideoMemoryAllocations=1"

_both_order_ok=$(awk '
	/amd-ucode\.img$/ { step = 1 }
	/intel-ucode\.img$/ { if (step == 1) step = 2 }
	/initramfs-6\.16\.1-curve\.img$/ { if (step == 2) ok++; step = 0 }
	END { print (ok == 2) ? "yes" : "no" }
' "$MK_EFI/EFI/curve/limine.conf")
[ "$_both_order_ok" = "yes" ] && pass "amd-ucode.img and intel-ucode.img precede initramfs in both UEFI entries" || fail "amd-ucode.img and intel-ucode.img precede initramfs in both UEFI entries"

mk_uc_status=$(CURVE_BOOT_MOUNTINFO="$TMP/empty-mi" "$REPO_DIR/curve-boot" status --root "$MK_ROOT")
assert_contains "$mk_uc_status" "Microcode      : amd-ucode.img intel-ucode.img" "curve-boot status reports installed microcode images"

# Verify removing amd-ucode.img leaves only intel-ucode.img and removes stale EFI/curve/amd-ucode.img, and cmdline stays idempotent
rm -f "$MK_ROOT/boot/amd-ucode.img"
CURVE_BOOT_HELPER="$REPO_DIR/curve-boot-helper" \
CURVE_BOOT_MOUNTINFO="$TMP/empty-mi" \
	"$REPO_DIR/curve-boot" update --root "$MK_ROOT" >/dev/null 2>&1
[ ! -e "$MK_EFI/EFI/curve/amd-ucode.img" ] && [ -s "$MK_EFI/EFI/curve/intel-ucode.img" ] && \
	pass "curve-boot update cleans up removed amd-ucode.img and keeps intel-ucode.img" || \
	fail "curve-boot update cleans up removed amd-ucode.img and keeps intel-ucode.img"
mk_intel_lconf=$(cat "$MK_EFI/EFI/curve/limine.conf")
assert_not_contains "$mk_intel_lconf" "amd-ucode.img" "limine.conf drops removed amd-ucode.img"
assert_contains "$mk_intel_lconf" "module_path: boot():/EFI/curve/intel-ucode.img" "limine.conf keeps intel-ucode.img"
_nv_dup_cnt=$(awk '/^[[:space:]]*cmdline:/ { n=split($0,a," "); c=0; for(i=1;i<=n;i++) if(a[i] ~ /NVreg_PreserveVideoMemoryAllocations/) c++; print c; exit }' "$MK_EFI/EFI/curve/limine.conf")
[ "$_nv_dup_cnt" = "1" ] && pass "NVIDIA NVreg_PreserveVideoMemoryAllocations=0 is idempotent across updates" || fail "NVIDIA NVreg_PreserveVideoMemoryAllocations=0 is idempotent across updates"

# Also verify curve-boot install --efi-directory copies microcode and orders module_path before initramfs
MK_INST_EFI="$TMP/mkinstefi"
mkdir -p "$MK_INST_EFI"
printf 'FAKE_AMD_UCODE_CPIO' > "$MK_ROOT/boot/amd-ucode.img"
rm -f "$MK_ROOT/boot/intel-ucode.img"
CURVE_BOOT_HELPER="$REPO_DIR/curve-boot-helper" \
CURVE_BOOT_MOUNTINFO="$TMP/empty-mi" \
	"$REPO_DIR/curve-boot" install --root "$MK_ROOT" --efi-directory "$MK_INST_EFI" \
	--bootloader-id curve --no-nvram --root-uuid 99999999-8888-7777-6666-555555555555 \
	--root-fstype kestrel --extra-cmdline "nvidia_drm.modeset=1" >/dev/null 2>&1
[ -s "$MK_INST_EFI/EFI/curve/amd-ucode.img" ] && pass "curve-boot install copies amd-ucode.img to ESP" || fail "curve-boot install copies amd-ucode.img to ESP"
mk_inst_lconf=$(cat "$MK_INST_EFI/EFI/curve/limine.conf")
assert_contains "$mk_inst_lconf" "nvidia_drm.modeset=1 nvidia_drm.fbdev=1 nvidia.NVreg_PreserveVideoMemoryAllocations=0" "curve-boot install completes NVIDIA cmdline args"

# ---- 8. repoc-extra tests ----

RE_REPO="$TMP/re-repo"
RE_CACHE="$TMP/re-cache"
RE_BIN="$TMP/re-bin"
RE_LOG="$TMP/re-log"
RE_CONF="$TMP/re-repoc.conf"
mkdir -p "$RE_REPO/gmake" "$RE_REPO/git" "$RE_REPO/nvidia-open" "$RE_REPO/nvidia-modprobe" "$RE_REPO/nvidia-utils" "$RE_REPO/nvidia-settings" "$RE_BIN"

cat > "$RE_CONF" <<'EOF'
[options]
RootDir = /
DBPath = /var/lib/repoc
CacheDir = /var/cache/repoc/pkg
PolicyFile = /usr/share/repoc/license-policy.conf
Architecture = x86_64
SigLevel = Required

[core]
Server = https://example.invalid/core
EOF

cat > "$RE_REPO/gmake/PKGBUILD" <<'EOF'
pkgname=gmake
pkgver=4.4.1
pkgrel=1
pkgdesc='GNU Make'
url='https://www.gnu.org/software/make/'
arch='x86_64'
license='GPL-3.0-or-later'
depends='lovelibc'
EOF

cat > "$RE_REPO/git/PKGBUILD" <<'EOF'
pkgname=git
pkgver=2.50.1
pkgrel=1
pkgdesc='Fast distributed version control system'
url='https://git-scm.com/'
arch='x86_64'
license='GPL-2.0-only'
depends='lovelibc libcurl expat openssl pcre2 zlib'
makedepends='perl gmake'
EOF

cat > "$RE_REPO/nvidia-open/PKGBUILD" <<'EOF'
pkgname=nvidia-open
pkgver=580.196.07
pkgrel=1
pkgdesc='NVIDIA open kernel modules'
url='https://github.com/NVIDIA/open-gpu-kernel-modules'
arch='x86_64'
license='MIT AND GPL-2.0-only'
depends='linux'
makedepends='gmake'
install=nvidia-open.install
EOF

cat > "$RE_REPO/nvidia-open/nvidia-open.install" <<'EOF'
post_install() { :; }
EOF

cat > "$RE_REPO/nvidia-modprobe/PKGBUILD" <<'EOF'
pkgname=nvidia-modprobe
pkgver=580.196.07
pkgrel=2
pkgdesc='NVIDIA modprobe helper'
url='https://github.com/NVIDIA/nvidia-modprobe'
arch='x86_64'
license='GPL-2.0-only'
depends='lovelibc'
makedepends='gmake'
EOF

cat > "$RE_REPO/nvidia-utils/PKGBUILD" <<'EOF'
pkgname=nvidia-utils
pkgver=580.196.07
pkgrel=2
pkgdesc='NVIDIA userspace libraries'
url='https://www.nvidia.com/'
arch='x86_64'
license='LicenseRef-NVIDIA'
depends='lovelibc nvidia-open nvidia-modprobe'
EOF

cat > "$RE_REPO/nvidia-settings/PKGBUILD" <<'EOF'
pkgname=nvidia-settings
pkgver=580.196.07
pkgrel=1
pkgdesc='NVIDIA settings tool'
url='https://github.com/NVIDIA/nvidia-settings'
arch='x86_64'
license='GPL-2.0-only'
depends='lovelibc nvidia-utils'
makedepends='gmake'
EOF

re_sha() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$1" | awk '{print $1}'
	else
		openssl dgst -sha256 -r "$1" | awk '{print $1}'
	fi
}

{
	printf 'pkgbase\tpkgver\tpkgrel\tlicense\tpath\tpkgbuild_sha256\n'
	printf 'git\t2.50.1\t1\tGPL-2.0-only\tgit/PKGBUILD\t%s\n' "$(re_sha "$RE_REPO/git/PKGBUILD")"
	printf 'gmake\t4.4.1\t1\tGPL-3.0-or-later\tgmake/PKGBUILD\t%s\n' "$(re_sha "$RE_REPO/gmake/PKGBUILD")"
	printf 'nvidia-modprobe\t580.196.07\t2\tGPL-2.0-only\tnvidia-modprobe/PKGBUILD\t%s\n' "$(re_sha "$RE_REPO/nvidia-modprobe/PKGBUILD")"
	printf 'nvidia-open\t580.196.07\t1\tMIT AND GPL-2.0-only\tnvidia-open/PKGBUILD\t%s\n' "$(re_sha "$RE_REPO/nvidia-open/PKGBUILD")"
	printf 'nvidia-settings\t580.196.07\t1\tGPL-2.0-only\tnvidia-settings/PKGBUILD\t%s\n' "$(re_sha "$RE_REPO/nvidia-settings/PKGBUILD")"
	printf 'nvidia-utils\t580.196.07\t2\tLicenseRef-NVIDIA\tnvidia-utils/PKGBUILD\t%s\n' "$(re_sha "$RE_REPO/nvidia-utils/PKGBUILD")"
} > "$RE_REPO/index.tsv"

cat > "$RE_BIN/repoc" <<'EOF'
#!/bin/sh
conf=""
while [ $# -gt 0 ]; do
	case "$1" in
	--config) conf=$2; shift 2 ;;
	-Q)
		[ "$2" = "lovelibc" ] && { echo "lovelibc 0.1-1"; exit 0; }
		exit 1
		;;
	-T)
		case "$2" in
		lovelibc|libcurl|expat|openssl|pcre2|zlib|linux) exit 0 ;;
		*) echo "$2"; exit 1 ;;
		esac
		;;
	-Si)
		if [ $# -eq 1 ]; then
			cat <<'EOSI'
Name            : perl
Provides        : None

Name            : msgc
Provides        : None

Name            : libevent
Provides        : libevent-2.1.so=7-64

Name            : lovelibc
Provides        : libc.so=libc.so-64

Name            : libcurl
Provides        : None

Name            : expat
Provides        : None

Name            : openssl
Provides        : None

Name            : pcre2
Provides        : None

Name            : zlib
Provides        : None

Name            : linux
Provides        : None
EOSI
			exit 0
		fi
		case "$2" in
		perl|msgc|libevent|lovelibc|libcurl|expat|openssl|pcre2|zlib|linux) echo "Name : $2"; exit 0 ;;
		*) exit 1 ;;
		esac
		;;
	-S)
		printf 'REPOC_S %s\n' "$*" >> "$RE_LOG"
		exit 0
		;;
	-U)
		grep -q "AllowLicense = \*" "$conf" || { echo "missing AllowLicense" >&2; exit 1; }
		siglvl=$(awk -F= '/^[[:space:]]*LocalFileSigLevel[[:space:]]*=/{gsub(/^[[:space:]]+|[[:space:]]+$/,"",$2); print $2; exit}' "$conf")
		[ -n "$siglvl" ] || { echo "missing LocalFileSigLevel" >&2; exit 1; }
		shift
		files=""
		nc=0
		for a in "$@"; do
			case "$a" in
			--noconfirm) nc=1 ;;
			-*) ;;
			*)
				files="$files $a"
				if [ "$siglvl" = "Required" ]; then
					[ -f "${a}.sig" ] || { echo "missing signature for $a" >&2; exit 1; }
					grep -q "^VALID_SIG$" "${a}.sig" || { echo "invalid signature for $a" >&2; exit 1; }
				fi
				;;
			esac
		done
		printf 'REPOC_U SIG=%s%s\n' "$siglvl" "$files" >> "$RE_LOG"
		[ "$nc" -eq 1 ] && printf 'REPOC_U_NOCONFIRM\n' >> "$RE_LOG"
		exit 0
		;;
	*) shift ;;
	esac
done
exit 0
EOF

cat > "$RE_BIN/repoc-build" <<'EOF'
#!/bin/sh
conf=""
dir=""
mode="build"
while [ $# -gt 0 ]; do
	case "$1" in
	--config) conf=$2; shift 2 ;;
	-D) dir=$2; shift 2 ;;
	--printsrcinfo) mode="srcinfo"; shift ;;
	--packagelist) mode="pkglist"; shift ;;
	*) shift ;;
	esac
done
pkg=$(awk -F= '/^pkgname=/{print $2}' "$dir/PKGBUILD")
ver=$(awk -F= '/^pkgver=/{print $2}' "$dir/PKGBUILD")
rel=$(awk -F= '/^pkgrel=/{print $2}' "$dir/PKGBUILD")
desc=$(awk -F= '/^pkgdesc=/{gsub(/^'\''|'\''$/,"",$2); print $2}' "$dir/PKGBUILD")
lic=$(awk -F= '/^license=/{gsub(/^'\''|'\''$/,"",$2); print $2}' "$dir/PKGBUILD")
deps=$(awk -F= '/^depends=/{gsub(/^'\''|'\''$/,"",$2); print $2}' "$dir/PKGBUILD")
mdeps=$(awk -F= '/^makedepends=/{gsub(/^'\''|'\''$/,"",$2); print $2}' "$dir/PKGBUILD")
provs=$(awk -F= '/^provides=/{gsub(/^'\''|'\''$/,"",$2); print $2}' "$dir/PKGBUILD")
case "$mode" in
srcinfo)
	printf 'pkgbase = %s\n\tpkgdesc = %s\n\tpkgver = %s\n\tpkgrel = %s\n\tarch = x86_64\n\tlicense = %s\n' "$pkg" "$desc" "$ver" "$rel" "$lic"
	for d in $deps; do printf '\tdepends = %s\n' "$d"; done
	for m in $mdeps; do printf '\tmakedepends = %s\n' "$m"; done
	for p in $provs; do printf '\tprovides = %s\n' "$p"; done
	;;
pkglist)
	printf '%s-%s-%s-x86_64.pkg.tar.zst\n' "$pkg" "$ver" "$rel"
	;;
build)
	grep -q "Sandbox = current" "$conf" || { echo "missing Sandbox = current" >&2; exit 1; }
	grep -q "AllowLicense = \*" "$conf" || { echo "missing AllowLicense" >&2; exit 1; }
	pkgdest=$(awk -F= '/^PKGDEST/{gsub(/^[[:space:]]+/,"",$2); print $2}' "$conf")
	mkdir -p "$pkgdest"
	: > "$pkgdest/${pkg}-${ver}-${rel}-x86_64.pkg.tar.zst"
	printf 'BUILD %s\n' "$pkg" >> "$RE_LOG"
	;;
esac
EOF
chmod 0755 "$RE_BIN/repoc" "$RE_BIN/repoc-build"

export RE_LOG
: > "$RE_LOG"

PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_CACHE" -c "$RE_CONF" -u "file://$RE_REPO" --no-bin sync >/dev/null 2>&1
[ -f "$RE_CACHE/index.tsv" ] && pass "repoc-extra sync fetches index.tsv" || fail "repoc-extra sync fetches index.tsv"

re_list=$(PATH="$RE_BIN:$PATH" "$REPO_DIR/repoc-extra" -C "$RE_CACHE" -c "$RE_CONF" -u "file://$RE_REPO" --no-bin list)
assert_contains "$re_list" "git" "repoc-extra list shows git"
assert_contains "$re_list" "nvidia-open" "repoc-extra list shows nvidia-open"

re_search=$(PATH="$RE_BIN:$PATH" "$REPO_DIR/repoc-extra" -C "$RE_CACHE" -c "$RE_CONF" -u "file://$RE_REPO" --no-bin search NVIDIA)
assert_contains "$re_search" "nvidia-open" "repoc-extra search is case-insensitive"
assert_contains "$re_search" "nvidia-utils" "repoc-extra search finds nvidia-utils"
assert_not_contains "$re_search" "git" "repoc-extra search filters non-matches"

re_info=$(PATH="$RE_BIN:$PATH" "$REPO_DIR/repoc-extra" -C "$RE_CACHE" -c "$RE_CONF" -u "file://$RE_REPO" --no-bin info git)
assert_contains "$re_info" "Name            : git" "repoc-extra info prints package name"
assert_contains "$re_info" "Make Depends    : perl gmake" "repoc-extra info prints makedepends"

PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_CACHE" -c "$RE_CONF" -u "file://$RE_REPO" --no-bin install --noconfirm git >/dev/null 2>&1
re_log_git=$(cat "$RE_LOG")
assert_contains "$re_log_git" "REPOC_S -S --needed --noconfirm perl" "repoc-extra install --no-bin installs missing core makedepends"
assert_contains "$re_log_git" "BUILD gmake" "repoc-extra install --no-bin builds extra dep gmake"
assert_contains "$re_log_git" "BUILD git" "repoc-extra install --no-bin builds target git"
assert_contains "$re_log_git" "REPOC_U SIG=Never" "repoc-extra source install uses LocalFileSigLevel = Never"
_gmake_ln=$(grep -n "^BUILD gmake$" "$RE_LOG" | cut -d: -f1)
_git_ln=$(grep -n "^BUILD git$" "$RE_LOG" | cut -d: -f1)
[ -n "$_gmake_ln" ] && [ -n "$_git_ln" ] && [ "$_gmake_ln" -lt "$_git_ln" ] && \
	pass "repoc-extra builds gmake before git (topological order)" || \
	fail "repoc-extra builds gmake before git (topological order)"

: > "$RE_LOG"
PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_CACHE" -c "$RE_CONF" -u "file://$RE_REPO" --no-bin install --noconfirm nvidia >/dev/null 2>&1
[ -f "$RE_CACHE/extra/nvidia-open/nvidia-open.install" ] && \
	pass "repoc-extra fetches sibling .install scriptlet" || \
	fail "repoc-extra fetches sibling .install scriptlet"
_nopen_ln=$(grep -n "^BUILD nvidia-open$" "$RE_LOG" | cut -d: -f1)
_nmodp_ln=$(grep -n "^BUILD nvidia-modprobe$" "$RE_LOG" | cut -d: -f1)
_nutil_ln=$(grep -n "^BUILD nvidia-utils$" "$RE_LOG" | cut -d: -f1)
_nset_ln=$(grep -n "^BUILD nvidia-settings$" "$RE_LOG" | cut -d: -f1)
[ -n "$_nopen_ln" ] && [ -n "$_nmodp_ln" ] && [ -n "$_nutil_ln" ] && [ -n "$_nset_ln" ] && \
	[ "$_nopen_ln" -lt "$_nutil_ln" ] && [ "$_nmodp_ln" -lt "$_nutil_ln" ] && [ "$_nutil_ln" -lt "$_nset_ln" ] && \
	pass "repoc-extra expands nvidia meta-alias in topological order (including nvidia-modprobe)" || \
	fail "repoc-extra expands nvidia meta-alias in topological order (including nvidia-modprobe)"

: > "$RE_LOG"
re_bld=$(PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_CACHE" -c "$RE_CONF" -u "file://$RE_REPO" --no-bin build --noconfirm gmake)
assert_contains "$re_bld" "gmake-4.4.1-1-x86_64.pkg.tar.zst" "repoc-extra build outputs package path"
assert_not_contains "$(cat "$RE_LOG")" "REPOC_U" "repoc-extra build does not invoke repoc -U"

# ---- 8b. repoc-extra signed extra-bin fast-path, fallback, and recursive makedepends ----

RE_BIN_REPO="$TMP/re-extra-bin"
RE_BIN_CACHE="$TMP/re-bin-cache"
mkdir -p "$RE_BIN_REPO/packages/x86_64" \
	"$RE_REPO/perl-xml-parser" "$RE_REPO/intltool" "$RE_REPO/libxfce4ui" "$RE_REPO/thunar"

cat > "$RE_REPO/perl-xml-parser/PKGBUILD" <<'EOF'
pkgname=perl-xml-parser
pkgver=2.47
pkgrel=1
pkgdesc='XML parser for Perl'
url='https://metacpan.org/'
arch='x86_64'
license='GPL-1.0-or-later'
depends='lovelibc perl expat'
makedepends='gmake'
provides='perl-xml-virtual'
EOF

cat > "$RE_REPO/intltool/PKGBUILD" <<'EOF'
pkgname=intltool
pkgver=0.51.0
pkgrel=1
pkgdesc='Internationalization tools'
url='https://freedesktop.org/'
arch='any'
license='GPL-2.0-or-later'
depends='perl perl-xml-virtual'
makedepends='gmake'
EOF

cat > "$RE_REPO/libxfce4ui/PKGBUILD" <<'EOF'
pkgname=libxfce4ui
pkgver=4.20.2
pkgrel=2
pkgdesc='Xfce widgets'
url='https://xfce.org/'
arch='x86_64'
license='LGPL-2.0-or-later'
depends='lovelibc'
makedepends='gmake msgc intltool'
EOF

cat > "$RE_REPO/thunar/PKGBUILD" <<'EOF'
pkgname=thunar
pkgver=4.20.4
pkgrel=3
pkgdesc='Xfce file manager'
url='https://xfce.org/'
arch='x86_64'
license='GPL-2.0-or-later'
depends='lovelibc libxfce4ui'
makedepends='gmake msgc'
EOF

{
	printf 'perl-xml-parser\t2.47\t1\tGPL-1.0-or-later\tperl-xml-parser/PKGBUILD\t%s\n' "$(re_sha "$RE_REPO/perl-xml-parser/PKGBUILD")"
	printf 'intltool\t0.51.0\t1\tGPL-2.0-or-later\tintltool/PKGBUILD\t%s\n' "$(re_sha "$RE_REPO/intltool/PKGBUILD")"
	printf 'libxfce4ui\t4.20.2\t2\tLGPL-2.0-or-later\tlibxfce4ui/PKGBUILD\t%s\n' "$(re_sha "$RE_REPO/libxfce4ui/PKGBUILD")"
	printf 'thunar\t4.20.4\t3\tGPL-2.0-or-later\tthunar/PKGBUILD\t%s\n' "$(re_sha "$RE_REPO/thunar/PKGBUILD")"
} >> "$RE_REPO/index.tsv"

# Create signed mock binary packages in extra-bin for git (with libevent soname dep) and libxfce4ui.
printf 'FAKE_GIT_PKG' > "$RE_BIN_REPO/packages/x86_64/git-2.50.1-1-x86_64.pkg.tar.zst"
printf 'VALID_SIG\n' > "$RE_BIN_REPO/packages/x86_64/git-2.50.1-1-x86_64.pkg.tar.zst.sig"
printf 'FAKE_LIBXFCE4UI_PKG' > "$RE_BIN_REPO/packages/x86_64/libxfce4ui-4.20.2-2-x86_64.pkg.tar.zst"
printf 'VALID_SIG\n' > "$RE_BIN_REPO/packages/x86_64/libxfce4ui-4.20.2-2-x86_64.pkg.tar.zst.sig"
# Stale thunar version (4.20.4-2 vs index 4.20.4-3) to prove automatic fallback to source build!
printf 'STALE_THUNAR_PKG' > "$RE_BIN_REPO/packages/x86_64/thunar-4.20.4-2-x86_64.pkg.tar.zst"
printf 'VALID_SIG\n' > "$RE_BIN_REPO/packages/x86_64/thunar-4.20.4-2-x86_64.pkg.tar.zst.sig"

{
	printf 'pkgname\tpkgver\tpkgrel\tfilename\tsha256\tdepends\tprovides\n'
	printf 'git\t2.50.1\t1\tgit-2.50.1-1-x86_64.pkg.tar.zst\t%s\tlovelibc libcurl expat openssl pcre2 zlib libevent-2.1.so=7-64\t\n' \
		"$(re_sha "$RE_BIN_REPO/packages/x86_64/git-2.50.1-1-x86_64.pkg.tar.zst")"
	printf 'libxfce4ui\t4.20.2\t2\tlibxfce4ui-4.20.2-2-x86_64.pkg.tar.zst\t%s\tlovelibc\tlibxfce4ui-2.so=0-64\n' \
		"$(re_sha "$RE_BIN_REPO/packages/x86_64/libxfce4ui-4.20.2-2-x86_64.pkg.tar.zst")"
	printf 'thunar\t4.20.4\t2\tthunar-4.20.4-2-x86_64.pkg.tar.zst\t%s\tlovelibc libxfce4ui\t\n' \
		"$(re_sha "$RE_BIN_REPO/packages/x86_64/thunar-4.20.4-2-x86_64.pkg.tar.zst")"
} > "$RE_BIN_REPO/packages/x86_64/manifest.tsv"

# Sync fetches both index.tsv and extra-bin-manifest.tsv
PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_BIN_CACHE" -c "$RE_CONF" -u "file://$RE_REPO" --bin-url "file://$RE_BIN_REPO" sync >/dev/null 2>&1
[ -f "$RE_BIN_CACHE/extra-bin-manifest.tsv" ] && \
	pass "repoc-extra sync fetches extra-bin manifest.tsv" || \
	fail "repoc-extra sync fetches extra-bin manifest.tsv"

re_binfo=$(PATH="$RE_BIN:$PATH" "$REPO_DIR/repoc-extra" -C "$RE_BIN_CACHE" -c "$RE_CONF" -u "file://$RE_REPO" --bin-url "file://$RE_BIN_REPO" info git)
assert_contains "$re_binfo" "Prebuilt Binary : yes (git-2.50.1-1-x86_64.pkg.tar.zst)" "repoc-extra info reports prebuilt binary availability"

# 1) Signed extra-bin fast-path: downloads binary + sig, resolves core soname dep (libevent), skips makedepends (perl/gmake), enforces LocalFileSigLevel = Required
: > "$RE_LOG"
PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_BIN_CACHE" -c "$RE_CONF" -u "file://$RE_REPO" --bin-url "file://$RE_BIN_REPO" install --noconfirm git >/dev/null 2>&1
re_bin_log=$(cat "$RE_LOG")
assert_contains "$re_bin_log" "REPOC_S -S --needed --noconfirm libevent" "repoc-extra extra-bin resolves core soname dep libevent-2.1.so=7-64 -> libevent"
assert_contains "$re_bin_log" "REPOC_U SIG=Required $RE_BIN_CACHE/binpkg/git-2.50.1-1-x86_64.pkg.tar.zst" "repoc-extra extra-bin installs with LocalFileSigLevel = Required"
assert_not_contains "$re_bin_log" "BUILD" "repoc-extra extra-bin fast-path does not compile from source"
assert_not_contains "$re_bin_log" "perl" "repoc-extra extra-bin fast-path skips build-only makedepends"

# 2) Explicit --build / -B forces source compilation even when extra-bin has matching signed binary
: > "$RE_LOG"
PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_BIN_CACHE" -c "$RE_CONF" -u "file://$RE_REPO" --bin-url "file://$RE_BIN_REPO" install -B --noconfirm git >/dev/null 2>&1
re_b_log=$(cat "$RE_LOG")
assert_contains "$re_b_log" "BUILD gmake" "repoc-extra -B forces source build of makedepends"
assert_contains "$re_b_log" "BUILD git" "repoc-extra -B forces source build of target"
assert_not_contains "$re_b_log" "SIG=Required" "repoc-extra -B uses LocalFileSigLevel = Never for locally compiled packages"

# 3) Mixed install: stale thunar in manifest falls back to source build while matching libxfce4ui installs from extra-bin!
: > "$RE_LOG"
PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_BIN_CACHE" -c "$RE_CONF" -u "file://$RE_REPO" --bin-url "file://$RE_BIN_REPO" install --noconfirm thunar >/dev/null 2>&1
re_mix_log=$(cat "$RE_LOG")
assert_contains "$re_mix_log" "REPOC_U SIG=Required $RE_BIN_CACHE/binpkg/libxfce4ui-4.20.2-2-x86_64.pkg.tar.zst" "repoc-extra mixed install uses signed extra-bin for matching dep libxfce4ui"
assert_contains "$re_mix_log" "BUILD gmake" "repoc-extra mixed install builds source makedepend gmake for fallback target"
assert_contains "$re_mix_log" "BUILD thunar" "repoc-extra mixed install falls back to source build for version-mismatched thunar"
assert_contains "$re_mix_log" "REPOC_U SIG=Never $RE_BIN_CACHE/pkg/thunar-4.20.4-3-x86_64.pkg.tar.zst" "repoc-extra mixed install uses LocalFileSigLevel = Never for compiled thunar"

# 4) Recursive makedepends + virtual provides topo sort under --build:
# thunar -> depends libxfce4ui -> makedepends intltool -> depends perl-xml-virtual (provided by perl-xml-parser) -> makedepends gmake
# Register perl-xml-virtual in manifest provides so virtual resolution works across the full chain.
printf 'perl-xml-parser\t2.47\t1\tperl-xml-parser-2.47-1-x86_64.pkg.tar.zst\t0000\tlovelibc perl expat\tperl-xml-virtual\n' >> "$RE_BIN_CACHE/extra-bin-manifest.tsv"
: > "$RE_LOG"
PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_BIN_CACHE" -c "$RE_CONF" -u "file://$RE_REPO" install --build --noconfirm thunar >/dev/null 2>&1
re_rec_log=$(cat "$RE_LOG")
assert_contains "$re_rec_log" "msgc" "repoc-extra recursive --build pulls core makedep msgc"
_l_gmake=$(grep -n "^BUILD gmake$" "$RE_LOG" | cut -d: -f1)
_l_pxml=$(grep -n "^BUILD perl-xml-parser$" "$RE_LOG" | cut -d: -f1)
_l_intl=$(grep -n "^BUILD intltool$" "$RE_LOG" | cut -d: -f1)
_l_xui=$(grep -n "^BUILD libxfce4ui$" "$RE_LOG" | cut -d: -f1)
_l_thu=$(grep -n "^BUILD thunar$" "$RE_LOG" | cut -d: -f1)
[ -n "$_l_gmake" ] && [ -n "$_l_pxml" ] && [ -n "$_l_intl" ] && [ -n "$_l_xui" ] && [ -n "$_l_thu" ] && \
	[ "$_l_gmake" -lt "$_l_pxml" ] && [ "$_l_pxml" -lt "$_l_intl" ] && [ "$_l_intl" -lt "$_l_xui" ] && [ "$_l_xui" -lt "$_l_thu" ] && \
	pass "repoc-extra --build recursively resolves makedepends + virtual provides in exact topological order" || \
	fail "repoc-extra --build recursively resolves makedepends + virtual provides in exact topological order"

# 5) Bad signature in extra-bin MUST fail hard (never downgrade to unsigned or source build)
rm -f "$RE_BIN_CACHE/binpkg/git-2.50.1-1-x86_64.pkg.tar.zst"*
printf 'BAD_SIG\n' > "$RE_BIN_REPO/packages/x86_64/git-2.50.1-1-x86_64.pkg.tar.zst.sig"
if PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_BIN_CACHE" -c "$RE_CONF" -u "file://$RE_REPO" --bin-url "file://$RE_BIN_REPO" install --noconfirm git >/dev/null 2>&1; then
	fail "repoc-extra rejects extra-bin package with invalid signature"
else
	pass "repoc-extra rejects extra-bin package with invalid signature"
fi

# 6) Tampered SHA-256 in extra-bin MUST fail hard
printf 'VALID_SIG\n' > "$RE_BIN_REPO/packages/x86_64/git-2.50.1-1-x86_64.pkg.tar.zst.sig"
printf 'TAMPERED_GIT_PKG' > "$RE_BIN_REPO/packages/x86_64/git-2.50.1-1-x86_64.pkg.tar.zst"
rm -f "$RE_BIN_CACHE/binpkg/git-2.50.1-1-x86_64.pkg.tar.zst"*
if PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_BIN_CACHE" -c "$RE_CONF" -u "file://$RE_REPO" --bin-url "file://$RE_BIN_REPO" install --noconfirm git >/dev/null 2>&1; then
	fail "repoc-extra rejects extra-bin package with SHA-256 mismatch"
else
	pass "repoc-extra rejects extra-bin package with SHA-256 mismatch"
fi

# 7) extra.db fallback when manifest.tsv is absent
RE_DB_REPO="$TMP/re-db-bin"
RE_DB_CACHE="$TMP/re-db-cache"
mkdir -p "$RE_DB_REPO/packages/x86_64" "$TMP/dbbuild/git-2.50.1-1"
printf 'FAKE_GIT_DB_PKG' > "$RE_DB_REPO/packages/x86_64/git-2.50.1-1-x86_64.pkg.tar.zst"
printf 'VALID_SIG\n' > "$RE_DB_REPO/packages/x86_64/git-2.50.1-1-x86_64.pkg.tar.zst.sig"
cat > "$TMP/dbbuild/git-2.50.1-1/desc" <<EOF
%FILENAME%
git-2.50.1-1-x86_64.pkg.tar.zst

%NAME%
git

%VERSION%
2.50.1-1

%SHA256SUM%
$(re_sha "$RE_DB_REPO/packages/x86_64/git-2.50.1-1-x86_64.pkg.tar.zst")

%DEPENDS%
lovelibc
libcurl
EOF
tar -cf "$RE_DB_REPO/packages/x86_64/extra.db" -C "$TMP/dbbuild" git-2.50.1-1/desc
: > "$RE_LOG"
PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_DB_CACHE" -c "$RE_CONF" -u "file://$RE_REPO" --bin-url "file://$RE_DB_REPO" install --noconfirm git >/dev/null 2>&1
assert_contains "$(cat "$RE_LOG")" "REPOC_U SIG=Required $RE_DB_CACHE/binpkg/git-2.50.1-1-x86_64.pkg.tar.zst" "repoc-extra falls back to extra.db when manifest.tsv is absent"

rm -rf "$RE_CACHE/extra/gmake"
printf '# tampered\n' >> "$RE_REPO/gmake/PKGBUILD"
if PATH="$RE_BIN:$PATH" "$REPO_DIR/repoc-extra" -C "$RE_CACHE" -c "$RE_CONF" -u "file://$RE_REPO" --no-bin info gmake >/dev/null 2>&1; then
	fail "repoc-extra rejects PKGBUILD with SHA-256 mismatch"
else
	pass "repoc-extra rejects PKGBUILD with SHA-256 mismatch"
fi

# ---- 8c. repoc-extra 3-tier URL conventions (GitLab /-/raw/main + Hugging Face /resolve/main + flat fallback) ----

re_help=$("$REPO_DIR/repoc-extra" --help)
assert_contains "$re_help" "https://gitlab.com/curvelinux/extra" "repoc-extra --help shows GitLab default recipe URL"
assert_contains "$re_help" "https://huggingface.co/datasets/curvelinux/extra-bin" "repoc-extra --help shows Hugging Face default binary URL"

RE_GL_LOCAL="$TMP/re-gl-local"
RE_HF_LOCAL="$TMP/re-hf-local"
RE_FLAT_SRV="$TMP/re-flat-srv"
mkdir -p "$RE_GL_LOCAL/-/raw/main/gmake" "$RE_GL_LOCAL/-/raw/main/git" \
	"$RE_HF_LOCAL/resolve/main/packages/x86_64" \
	"$RE_FLAT_SRV/gmake"

cat > "$RE_GL_LOCAL/-/raw/main/gmake/PKGBUILD" <<'EOF'
pkgname=gmake
pkgver=4.4.1
pkgrel=1
pkgdesc='GNU Make'
url='https://www.gnu.org/software/make/'
arch='x86_64'
license='GPL-3.0-or-later'
depends='lovelibc'
EOF

cat > "$RE_GL_LOCAL/-/raw/main/git/PKGBUILD" <<'EOF'
pkgname=git
pkgver=2.50.1
pkgrel=1
pkgdesc='Fast distributed version control system'
url='https://git-scm.com/'
arch='x86_64'
license='GPL-2.0-only'
depends='lovelibc libcurl expat openssl pcre2 zlib'
makedepends='perl gmake'
EOF

{
	printf 'pkgbase\tpkgver\tpkgrel\tlicense\tpath\tpkgbuild_sha256\n'
	printf 'git\t2.50.1\t1\tGPL-2.0-only\tgit/PKGBUILD\t%s\n' "$(re_sha "$RE_GL_LOCAL/-/raw/main/git/PKGBUILD")"
	printf 'gmake\t4.4.1\t1\tGPL-3.0-or-later\tgmake/PKGBUILD\t%s\n' "$(re_sha "$RE_GL_LOCAL/-/raw/main/gmake/PKGBUILD")"
} > "$RE_GL_LOCAL/-/raw/main/index.tsv"

cp "$RE_GL_LOCAL/-/raw/main/gmake/PKGBUILD" "$RE_FLAT_SRV/gmake/PKGBUILD"
cp "$RE_GL_LOCAL/-/raw/main/index.tsv" "$RE_FLAT_SRV/index.tsv"

printf 'CLEAN_GIT_HF_PKG' > "$RE_HF_LOCAL/resolve/main/packages/x86_64/git-2.50.1-1-x86_64.pkg.tar.zst"
printf 'VALID_SIG\n' > "$RE_HF_LOCAL/resolve/main/packages/x86_64/git-2.50.1-1-x86_64.pkg.tar.zst.sig"
{
	printf 'pkgname\tpkgver\tpkgrel\tfilename\tsha256\tdepends\tprovides\n'
	printf 'git\t2.50.1\t1\tgit-2.50.1-1-x86_64.pkg.tar.zst\t%s\tlovelibc libcurl expat openssl pcre2 zlib\t\n' \
		"$(re_sha "$RE_HF_LOCAL/resolve/main/packages/x86_64/git-2.50.1-1-x86_64.pkg.tar.zst")"
} > "$RE_HF_LOCAL/resolve/main/packages/x86_64/manifest.tsv"

# Local path & file:// support for GitLab /-/raw/main and HF /resolve/main layouts
RE_LOC_CACHE="$TMP/re-loc-cache"
PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_LOC_CACHE" -c "$RE_CONF" -u "file://$RE_GL_LOCAL" --bin-url "$RE_HF_LOCAL" sync >/dev/null 2>&1
[ -f "$RE_LOC_CACHE/index.tsv" ] && [ -f "$RE_LOC_CACHE/extra-bin-manifest.tsv" ] && \
	pass "repoc-extra local file:// and /* paths resolve /-/raw/main and /resolve/main" || \
	fail "repoc-extra local file:// and /* paths resolve /-/raw/main and /resolve/main"

# Mock curl to prove exact HTTPS URL conventions for GitLab, Hugging Face, pre-qualified, and flat mirrors
RE_CURL_LOG="$TMP/re-curl.log"
export RE_CURL_LOG RE_GL_LOCAL RE_HF_LOCAL RE_FLAT_SRV
cat > "$RE_BIN/curl" <<'EOF'
#!/bin/sh
dest=""
url=""
while [ $# -gt 0 ]; do
	case "$1" in
	-o) dest=$2; shift 2 ;;
	--retry|--connect-timeout) shift 2 ;;
	-*) shift ;;
	*) url=$1; shift ;;
	esac
done
printf '%s\n' "$url" >> "$RE_CURL_LOG"
case "$url" in
https://gitlab.com/curvelinux/extra/-/raw/main/*)
	rel=${url#https://gitlab.com/curvelinux/extra/-/raw/main/}
	[ -f "$RE_GL_LOCAL/-/raw/main/$rel" ] || exit 22
	cp "$RE_GL_LOCAL/-/raw/main/$rel" "$dest"
	;;
https://huggingface.co/datasets/curvelinux/extra-bin/resolve/main/*)
	rel=${url#https://huggingface.co/datasets/curvelinux/extra-bin/resolve/main/}
	[ -f "$RE_HF_LOCAL/resolve/main/$rel" ] || exit 22
	cp "$RE_HF_LOCAL/resolve/main/$rel" "$dest"
	;;
https://mirror.example.invalid/curve-extra/-/raw/main/*)
	exit 22
	;;
https://mirror.example.invalid/curve-extra/*)
	rel=${url#https://mirror.example.invalid/curve-extra/}
	[ -f "$RE_FLAT_SRV/$rel" ] || exit 22
	cp "$RE_FLAT_SRV/$rel" "$dest"
	;;
*)
	exit 22
	;;
esac
EOF
chmod 0755 "$RE_BIN/curl"

# Default URLs (unset env overrides): GitLab recipes + Hugging Face binaries
RE_HTTPS_CACHE="$TMP/re-https-cache"
: > "$RE_CURL_LOG"
: > "$RE_LOG"
env -u REPOC_EXTRA_URL -u REPOC_EXTRA_BIN_URL PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_HTTPS_CACHE" -c "$RE_CONF" sync >/dev/null 2>&1
re_cl=$(cat "$RE_CURL_LOG")
assert_contains "$re_cl" "https://gitlab.com/curvelinux/extra/-/raw/main/index.tsv" "repoc-extra default sync fetches GitLab /-/raw/main/index.tsv"
assert_contains "$re_cl" "https://huggingface.co/datasets/curvelinux/extra-bin/resolve/main/packages/x86_64/manifest.tsv" "repoc-extra default sync fetches Hugging Face /resolve/main/packages/x86_64/manifest.tsv"

# Signed binary install over HTTPS from Hugging Face
: > "$RE_CURL_LOG"
: > "$RE_LOG"
env -u REPOC_EXTRA_URL -u REPOC_EXTRA_BIN_URL PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_HTTPS_CACHE" -c "$RE_CONF" install --noconfirm git >/dev/null 2>&1
re_cl_bin=$(cat "$RE_CURL_LOG")
assert_contains "$re_cl_bin" "https://huggingface.co/datasets/curvelinux/extra-bin/resolve/main/packages/x86_64/git-2.50.1-1-x86_64.pkg.tar.zst" "repoc-extra HTTPS binary install fetches HF package via /resolve/main/"
assert_contains "$re_cl_bin" "https://huggingface.co/datasets/curvelinux/extra-bin/resolve/main/packages/x86_64/git-2.50.1-1-x86_64.pkg.tar.zst.sig" "repoc-extra HTTPS binary install fetches HF .sig via /resolve/main/"
assert_contains "$(cat "$RE_LOG")" "REPOC_U SIG=Required $RE_HTTPS_CACHE/binpkg/git-2.50.1-1-x86_64.pkg.tar.zst" "repoc-extra HTTPS binary install verifies signature"

# Source build over HTTPS from GitLab using --from-source
: > "$RE_CURL_LOG"
: > "$RE_LOG"
env -u REPOC_EXTRA_URL -u REPOC_EXTRA_BIN_URL PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_HTTPS_CACHE" -c "$RE_CONF" install --from-source --noconfirm gmake >/dev/null 2>&1
re_cl_src=$(cat "$RE_CURL_LOG")
assert_contains "$re_cl_src" "https://gitlab.com/curvelinux/extra/-/raw/main/gmake/PKGBUILD" "repoc-extra HTTPS --from-source fetches GitLab PKGBUILD via /-/raw/main/"
assert_contains "$(cat "$RE_LOG")" "BUILD gmake" "repoc-extra HTTPS --from-source compiles gmake"

# Pre-qualified /-/raw/main and /resolve/main URLs must not double-append raw prefixes
RE_PREQ_CACHE="$TMP/re-preq-cache"
: > "$RE_CURL_LOG"
PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_PREQ_CACHE" -c "$RE_CONF" \
	-u "https://gitlab.com/curvelinux/extra/-/raw/main" \
	--bin-url "https://huggingface.co/datasets/curvelinux/extra-bin/resolve/main" sync >/dev/null 2>&1
re_cl_preq=$(cat "$RE_CURL_LOG")
assert_contains "$re_cl_preq" "https://gitlab.com/curvelinux/extra/-/raw/main/index.tsv" "repoc-extra pre-qualified GitLab raw URL works without duplication"
assert_contains "$re_cl_preq" "https://huggingface.co/datasets/curvelinux/extra-bin/resolve/main/packages/x86_64/manifest.tsv" "repoc-extra pre-qualified HF resolve URL works without duplication"
assert_not_contains "$re_cl_preq" "/-/raw/main/-/raw/main" "repoc-extra does not double-append /-/raw/main"
assert_not_contains "$re_cl_preq" "/resolve/main/resolve/main" "repoc-extra does not double-append /resolve/main"

# Flat HTTP mirror fallback when /-/raw/main/ returns 404
RE_FLAT_CACHE="$TMP/re-flat-cache"
: > "$RE_CURL_LOG"
PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_FLAT_CACHE" -c "$RE_CONF" \
	-u "https://mirror.example.invalid/curve-extra" --no-bin sync >/dev/null 2>&1
re_cl_flat=$(cat "$RE_CURL_LOG")
assert_contains "$re_cl_flat" "https://mirror.example.invalid/curve-extra/-/raw/main/index.tsv" "repoc-extra tries GitLab raw path first for non-HF HTTPS mirror"
assert_contains "$re_cl_flat" "https://mirror.example.invalid/curve-extra/index.tsv" "repoc-extra falls back to flat HTTP mirror path on 404"
[ -f "$RE_FLAT_CACHE/index.tsv" ] && pass "repoc-extra flat HTTP mirror sync succeeded" || fail "repoc-extra flat HTTP mirror sync succeeded"

# ---- 8d. repoc-extra upfront confirmation before download regression tests ----

# Ensure manifest includes a core dep (libevent-2.1.so=7-64 -> libevent) on git so both repoc -S and repoc -U are exercised.
RE_CFM_CACHE="$TMP/re-cfm-cache"
mkdir -p "$RE_CFM_CACHE"
cp "$RE_HTTPS_CACHE/index.tsv" "$RE_CFM_CACHE/index.tsv"
{
	printf 'pkgname\tpkgver\tpkgrel\tfilename\tsha256\tdepends\tprovides\n'
	printf 'git\t2.50.1\t1\tgit-2.50.1-1-x86_64.pkg.tar.zst\t%s\tlovelibc libcurl expat openssl pcre2 zlib libevent-2.1.so=7-64\t\n' \
		"$(re_sha "$RE_HF_LOCAL/resolve/main/packages/x86_64/git-2.50.1-1-x86_64.pkg.tar.zst")"
} > "$RE_CFM_CACHE/extra-bin-manifest.tsv"
printf 'https://huggingface.co/datasets/curvelinux/extra-bin\n' > "$RE_CFM_CACHE/extra-bin-manifest.url"

# 1) Declining ('n') exits non-zero AND performs ZERO downloads and ZERO repoc -S / -U calls
: > "$RE_CURL_LOG"
: > "$RE_LOG"
set +e
re_decl_out=$(printf 'n\n' | env -u REPOC_EXTRA_URL -u REPOC_EXTRA_BIN_URL PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_CFM_CACHE" -c "$RE_CONF" install git 2>&1)
re_decl_rc=$?
set -e
[ "$re_decl_rc" -ne 0 ] && pass "repoc-extra install exits non-zero when user declines ('n')" || fail "repoc-extra install exits non-zero when user declines ('n')"
assert_contains "$re_decl_out" "Core packages (1): libevent" "repoc-extra prints core package summary before prompting"
assert_contains "$re_decl_out" "Prebuilt extra-bin packages (1): git-2.50.1-1" "repoc-extra prints extra-bin summary before prompting"
assert_contains "$re_decl_out" ":: Proceed with installation? [Y/n] " "repoc-extra prints upfront installation confirmation prompt"
assert_contains "$re_decl_out" "transaction cancelled" "repoc-extra reports cancelled transaction on 'n'"
[ ! -s "$RE_CURL_LOG" ] && pass "repoc-extra decline ('n') performs ZERO binary downloads" || fail "repoc-extra decline ('n') performs ZERO binary downloads (got: $(cat "$RE_CURL_LOG"))"
[ ! -s "$RE_LOG" ] && pass "repoc-extra decline ('n') performs ZERO repoc -S / -U calls" || fail "repoc-extra decline ('n') performs ZERO repoc -S / -U calls (got: $(cat "$RE_LOG"))"
[ ! -e "$RE_CFM_CACHE/binpkg/git-2.50.1-1-x86_64.pkg.tar.zst" ] && pass "repoc-extra decline ('n') leaves binpkg cache untouched" || fail "repoc-extra decline ('n') leaves binpkg cache untouched"

# 2) EOF on stdin exits non-zero with ZERO downloads and ZERO repoc calls
: > "$RE_CURL_LOG"
: > "$RE_LOG"
set +e
re_eof_out=$(env -u REPOC_EXTRA_URL -u REPOC_EXTRA_BIN_URL PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_CFM_CACHE" -c "$RE_CONF" install git </dev/null 2>&1)
re_eof_rc=$?
set -e
[ "$re_eof_rc" -ne 0 ] && pass "repoc-extra install exits non-zero on EOF" || fail "repoc-extra install exits non-zero on EOF"
[ ! -s "$RE_CURL_LOG" ] && [ ! -s "$RE_LOG" ] && pass "repoc-extra EOF performs ZERO downloads and ZERO repoc calls" || fail "repoc-extra EOF performs ZERO downloads and ZERO repoc calls"

# 3) Accepting ('y') prompts ONCE before downloading, downloads packages, and invokes repoc -S/-U with --noconfirm
: > "$RE_CURL_LOG"
: > "$RE_LOG"
re_yes_out=$(printf 'y\n' | env -u REPOC_EXTRA_URL -u REPOC_EXTRA_BIN_URL PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_CFM_CACHE" -c "$RE_CONF" install git 2>&1)
assert_contains "$re_yes_out" ":: Proceed with installation? [Y/n] " "repoc-extra accept ('y') prompts upfront"
_p_cnt=$(printf '%s\n' "$re_yes_out" | grep -c ":: Proceed with installation?")
[ "$_p_cnt" -eq 1 ] && pass "repoc-extra accept ('y') prompts exactly ONCE" || fail "repoc-extra accept ('y') prompts exactly ONCE (got $_p_cnt)"
assert_contains "$(cat "$RE_CURL_LOG")" "git-2.50.1-1-x86_64.pkg.tar.zst" "repoc-extra accept ('y') downloads binary after confirmation"
assert_contains "$(cat "$RE_LOG")" "REPOC_S -S --needed --noconfirm libevent" "repoc-extra accept ('y') passes --noconfirm to repoc -S"
assert_contains "$(cat "$RE_LOG")" "REPOC_U SIG=Required $RE_CFM_CACHE/binpkg/git-2.50.1-1-x86_64.pkg.tar.zst" "repoc-extra accept ('y') installs binary via repoc -U"
assert_contains "$(cat "$RE_LOG")" "REPOC_U_NOCONFIRM" "repoc-extra accept ('y') passes --noconfirm to repoc -U"

# 4) Accepting with empty Enter (default Y) proceeds and invokes repoc -U --noconfirm
rm -f "$RE_CFM_CACHE/binpkg/git-2.50.1-1-x86_64.pkg.tar.zst"*
: > "$RE_CURL_LOG"
: > "$RE_LOG"
re_ent_out=$(printf '\n' | env -u REPOC_EXTRA_URL -u REPOC_EXTRA_BIN_URL PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_CFM_CACHE" -c "$RE_CONF" install git 2>&1)
assert_contains "$re_ent_out" ":: Proceed with installation? [Y/n] " "repoc-extra default Enter prompts upfront"
assert_contains "$(cat "$RE_CURL_LOG")" "git-2.50.1-1-x86_64.pkg.tar.zst" "repoc-extra default Enter downloads binary"
assert_contains "$(cat "$RE_LOG")" "REPOC_U_NOCONFIRM" "repoc-extra default Enter invokes repoc -U --noconfirm"

# 5) Passing -y / --noconfirm skips the prompt completely
rm -f "$RE_CFM_CACHE/binpkg/git-2.50.1-1-x86_64.pkg.tar.zst"*
: > "$RE_CURL_LOG"
: > "$RE_LOG"
re_nc_out=$(env -u REPOC_EXTRA_URL -u REPOC_EXTRA_BIN_URL PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_CFM_CACHE" -c "$RE_CONF" install -y git </dev/null 2>&1)
assert_not_contains "$re_nc_out" ":: Proceed with installation?" "repoc-extra -y skips confirmation prompt"
assert_contains "$(cat "$RE_CURL_LOG")" "git-2.50.1-1-x86_64.pkg.tar.zst" "repoc-extra -y downloads binary without prompting"
assert_contains "$(cat "$RE_LOG")" "REPOC_U_NOCONFIRM" "repoc-extra -y invokes repoc -U --noconfirm"

# 6) build command prompts with ':: Proceed with build? [Y/n] ' and cancels cleanly on 'n'
: > "$RE_LOG"
set +e
re_bdecl_out=$(printf 'n\n' | env -u REPOC_EXTRA_URL -u REPOC_EXTRA_BIN_URL PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_CFM_CACHE" -c "$RE_CONF" build gmake 2>&1)
re_bdecl_rc=$?
set -e
[ "$re_bdecl_rc" -ne 0 ] && pass "repoc-extra build exits non-zero when user declines ('n')" || fail "repoc-extra build exits non-zero when user declines ('n')"
assert_contains "$re_bdecl_out" "Source recipes to build (1): gmake-4.4.1-1" "repoc-extra build prints source summary before prompting"
assert_contains "$re_bdecl_out" ":: Proceed with build? [Y/n] " "repoc-extra build prompts with build message"
[ ! -s "$RE_LOG" ] && pass "repoc-extra build decline ('n') performs ZERO build/repoc calls" || fail "repoc-extra build decline ('n') performs ZERO build/repoc calls"

# --- repoc-extra package groups tests ---
RE_GRP_CACHE="$TMP/re-grp-cache"
RE_GRP_GL="$TMP/re-grp-gl"
RE_GRP_HF="$TMP/re-grp-hf"
mkdir -p "$RE_GRP_CACHE" "$RE_GRP_GL/-/raw/main" "$RE_GRP_HF/resolve/main/packages/x86_64"

# Create dummy binpkgs for install expansion test
printf 'fake-alpha' > "$RE_GRP_HF/resolve/main/packages/x86_64/alpha-1.0-1-x86_64.pkg.tar.zst"
printf 'VALID_SIG\n' > "$RE_GRP_HF/resolve/main/packages/x86_64/alpha-1.0-1-x86_64.pkg.tar.zst.sig"
printf 'fake-beta' > "$RE_GRP_HF/resolve/main/packages/x86_64/beta-2.0-1-x86_64.pkg.tar.zst"
printf 'VALID_SIG\n' > "$RE_GRP_HF/resolve/main/packages/x86_64/beta-2.0-1-x86_64.pkg.tar.zst.sig"
_alpha_sha=$(re_sha "$RE_GRP_HF/resolve/main/packages/x86_64/alpha-1.0-1-x86_64.pkg.tar.zst")
_beta_sha=$(re_sha "$RE_GRP_HF/resolve/main/packages/x86_64/beta-2.0-1-x86_64.pkg.tar.zst")

# Build a small extra.db with %GROUPS% for extra.db-first and fallback testing
RE_GRP_DBWORK="$TMP/re-grp-dbwork"
mkdir -p "$RE_GRP_DBWORK/alpha-1.0-1" "$RE_GRP_DBWORK/beta-2.0-1" "$RE_GRP_DBWORK/solo-1.0-1" "$RE_GRP_DBWORK/tools-0.1-1"
printf '%%FILENAME%%\nalpha-1.0-1-x86_64.pkg.tar.zst\n\n%%NAME%%\nalpha\n\n%%VERSION%%\n1.0-1\n\n%%SHA256SUM%%\n%s\n\n%%GROUPS%%\ndesktop\ntools\n\n%%DEPENDS%%\nlovelibc\n' "$_alpha_sha" > "$RE_GRP_DBWORK/alpha-1.0-1/desc"
printf '%%FILENAME%%\nbeta-2.0-1-x86_64.pkg.tar.zst\n\n%%NAME%%\nbeta\n\n%%VERSION%%\n2.0-1\n\n%%SHA256SUM%%\n%s\n\n%%GROUPS%%\ndesktop\n\n%%DEPENDS%%\nlovelibc\n' "$_beta_sha" > "$RE_GRP_DBWORK/beta-2.0-1/desc"
printf '%%FILENAME%%\nsolo-1.0-1-x86_64.pkg.tar.zst\n\n%%NAME%%\nsolo\n\n%%VERSION%%\n1.0-1\n\n%%SHA256SUM%%\n%s\n\n%%GROUPS%%\ntools\n\n%%DEPENDS%%\nlovelibc\n' "$_beta_sha" > "$RE_GRP_DBWORK/solo-1.0-1/desc"
printf '%%FILENAME%%\nalpha-1.0-1-x86_64.pkg.tar.zst\n\n%%NAME%%\ntools\n\n%%VERSION%%\n0.1-1\n\n%%SHA256SUM%%\n%s\n\n%%DEPENDS%%\nlovelibc\n' "$_alpha_sha" > "$RE_GRP_DBWORK/tools-0.1-1/desc"
tar -cf "$RE_GRP_HF/resolve/main/packages/x86_64/extra.db" -C "$RE_GRP_DBWORK" alpha-1.0-1 beta-2.0-1 solo-1.0-1 tools-0.1-1

# 1) 7-column index.tsv with groups column
{
	printf 'pkgbase\tpkgver\tpkgrel\tlicense\tpath\tpkgbuild_sha256\tgroups\n'
	printf 'alpha\t1.0\t1\tMIT\talpha/PKGBUILD\t0000\tdesktop tools\n'
	printf 'beta\t2.0\t1\tMIT\tbeta/PKGBUILD\t0000\tdesktop\n'
	printf 'solo\t1.0\t1\tMIT\tsolo/PKGBUILD\t0000\ttools\n'
	printf 'tools\t0.1\t1\tMIT\ttools/PKGBUILD\t0000\t\n'
} > "$RE_GRP_GL/-/raw/main/index.tsv"
{
	printf 'pkgname\tpkgver\tpkgrel\tfilename\tsha256\tdepends\tprovides\tgroups\n'
	printf 'alpha\t1.0\t1\talpha-1.0-1-x86_64.pkg.tar.zst\t%s\tlovelibc\t\tdesktop tools\n' "$_alpha_sha"
	printf 'beta\t2.0\t1\tbeta-2.0-1-x86_64.pkg.tar.zst\t%s\tlovelibc\t\tdesktop\n' "$_beta_sha"
	printf 'solo\t1.0\t1\tsolo-1.0-1-x86_64.pkg.tar.zst\t%s\tlovelibc\t\ttools\n' "$_beta_sha"
	printf 'tools\t0.1\t1\talpha-1.0-1-x86_64.pkg.tar.zst\t%s\tlovelibc\t\t\n' "$_alpha_sha"
} > "$RE_GRP_HF/resolve/main/packages/x86_64/manifest.tsv"

# Sync with 7-col index.tsv + 8-col manifest.tsv
env PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_GRP_CACHE" -c "$RE_CONF" -u "file://$RE_GRP_GL" --bin-url "file://$RE_GRP_HF" sync >/dev/null 2>&1
re_gl_all=$(env PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_GRP_CACHE" -c "$RE_CONF" groups 2>&1)
assert_contains "$re_gl_all" "desktop" "repoc-extra groups lists desktop"
assert_contains "$re_gl_all" "tools" "repoc-extra groups lists tools"
assert_contains "$(printf '%s\n' "$re_gl_all" | awk '$1 == "desktop" { print $2 }')" "2" "repoc-extra groups reports count 2 for desktop"
assert_contains "$(printf '%s\n' "$re_gl_all" | awk '$1 == "tools" { print $2 }')" "2" "repoc-extra groups reports count 2 for tools"

# -Sg alias lists members of a specific group
re_sg_desk=$(env PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_GRP_CACHE" -c "$RE_CONF" -Sg desktop 2>&1)
assert_contains "$re_sg_desk" "desktop alpha" "repoc-extra -Sg desktop includes alpha"
assert_contains "$re_sg_desk" "desktop beta" "repoc-extra -Sg desktop includes beta"

# Missing group returns non-zero
set +e
re_sg_miss=$(env PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_GRP_CACHE" -c "$RE_CONF" groups nonexistent 2>&1)
re_sg_miss_rc=$?
set -e
[ "$re_sg_miss_rc" -ne 0 ] && pass "repoc-extra groups nonexistent exits non-zero" || fail "repoc-extra groups nonexistent exits non-zero"

# Group expansion in install shows unified plan and prompts ONCE before downloading
: > "$RE_LOG"
set +e
re_ginst_decl=$(printf 'n\n' | env PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_GRP_CACHE" -c "$RE_CONF" -u "file://$RE_GRP_GL" --bin-url "file://$RE_GRP_HF" install desktop 2>&1)
re_ginst_decl_rc=$?
set -e
[ "$re_ginst_decl_rc" -ne 0 ] && pass "repoc-extra install group exits non-zero when declined" || fail "repoc-extra install group exits non-zero when declined"
assert_contains "$re_ginst_decl" "expanding group 'desktop' to 2 package(s): alpha beta" "repoc-extra install expands group desktop"
assert_contains "$re_ginst_decl" "Prebuilt extra-bin packages (2): alpha-1.0-1 beta-2.0-1" "repoc-extra install group prints unified plan"
[ ! -s "$RE_LOG" ] && pass "repoc-extra install group decline performs ZERO repoc calls" || fail "repoc-extra install group decline performs ZERO repoc calls"

: > "$RE_LOG"
re_ginst_yes=$(printf 'y\n' | env PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_GRP_CACHE" -c "$RE_CONF" -u "file://$RE_GRP_GL" --bin-url "file://$RE_GRP_HF" install desktop 2>&1)
_gp_cnt=$(printf '%s\n' "$re_ginst_yes" | grep -c ":: Proceed with installation?")
[ "$_gp_cnt" -eq 1 ] && pass "repoc-extra install group prompts exactly ONCE" || fail "repoc-extra install group prompts exactly ONCE (got $_gp_cnt)"
assert_contains "$(cat "$RE_LOG")" "alpha-1.0-1-x86_64.pkg.tar.zst" "repoc-extra install group installs alpha"
assert_contains "$(cat "$RE_LOG")" "beta-2.0-1-x86_64.pkg.tar.zst" "repoc-extra install group installs beta"

# Exact package name takes precedence over group name (matching repoc resolve.c)
: > "$RE_LOG"
re_exact=$(printf 'n\n' | env PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_GRP_CACHE" -c "$RE_CONF" -u "file://$RE_GRP_GL" --bin-url "file://$RE_GRP_HF" install tools 2>&1 || true)
assert_not_contains "$re_exact" "expanding group 'tools'" "repoc-extra prefers exact pkgname 'tools' over group 'tools'"
assert_contains "$re_exact" "Prebuilt extra-bin packages (1): tools-0.1-1" "repoc-extra resolves exact pkgname 'tools'"

# 2) Backwards compatibility: 6-column index.tsv + extra.db %GROUPS% fallback (no manifest.tsv)
RE_GRP2_CACHE="$TMP/re-grp2-cache"
RE_GRP2_GL="$TMP/re-grp2-gl"
RE_GRP2_HF="$TMP/re-grp2-hf"
mkdir -p "$RE_GRP2_CACHE" "$RE_GRP2_GL/-/raw/main" "$RE_GRP2_HF/resolve/main/packages/x86_64"
{
	printf 'pkgbase\tpkgver\tpkgrel\tlicense\tpath\tpkgbuild_sha256\n'
	printf 'alpha\t1.0\t1\tMIT\talpha/PKGBUILD\t0000\n'
	printf 'beta\t2.0\t1\tMIT\tbeta/PKGBUILD\t0000\n'
	printf 'solo\t1.0\t1\tMIT\tsolo/PKGBUILD\t0000\n'
} > "$RE_GRP2_GL/-/raw/main/index.tsv"
cp "$RE_GRP_HF/resolve/main/packages/x86_64/extra.db" "$RE_GRP2_HF/resolve/main/packages/x86_64/extra.db"
env PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_GRP2_CACHE" -c "$RE_CONF" -u "file://$RE_GRP2_GL" --bin-url "file://$RE_GRP2_HF" sync >/dev/null 2>&1
re_db_grps=$(env PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_GRP2_CACHE" -c "$RE_CONF" groups tools 2>&1)
assert_contains "$re_db_grps" "tools alpha" "repoc-extra reads %GROUPS% from extra.db with 6-col index.tsv (alpha)"
assert_contains "$re_db_grps" "tools solo" "repoc-extra reads %GROUPS% from extra.db with 6-col index.tsv (solo)"

# 3) 6-column Hugging Face manifest.tsv header normalization (including hyphenated pkgnames/versions)
RE_HF6_CACHE="$TMP/re-hf6-cache"
RE_HF6_GL="$TMP/re-hf6-gl"
RE_HF6_HF="$TMP/re-hf6-hf"
mkdir -p "$RE_HF6_CACHE" "$RE_HF6_GL/-/raw/main" "$RE_HF6_HF/resolve/main/packages/x86_64"
{
	printf 'pkgbase\tpkgver\tpkgrel\tlicense\tpath\tpkgbuild_sha256\tgroups\n'
	printf '7zip\t25.01\t2\tLGPL-2.1\t7zip/PKGBUILD\t0000\t\n'
	printf 'my-cool-pkg\t1.2.3-rc1\t4\tMIT\tmy-cool-pkg/PKGBUILD\t0000\t\n'
} > "$RE_HF6_GL/-/raw/main/index.tsv"
{
	printf 'pkgname\tpkgver\tarch\tfilename\tsize\tsha256\n'
	printf '7zip\t25.01-2\tx86_64\t7zip-25.01-2-x86_64.pkg.tar.zst\t1062048\ta84d24959d10420736e840c20253797f996d298d2a09b71ae92af45fd23fd8f1\n'
	printf 'my-cool-pkg\t1.2.3-rc1-4\tx86_64\tmy-cool-pkg-1.2.3-rc1-4-x86_64.pkg.tar.zst\t4096\tbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n'
} > "$RE_HF6_HF/resolve/main/packages/x86_64/manifest.tsv"
re_hf6_out=$(env PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_HF6_CACHE" -c "$RE_CONF" -u "file://$RE_HF6_GL" --bin-url "file://$RE_HF6_HF" sync 2>&1)
assert_not_contains "$re_hf6_out" "warning" "repoc-extra 6-col HF manifest sync emits no warnings"
assert_contains "$re_hf6_out" "synced 2 prebuilt binary entries" "repoc-extra 6-col HF manifest syncs 2 entries"
re_hf6_hdr=$(head -n 1 "$RE_HF6_CACHE/extra-bin-manifest.tsv")
[ "$re_hf6_hdr" = "$(printf 'pkgname\tpkgver\tpkgrel\tfilename\tsha256')" ] && \
	pass "repoc-extra normalizes 6-col HF manifest header to 5-col" || \
	fail "repoc-extra normalizes 6-col HF manifest header to 5-col (got: $re_hf6_hdr)"
re_hf6_row=$(awk -F '\t' '$1 == "my-cool-pkg" { print $0 }' "$RE_HF6_CACHE/extra-bin-manifest.tsv")
[ "$re_hf6_row" = "$(printf 'my-cool-pkg\t1.2.3-rc1\t4\tmy-cool-pkg-1.2.3-rc1-4-x86_64.pkg.tar.zst\tbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb')" ] && \
	pass "repoc-extra splits hyphenated pkgname/ver-rel cleanly on last hyphen" || \
	fail "repoc-extra splits hyphenated pkgname/ver-rel cleanly on last hyphen (got: $re_hf6_row)"

# 4) Corrupt/unexpected manifest.tsv is ignored when valid extra.db is present (extra.db preferred first)
RE_BADM_CACHE="$TMP/re-badm-cache"
RE_BADM_GL="$TMP/re-badm-gl"
RE_BADM_HF="$TMP/re-badm-hf"
mkdir -p "$RE_BADM_CACHE" "$RE_BADM_GL/-/raw/main" "$RE_BADM_HF/resolve/main/packages/x86_64"
cp "$RE_GRP2_GL/-/raw/main/index.tsv" "$RE_BADM_GL/-/raw/main/index.tsv"
printf 'bogus\theader\tline\n' > "$RE_BADM_HF/resolve/main/packages/x86_64/manifest.tsv"
cp "$RE_GRP_HF/resolve/main/packages/x86_64/extra.db" "$RE_BADM_HF/resolve/main/packages/x86_64/extra.db"
re_badm_out=$(env PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_BADM_CACHE" -c "$RE_CONF" -u "file://$RE_BADM_GL" --bin-url "file://$RE_BADM_HF" sync 2>&1)
assert_not_contains "$re_badm_out" "warning" "repoc-extra prefers valid extra.db over corrupt manifest.tsv with zero warnings"
[ -f "$RE_BADM_CACHE/extra-bin-manifest.tsv" ] && \
	pass "repoc-extra populates cache from extra.db when corrupt manifest.tsv exists" || \
	fail "repoc-extra populates cache from extra.db when corrupt manifest.tsv exists"
re_badm_hdr=$(head -n 1 "$RE_BADM_CACHE/extra-bin-manifest.tsv")
[ "$re_badm_hdr" = "$(printf 'pkgname\tpkgver\tpkgrel\tfilename\tsha256\tdepends\tprovides\tgroups')" ] && \
	pass "repoc-extra extra.db cache preserves full 8-column header (depends/provides/groups)" || \
	fail "repoc-extra extra.db cache preserves full 8-column header (got: $re_badm_hdr)"

# 5) Regression: fetch_recipe fetches multi-line and $pkgname-expanded local source= files BEFORE repoc-build --printsrcinfo
RE_LOC_CACHE="$TMP/re-loc-cache"
RE_LOC_GL="$TMP/re-loc-gl"
RE_LOC_HF="$TMP/re-loc-hf"
RE_LOC_BIN="$TMP/re-loc-bin"
mkdir -p "$RE_LOC_CACHE" "$RE_LOC_GL/-/raw/main/rav1e-test" "$RE_LOC_GL/-/raw/main/fuse3-test" \
	"$RE_LOC_HF/resolve/main/packages/x86_64" "$RE_LOC_BIN"

cat > "$RE_LOC_GL/-/raw/main/rav1e-test/PKGBUILD" <<'EOF'
pkgname=rav1e-test
pkgver=0.8.1
pkgrel=3
pkgdesc='Multi-line local source test'
arch='x86_64'
license='BSD-2-Clause'
depends='lovelibc'
source="rav1e-test-$pkgver.tar.gz::https://example.invalid/rav1e-test-$pkgver.tar.gz
	Cargo.lock
	$pkgname-$pkgver.h"
sha256sums='0000 1111 2222'
package() { :; }
EOF
printf 'cargo-lock-content\n' > "$RE_LOC_GL/-/raw/main/rav1e-test/Cargo.lock"
printf '/* header */\n' > "$RE_LOC_GL/-/raw/main/rav1e-test/rav1e-test-0.8.1.h"

cat > "$RE_LOC_GL/-/raw/main/fuse3-test/PKGBUILD" <<'EOF'
pkgname=fuse3-test
pkgver=3.17.4
pkgrel=2
pkgdesc='Leading newline local patch test'
arch='x86_64'
license='LGPL-2.1-only'
depends='lovelibc'
source="
	https://example.invalid/fuse-$pkgver.tar.gz
	${pkgname}-fix.patch
"
sha256sums='0000 1111'
package() { :; }
EOF
printf 'diff --git a/a b/a\n' > "$RE_LOC_GL/-/raw/main/fuse3-test/fuse3-test-fix.patch"

{
	printf 'pkgbase\tpkgver\tpkgrel\tlicense\tpath\tpkgbuild_sha256\tgroups\n'
	printf 'rav1e-test\t0.8.1\t3\tBSD-2-Clause\trav1e-test/PKGBUILD\t%s\t\n' "$(re_sha "$RE_LOC_GL/-/raw/main/rav1e-test/PKGBUILD")"
	printf 'fuse3-test\t3.17.4\t2\tLGPL-2.1-only\tfuse3-test/PKGBUILD\t%s\t\n' "$(re_sha "$RE_LOC_GL/-/raw/main/fuse3-test/PKGBUILD")"
} > "$RE_LOC_GL/-/raw/main/index.tsv"

# Strict mock repoc-build that FAILS --printsrcinfo if any local source file is missing from -D dir.
cat > "$RE_LOC_BIN/repoc-build" <<'EOF'
#!/bin/sh
rdir=""
mode=""
while [ $# -gt 0 ]; do
	case "$1" in
	-D) rdir=$2; shift 2 ;;
	--printsrcinfo) mode="srcinfo"; shift ;;
	--config|-b) shift 2 ;;
	*) shift ;;
	esac
done
[ "$mode" = "srcinfo" ] || exit 0
case "$rdir" in
*rav1e-test)
	if [ ! -f "$rdir/Cargo.lock" ] || [ ! -f "$rdir/rav1e-test-0.8.1.h" ]; then
		echo "source: missing local file in $rdir" >&2
		exit 1
	fi
	printf 'pkgbase = rav1e-test\npkgver = 0.8.1\npkgrel = 3\npkgdesc = Multi-line local source test\n\tdepends = lovelibc\n'
	;;
*fuse3-test)
	if [ ! -f "$rdir/fuse3-test-fix.patch" ]; then
		echo "source: missing local file in $rdir" >&2
		exit 1
	fi
	printf 'pkgbase = fuse3-test\npkgver = 3.17.4\npkgrel = 2\npkgdesc = Leading newline local patch test\n\tdepends = lovelibc\n'
	;;
*)
	exit 1
	;;
esac
EOF
chmod +x "$RE_LOC_BIN/repoc-build"

env PATH="$RE_LOC_BIN:$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_LOC_CACHE" -c "$RE_CONF" -u "file://$RE_LOC_GL" --bin-url "file://$RE_LOC_HF" sync >/dev/null 2>&1

re_loc_rav=$(env PATH="$RE_LOC_BIN:$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_LOC_CACHE" -c "$RE_CONF" -u "file://$RE_LOC_GL" --bin-url "file://$RE_LOC_HF" info rav1e-test 2>&1)
assert_contains "$re_loc_rav" "Multi-line local source test" "repoc-extra info rav1e-test fetches local sources before --printsrcinfo"
[ -f "$RE_LOC_CACHE/extra/rav1e-test/Cargo.lock" ] && [ -f "$RE_LOC_CACHE/extra/rav1e-test/rav1e-test-0.8.1.h" ] && \
	pass "repoc-extra fetches Cargo.lock and \$pkgname-\$pkgver.h into recipe dir" || \
	fail "repoc-extra fetches Cargo.lock and \$pkgname-\$pkgver.h into recipe dir"

re_loc_fuse=$(env PATH="$RE_LOC_BIN:$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_LOC_CACHE" -c "$RE_CONF" -u "file://$RE_LOC_GL" --bin-url "file://$RE_LOC_HF" info fuse3-test 2>&1)
assert_contains "$re_loc_fuse" "Leading newline local patch test" "repoc-extra info fuse3-test fetches local patch before --printsrcinfo"
[ -f "$RE_LOC_CACHE/extra/fuse3-test/fuse3-test-fix.patch" ] && \
	pass "repoc-extra fetches \${pkgname}-fix.patch into recipe dir" || \
	fail "repoc-extra fetches \${pkgname}-fix.patch into recipe dir"

# 6) Regression: extra.db preferred over 6-col manifest.tsv and resolves transitive deps/provides with ZERO PKGBUILD fetches
RE_DBP_CACHE="$TMP/re-dbp-cache"
RE_DBP_GL="$TMP/re-dbp-gl"
RE_DBP_HF="$TMP/re-dbp-hf"
RE_DBP_DBW="$TMP/re-dbp-dbw"
mkdir -p "$RE_DBP_CACHE" "$RE_DBP_GL/-/raw/main" "$RE_DBP_HF/resolve/main/packages/x86_64" \
	"$RE_DBP_DBW/app-1.0-1" "$RE_DBP_DBW/libfoo-2.0-1" "$RE_DBP_DBW/dataonly-1.0-1"

printf '%%FILENAME%%\napp-1.0-1-x86_64.pkg.tar.zst\n\n%%NAME%%\napp\n\n%%VERSION%%\n1.0-1\n\n%%SHA256SUM%%\n1111111111111111111111111111111111111111111111111111111111111111\n\n%%GROUPS%%\nmygrp\n\n%%DEPENDS%%\nlovelibc\nvirtual-foo\ndataonly\n' > "$RE_DBP_DBW/app-1.0-1/desc"
printf '%%FILENAME%%\nlibfoo-2.0-1-x86_64.pkg.tar.zst\n\n%%NAME%%\nlibfoo\n\n%%VERSION%%\n2.0-1\n\n%%SHA256SUM%%\n2222222222222222222222222222222222222222222222222222222222222222\n\n%%PROVIDES%%\nvirtual-foo=2.0\n\n%%DEPENDS%%\nlovelibc\n' > "$RE_DBP_DBW/libfoo-2.0-1/desc"
printf '%%FILENAME%%\ndataonly-1.0-1-any.pkg.tar.zst\n\n%%NAME%%\ndataonly\n\n%%VERSION%%\n1.0-1\n\n%%SHA256SUM%%\n3333333333333333333333333333333333333333333333333333333333333333\n' > "$RE_DBP_DBW/dataonly-1.0-1/desc"
tar -cf "$RE_DBP_HF/resolve/main/packages/x86_64/extra.db" -C "$RE_DBP_DBW" app-1.0-1 libfoo-2.0-1 dataonly-1.0-1

# Also place a 6-col HF manifest.tsv (without depends/provides/groups) to prove extra.db wins.
{
	printf 'pkgname\tpkgver\tarch\tfilename\tsize\tsha256\n'
	printf 'app\t1.0-1\tx86_64\tapp-1.0-1-x86_64.pkg.tar.zst\t100\t1111111111111111111111111111111111111111111111111111111111111111\n'
	printf 'libfoo\t2.0-1\tx86_64\tlibfoo-2.0-1-x86_64.pkg.tar.zst\t100\t2222222222222222222222222222222222222222222222222222222222222222\n'
	printf 'dataonly\t1.0-1\tany\tdataonly-1.0-1-any.pkg.tar.zst\t100\t3333333333333333333333333333333333333333333333333333333333333333\n'
} > "$RE_DBP_HF/resolve/main/packages/x86_64/manifest.tsv"

# Notice: NO PKGBUILDs exist under $RE_DBP_GL/-/raw/main/ at all!
{
	printf 'pkgbase\tpkgver\tpkgrel\tlicense\tpath\tpkgbuild_sha256\tgroups\n'
	printf 'app\t1.0\t1\tMIT\tapp/PKGBUILD\t0000\tmygrp\n'
	printf 'libfoo\t2.0\t1\tMIT\tlibfoo/PKGBUILD\t0000\t\n'
	printf 'dataonly\t1.0\t1\tMIT\tdataonly/PKGBUILD\t0000\t\n'
} > "$RE_DBP_GL/-/raw/main/index.tsv"

env PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_DBP_CACHE" -c "$RE_CONF" -u "file://$RE_DBP_GL" --bin-url "file://$RE_DBP_HF" sync >/dev/null 2>&1
re_dbp_inst=$(printf 'n\n' | env PATH="$RE_BIN:$PATH" REPOC_EXTRA_SUDO=none \
	"$REPO_DIR/repoc-extra" -C "$RE_DBP_CACHE" -c "$RE_CONF" -u "file://$RE_DBP_GL" --bin-url "file://$RE_DBP_HF" install mygrp 2>&1 || true)
assert_contains "$re_dbp_inst" "Prebuilt extra-bin packages (3): libfoo-2.0-1 dataonly-1.0-1 app-1.0-1" \
	"repoc-extra resolves transitive deps + virtual provides + zero-dep pkgs purely from extra.db without fetching PKGBUILDs"

printf '\nSummary: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
