#!/usr/bin/env bash
# build-talkman-rootfs.sh (fixed version; same variables, same flow)
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK_DIR="${WORK_DIR:-${WORK:-${ROOT_DIR}/.work-rootfs}}"
OUT_DIR="${OUT_DIR:-${ROOT_DIR}/out}"

ROOTFS_SIZE_MB="${ROOTFS_SIZE_MB:-3072}"
ROOTFS_LABEL="${ROOTFS_LABEL:-pmOS_root}"
DEVICE_PKG="${DEVICE_PKG:-device-microsoft-talkman}"
DEVICE_DIR="${DEVICE_DIR:-}"
PHONE_USER="${PHONE_USER:-user}"
PHONE_SSH_PUBKEY="${PHONE_SSH_PUBKEY:-}"
PHONE_PASSWORD="${PHONE_PASSWORD:-}"
PHONE_PASSWORD_HASH="${PHONE_PASSWORD_HASH:-}"
HOSTNAME_="${HOSTNAME_:-lumia950}"

ALPINE_MIRROR="${ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine}"
ALPINE_BRANCH="${ALPINE_BRANCH:-v3.24}"
PMOS_MIRROR="${PMOS_MIRROR:-https://mirror.postmarketos.org/postmarketos}"
PMOS_BRANCH="${PMOS_BRANCH:-v26.06}"
PMOS_SYSTEMD_REPO="${PMOS_SYSTEMD_REPO:-${PMOS_MIRROR}/extra-repos/systemd/${PMOS_BRANCH}}"

KERNEL_APK="${KERNEL_APK:-}"
KERNEL_APK_URL="${KERNEL_APK_URL:-}"
KERNEL_APK_SHA256="${KERNEL_APK_SHA256:-}"
KERNEL_PKGNAME="${KERNEL_PKGNAME:-linux-postmarketos-qcom-msm8994}"

ROOTFS_DIR="${WORK_DIR}/rootfs"
BUILDER_DIR="${WORK_DIR}/builder"
BOOT_STAGING="${WORK_DIR}/boot-staging"
APK_CACHE="${WORK_DIR}/apk-cache"
APK_IN="${WORK_DIR}/apks"
HOST_ALPINE_DIR="${WORK_DIR}/alpine-host"
IMG_PATH="${OUT_DIR}/microsoft-talkman-root.img"

