#!/usr/bin/env bash
# build-talkman-rootfs.sh (no-abuild direct packaging; same variables, same flow)
set -euo pipefail

# ==============================================================================
# 1. CẤU HÌNH BIẾN (giữ nguyên tên biến gốc của bạn)
# ==============================================================================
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
PMOS_REPO="${PMOS_REPO:-v26.06}"
PMOS_SYSTEMD_REPO="${PMOS_SYSTEMD_REPO:-${PMOS_MIRROR}/extra-repos/systemd/${PMOS_REPO}}"

ARCH="${ARCH:-aarch64}"
HOST_ARCH="$(uname -m)"
APK_STATIC_URL="${APK_STATIC_URL:-}"

KERNEL_APK="${KERNEL_APK:-${ROOT_DIR}/work-in/kernel.apk}"
USE_ABUILD_IN_CHROOT="${USE_ABUILD_IN_CHROOT:-0}"

# ==============================================================================
# 2. HÀM TIỆN ÍCH
# ==============================================================================
log()  { printf '[build-talkman-rootfs] %s\n' "$*" >&2; }
die()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "Thiếu lệnh trên host: $1"; }

need mke2fs
need truncate
need tar
need curl

mkdir -p "$WORK_DIR" "$OUT_DIR"

HOST_ALPINE_DIR="${WORK_DIR}/.tools/alpine-host"
APK_STATIC="${WORK_DIR}/.tools/apk.static"
mkdir -p "$(dirname "$APK_STATIC")"

USE_CHROOT_APK=0
APK_BIN="/sbin/apk"

resolve_apk_static_url() {
    local arch="$1"
    local idx_dir="${WORK_DIR}/.tools/apkindex-${arch}"
    rm -rf "$idx_dir"
    mkdir -p "$idx_dir"
    curl -fsSL --retry 3 "${ALPINE_MIRROR}/${ALPINE_BRANCH}/main/${arch}/APKINDEX.tar.gz" -o "${idx_dir}/APKINDEX.tar.gz"
    tar -xzf "${idx_dir}/APKINDEX.tar.gz" -C "$idx_dir" APKINDEX
    local ver
    ver="$(awk -F: '/^P:apk-tools-static$/{found=1} found && /^V:/{print $2; exit}' "${idx_dir}/APKINDEX")"
    rm -rf "$idx_dir"
    [[ -n "$ver" ]] || return 1
    printf '%s\n' "${ALPINE_MIRROR}/${ALPINE_BRANCH}/main/${arch}/apk-tools-static-${ver}.apk"
}

bootstrap_chroot_apk() {
    local arch="$1"
    log "Fallback: tải Alpine ${ALPINE_BRANCH} minirootfs cho ${arch} để chạy apk trong chroot..."
    rm -rf "$HOST_ALPINE_DIR"
    mkdir -p "$HOST_ALPINE_DIR"
    local tmp_dir tarball
    tmp_dir="$(mktemp -d)"
    tarball="$(curl -fsSL --retry 3 "${ALPINE_MIRROR}/${ALPINE_BRANCH}/releases/${arch}/latest-releases.yaml" \
        | awk "/file: alpine-minirootfs-.*-${arch}\\.tar\\.gz/{print \$2; exit}")"
    [[ -n "$tarball" ]] || { rm -rf "$tmp_dir"; die "Không xác định được minirootfs cho ${arch}"; }
    curl -fsSL --retry 3 "${ALPINE_MIRROR}/${ALPINE_BRANCH}/releases/${arch}/${tarball}" -o "${tmp_dir}/rootfs.tar.gz"
    tar -xzf "${tmp_dir}/rootfs.tar.gz" -C "$HOST_ALPINE_DIR"
    rm -rf "$tmp_dir"
    [[ -f /etc/resolv.conf ]] && cp -f /etc/resolv.conf "${HOST_ALPINE_DIR}/etc/resolv.conf"

    local p
    for p in /sbin/apk /usr/sbin/apk /bin/apk /usr/bin/apk; do
        if chroot "$HOST_ALPINE_DIR" "$p" --version >/dev/null 2>&1; then
            APK_BIN="$p"
            USE_CHROOT_APK=1
            log "Dùng ${APK_BIN} trong chroot minirootfs"
            return 0
        fi
    done
    die "Không tìm thấy apk chạy được trong minirootfs"
}

