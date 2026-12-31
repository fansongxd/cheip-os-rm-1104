#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK_DIR="${WORK_DIR:-${ROOT_DIR}/.work-rootfs}"
OUT_DIR="${OUT_DIR:-${ROOT_DIR}/out}"

ROOTFS_SIZE_MB="${ROOTFS_SIZE_MB:-3072}"
ROOTFS_LABEL="${ROOTFS_LABEL:-pmOS_root}"
DEVICE_PKG="${DEVICE_PKG:-device-microsoft-talkman}"
PHONE_USER="${PHONE_USER:-user}"
PHONE_SSH_PUBKEY="${PHONE_SSH_PUBKEY:-}"
PHONE_PASSWORD="${PHONE_PASSWORD:-}"

ALPINE_MIRROR="${ALPINE_MIRROR:-http://dl-cdn.alpinelinux.org/alpine}"
ALPINE_BRANCH="${ALPINE_BRANCH:-edge}"
PMOS_MIRROR="${PMOS_MIRROR:-http://mirror.postmarketos.org/postmarketos}"
PMOS_BRANCH="${PMOS_BRANCH:-v26.06}"
PMOS_SYSTEMD_REPO="${PMOS_SYSTEMD_REPO:-http://mirror.postmarketos.org/postmarketos/extra-repos/systemd/v26.06}"

KERNEL_APK_URL="${KERNEL_APK_URL:-}"
KERNEL_APK_SHA256="${KERNEL_APK_SHA256:-}"

ROOTFS_DIR="${WORK_DIR}/rootfs"
BOOT_STAGING="${WORK_DIR}/boot-staging"
APK_CACHE="${WORK_DIR}/apk-cache"
ABUILD_HOME="${WORK_DIR}/abuild"
HOST_ALPINE_DIR="${WORK_DIR}/alpine-host"
IMG_PATH="${OUT_DIR}/microsoft-talkman-root.img"

log() {
  printf '[%s] %s\n' "$(date -u '+%H:%M:%S')" "$*"
}

cleanup_mounts() {
  for mp in \
    "${ROOTFS_DIR}/boot" \
    "${ROOTFS_DIR}/dev/pts" \
    "${ROOTFS_DIR}/dev" \
    "${ROOTFS_DIR}/proc" \
    "${ROOTFS_DIR}/sys" \
    "${ROOTFS_DIR}/tmp" \
    "${HOST_ALPINE_DIR}/host-work" \
    "${HOST_ALPINE_DIR}/proc" \
    "${HOST_ALPINE_DIR}/dev"
  do
    if mountpoint -q "$mp" 2>/dev/null; then
      umount -lf "$mp" 2>/dev/null || true
    fi
  done
}
trap cleanup_mounts EXIT

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing required host command: $1" >&2
    exit 1
  }
}

run_apk() {
  if [ "${USE_CHROOT_APK:-0}" = "1" ]; then
    mkdir -p "${HOST_ALPINE_DIR}/host-work" "${HOST_ALPINE_DIR}/proc" "${HOST_ALPINE_DIR}/dev"
    mountpoint -q "${HOST_ALPINE_DIR}/host-work" || mount --bind "$WORK_DIR" "${HOST_ALPINE_DIR}/host-work"
    mountpoint -q "${HOST_ALPINE_DIR}/proc" || mount -t proc proc "${HOST_ALPINE_DIR}/proc"
    mountpoint -q "${HOST_ALPINE_DIR}/dev" || mount --bind /dev "${HOST_ALPINE_DIR}/dev"

    local args=() a mapped
    for a in "$@"; do
      case "$a" in
        "${WORK_DIR}"*)
          mapped="/host-work${a#${WORK_DIR}}"
          args+=("$mapped")
          ;;
        *)
          args+=("$a")
          ;;
      esac
    done
    chroot "$HOST_ALPINE_DIR" /bin/apk "${args[@]}"
  else
    apk "$@"
  fi
}