log()  { printf '[%s] %s\n' "$(date -u '+%H:%M:%S')" "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

MOUNTED=()
cleanup_mounts() {
  local i
  for ((i=${#MOUNTED[@]}-1; i>=0; i--)); do
    umount -R "${MOUNTED[i]}" 2>/dev/null || umount -l "${MOUNTED[i]}" 2>/dev/null || true
  done
  MOUNTED=()
}
trap cleanup_mounts EXIT

require_cmd() { command -v "$1" >/dev/null 2>&1 || die "Missing required host command: $1"; }

CHROOT_CMD="$(command -v chroot 2>/dev/null || true)"
[ -n "$CHROOT_CMD" ] || [ -x /usr/sbin/chroot ] && CHROOT_CMD="${CHROOT_CMD:-/usr/sbin/chroot}"

run_chroot() {
  [ -n "$CHROOT_CMD" ] || die "chroot command not found"
  "$CHROOT_CMD" "$@"
}

mount_api() {
  local t="$1"
  mkdir -p "$t/proc" "$t/sys" "$t/dev" "$t/boot"
  mount -t proc proc "$t/proc";                MOUNTED+=("$t/proc")
  mount --rbind /sys "$t/sys";                 MOUNTED+=("$t/sys")
  mount --make-rprivate "$t/sys" 2>/dev/null || true
  mount --rbind /dev "$t/dev";                 MOUNTED+=("$t/dev")
  mount --make-rprivate "$t/dev" 2>/dev/null || true
}

install_unshare_fallback() {
  local t="$1"
  if [ -e "$t/sbin/unshare" ] && [ ! -e "$t/sbin/unshare.real" ]; then
    mv "$t/sbin/unshare" "$t/sbin/unshare.real"
    cat > "$t/sbin/unshare" <<'SHIM'
#!/bin/sh
if /sbin/unshare.real "$@"; then
  exit 0
fi
while [ "$#" -gt 0 ]; do
  case "$1" in
    --) shift; break ;;
    -*) shift ;;
    *)  break ;;
  esac
done
[ "$#" -gt 0 ] || exit 0
exec "$@"
SHIM
    chmod 0755 "$t/sbin/unshare"
  fi
}

APK_BIN=/sbin/apk
run_apk() {
  if [ "${USE_CHROOT_APK:-0}" = "1" ]; then
    mkdir -p "${HOST_ALPINE_DIR}/host-work" "${HOST_ALPINE_DIR}/proc" "${HOST_ALPINE_DIR}/dev"
    if ! mountpoint -q "${HOST_ALPINE_DIR}/host-work"; then
      mount --rbind "$WORK_DIR" "${HOST_ALPINE_DIR}/host-work"
      mount --make-rprivate "${HOST_ALPINE_DIR}/host-work" 2>/dev/null || true
      MOUNTED+=("${HOST_ALPINE_DIR}/host-work")
    fi
    if ! mountpoint -q "${HOST_ALPINE_DIR}/proc"; then
      mount -t proc proc "${HOST_ALPINE_DIR}/proc"
      MOUNTED+=("${HOST_ALPINE_DIR}/proc")
    fi
    if ! mountpoint -q "${HOST_ALPINE_DIR}/dev"; then
      mount --bind /dev "${HOST_ALPINE_DIR}/dev"
      MOUNTED+=("${HOST_ALPINE_DIR}/dev")
    fi
    local args=() a
    for a in "$@"; do
      case "$a" in
        "${WORK_DIR}"*) args+=("/host-work${a#"${WORK_DIR}"}") ;;
        *)              args+=("$a") ;;
      esac
    done
    run_chroot "$HOST_ALPINE_DIR" "$APK_BIN" "${args[@]}"
  else
    apk "$@"
  fi
}

bootstrap_host_apk() {
  if command -v apk >/dev/null 2>&1; then
    USE_CHROOT_APK=0
    return 0
  fi
  require_cmd tar; require_cmd curl
  local host_arch tarball tmp_dir p
  host_arch="$(uname -m)"
  case "$host_arch" in
    x86_64|aarch64) ;;
    *) die "Unsupported host architecture for apk bootstrap: ${host_arch}" ;;
  esac

  log "Bootstrapping Alpine ${ALPINE_BRANCH} minirootfs chroot for apk on ${host_arch}"
  rm -rf "$HOST_ALPINE_DIR"; mkdir -p "$HOST_ALPINE_DIR"
  tmp_dir="$(mktemp -d)"
  tarball="$(curl -fsSL "${ALPINE_MIRROR}/${ALPINE_BRANCH}/releases/${host_arch}/latest-releases.yaml" \
    | awk "/file: alpine-minirootfs-.*-${host_arch}\\.tar\\.gz/{print \$2; exit}")"
  [ -n "$tarball" ] || { rm -rf "$tmp_dir"; die "Failed to resolve Alpine minirootfs tarball for ${host_arch}"; }
  curl -fsSL "${ALPINE_MIRROR}/${ALPINE_BRANCH}/releases/${host_arch}/${tarball}" -o "${tmp_dir}/rootfs.tar.gz"
  tar -xzf "${tmp_dir}/rootfs.tar.gz" -C "$HOST_ALPINE_DIR"
  rm -rf "$tmp_dir"
  [ -f /etc/resolv.conf ] && cp /etc/resolv.conf "${HOST_ALPINE_DIR}/etc/resolv.conf"
  install_unshare_fallback "$HOST_ALPINE_DIR"

  APK_BIN=""
  for p in /sbin/apk /usr/sbin/apk /bin/apk /usr/bin/apk; do
    if run_chroot "$HOST_ALPINE_DIR" "$p" --version >/dev/null 2>&1; then
      APK_BIN="$p"
      break
    fi
  done
  [ -n "$APK_BIN" ] || die "no working apk inside the extracted minirootfs (tried /sbin /usr/sbin /bin /usr/bin)"
  log "using $APK_BIN from the minirootfs: $(run_chroot "$HOST_ALPINE_DIR" "$APK_BIN" --version)"
  USE_CHROOT_APK=1
}