if ! command -v apk >/dev/null 2>&1; then
    if [[ ! -x "$APK_STATIC" ]]; then
        url="$APK_STATIC_URL"
        if [[ -z "$url" ]]; then
            url="$(resolve_apk_static_url "$HOST_ARCH" || true)"
        fi
        if [[ -n "$url" ]]; then
            log "Tải apk-tools-static từ ${url} ..."
            tmp_apk="${WORK_DIR}/.tools/apk-tools-static.apk"
            if curl -fsSL --retry 3 -o "$tmp_apk" "$url"; then
                tar -xzf "$tmp_apk" -C "${WORK_DIR}/.tools"
                mv -f "${WORK_DIR}/.tools/sbin/apk.static" "$APK_STATIC" 2>/dev/null || \
                    mv -f "${WORK_DIR}/.tools/apk.static" "$APK_STATIC" 2>/dev/null || true
                rm -f "$tmp_apk"
                if [[ -x "$APK_STATIC" ]]; then
                    chmod +x "$APK_STATIC"
                fi
            else
                rm -f "$tmp_apk"
            fi
        fi
    fi

    if [[ -x "$APK_STATIC" ]]; then
        APK_CMD=("$APK_STATIC")
    else
        bootstrap_chroot_apk "$HOST_ARCH"
    fi
else
    APK_CMD=(apk)
fi

run_apk_rootfs() {
    local rootfs="$1"
    shift
    if [[ "$USE_CHROOT_APK" == "1" ]]; then
        mkdir -p "${HOST_ALPINE_DIR}/host-work" "${HOST_ALPINE_DIR}/proc" "${HOST_ALPINE_DIR}/dev"
        mountpoint -q "${HOST_ALPINE_DIR}/host-work" || mount --rbind "$WORK_DIR" "${HOST_ALPINE_DIR}/host-work"
        mount --make-rprivate "${HOST_ALPINE_DIR}/host-work" 2>/dev/null || true
        mountpoint -q "${HOST_ALPINE_DIR}/proc" || mount -t proc proc "${HOST_ALPINE_DIR}/proc"
        mountpoint -q "${HOST_ALPINE_DIR}/dev" || mount --bind /dev "${HOST_ALPINE_DIR}/dev"

        local mapped_root="$rootfs"
        case "$rootfs" in
            "${WORK_DIR}"*) mapped_root="/host-work${rootfs#"${WORK_DIR}"}" ;;
        esac

        local args=() a
        for a in "$@"; do
            case "$a" in
                "${WORK_DIR}"*) args+=("/host-work${a#"${WORK_DIR}"}") ;;
                *)              args+=("$a") ;;
            esac
        done
        chroot "$HOST_ALPINE_DIR" "$APK_BIN" --root "$mapped_root" "${args[@]}"
    else
        "${APK_CMD[@]}" --root "$rootfs" "$@"
    fi
}

cleanup_host_apk_mounts() {
    if [[ "$USE_CHROOT_APK" == "1" ]]; then
        for mp in "${HOST_ALPINE_DIR}/host-work" "${HOST_ALPINE_DIR}/proc" "${HOST_ALPINE_DIR}/dev"; do
            mountpoint -q "$mp" 2>/dev/null && umount -R "$mp" 2>/dev/null || umount -l "$mp" 2>/dev/null || true
        done
    fi
}
trap cleanup_host_apk_mounts EXIT

copy_talkman_payload() {
    local src="$1" dst="$2"
    mkdir -p "$dst/usr/libexec" "$dst/usr/lib/systemd/system" "$dst/usr/lib/udev/rules.d" "$dst/usr/share/mkinitfs/modules"
    local f
    while IFS= read -r -d '' f; do
        local base
        base="$(basename "$f")"
        case "$base" in
            talkman-*.sh)
                cp -f "$f" "$dst/usr/libexec/${base}"
                chmod 0755 "$dst/usr/libexec/${base}"
                ;;
            talkman-*.service|talkman-*.timer)
                cp -f "$f" "$dst/usr/lib/systemd/system/${base}"
                chmod 0644 "$dst/usr/lib/systemd/system/${base}"
                ;;
            *bluetooth*.rules|90-talkman-bluetooth-off.rules)
                cp -f "$f" "$dst/usr/lib/udev/rules.d/90-talkman-bluetooth-off.rules"
                chmod 0644 "$dst/usr/lib/udev/rules.d/90-talkman-bluetooth-off.rules"
                ;;
            *modules*|modules-initfs)
                cp -f "$f" "$dst/usr/share/mkinitfs/modules/00-device-microsoft-talkman.modules"
                chmod 0644 "$dst/usr/share/mkinitfs/modules/00-device-microsoft-talkman.modules"
                ;;
        esac
    done < <(find "$src" -maxdepth 3 -type f -print0)
}