bootstrap_host_apk() {
  if command -v apk >/dev/null 2>&1; then
    USE_CHROOT_APK=0
    return 0
  fi

  if command -v apt-get >/dev/null 2>&1; then
    log "Host apk not found; trying apt-get install apk-tools"
    if apt-get update -qq && apt-get install -y --no-install-recommends apk-tools; then
      if command -v apk >/dev/null 2>&1; then
        USE_CHROOT_APK=0
        return 0
      fi
    fi
  fi

  require_cmd tar
  require_cmd curl
  local host_arch tarball tmp_dir
  host_arch="$(uname -m)"
  case "$host_arch" in
    x86_64|aarch64) ;;
    *)
      echo "Unsupported host architecture for apk bootstrap: ${host_arch}" >&2
      exit 1
      ;;
  esac

  log "Bootstrapping Alpine minirootfs chroot for apk on ${host_arch}"
  rm -rf "$HOST_ALPINE_DIR"
  mkdir -p "$HOST_ALPINE_DIR"
  tmp_dir="$(mktemp -d)"
  tarball="$(curl -fsSL "${ALPINE_MIRROR}/${ALPINE_BRANCH}/releases/${host_arch}/latest-releases.yaml" \
    | awk "/file: alpine-minirootfs-.*-${host_arch}\\.tar\\.gz/{print \$2; exit}")"
  if [ -z "$tarball" ]; then
    rm -rf "$tmp_dir"
    echo "Failed to resolve Alpine minirootfs tarball for ${host_arch}" >&2
    exit 1
  fi

  curl -fsSL "${ALPINE_MIRROR}/${ALPINE_BRANCH}/releases/${host_arch}/${tarball}" -o "${tmp_dir}/rootfs.tar.gz"
  tar -xzf "${tmp_dir}/rootfs.tar.gz" -C "$HOST_ALPINE_DIR"
  rm -rf "$tmp_dir"

  if [ ! -x "${HOST_ALPINE_DIR}/bin/apk" ]; then
    echo "Failed to locate /bin/apk inside extracted Alpine minirootfs" >&2
    exit 1
  fi

  USE_CHROOT_APK=1
}

USE_CHROOT_APK=0
bootstrap_host_apk
require_cmd qemu-aarch64-static
require_cmd mkfs.ext4
require_cmd curl
require_cmd sha256sum

mkdir -p "$WORK_DIR" "$OUT_DIR" "$ROOTFS_DIR" "$BOOT_STAGING" "$APK_CACHE" "$ABUILD_HOME"
cleanup_mounts

log "Preparing Alpine/postmarketOS repositories for aarch64"
mkdir -p "${ROOTFS_DIR}/etc/apk" "${ROOTFS_DIR}/etc/abuild" "${ROOTFS_DIR}/usr/bin"
cp /usr/bin/qemu-aarch64-static "${ROOTFS_DIR}/usr/bin/qemu-aarch64-static"

cat > "${ROOTFS_DIR}/etc/apk/repositories" <<EOF
${ALPINE_MIRROR}/${ALPINE_BRANCH}/main
${ALPINE_MIRROR}/${ALPINE_BRANCH}/community
${PMOS_MIRROR}/master
${PMOS_MIRROR}/${PMOS_BRANCH}
EOF

if [ -n "$PMOS_SYSTEMD_REPO" ]; then
  printf '%s\n' "$PMOS_SYSTEMD_REPO" >> "${ROOTFS_DIR}/etc/apk/repositories"
fi

log "Initializing apk rootfs"
run_apk --arch aarch64 \
  --root "$ROOTFS_DIR" \
  --cache-dir "$APK_CACHE" \
  --initdb \
  --no-interactive

run_apk --arch aarch64 \
  --root "$ROOTFS_DIR" \
  --cache-dir "$APK_CACHE" \
  --repositories-file "${ROOTFS_DIR}/etc/apk/repositories" \
  --allow-untrusted \
  --no-interactive \
  add \
    alpine-base \
    util-linux \
    e2fsprogs \
    ca-certificates \
    openssh-server \
    networkmanager \
    sudo-rs \
    systemd \
    systemd-boot