write_repos() {
  cat > "$1/etc/apk/repositories" <<REPOS
${ALPINE_MIRROR}/${ALPINE_BRANCH}/main
${ALPINE_MIRROR}/${ALPINE_BRANCH}/community
${PMOS_MIRROR}/${PMOS_BRANCH}
${PMOS_SYSTEMD_REPO}
REPOS
}

prepare_tree() {
  local t="$1"
  rm -rf "$t"; mkdir -p "$t/etc/apk/keys" "$t/usr/bin" "$t/boot"
  cp /usr/bin/qemu-aarch64-static "$t/usr/bin/qemu-aarch64-static"
  [ -f /etc/resolv.conf ] && cp /etc/resolv.conf "$t/etc/resolv.conf"
  [ -d "${HOST_ALPINE_DIR}/etc/apk/keys" ] && cp -a "${HOST_ALPINE_DIR}/etc/apk/keys/." "$t/etc/apk/keys/"
  write_repos "$t"
}

apk_add() {
  local t="$1"; shift
  run_apk --arch aarch64 --root "$t" --cache-dir "$APK_CACHE" --initdb \
    --repositories-file "$t/etc/apk/repositories" --allow-untrusted --no-interactive add "$@"
}

apk_add_noscripts() {
  local t="$1"; shift
  run_apk --arch aarch64 --root "$t" --cache-dir "$APK_CACHE" --initdb \
    --repositories-file "$t/etc/apk/repositories" --allow-untrusted --no-interactive --no-scripts add "$@"
}

unpack_cached_abuild_if_missing() {
  local t="$1"
  if [ -x "$t/usr/bin/abuild" ] || [ -x "$t/bin/abuild" ]; then
    return 0
  fi
  local apk_file
  apk_file="$(find "$APK_CACHE" -name 'abuild-*.apk' 2>/dev/null | head -n 1 || true)"
  if [ -n "$apk_file" ]; then
    warn "abuild missing in builder tree; extracting $apk_file directly"
    tar -xzf "$apk_file" -C "$t" 2>/dev/null || true
  fi
}

