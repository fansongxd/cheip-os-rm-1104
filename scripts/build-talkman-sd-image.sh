#!/usr/bin/env bash
# Builds a microSD image for the Lumia 950 (talkman) from files that CI already made.
# Needs no root and no loop devices: it writes the partitions with dd at fixed offsets.
#
#   build-talkman-sd-image.sh --vmlinuz F --initramfs F --dtb F --root-img F --out sd.img [--boot-mb 256]
#
# Layout (GPT): 1 MiB gap | pmOS_boot FAT32 (Image, initramfs, dtb) | pmOS_root ext4 (the root image, as is)
# Nothing here touches a phone. The image only ever goes to a microSD card, by the person's own hand.
set -euo pipefail

BOOT_MB=256
VMLINUZ="" INITRAMFS="" DTB="" ROOT_IMG="" OUT=""
DTB_NAME="msm8992-msft-lumia-octagon-talkman.dtb"

die() { echo "ERROR: $*" >&2; exit 1; }
while [ $# -gt 0 ]; do
  case "$1" in
    --vmlinuz)   VMLINUZ="$2"; shift 2 ;;
    --initramfs) INITRAMFS="$2"; shift 2 ;;
    --dtb)       DTB="$2"; shift 2 ;;
    --root-img)  ROOT_IMG="$2"; shift 2 ;;
    --out)       OUT="$2"; shift 2 ;;
    --boot-mb)   BOOT_MB="$2"; shift 2 ;;
    *) die "unknown option: $1" ;;
  esac
done
for v in VMLINUZ INITRAMFS DTB ROOT_IMG OUT; do [ -n "${!v}" ] || die "missing --$(echo "$v" | tr 'A-Z_' 'a-z-')"; done
for f in "$VMLINUZ" "$INITRAMFS" "$DTB" "$ROOT_IMG"; do [ -s "$f" ] || die "missing or empty: $f"; done
case "$BOOT_MB" in ''|*[!0-9]*) die "--boot-mb must be a number" ;; esac
for t in gzip od mkfs.vfat mcopy mdir sgdisk e2label e2fsck dumpe2fs truncate dd cmp sha256sum file; do
  command -v "$t" >/dev/null 2>&1 || die "tool not found: $t"
done

# ---- checks on the inputs ---------------------------------------------------
# The root image must be the ext4 the initramfs looks for (label pmOS_root) and be clean.
file -b "$ROOT_IMG" | grep -qi 'ext[234] filesystem' || die "$ROOT_IMG is not an ext2/3/4 image"
lbl="$(e2label "$ROOT_IMG" 2>/dev/null || true)"
[ "$lbl" = "pmOS_root" ] || die "root image label is '${lbl}', the initramfs needs pmOS_root"
e2fsck -fn "$ROOT_IMG" >/dev/null 2>&1 || die "e2fsck reports errors in $ROOT_IMG"
# The initramfs is a gzip-compressed cpio archive (mkinitfs default)
file -b "$INITRAMFS" | grep -qiE 'gzip|cpio|XZ|Zstandard|LZ4' || die "$INITRAMFS does not look like an initramfs"

# ---- the kernel: GRUB on arm64 loads a raw arm64 "Image", not a gzip file ----
# pmOS ships vmlinuz as gzip'd Image. Decompress it, then require the arm64 Image magic
# "ARMd" at byte 56 (the header of Documentation/arch/arm64/booting); refuse anything else.
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
KERNEL="$WORK/Image"
if [ "$(head -c2 "$VMLINUZ" | od -An -tx1 | tr -d ' \n')" = "1f8b" ]; then
  gzip -dc "$VMLINUZ" > "$KERNEL" || die "cannot decompress $VMLINUZ"
  echo "kernel: gzip decompressed, $(stat -c%s "$VMLINUZ") -> $(stat -c%s "$KERNEL") bytes"
else
  cp "$VMLINUZ" "$KERNEL"; echo "kernel: not gzip, used as is"
fi
magic="$(dd if="$KERNEL" bs=1 skip=56 count=4 status=none | od -An -c | tr -d ' \n')"
[ "$magic" = "ARMd" ] || die "the kernel has no arm64 Image magic (ARMd at byte 56, found '${magic}'): GRUB would not load it"
echo "kernel: arm64 Image magic ARMd ok"

# ---- geometry (512-byte sectors, 1 MiB alignment) ----------------------------
SS=512
MIB=$((1024*1024))
ROOT_BYTES=$(stat -c%s "$ROOT_IMG")
BOOT_BYTES=$((BOOT_MB*MIB))
# the files must fit in the FAT with room to spare
NEED=$(( $(stat -c%s "$KERNEL") + $(stat -c%s "$INITRAMFS") + $(stat -c%s "$DTB") ))
[ $((NEED*2)) -le $BOOT_BYTES ] || die "boot files (${NEED} bytes) are too big for a ${BOOT_MB} MiB pmOS_boot: raise --boot-mb"
# root partition: the image rounded up to a whole MiB
ROOT_PART_BYTES=$(( (ROOT_BYTES + MIB - 1) / MIB * MIB ))
START1=$((MIB/SS))                              # sector 2048
SIZE1=$((BOOT_BYTES/SS))
START2=$((START1 + SIZE1))
SIZE2=$((ROOT_PART_BYTES/SS))
# 1 MiB in front, 1 MiB after the last partition for the backup GPT
TOTAL_BYTES=$(( MIB + BOOT_BYTES + ROOT_PART_BYTES + MIB ))

