#!/usr/bin/env bash
# build-talkman-rootfs.sh - build microsoft-talkman-root.img (ext4, aarch64)
# WITHOUT pmbootstrap: Alpine minirootfs + apk (run under qemu-user) + the
# real device-microsoft-talkman package built from YOUR device folder.
#
# Run as root on a Linux PC / CI runner. It never touches a phone.
# Everything not listed as VERIFIED in docs/TALKMAN-ROOTFS.md is UNTESTED on hardware.
set -euo pipefail

# ---------------------------------------------------------------- settings
OUT_DIR="${OUT_DIR:-$PWD/out}"
WORK="${WORK:-$PWD/.work-talkman}"
DEVICE_DIR="${DEVICE_DIR:-device-microsoft-talkman}"   # folder with APKBUILD + sources

ALPINE_BRANCH="${ALPINE_BRANCH:-v3.24}"                # postmarketOS v26.06 = Alpine 3.24
ALPINE_MIRROR="${ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine}"
MINIROOTFS_URL="${MINIROOTFS_URL:-}"                   # empty = read latest-releases.yaml
PMOS_VERSION="${PMOS_VERSION:-v26.06}"
PMOS_MIRROR="${PMOS_MIRROR:-https://mirror.postmarketos.org/postmarketos}"
# UNVERIFIED path: check on pkgs.postmarketos.org if apk cannot find postmarketos-base-systemd
PMOS_SYSTEMD_REPO="${PMOS_SYSTEMD_REPO:-$PMOS_MIRROR/extra-repos/systemd/$PMOS_VERSION}"
PMOS_KEYS_DIR="${PMOS_KEYS_DIR:-}"                     # dir with the pmOS *.pub (preferred)

KERNEL_APK="${KERNEL_APK:-}"                           # placeholder: path of linux-...-6.18.66-r2.apk
KERNEL_PKGNAME="${KERNEL_PKGNAME:-linux-postmarketos-qcom-msm8994}"  # name the device APKBUILD depends on

# UNVERIFIED package names: apk aborts if one does not exist in v26.06
BASE_PACKAGES="${BASE_PACKAGES:-alpine-base postmarketos-base postmarketos-base-systemd postmarketos-initramfs networkmanager openssh-server sudo-rs e2fsprogs}"
EXTRA_PACKAGES="${EXTRA_PACKAGES:-}"
ENABLE_UNITS="${ENABLE_UNITS:-NetworkManager.service sshd.service}"

HOSTNAME_="${HOSTNAME_:-lumia950}"
PHONE_USER="${PHONE_USER:-}"                           # required
PHONE_PASSWORD_HASH="${PHONE_PASSWORD_HASH:-}"         # crypt hash (openssl passwd -6); optional
PHONE_SSH_PUBKEY="${PHONE_SSH_PUBKEY:-}"               # one public key line; optional
USER_GROUPS="${USER_GROUPS:-wheel input video audio}"
ROOT_IMG_MB="${ROOT_IMG_MB:-}"                         # empty = used size + 30 %, min 600
IMG_NAME="${IMG_NAME:-microsoft-talkman-root.img}"

# ------------------------------------------------------------------ helpers
log()  { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "run as root (sudo -E $0)"
for t in tar curl sha256sum mke2fs e2fsck file python3 find awk sed; do
  command -v "$t" >/dev/null || die "missing tool: $t"
done
[ -n "$PHONE_USER" ] || die "set PHONE_USER"
[ -n "$PHONE_PASSWORD_HASH$PHONE_SSH_PUBKEY" ] || die "set PHONE_SSH_PUBKEY and/or PHONE_PASSWORD_HASH (else you cannot log in)"
case "$PHONE_USER" in *[!a-z0-9_-]*|'') die "PHONE_USER must be lowercase letters, digits, _ or -";; esac
[ -f "$DEVICE_DIR/APKBUILD" ] || [ -f "$DEVICE_DIR/APKBUILD.txt" ] || die "no APKBUILD in $DEVICE_DIR"
if [ -n "$KERNEL_APK" ]; then
  [ -f "$KERNEL_APK" ] || die "KERNEL_APK not found: $KERNEL_APK"
  case "$(basename "$KERNEL_APK")" in
    "$KERNEL_PKGNAME"-[0-9]*) ;;
    *) warn "kernel apk is not named $KERNEL_PKGNAME-<version>.apk: the device package depends on that name";;
  esac
fi