# ---------------------------------------------------------------- main
USE_CHROOT_APK=0
bootstrap_host_apk
require_cmd qemu-aarch64-static; require_cmd mkfs.ext4; require_cmd curl; require_cmd sha256sum; require_cmd openssl
[ -n "$CHROOT_CMD" ] || die "Missing required host command: chroot"
if [ "$(uname -m)" != aarch64 ] && [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
  die "qemu-aarch64 binfmt is not registered (apt install qemu-user-static binfmt-support)"
fi
[ -n "$PHONE_SSH_PUBKEY$PHONE_PASSWORD$PHONE_PASSWORD_HASH" ] || die "set PHONE_SSH_PUBKEY, PHONE_PASSWORD_HASH or PHONE_PASSWORD, or you cannot log in"

cleanup_mounts
rm -rf "$ROOTFS_DIR" "$BUILDER_DIR" "$BOOT_STAGING" "$APK_IN"
mkdir -p "$WORK_DIR" "$OUT_DIR" "$BOOT_STAGING" "$APK_CACHE" "$APK_IN"

KERNEL_FILE=""
if [ -n "$KERNEL_APK_URL" ]; then
  log "Downloading kernel APK"
  curl -fsSL --proto '=https' --proto-redir '=https' "$KERNEL_APK_URL" -o "${APK_IN}/kernel.apk"
  [ -z "$KERNEL_APK_SHA256" ] || echo "${KERNEL_APK_SHA256}  ${APK_IN}/kernel.apk" | sha256sum -c -
  KERNEL_FILE="${APK_IN}/kernel.apk"
elif [ -n "$KERNEL_APK" ]; then
  [ -f "$KERNEL_APK" ] || die "KERNEL_APK not found: $KERNEL_APK"
  cp "$KERNEL_APK" "${APK_IN}/kernel.apk"; KERNEL_FILE="${APK_IN}/kernel.apk"
fi

DEVICE_PKG_DIR=""
for cand in "$DEVICE_DIR" "${ROOT_DIR}/${DEVICE_PKG}" "${ROOT_DIR}/device/${DEVICE_PKG}" \
            "${ROOT_DIR}/hybris/device/${DEVICE_PKG}" "${ROOT_DIR}/packages/device/${DEVICE_PKG}"; do
  [ -n "$cand" ] || continue
  [ -f "${cand}/APKBUILD" ] || [ -f "${cand}/APKBUILD.txt" ] || continue
  DEVICE_PKG_DIR="$(cd "$cand" && pwd)"; break
done

if [ -n "$DEVICE_PKG_DIR" ]; then
  log "Building ${DEVICE_PKG} from ${DEVICE_PKG_DIR} in a separate builder tree"
  prepare_tree "$BUILDER_DIR"
  apk_add_noscripts "$BUILDER_DIR" alpine-base alpine-sdk devicepkg-dev abuild
  unpack_cached_abuild_if_missing "$BUILDER_DIR"
  install_unshare_fallback "$BUILDER_DIR"
  mount_api "$BUILDER_DIR"

  SRC="${BUILDER_DIR}/build/pkg"; mkdir -p "$SRC"; cp -a "${DEVICE_PKG_DIR}/." "$SRC/"
  for n in APKBUILD deviceinfo modules-initfs; do [ -f "$SRC/$n" ] || { [ -f "$SRC/$n.txt" ] && cp "$SRC/$n.txt" "$SRC/$n"; } || true; done
  if [ -z "$KERNEL_FILE" ]; then
    warn "no kernel apk: the kernel dependency is dropped from the TEMPORARY copy of the APKBUILD (placeholder build)"
    sed -i "/^[[:space:]]*${KERNEL_PKGNAME}[[:space:]]*\$/d" "$SRC/APKBUILD"
  fi

  mkdir -p "${BUILDER_DIR}/etc/abuild"
  openssl genrsa -out "${BUILDER_DIR}/etc/abuild/talkman-ci.rsa" 2048 >/dev/null 2>&1
  openssl rsa -in "${BUILDER_DIR}/etc/abuild/talkman-ci.rsa" -pubout -out "${BUILDER_DIR}/etc/abuild/talkman-ci.rsa.pub" >/dev/null 2>&1
  cp "${BUILDER_DIR}/etc/abuild/talkman-ci.rsa.pub" "${BUILDER_DIR}/etc/apk/keys/"
  printf 'PACKAGER="ci <ci@localhost>"\nPACKAGER_PRIVKEY="/etc/abuild/talkman-ci.rsa"\nCARCH="aarch64"\n' > "${BUILDER_DIR}/etc/abuild.conf"

  ABUILD_PATH=""
  for p in "${BUILDER_DIR}/usr/bin/abuild" "${BUILDER_DIR}/bin/abuild" "${BUILDER_DIR}/sbin/abuild"; do
    if [ -x "$p" ]; then ABUILD_PATH="/${p#"${BUILDER_DIR}/"}"; break; fi
  done

  if [ -n "$ABUILD_PATH" ]; then
    run_chroot "$BUILDER_DIR" /bin/sh -ec "
      export HOME=/root
      export PATH=/usr/sbin:/usr/bin:/sbin:/bin
      cd /build/pkg
      ${ABUILD_PATH} -F checksum
      ${ABUILD_PATH} -F -d
    "
    find "${BUILDER_DIR}/root/packages" -name "${DEVICE_PKG}-*.apk" -exec cp {} "${APK_IN}/" \; 2>/dev/null || true
  fi

  if ! ls "${APK_IN}/${DEVICE_PKG}"-*.apk >/dev/null 2>&1; then
    warn "abuild unavailable or produced no apk; packaging ${DEVICE_PKG} payload directly into ${APK_IN}"
    PKG_STAGE="${WORK_DIR}/pkg-stage"
    rm -rf "$PKG_STAGE"; mkdir -p "$PKG_STAGE/etc/deviceinfo" "$PKG_STAGE/usr/share/mkinitfs/files" "$PKG_STAGE/etc/systemd/system"
    [ -f "$SRC/deviceinfo" ] && cp "$SRC/deviceinfo" "$PKG_STAGE/etc/deviceinfo/deviceinfo"
    cp -a "$SRC/." "$PKG_STAGE/usr/share/device-microsoft-talkman/"
    PKGVER="$(awk -F= '/^pkgver=/{gsub(/["'\'']/,"",$2); print $2; exit}' "$SRC/APKBUILD" || true)"
    PKGREL="$(awk -F= '/^pkgrel=/{gsub(/["'\'']/,"",$2); print $2; exit}' "$SRC/APKBUILD" || true)"
    PKGVER="${PKGVER:-1}"; PKGREL="${PKGREL:-r0}"
    cat > "$PKG_STAGE/.PKGINFO" <<EOF