if [ ! -e "${ROOTFS_DIR}/usr/sbin/losetup" ] && [ -e "${ROOTFS_DIR}/bin/busybox" ]; then
  ln -sf /bin/busybox "${ROOTFS_DIR}/usr/sbin/losetup"
fi

if [ -n "$KERNEL_APK_URL" ]; then
  KERNEL_APK_FILE="${WORK_DIR}/kernel-override.apk"
  log "Downloading kernel APK override"
  curl -fsSL "$KERNEL_APK_URL" -o "$KERNEL_APK_FILE"
  if [ -n "$KERNEL_APK_SHA256" ]; then
    echo "${KERNEL_APK_SHA256}  ${KERNEL_APK_FILE}" | sha256sum -c -
  fi
  run_apk --arch aarch64 \
    --root "$ROOTFS_DIR" \
    --cache-dir "$APK_CACHE" \
    --allow-untrusted \
    --no-interactive \
    add "$KERNEL_APK_FILE"
fi

DEVICE_PKG_DIR=""
for cand in \
  "${ROOT_DIR}/device/${DEVICE_PKG}" \
  "${ROOT_DIR}/hybris/device/${DEVICE_PKG}" \
  "${ROOT_DIR}/packages/device/${DEVICE_PKG}"
do
  if [ -f "${cand}/APKBUILD" ]; then
    DEVICE_PKG_DIR="$cand"
    break
  fi
done

if [ -n "$DEVICE_PKG_DIR" ]; then
  log "Building local device package from ${DEVICE_PKG_DIR}"
  rm -rf "${ABUILD_HOME}/pkgsrc"
  mkdir -p "${ABUILD_HOME}/pkgsrc"
  cp -a "${DEVICE_PKG_DIR}/." "${ABUILD_HOME}/pkgsrc/"

  if [ ! -f "${ABUILD_HOME}/id_rsa" ]; then
    openssl genrsa -out "${ABUILD_HOME}/id_rsa" 2048 >/dev/null 2>&1
    openssl rsa -in "${ABUILD_HOME}/id_rsa" -pubout -out "${ABUILD_HOME}/id_rsa.pub" >/dev/null 2>&1
  fi

  KEY_NAME="talkman-ci.rsa"
  cp "${ABUILD_HOME}/id_rsa" "${ROOTFS_DIR}/etc/abuild/${KEY_NAME}"
  cp "${ABUILD_HOME}/id_rsa.pub" "${ROOTFS_DIR}/etc/abuild/${KEY_NAME}.pub"
  cp "${ABUILD_HOME}/id_rsa.pub" "${ROOTFS_DIR}/etc/apk/keys/${KEY_NAME}.pub"

  cat > "${ROOTFS_DIR}/etc/abuild.conf" <<EOF
PACKAGER_PRIVKEY="/etc/abuild/${KEY_NAME}"
CARCH="aarch64"
CTARGET="aarch64"
JOBS="$(nproc)"
EOF

  mkdir -p "${ROOTFS_DIR}/tmp/pkgsrc"
  cp -a "${ABUILD_HOME}/pkgsrc/." "${ROOTFS_DIR}/tmp/pkgsrc/"

  mount -t tmpfs -o size=512m tmpfs "${ROOTFS_DIR}/tmp"
  mount -t proc proc "${ROOTFS_DIR}/proc"
  mount -t sysfs sysfs "${ROOTFS_DIR}/sys"
  mount --bind /dev "${ROOTFS_DIR}/dev"
  mount --bind /dev/pts "${ROOTFS_DIR}/dev/pts"
  mount --bind "$BOOT_STAGING" "${ROOTFS_DIR}/boot"

  chroot "$ROOTFS_DIR" /bin/sh -lc '
    set -e
    cd /tmp/pkgsrc
    export HOME=/root
    abuild -F -r || abuild -F -d
    find /root/packages -name "*.apk" -exec cp {} /tmp/ \;
  '

  LOCAL_APKS=()
  while IFS= read -r -d '' apk_file; do
    LOCAL_APKS+=("$apk_file")
  done < <(find "${ROOTFS_DIR}/tmp" -maxdepth 1 -name '*.apk' -print0)

  if [ "${#LOCAL_APKS[@]}" -gt 0 ]; then
    run_apk --arch aarch64 \
      --root "$ROOTFS_DIR" \
      --cache-dir "$APK_CACHE" \
      --allow-untrusted \
      --no-interactive \
      add "${LOCAL_APKS[@]}"
  fi