mkdir -p "$(dirname "$OUT")"

# ---- pmOS_boot: a FAT32 of its own, then dd'd into place --------------------
BOOT_IMG="$WORK/boot.fat"
truncate -s "$BOOT_BYTES" "$BOOT_IMG"
mkfs.vfat -F 32 -n pmOS_boot -S 512 "$BOOT_IMG" >/dev/null
mcopy -i "$BOOT_IMG" "$KERNEL"    ::Image
mcopy -i "$BOOT_IMG" "$INITRAMFS" ::initramfs
mcopy -i "$BOOT_IMG" "$DTB"       "::${DTB_NAME}"

# ---- the whole disk ---------------------------------------------------------
rm -f "$OUT"
truncate -s "$TOTAL_BYTES" "$OUT"
sgdisk -o "$OUT" >/dev/null
sgdisk -n "1:${START1}:+$((SIZE1))" -t 1:ef00 -c 1:pmOS_boot "$OUT" >/dev/null
sgdisk -n "2:${START2}:+$((SIZE2))" -t 2:8300 -c 2:pmOS_root "$OUT" >/dev/null
dd if="$BOOT_IMG" of="$OUT" bs="$MIB" seek=$((START1*SS/MIB)) conv=notrunc status=none
dd if="$ROOT_IMG" of="$OUT" bs="$MIB" seek=$((START2*SS/MIB)) conv=notrunc status=none

# ---- verify what was written, from the output file itself ---------------------
fail=0
echo "== partition table"
sgdisk -v "$OUT" >"$WORK/sgv" 2>&1 && grep -q 'No problems found' "$WORK/sgv" && echo "  ok    GPT has no problems" || { cat "$WORK/sgv"; echo "  FAIL  GPT check"; fail=1; }
sgdisk -p "$OUT" | sed -n '/^Number/,$p' | sed 's/^/  /'
# partitions sit where the script said, with the right names
for n in 1 2; do
  nm="$(sgdisk -i "$n" "$OUT" | sed -n "s/^Partition name: '\(.*\)'/\1/p")"
  [ "$n" = 1 ] && want=pmOS_boot || want=pmOS_root
  [ "$nm" = "$want" ] && echo "  ok    partition $n is named $want" || { echo "  FAIL  partition $n is named '$nm', want $want"; fail=1; }
done

echo "== pmOS_boot (FAT32) read back from the image"
OFF1=$((START1*SS))
lab="$(mdir -i "${OUT}@@${OFF1}" :: 2>/dev/null | sed -n 's/^ Volume in drive . is \(.*\)$/\1/p')"
lab="${lab%"${lab##*[![:space:]]}"}"   # FAT pads the 11-character label with spaces
[ "$lab" = "pmOS_boot" ] && echo "  ok    FAT label pmOS_boot" || { echo "  FAIL  FAT label is '${lab}'"; fail=1; }
for pair in "Image:$KERNEL" "initramfs:$INITRAMFS" "${DTB_NAME}:$DTB"; do
  dst="${pair%%:*}"; src="${pair#*:}"
  mcopy -n -i "${OUT}@@${OFF1}" "::${dst}" "$WORK/rb.bin" 2>/dev/null || { echo "  FAIL  ${dst} is missing in the FAT"; fail=1; continue; }
  if cmp -s "$WORK/rb.bin" "$src"; then echo "  ok    ${dst} identical to its source ($(stat -c%s "$src") bytes)"
  else echo "  FAIL  ${dst} differs from its source"; fail=1; fi
  rm -f "$WORK/rb.bin"
done

echo "== pmOS_root (ext4) read back from the image"
OFF2=$((START2*SS))
if cmp -s -n "$ROOT_BYTES" <(dd if="$OUT" bs="$MIB" skip=$((OFF2/MIB)) count=$(( (ROOT_BYTES + MIB - 1) / MIB )) status=none) "$ROOT_IMG"; then
  echo "  ok    the root partition starts with the root image, byte for byte ($ROOT_BYTES bytes)"
else echo "  FAIL  root partition differs from the root image"; fail=1; fi
dd if="$OUT" of="$WORK/root.rb" bs="$MIB" skip=$((OFF2/MIB)) count=$((ROOT_PART_BYTES/MIB)) status=none
lbl2="$(e2label "$WORK/root.rb" 2>/dev/null || true)"
[ "$lbl2" = "pmOS_root" ] && echo "  ok    ext4 label pmOS_root inside the image" || { echo "  FAIL  ext4 label '${lbl2}'"; fail=1; }
e2fsck -fn "$WORK/root.rb" >/dev/null 2>&1 && echo "  ok    e2fsck clean on the copy read back" || { echo "  FAIL  e2fsck on the copy"; fail=1; }
rm -f "$WORK/root.rb"

echo "== result"
echo "  image: $OUT ($(stat -c%s "$OUT") bytes = $((TOTAL_BYTES/MIB)) MiB)"
echo "  a card must be at least $((TOTAL_BYTES/MIB + 1)) MiB"
[ $fail -eq 0 ] && { echo "RESULT: PASS"; exit 0; } || { echo "RESULT: FAIL"; exit 1; }