pkgname = ${DEVICE_PKG}
pkgver = ${PKGVER}-${PKGREL}
pkgdesc = Microsoft Lumia 950 device package (CI fallback)
url = https://postmarketos.org
arch = aarch64
EOF
    tar -czf "${APK_IN}/${DEVICE_PKG}-${PKGVER}-${PKGREL}.apk" -C "$PKG_STAGE" .
    rm -rf "$PKG_STAGE"
  fi
  cleanup_mounts
  rm -rf "$BUILDER_DIR"
else
  warn "no APKBUILD found for ${DEVICE_PKG}; will try to install it from the repositories (the public pmOS repo does not have it)"
fi

log "Preparing the root filesystem (Alpine ${ALPINE_BRANCH} + postmarketOS ${PMOS_BRANCH})"
prepare_tree "$ROOTFS_DIR"
apk_add_noscripts "$ROOTFS_DIR" alpine-base util-linux e2fsprogs ca-certificates openssh-server networkmanager sudo-rs systemd systemd-boot
install_unshare_fallback "$ROOTFS_DIR"

mount -o bind "$BOOT_STAGING" "${ROOTFS_DIR}/boot"; MOUNTED+=("${ROOTFS_DIR}/boot")
mount_api "$ROOTFS_DIR"

[ -z "$KERNEL_FILE" ] || apk_add "$ROOTFS_DIR" "$KERNEL_FILE"
if ls "${APK_IN}/${DEVICE_PKG}"-*.apk >/dev/null 2>&1; then
  apk_add "$ROOTFS_DIR" "${APK_IN}/${DEVICE_PKG}"-*.apk
else
  apk_add "$ROOTFS_DIR" "$DEVICE_PKG"
fi

log "Configuring hostname, fstab, user, SSH, services"
echo "$HOSTNAME_" > "${ROOTFS_DIR}/etc/hostname"
printf 'LABEL=pmOS_root / ext4 defaults 0 1\nLABEL=pmOS_boot /boot vfat defaults,nofail 0 2\n' > "${ROOTFS_DIR}/etc/fstab"
: > "${ROOTFS_DIR}/etc/machine-id"

run_chroot "$ROOTFS_DIR" /bin/sh -ec "
  id -u '${PHONE_USER}' >/dev/null 2>&1 || adduser -D -s /bin/sh '${PHONE_USER}'
  for g in wheel input video audio; do addgroup -S \$g 2>/dev/null || true; addgroup '${PHONE_USER}' \$g 2>/dev/null || true; done
  passwd -l root >/dev/null"
if [ -z "$PHONE_PASSWORD_HASH" ] && [ -n "$PHONE_PASSWORD" ]; then
  PHONE_PASSWORD_HASH="$(printf '%s' "$PHONE_PASSWORD" | openssl passwd -6 -stdin)"
fi
if [ -n "$PHONE_PASSWORD_HASH" ]; then
  printf '%s:%s\n' "$PHONE_USER" "$PHONE_PASSWORD_HASH" | run_chroot "$ROOTFS_DIR" chpasswd -e