# ==============================================================================
# 3. KHỞI TẠO ROOTFS VÀ CẤU HÌNH REPOSITORY
# ==============================================================================
log "Chuẩn bị rootfs tại ${WORK_DIR} (${ARCH})"
rm -rf "${WORK_DIR}/rootfs"
ROOTFS="${WORK_DIR}/rootfs"
mkdir -p "$ROOTFS"/{etc/apk,dev,proc,sys,tmp,root,home,var/cache/apk,usr/bin,usr/sbin,bin,sbin}

chmod 1777 "${ROOTFS}/tmp"

cat > "${ROOTFS}/etc/apk/repositories" <<EOF
${ALPINE_MIRROR}/${ALPINE_BRANCH}/main
${ALPINE_MIRROR}/${ALPINE_BRANCH}/community
${PMOS_MIRROR}/${PMOS_REPO}
EOF
if [[ -n "$PMOS_SYSTEMD_REPO" ]]; then
    printf '%s\n' "$PMOS_SYSTEMD_REPO" >> "${ROOTFS}/etc/apk/repositories"
fi

cat > "${ROOTFS}/etc/apk/arch" <<EOF
${ARCH}
EOF

mkdir -p "${ROOTFS}/etc/apk/keys"

shopt -s nullglob
for k in /etc/apk/keys/*.pub "${HOST_ALPINE_DIR}/etc/apk/keys"/*.pub; do
    cp -f "$k" "${ROOTFS}/etc/apk/keys/" || true
done
shopt -u nullglob

# ==============================================================================
# 4. CÀI PACKAGE TRỰC TIẾP VÀO ROOTFS (KHÔNG DÙNG ABUILD)
# ==============================================================================
PACKAGES=(
    alpine-base
    alpine-release
    busybox
    openssh
    openssh-server
    ca-certificates
    curl
    bash
    doas
    sudo
    e2fsprogs
    shadow
    util-linux
    systemd
    postmarketos-base
    postmarketos-base-systemd
    postmarketos-base-apk
    "${DEVICE_PKG}"
)

if [[ -n "$DEVICE_DIR" && -d "$DEVICE_DIR" ]]; then
    FILTERED_PKGS=()
    for pkg in "${PACKAGES[@]}"; do
        [[ "$pkg" == "$DEVICE_PKG" ]] && continue
        FILTERED_PKGS+=("$pkg")
    done
    PACKAGES=("${FILTERED_PKGS[@]}")
fi

log "Cài đặt ${#PACKAGES[@]} gói vào rootfs..."
run_apk_rootfs "$ROOTFS" add \
    --arch "$ARCH" \
    --initdb \
    --no-cache \
    --allow-untrusted \
    --repositories-file "${ROOTFS}/etc/apk/repositories" \
    --keys-dir "${ROOTFS}/etc/apk/keys" \
    "${PACKAGES[@]}" || {
        log "Cài đặt gói đầy đủ thất bại, thử lại không có systemd..."
        run_apk_rootfs "$ROOTFS" add \
            --arch "$ARCH" \
            --initdb \
            --no-cache \
            --allow-untrusted \
            --repositories-file "${ROOTFS}/etc/apk/repositories" \
            --keys-dir "${ROOTFS}/etc/apk/keys" \
            alpine-base openssh ca-certificates bash shadow util-linux
    }

if [[ -n "$KERNEL_APK" && -f "$KERNEL_APK" ]]; then
    log "Cài kernel APK từ ${KERNEL_APK}..."
    cp -f "$KERNEL_APK" "${WORK_DIR}/kernel-override.apk"
    run_apk_rootfs "$ROOTFS" add \
        --arch "$ARCH" \
        --no-cache \
        --allow-untrusted \
        "${WORK_DIR}/kernel-override.apk" || log "CẢNH BÁO: cài kernel APK thất bại"
fi

# ==============================================================================
# 5. ĐÓNG GÓI TRỰC TIẾP TỪ DEVICE_DIR (NO-ABUILD)
# ==============================================================================
if [[ -n "$DEVICE_DIR" && -d "$DEVICE_DIR" ]]; then
    log "Direct packaging từ DEVICE_DIR=${DEVICE_DIR} (không dùng abuild)..."

    for overlay in \
        "${DEVICE_DIR}/files" \
        "${DEVICE_DIR}/rootfs-overlay" \
        "${DEVICE_DIR}/overlay"
    do
        if [[ -d "$overlay" ]]; then
            log "Copy overlay: $overlay -> $ROOTFS"
            cp -a "$overlay"/. "$ROOTFS"/
        fi
    done

    copy_talkman_payload "$DEVICE_DIR" "$ROOTFS"

    if [[ -d "${DEVICE_DIR}/boot" ]]; then
        mkdir -p "${ROOTFS}/boot"
        cp -a "${DEVICE_DIR}/boot"/. "${ROOTFS}/boot"/
    fi
    if [[ -d "${DEVICE_DIR}/lib/modules" ]]; then
        mkdir -p "${ROOTFS}/lib/modules"
        cp -a "${DEVICE_DIR}/lib/modules"/. "${ROOTFS}/lib/modules"/
    fi
    if [[ -d "${DEVICE_DIR}/usr/share" ]]; then
        mkdir -p "${ROOTFS}/usr/share"
        cp -a "${DEVICE_DIR}/usr/share"/. "${ROOTFS}/usr/share"/
    fi
    if [[ -f "${DEVICE_DIR}/deviceinfo" ]]; then
        mkdir -p "${ROOTFS}/usr/share/deviceinfo"
        cp -f "${DEVICE_DIR}/deviceinfo" "${ROOTFS}/usr/share/deviceinfo/deviceinfo"
        if [[ -e "${ROOTFS}/etc/deviceinfo" && ! -d "${ROOTFS}/etc/deviceinfo" ]]; then
            rm -f "${ROOTFS}/etc/deviceinfo"
        fi
        mkdir -p "${ROOTFS}/etc/deviceinfo"
        cp -f "${DEVICE_DIR}/deviceinfo" "${ROOTFS}/etc/deviceinfo/deviceinfo"
    fi
fi

# Đảm bảo /sbin/init trỏ tới file thực tồn tại (ưu tiên systemd)
rm -f "${ROOTFS}/sbin/init"
if [[ -x "${ROOTFS}/usr/lib/systemd/systemd" ]]; then
    ln -sf /usr/lib/systemd/systemd "${ROOTFS}/sbin/init"
elif [[ -x "${ROOTFS}/lib/systemd/systemd" ]]; then
    ln -sf /lib/systemd/systemd "${ROOTFS}/sbin/init"
elif [[ -x "${ROOTFS}/bin/systemd" ]]; then
    ln -sf /bin/systemd "${ROOTFS}/sbin/init"
elif [[ -x "${ROOTFS}/bin/busybox" ]]; then
    ln -sf /bin/busybox "${ROOTFS}/sbin/init"
fi

# ==============================================================================
# 6. CẤU HÌNH HOSTNAME, FSTAB, USER, SSH, PASSWORD
# ==============================================================================
log "Cấu hình hostname, fstab, user=${PHONE_USER}, SSH..."
echo "$HOSTNAME_" > "${ROOTFS}/etc/hostname"
cat > "${ROOTFS}/etc/hosts" <<EOF
127.0.0.1   localhost ${HOSTNAME_}
::1         localhost ip6-localhost ip6-loopback
EOF

cat > "${ROOTFS}/etc/fstab" <<EOF
LABEL=${ROOTFS_LABEL} / ext4 defaults 0 1
LABEL=pmOS_boot /boot vfat defaults,nofail 0 2
EOF

if ! grep -q "^${PHONE_USER}:" "${ROOTFS}/etc/passwd" 2>/dev/null; then
    echo "${PHONE_USER}:x:1000:1000:${PHONE_USER}:/home/${PHONE_USER}:/bin/sh" >> "${ROOTFS}/etc/passwd"
    echo "${PHONE_USER}:x:1000:" >> "${ROOTFS}/etc/group"
    echo "${PHONE_USER}:!:19000:0:99999:7:::" >> "${ROOTFS}/etc/shadow"
    echo "${PHONE_USER}:!::" >> "${ROOTFS}/etc/gshadow" 2>/dev/null || true
fi

mkdir -p "${ROOTFS}/home/${PHONE_USER}"
chown -R 1000:1000 "${ROOTFS}/home/${PHONE_USER}" 2>/dev/null || true

if [[ -f "${ROOTFS}/etc/shadow" ]]; then
    python3 - "${ROOTFS}/etc/shadow" <<'PY'
import sys
path = sys.argv[1]
lines = open(path).read().splitlines()
out = []
for line in lines:
    parts = line.split(':')
    if parts and parts[0] == 'root':
        if len(parts) > 1 and not parts[1].startswith('!'):
            parts[1] = '!' + parts[1]
        out.append(':'.join(parts))
    else:
        out.append(line)
open(path, 'w').write('\n'.join(out) + '\n')
PY
fi

if [[ -n "$PHONE_PASSWORD_HASH" ]]; then
    log "Dùng PHONE_PASSWORD_HASH có sẵn"
    python3 - "$ROOTFS/etc/shadow" "$PHONE_USER" "$PHONE_PASSWORD_HASH" <<'PY'
import sys
path, user, h = sys.argv[1], sys.argv[2], sys.argv[3]
lines = open(path).read().splitlines()
out = []
found = False
for line in lines:
    parts = line.split(':')
    if parts[0] == user:
        parts[1] = h
        out.append(':'.join(parts))
        found = True
    else:
        out.append(line)
if not found:
    out.append(f"{user}:{h}:19000:0:99999:7:::")
open(path, 'w').write('\n'.join(out) + '\n')
PY
elif [[ -n "$PHONE_PASSWORD" ]]; then
    log "Sinh hash SHA-512 từ PHONE_PASSWORD"
    if command -v openssl >/dev/null 2>&1; then
        HASH="$(openssl passwd -6 "$PHONE_PASSWORD")"
    elif command -v mkpasswd >/dev/null 2>&1; then
        HASH="$(mkpasswd -m sha-512 "$PHONE_PASSWORD")"
    else
        die "Cần openssl hoặc mkpasswd để băm PHONE_PASSWORD, hoặc truyền PHONE_PASSWORD_HASH"
    fi
    python3 - "$ROOTFS/etc/shadow" "$PHONE_USER" "$HASH" <<'PY'
import sys
path, user, h = sys.argv[1], sys.argv[2], sys.argv[3]
lines = open(path).read().splitlines()
out = []
found = False
for line in lines:
    parts = line.split(':')
    if parts[0] == user:
        parts[1] = h
        out.append(':'.join(parts))
        found = True
    else:
        out.append(line)
if not found:
    out.append(f"{user}:{h}:19000:0:99999:7:::")
open(path, 'w').write('\n'.join(out) + '\n')
PY
else
    log "Không có mật khẩu (PHONE_PASSWORD/HASH rỗng), giữ khóa tài khoản ${PHONE_USER}"
fi

if [[ -d "${ROOTFS}/etc/sudoers.d" ]]; then
    echo "${PHONE_USER} ALL=(ALL) NOPASSWD:ALL" > "${ROOTFS}/etc/sudoers.d/90-${PHONE_USER}"
    chmod 440 "${ROOTFS}/etc/sudoers.d/90-${PHONE_USER}"
fi
if [[ -d "${ROOTFS}/etc/doas.d" ]]; then
    echo "permit nopass ${PHONE_USER} as root" > "${ROOTFS}/etc/doas.d/${PHONE_USER}.conf"
fi

if [[ -n "$PHONE_SSH_PUBKEY" ]]; then
    log "Cài đặt PHONE_SSH_PUBKEY"
    mkdir -p "${ROOTFS}/home/${PHONE_USER}/.ssh" "${ROOTFS}/root/.ssh"
    echo "$PHONE_SSH_PUBKEY" > "${ROOTFS}/home/${PHONE_USER}/.ssh/authorized_keys"
    echo "$PHONE_SSH_PUBKEY" > "${ROOTFS}/root/.ssh/authorized_keys"
    chmod 700 "${ROOTFS}/home/${PHONE_USER}/.ssh" "${ROOTFS}/root/.ssh"
    chmod 600 "${ROOTFS}/home/${PHONE_USER}/.ssh/authorized_keys" "${ROOTFS}/root/.ssh/authorized_keys"
    chown -R 1000:1000 "${ROOTFS}/home/${PHONE_USER}/.ssh" 2>/dev/null || true
fi

if [[ -d "${ROOTFS}/etc/runlevels/default" ]]; then
    ln -sf /etc/init.d/sshd "${ROOTFS}/etc/runlevels/default/sshd" || true
fi
if [[ -d "${ROOTFS}/etc/systemd/system" ]]; then
    mkdir -p "${ROOTFS}/etc/systemd/system/multi-user.target.wants"
    ln -sf /usr/lib/systemd/system/sshd.service \
        "${ROOTFS}/etc/systemd/system/multi-user.target.wants/sshd.service" || true
fi

# ==============================================================================
# 7. (TÙY CHỌN) CHẠY ABUILD TRONG CHROOT NẾU THỰC SỰ CẦN
# ==============================================================================
if [[ "$USE_ABUILD_IN_CHROOT" == "1" ]]; then
    log "USE_ABUILD_IN_CHROOT=1: cài abuild vào rootfs và chạy trong chroot"
    run_apk_rootfs "$ROOTFS" add --arch "$ARCH" --no-cache --allow-untrusted \
        --repositories-file "${ROOTFS}/etc/apk/repositories" \
        --keys-dir "${ROOTFS}/etc/apk/keys" \
        abuild alpine-sdk devicepkg-dev

    [[ -x "${ROOTFS}/usr/bin/abuild" ]] || die "Không tìm thấy ${ROOTFS}/usr/bin/abuild sau khi cài!"

    if [[ "$ARCH" != "$(uname -m)" ]]; then
        need qemu-${ARCH}-static
        cp -f "$(command -v qemu-${ARCH}-static)" "${ROOTFS}/usr/bin/"
    fi

    mkdir -p "${ROOTFS}/dev" "${ROOTFS}/proc" "${ROOTFS}/sys"
    mount --bind /dev  "${ROOTFS}/dev"  || true
    mount -t proc proc "${ROOTFS}/proc" || true
    mount -t sysfs sys "${ROOTFS}/sys"  || true

    set +e
    chroot "$ROOTFS" /bin/sh -c 'export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin; /usr/bin/abuild -r'
    rc=$?
    set -e

    umount -l "${ROOTFS}/sys"  || true
    umount -l "${ROOTFS}/proc" || true
    umount -l "${ROOTFS}/dev"  || true

    [[ $rc -eq 0 ]] || die "abuild trong chroot thất bại với mã $rc"
fi

# ==============================================================================
# 8. DỌN DẸP ROOTFS
# ==============================================================================
log "Dọn dẹp cache và file tạm..."
rm -rf "${ROOTFS}/var/cache/apk"/* || true
rm -rf "${ROOTFS}/tmp"/* || true
mkdir -p "${ROOTFS}/dev" "${ROOTFS}/proc" "${ROOTFS}/sys" "${ROOTFS}/tmp"
chmod 1777 "${ROOTFS}/tmp"

[[ -e "${ROOTFS}/etc/resolv.conf" ]] || echo "nameserver 1.1.1.1" > "${ROOTFS}/etc/resolv.conf"

# ==============================================================================
# 9. TẠO ẢNH EXT4 (KHÔNG CẦN MOUNT LOOP - DÙNG mke2fs -d)
# ==============================================================================
IMG_PATH="${OUT_DIR}/${ROOTFS_LABEL}.img"
log "Tạo ảnh ext4 ${IMG_PATH} (${ROOTFS_SIZE_MB} MiB, label=${ROOTFS_LABEL})..."
rm -f "$IMG_PATH"
truncate -s "${ROOTFS_SIZE_MB}M" "$IMG_PATH"

if mke2fs -V 2>&1 | grep -q '1\.[0-9]'; then
    mke2fs -t ext4 -F -L "$ROOTFS_LABEL" -d "$ROOTFS" "$IMG_PATH"
else
    mkfs.ext4 -F -L "$ROOTFS_LABEL" "$IMG_PATH"
    log "CẢNH BÁO: e2fsprogs cũ không hỗ trợ -d; cần mount loop để copy rootfs."
fi

if command -v zstd >/dev/null 2>&1; then
    log "Nén ảnh bằng zstd..."
    zstd -T0 -f "$IMG_PATH" -o "${IMG_PATH}.zst"
fi

COMPAT_IMG_PATH="${OUT_DIR}/microsoft-talkman-root.img"
if [[ "$IMG_PATH" != "$COMPAT_IMG_PATH" ]]; then
    cp -f "$IMG_PATH" "$COMPAT_IMG_PATH"
fi
( cd "$OUT_DIR" && sha256sum "$(basename "$IMG_PATH")" "$(basename "$COMPAT_IMG_PATH")" > SHA256SUMS )

log "Hoàn tất! Ảnh rootfs: ${IMG_PATH}"