HOST_ARCH="$(uname -m)"
if [ "$HOST_ARCH" != aarch64 ]; then
  command -v qemu-aarch64-static >/dev/null || die "install qemu-user-static (and binfmt-support)"
  [ -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ] || update-binfmts --enable qemu-aarch64 2>/dev/null || true
  [ -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ] || die "qemu-aarch64 binfmt is not registered"
fi

ROOT="$WORK/rootfs"; BUILDER="$WORK/builder"; CACHE="$WORK/cache"
mkdir -p "$CACHE" "$OUT_DIR"

MOUNTED=()
mount_api() {  # $1 = tree
  mkdir -p "$1"/proc "$1"/sys "$1"/dev
  mount -t proc proc "$1/proc";  MOUNTED+=("$1/proc")
  mount --rbind /sys "$1/sys";   MOUNTED+=("$1/sys")
  mount --rbind /dev "$1/dev";   MOUNTED+=("$1/dev")
}
umount_all() {
  local i
  for ((i=${#MOUNTED[@]}-1; i>=0; i--)); do umount -R "${MOUNTED[i]}" 2>/dev/null || umount -l "${MOUNTED[i]}" 2>/dev/null || true; done
  MOUNTED=()
}
trap umount_all EXIT

run_in() {  # $1 = tree, rest = command (inside the aarch64 tree)
  local t="$1"; shift
  chroot "$t" /usr/bin/env -i HOME=/root TERM=dumb PATH=/usr/sbin:/usr/bin:/sbin:/bin "$@"
}

# ---------------------------------------------------------- 1. minirootfs
fetch_minirootfs() {
  local base="$ALPINE_MIRROR/$ALPINE_BRANCH/releases/aarch64" url sha file
  if [ -z "$MINIROOTFS_URL" ]; then
    curl -fsSL "$base/latest-releases.yaml" -o "$CACHE/latest-releases.yaml"
    # one YAML entry per block that starts with "-" in column 0; sha256 may come before or after file
    file="$(awk 'function flush(){ if (f ~ /^alpine-minirootfs-.*-aarch64\.tar\.gz$/ && h != "") { print f, h; found=1; exit } f=""; h="" }
      /^-/ { flush() } /^[ ]+file:/ { f=$2 } /^[ ]+sha256:/ { h=$2 } END { if (!found) flush() }' "$CACHE/latest-releases.yaml")"
    [ -n "$file" ] || die "cannot find the minirootfs in latest-releases.yaml (set MINIROOTFS_URL)"
    set -- $file; MINIROOTFS_FILE="$1"; sha="$2"; url="$base/$1"
  else
    MINIROOTFS_FILE="$(basename "$MINIROOTFS_URL")"; url="$MINIROOTFS_URL"; sha=""
  fi
  [ -s "$CACHE/$MINIROOTFS_FILE" ] || curl -fsSL "$url" -o "$CACHE/$MINIROOTFS_FILE"
  if [ -n "$sha" ]; then
    echo "$sha  $CACHE/$MINIROOTFS_FILE" | sha256sum -c - || die "minirootfs checksum mismatch"
  else
    warn "no checksum for a custom MINIROOTFS_URL"
  fi
}
new_tree() {  # $1 = dir
  rm -rf "$1"; mkdir -p "$1"
  tar -xzf "$CACHE/$MINIROOTFS_FILE" -C "$1"
  [ "$HOST_ARCH" = aarch64 ] || install -Dm755 "$(command -v qemu-aarch64-static)" "$1/usr/bin/qemu-aarch64-static"
  cp /etc/resolv.conf "$1/etc/resolv.conf"
  {
    echo "$ALPINE_MIRROR/$ALPINE_BRANCH/main"
    echo "$ALPINE_MIRROR/$ALPINE_BRANCH/community"
    echo "$PMOS_MIRROR/$PMOS_VERSION"
    echo "$PMOS_SYSTEMD_REPO"
  } > "$1/etc/apk/repositories"
  if [ -n "$PMOS_KEYS_DIR" ]; then
    cp "$PMOS_KEYS_DIR"/*.pub "$1/etc/apk/keys/"
  fi
}
bootstrap_keys() {  # $1 = tree. Without PMOS_KEYS_DIR: trust-on-first-use over https, once
  [ -n "$PMOS_KEYS_DIR" ] && return 0
  warn "PMOS_KEYS_DIR not set: fetching postmarketos-keys with --allow-untrusted (https only, one package). Check the key fingerprints it installs."
  run_in "$1" apk update --allow-untrusted
  run_in "$1" apk add --allow-untrusted postmarketos-keys
}

# ------------------------------------------- 2. build the device package
build_device_apk() {
  log "building device-microsoft-talkman from $DEVICE_DIR in an aarch64 builder"
  new_tree "$BUILDER"; mount_api "$BUILDER"
  bootstrap_keys "$BUILDER"
  run_in "$BUILDER" apk update
  run_in "$BUILDER" apk add alpine-sdk devicepkg-dev

  local src="$BUILDER/build/device-microsoft-talkman"
  mkdir -p "$src"; cp -a "$DEVICE_DIR"/. "$src"/
  # uploads from a chat client arrive as *.txt: accept both names (copy only)
  for n in APKBUILD deviceinfo modules-initfs; do
    [ -f "$src/$n" ] || { [ -f "$src/$n.txt" ] && cp "$src/$n.txt" "$src/$n"; } || true
  done
  [ -f "$src/APKBUILD" ] || die "APKBUILD missing"

  # every file in source= must exist, else abuild fails late
  local missing
  missing="$(cd "$src" && bash -c '. ./APKBUILD; for f in $source; do [ -e "$f" ] || echo "$f"; done')"
  [ -z "$missing" ] || die "files listed in APKBUILD source= are missing from $DEVICE_DIR: $(echo $missing)"

  if [ -z "$KERNEL_APK" ]; then
    warn "no KERNEL_APK: the kernel dependency is removed from the TEMPORARY copy of the APKBUILD so the device package can install; no vmlinuz/initramfs will be made"
    sed -i "/^[[:space:]]*$KERNEL_PKGNAME[[:space:]]*\$/d" "$src/APKBUILD"
  fi
  cp "$src/APKBUILD" "$src/APKBUILD.before-checksum"
  run_in "$BUILDER" sh -ec '
    export PACKAGER="local build <local@localhost>"
    cd /build/device-microsoft-talkman
    abuild-keygen -a -i -n
    abuild -F checksum
    abuild -F -r'
  if ! diff -q "$src/APKBUILD.before-checksum" "$src/APKBUILD" >/dev/null; then
    warn "sha512sums in your APKBUILD did not match the files: abuild rewrote them in the temporary copy only"
  fi
  DEVICE_APK="$(find "$BUILDER/root/packages" -name 'device-microsoft-talkman-*.apk' | head -n1)"
  [ -n "$DEVICE_APK" ] || die "abuild produced no device-microsoft-talkman apk"
  cp "$DEVICE_APK" "$OUT_DIR/"; DEVICE_APK="$OUT_DIR/$(basename "$DEVICE_APK")"
  cp "$BUILDER"/root/.abuild/*.rsa.pub "$WORK/local-abuild.rsa.pub"
  log "device apk content (check the paths):"; tar -tzf "$DEVICE_APK" 2>/dev/null | grep -v '^\.' | sed 's/^/    /' || warn "cannot list the apk (new apk format?)"
  umount_all
}

# ------------------------------------------------------ 3. the root tree
assemble_rootfs() {
  log "assembling the root filesystem"
  new_tree "$ROOT"; mount_api "$ROOT"
  bootstrap_keys "$ROOT"
  run_in "$ROOT" apk update
  # shellcheck disable=SC2086
  run_in "$ROOT" apk add $BASE_PACKAGES $EXTRA_PACKAGES

  mkdir -p "$ROOT/tmp/in"; cp "$DEVICE_APK" "$ROOT/tmp/in/"
  if [ -n "$KERNEL_APK" ]; then
    cp "$KERNEL_APK" "$ROOT/tmp/in/"
    # local files are signed by YOUR key: trusted only for these two files
    run_in "$ROOT" sh -c 'apk add --allow-untrusted /tmp/in/'"$(basename "$KERNEL_APK")"
  fi
  run_in "$ROOT" sh -c 'apk add --allow-untrusted /tmp/in/'"$(basename "$DEVICE_APK")"
  rm -rf "$ROOT/tmp/in"

  # ---- configuration written by this script (nothing else is touched)
  echo "$HOSTNAME_" > "$ROOT/etc/hostname"
  printf 'LABEL=pmOS_root / ext4 defaults 0 1\nLABEL=pmOS_boot /boot vfat defaults,nofail 0 2\n' > "$ROOT/etc/fstab"
  : > "$ROOT/etc/machine-id"
  run_in "$ROOT" sh -ec "
    adduser -D -s /bin/sh '$PHONE_USER'
    for g in $USER_GROUPS; do addgroup -S \"\$g\" 2>/dev/null || true; addgroup '$PHONE_USER' \"\$g\"; done
    passwd -l root"
  if [ -n "$PHONE_PASSWORD_HASH" ]; then
    printf '%s:%s\n' "$PHONE_USER" "$PHONE_PASSWORD_HASH" | run_in "$ROOT" chpasswd -e
  else
    run_in "$ROOT" passwd -l "$PHONE_USER"
  fi
  if [ -n "$PHONE_SSH_PUBKEY" ]; then
    install -d -m700 "$ROOT/home/$PHONE_USER/.ssh"
    printf '%s\n' "$PHONE_SSH_PUBKEY" > "$ROOT/home/$PHONE_USER/.ssh/authorized_keys"
    chmod 600 "$ROOT/home/$PHONE_USER/.ssh/authorized_keys"
    run_in "$ROOT" chown -R "$PHONE_USER:$PHONE_USER" "/home/$PHONE_USER/.ssh"
  fi
  grep -qs '^%wheel' "$ROOT/etc/sudoers" 2>/dev/null || echo '%wheel ALL=(ALL:ALL) ALL' >> "$ROOT/etc/sudoers"

  cat > "$ROOT/etc/systemd/system/talkman-ssh-hostkeys.service" <<'UNIT'
[Unit]
Description=Create SSH host keys on first boot
Before=sshd.service
ConditionPathExists=!/etc/ssh/ssh_host_ed25519_key
[Service]
Type=oneshot
ExecStart=/usr/bin/ssh-keygen -A
[Install]
WantedBy=multi-user.target
UNIT
  for u in $ENABLE_UNITS talkman-ssh-hostkeys.service; do
    run_in "$ROOT" systemctl enable "$u" || warn "could not enable $u (unit name wrong in this release?)"
  done

  log "installed versions"
  run_in "$ROOT" apk info -v "$KERNEL_PKGNAME" device-microsoft-talkman 2>&1 | sed 's/^/    /' || true

  # ---- boot files for pmOS_boot (only with a kernel)
  mkdir -p "$OUT_DIR/boot"
  if [ -n "$KERNEL_APK" ]; then
    local k i d
    k="$(ls -1 "$ROOT"/boot/vmlinuz* 2>/dev/null | sort -V | tail -n1 || true)"
    i="$(ls -1 "$ROOT"/boot/initramfs* 2>/dev/null | grep -v -- '-extra' | sort -V | tail -n1 || true)"
    d="$(find "$ROOT" \( -path "$ROOT/proc" -o -path "$ROOT/sys" -o -path "$ROOT/dev" \) -prune -o -name 'msm8992-msft-lumia-octagon-talkman.dtb' -print | head -n1)"
    [ -n "$k" ] && cp "$k" "$OUT_DIR/boot/vmlinuz"   || warn "no /boot/vmlinuz* in the kernel package"
    [ -n "$i" ] && cp "$i" "$OUT_DIR/boot/initramfs" || warn "no initramfs was generated (mkinitfs trigger failed? see the apk log above)"
    [ -n "$d" ] && cp "$d" "$OUT_DIR/boot/"          || warn "talkman DTB not found in the kernel package"
  else
    echo "no kernel apk given: no boot files" > "$OUT_DIR/boot/NO-KERNEL.txt"
  fi

  # ---- cleanup
  run_in "$ROOT" sh -c 'rm -rf /var/cache/apk/* /tmp/* /root/.ash_history'
  rm -f "$ROOT/etc/resolv.conf" "$ROOT/usr/bin/qemu-aarch64-static"
  umount_all
}

# --------------------------------------------------- 4. image + checks
make_image() {
  log "creating $IMG_NAME"
  local used_mb size_mb img="$OUT_DIR/$IMG_NAME"
  used_mb=$(( $(du -sm "$ROOT" | cut -f1) ))
  size_mb="${ROOT_IMG_MB:-$(( used_mb * 13 / 10 ))}"
  [ "$size_mb" -ge 600 ] || size_mb=600
  rm -f "$img"
  # orphan_file needs e2fsprogs >= 1.47 on the phone side as well: keep it off
  mke2fs -q -t ext4 -L pmOS_root -O ^orphan_file -d "$ROOT" "$img" "${size_mb}M" 2>/dev/null \
    || mke2fs -q -t ext4 -L pmOS_root -d "$ROOT" "$img" "${size_mb}M"
  ( cd "$OUT_DIR" && sha256sum "$IMG_NAME" > SHA256SUMS )
}

fetch_minirootfs
build_device_apk
assemble_rootfs
make_image
"$(dirname "$0")/verify-talkman-rootfs.sh" "$OUT_DIR/$IMG_NAME"
log "done: $OUT_DIR"; ls -la "$OUT_DIR" "$OUT_DIR/boot"