fi
grep -qs '^%wheel' "${ROOTFS_DIR}/etc/sudoers" 2>/dev/null || echo '%wheel ALL=(ALL:ALL) ALL' >> "${ROOTFS_DIR}/etc/sudoers"

if [ -n "$PHONE_SSH_PUBKEY" ]; then
  USER_HOME="$(run_chroot "$ROOTFS_DIR" /bin/sh -c "eval echo ~${PHONE_USER}")"
  mkdir -p "${ROOTFS_DIR}${USER_HOME}/.ssh"
  printf '%s\n' "$PHONE_SSH_PUBKEY" > "${ROOTFS_DIR}${USER_HOME}/.ssh/authorized_keys"
  chmod 700 "${ROOTFS_DIR}${USER_HOME}/.ssh"; chmod 600 "${ROOTFS_DIR}${USER_HOME}/.ssh/authorized_keys"
  run_chroot "$ROOTFS_DIR" chown -R "${PHONE_USER}:${PHONE_USER}" "${USER_HOME}/.ssh"
fi

cat > "${ROOTFS_DIR}/etc/systemd/system/talkman-ssh-hostkeys.service" <<'UNIT'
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
for u in NetworkManager.service sshd.service talkman-ssh-hostkeys.service; do
  run_chroot "$ROOTFS_DIR" systemctl enable "$u" || warn "could not enable $u (unit name differs in this release?)"
done

log "Installed versions"
run_apk --root "$ROOTFS_DIR" info -v "$DEVICE_PKG" "$KERNEL_PKGNAME" 2>&1 || true

log "Collecting staged boot artifacts into ${OUT_DIR}/boot"
rm -rf "${OUT_DIR}/boot"; mkdir -p "${OUT_DIR}/boot"
cp -aL "${BOOT_STAGING}/." "${OUT_DIR}/boot/" 2>/dev/null || true
for pair in "vmlinuz:vmlinuz*" "initramfs:initramfs*"; do
  want="${pair%%:*}"; pat="${pair#*:}"
  if [ ! -e "${OUT_DIR}/boot/${want}" ]; then
    f="$(ls -1 "${OUT_DIR}/boot"/$pat 2>/dev/null | grep -v -- '-extra' | sort -V | tail -n1 || true)"
    [ -z "$f" ] || cp "$f" "${OUT_DIR}/boot/${want}"
  fi
done
[ -e "${OUT_DIR}/boot/vmlinuz" ] || warn "no kernel in boot staging: this image cannot boot without one"

cleanup_mounts
rm -f "${ROOTFS_DIR}/usr/bin/qemu-aarch64-static" "${ROOTFS_DIR}/etc/resolv.conf"
rm -rf "${ROOTFS_DIR}/var/cache/apk/"* "${ROOTFS_DIR}/tmp/"* 2>/dev/null || true
find "${ROOTFS_DIR}/proc" "${ROOTFS_DIR}/sys" "${ROOTFS_DIR}/dev" -mindepth 1 -maxdepth 1 2>/dev/null | head -n1 | grep -q . \
  && die "proc/sys/dev in the image tree are not empty: a mount was left behind"

log "Creating ext4 rootfs image: ${IMG_PATH} (${ROOTFS_SIZE_MB} MiB, label=${ROOTFS_LABEL})"
rm -f "$IMG_PATH"; truncate -s "${ROOTFS_SIZE_MB}M" "$IMG_PATH"
mkfs.ext4 -q -F -L "$ROOTFS_LABEL" -d "$ROOTFS_DIR" "$IMG_PATH"
( cd "$OUT_DIR" && sha256sum "$(basename "$IMG_PATH")" > SHA256SUMS )

if [ -f "${ROOT_DIR}/scripts/verify-talkman-rootfs.sh" ]; then
  log "Running rootfs verification"
  bash "${ROOT_DIR}/scripts/verify-talkman-rootfs.sh" "$IMG_PATH" "${OUT_DIR}/boot"
fi
log "Build complete: ${IMG_PATH}"
