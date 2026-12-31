#!/usr/bin/env bash
# verify-talkman-rootfs.sh IMAGE [boot-dir]
# Read-only checks of microsoft-talkman-root.img. Needs no root, mounts nothing.
set -uo pipefail
IMG="${1:?usage: $0 microsoft-talkman-root.img [boot-dir]}"
BOOT="${2:-$(dirname "$IMG")/boot}"
fail=0; warns=0
ok()   { printf '  ok    %s\n' "$*"; }
bad()  { printf '  FAIL  %s\n' "$*"; fail=1; }
soft() { printf '  warn  %s\n' "$*"; warns=$((warns+1)); }

[ -f "$IMG" ] || { echo "no such image: $IMG"; exit 2; }
for t in e2fsck debugfs file; do command -v "$t" >/dev/null || { echo "missing tool: $t"; exit 2; }; done
dbg() { debugfs -R "$1" "$IMG" 2>/dev/null; }

echo "== filesystem"
desc="$(file -s "$IMG")"; echo "  $desc"
case "$desc" in *"ext4"*) ok "ext4";; *) bad "not ext4";; esac
case "$desc" in *'volume name "pmOS_root"'*) ok 'label pmOS_root (the initramfs looks for it)';; *) bad "label is not pmOS_root";; esac
# -f = force a full check, -n = change nothing (a check that does not fix is what we want here)
if e2fsck -fn "$IMG" >/tmp/e2fsck.$$ 2>&1; then ok "e2fsck -fn clean"; else bad "e2fsck reported problems:"; sed 's/^/        /' /tmp/e2fsck.$$; fi
rm -f /tmp/e2fsck.$$

# does $1 exist? debugfs follows directory symlinks (/sbin -> usr/sbin); the last component is checked as a link
exists() { dbg "stat $1" | grep -q '^Inode:'; }
# resolve a symlink chain to a real (non-symlink) inode
resolve() {
  local p="$1" n=0 line dest
  while [ $n -lt 10 ]; do
    line="$(dbg "stat $p")"
    echo "$line" | grep -q '^Inode:' || return 1
    echo "$line" | grep -q 'Type: symlink' || { echo "$p"; return 0; }
    dest="$(echo "$line" | sed -n 's/^Fast link dest: "\(.*\)"$/\1/p')"
    [ -n "$dest" ] || return 1                       # long links are not followed here
    case "$dest" in /*) p="$dest";; *) p="$(dirname "$p")/$dest";; esac
    p="$(realpath -m "$p")"; n=$((n+1))
  done
  return 1
}
need_any() {  # need_any LEVEL description path...
  local lvl="$1" what="$2"; shift 2; local p r
  for p in "$@"; do
    if r="$(resolve "$p")"; then ok "$what ($p -> $r)"; return 0; fi
  done
  if [ "$lvl" = FAIL ]; then bad "$what missing (tried: $*)"; else soft "$what not found (tried: $*)"; fi
  return 1
}

echo "== init and base system"
need_any FAIL "/sbin/init resolves to a real file" /sbin/init
need_any FAIL "systemd" /usr/lib/systemd/systemd /lib/systemd/systemd
need_any FAIL "busybox (switch_root is a busybox applet in the initramfs)" /bin/busybox
need_any FAIL "/etc/fstab" /etc/fstab
need_any FAIL "/etc/hostname" /etc/hostname
need_any FAIL "a login account database" /etc/passwd
dbg "cat /etc/fstab" | grep -q 'LABEL=pmOS_root' && ok "fstab uses LABEL=pmOS_root" || bad "fstab has no LABEL=pmOS_root"
dbg "cat /etc/passwd" | awk -F: '$3>=1000 && $3<65000 {f=1} END{exit !f}' && ok "a normal user exists" || bad "no user with uid >= 1000"
dbg "cat /etc/shadow" | grep -q '^root:[!*]' && ok "root login locked" || soft "root password is not locked"

echo "== remote access"
need_any FAIL "sshd" /usr/sbin/sshd /usr/bin/sshd
need_any WARN "NetworkManager" /usr/sbin/NetworkManager /usr/bin/NetworkManager
need_any WARN "sudo" /usr/bin/sudo /usr/bin/sudo-rs

echo "== device package (device-microsoft-talkman)"
need_any WARN "deviceinfo" /etc/deviceinfo /usr/share/deviceinfo/microsoft-talkman /usr/share/deviceinfo/deviceinfo
for f in /usr/libexec/talkman-wifi.sh /usr/libexec/talkman-charge-limit.sh /usr/libexec/talkman-usb-debug.sh \
         /usr/lib/systemd/system/talkman-wifi.service /usr/lib/systemd/system/talkman-charge-limit.service \
         /usr/lib/systemd/system/talkman-panel-off.service /usr/lib/udev/rules.d/90-talkman-bluetooth-off.rules; do
  need_any FAIL "$f" "$f"
done
need_any WARN "talkman-display-off binary" /usr/libexec/talkman-display-off
need_any WARN "initramfs module list from the device package" /usr/share/mkinitfs/modules/00-device-microsoft-talkman.modules /usr/share/mkinitfs/modules/*talkman*

echo "== kernel and boot files"
if [ -d "$BOOT" ] && [ -f "$BOOT/vmlinuz" ]; then
  ok "boot/vmlinuz present ($(du -h "$BOOT/vmlinuz" | cut -f1))"
  file -b "$BOOT/vmlinuz" | grep -qiE 'ARM64|aarch64|PE32\+' && ok "vmlinuz looks like an arm64 kernel" || soft "vmlinuz is not recognised as arm64: $(file -b "$BOOT/vmlinuz")"
  ls "$BOOT"/*.dtb >/dev/null 2>&1 && ok "dtb present" || bad "no .dtb in $BOOT"
  if [ -f "$BOOT/initramfs" ]; then
    list="$( (bsdtar -tf "$BOOT/initramfs" 2>/dev/null || { xz -dc "$BOOT/initramfs" 2>/dev/null || zstd -dc "$BOOT/initramfs" 2>/dev/null || gzip -dc "$BOOT/initramfs" 2>/dev/null; } | cpio -t 2>/dev/null) )"
    if [ -z "$list" ]; then soft "could not list the initramfs (compression unknown here)"
    elif echo "$list" | grep -Eq '(^|/)(switch_root|busybox)$|(^|/)init$'; then ok "initramfs has init/busybox (switch_root)"
    else bad "initramfs lists no init/busybox/switch_root"; fi
  else bad "boot/initramfs missing"; fi
else
  soft "no boot/vmlinuz next to the image: built WITHOUT a kernel (placeholder). This image cannot boot by itself."
fi

echo
if [ $fail -ne 0 ]; then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS ($warns warning(s))"