else
  log "No local APKBUILD found for ${DEVICE_PKG}; installing from configured repos"
  mount -t tmpfs -o size=512m tmpfs "${ROOTFS_DIR}/tmp"
  mount -t proc proc "${ROOTFS_DIR}/proc"
  mount -t sysfs sysfs "${ROOTFS_DIR}/sys"
  mount --bind /dev "${ROOTFS_DIR}/dev"
  mount --bind /dev/pts "${ROOTFS_DIR}/dev/pts"
  mount --bind "$BOOT_STAGING" "${ROOTFS_DIR}/boot"

  run_apk --arch aarch64 \
    --root "$ROOTFS_DIR" \
    --cache-dir "$APK_CACHE" \
    --repositories-file "${ROOTFS_DIR}/etc/apk/repositories" \
    --allow-untrusted \
    --no-interactive \
    add "$DEVICE_PKG"
fi

log "Configuring user and SSH authorized_keys"
chroot "$ROOTFS_DIR" /bin/sh -lc "
  set -e
  if ! id -u '${PHONE_USER}' >/dev/null 2>&1; then
    adduser -D -s /bin/sh '${PHONE_USER}'
  fi
  if [ -n '${PHONE_PASSWORD}' ]; then
    printf '%s\n%s\n' '${PHONE_PASSWORD}' '${PHONE_PASSWORD}' | passwd '${PHONE_USER}'
    printf '%s\n%s\n' '${PHONE_PASSWORD}' '${PHONE_PASSWORD}' | passwd root
  fi
"

if [ -n "$PHONE_SSH_PUBKEY" ]; then
  USER_HOME="$(chroot "$ROOTFS_DIR" /bin/sh -lc "eval echo ~${PHONE_USER}")"
  mkdir -p "${ROOTFS_DIR}${USER_HOME}/.ssh"
  printf '%s\n' "$PHONE_SSH_PUBKEY" > "${ROOTFS_DIR}${USER_HOME}/.ssh/authorized_keys"
  chmod 700 "${ROOTFS_DIR}${USER_HOME}/.ssh"
  chmod 600 "${ROOTFS_DIR}${USER_HOME}/.ssh/authorized_keys"
  chroot "$ROOTFS_DIR" /bin/sh -lc "chown -R ${PHONE_USER}:${PHONE_USER} '${USER_HOME}/.ssh'"
fi

log "Collecting staged boot artifacts into ${OUT_DIR}/boot"
rm -rf "${OUT_DIR}/boot"
mkdir -p "${OUT_DIR}/boot"
cp -a "${BOOT_STAGING}/." "${OUT_DIR}/boot/"

log "Printing installed versions"
run_apk --root "$ROOTFS_DIR" info -d -e "$DEVICE_PKG" linux-postmarketos-qcom-msm8994 || true

log "Creating ext4 rootfs image: ${IMG_PATH} (${ROOTFS_SIZE_MB} MiB, label=${ROOTFS_LABEL})"
rm -f "$IMG_PATH"
truncate -s "${ROOTFS_SIZE_MB}M" "$IMG_PATH"
mkfs.ext4 -F -L "$ROOTFS_LABEL" -d "$ROOTFS_DIR" "$IMG_PATH"

cleanup_mounts

if [ -f "${ROOT_DIR}/scripts/verify-talkman-rootfs.sh" ]; then
  log "Running rootfs verification"
  bash "${ROOT_DIR}/scripts/verify-talkman-rootfs.sh"
fi

log "Build complete: ${IMG_PATH}"
