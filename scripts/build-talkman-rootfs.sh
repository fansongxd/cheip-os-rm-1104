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
PMOS_REPO="${PMOS_REPO:-master}"

ARCH="${ARCH:-aarch64}"
APK_STATIC_URL="${APK_STATIC_URL:-${ALPINE_MIRROR}/${ALPINE_BRANCH}/main/${ARCH}/apk-tools-static.apk}"

# Nếu muốn chạy abuild bên trong chroot (không khuyến nghị nếu direct packaging):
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

APK_STATIC="${WORK_DIR}/.tools/apk.static"
mkdir -p "$(dirname "$APK_STATIC")"

# Tải apk.static nếu host không có apk
if ! command -v apk >/dev/null 2>&1; then
    if [[ ! -x "$APK_STATIC" ]]; then
        log "Tải apk.static từ ${APK_STATIC_URL} ..."
        tmp_apk="${WORK_DIR}/.tools/apk-tools-static.apk"
        curl -fL --retry 3 -o "$tmp_apk" "$APK_STATIC_URL"
        tar -xzf "$tmp_apk" -C "${WORK_DIR}/.tools"
        mv -f "${WORK_DIR}/.tools/sbin/apk.static" "$APK_STATIC" 2>/dev/null || \
            mv -f "${WORK_DIR}/.tools/apk.static" "$APK_STATIC" 2>/dev/null || \
            die "Không tìm thấy apk.static sau khi giải nén"
        chmod +x "$APK_STATIC"
        rm -f "$tmp_apk"
    fi
    APK_CMD=("$APK_STATIC")
else
    APK_CMD=(apk)
fi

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

cat > "${ROOTFS}/etc/apk/arch" <<EOF
${ARCH}
EOF

# Khóa APK
if [[ -f /etc/apk/keys/alpine-devel@lists.alpinelinux.org-*.rsa.pub ]]; then
    :
fi
mkdir -p "${ROOTFS}/etc/apk/keys"

# Copy key có sẵn từ host nếu có (tránh lỗi verify)
shopt -s nullglob
for k in /etc/apk/keys/*.pub; do
    cp -f "$k" "${ROOTFS}/etc/apk/keys/" || true
done
shopt -u nullglob

# ==============================================================================
# 4. CÀI PACKAGE TRỰC TIẾP VÀO ROOTFS (KHÔNG DÙNG ABUILD)
# ==============================================================================
# Lưu ý: Không cài alpine-sdk / build-base / devicepkg-dev vào rootfs cuối
# để tránh phình rootfs (~415 MiB) và tránh gọi /usr/bin/abuild ngoài ý muốn.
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
    postmarketos-base
    postmarketos-base-systemd
    postmarketos-base-apk
    "${DEVICE_PKG}"
)

# Nếu package không có trong repo (ví dụ DEVICE_PKG chưa lên repo), bỏ qua và
# đóng gói trực tiếp từ DEVICE_DIR ở bước 5.
if [[ -n "$DEVICE_DIR" && -d "$DEVICE_DIR" ]]; then
    FILTERED_PKGS=()
    for pkg in "${PACKAGES[@]}"; do
        [[ "$pkg" == "$DEVICE_PKG" ]] && continue
        FILTERED_PKGS+=("$pkg")
    done
    PACKAGES=("${FILTERED_PKGS[@]}")
fi

log "Cài đặt ${#PACKAGES[@]} gói vào rootfs..."
"${APK_CMD[@]}" add \
    --root "$ROOTFS" \
    --initdb \
    --no-cache \
    --allow-untrusted \
    --repositories-file "${ROOTFS}/etc/apk/repositories" \
    --keys-dir "${ROOTFS}/etc/apk/keys" \
    "${PACKAGES[@]}" || {
        log "Cài đặt gói đầy đủ thất bại, thử lại không có postmarketos-base-systemd..."
        "${APK_CMD[@]}" add \
            --root "$ROOTFS" \
            --initdb \
            --no-cache \
            --allow-untrusted \
            --repositories-file "${ROOTFS}/etc/apk/repositories" \
            --keys-dir "${ROOTFS}/etc/apk/keys" \
            alpine-base openssh ca-certificates bash shadow util-linux
    }

# ==============================================================================
# 5. ĐÓNG GÓI TRỰC TIẾP TỪ DEVICE_DIR (NO-ABUILD)
# ==============================================================================
# Thay vì gọi `abuild -r`, copy trực tiếp file thiết bị, firmware, kernel,
# modules, udev rules, deviceinfo... vào rootfs.
if [[ -n "$DEVICE_DIR" && -d "$DEVICE_DIR" ]]; then
    log "Direct packaging từ DEVICE_DIR=${DEVICE_DIR} (không dùng abuild)..."

    # Nếu có thư mục files/ hoặc rootfs-overlay/ trong DEVICE_DIR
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

    # Copy kernel / initramfs / firmware / modules nếu có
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
    fi
fi

# ==============================================================================
# 6. CẤU HÌNH HOSTNAME, USER, SSH, PASSWORD
# ==============================================================================
log "Cấu hình hostname, user=${PHONE_USER}, SSH..."
echo "$HOSTNAME_" > "${ROOTFS}/etc/hostname"
cat > "${ROOTFS}/etc/hosts" <<EOF
127.0.0.1   localhost ${HOSTNAME_}
::1         localhost ip6-localhost ip6-loopback
EOF

# Tạo user nếu chưa có
if ! grep -q "^${PHONE_USER}:" "${ROOTFS}/etc/passwd" 2>/dev/null; then
    echo "${PHONE_USER}:x:1000:1000:${PHONE_USER}:/home/${PHONE_USER}:/bin/sh" >> "${ROOTFS}/etc/passwd"
    echo "${PHONE_USER}:x:1000:" >> "${ROOTFS}/etc/group"
    echo "${PHONE_USER}:!:19000:0:99999:7:::" >> "${ROOTFS}/etc/shadow"
    echo "${PHONE_USER}:!::" >> "${ROOTFS}/etc/gshadow" 2>/dev/null || true
fi

mkdir -p "${ROOTFS}/home/${PHONE_USER}"
chown -R 1000:1000 "${ROOTFS}/home/${PHONE_USER}" 2>/dev/null || true

# Thiết lập mật khẩu
if [[ -n "$PHONE_PASSWORD_HASH" ]]; then
    log "Dùng PHONE_PASSWORD_HASH có sẵn"
    # Cập nhật shadow trực tiếp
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

# Cấp quyền sudo/doas cho user
if [[ -d "${ROOTFS}/etc/sudoers.d" ]]; then
    echo "${PHONE_USER} ALL=(ALL) NOPASSWD:ALL" > "${ROOTFS}/etc/sudoers.d/90-${PHONE_USER}"
    chmod 440 "${ROOTFS}/etc/sudoers.d/90-${PHONE_USER}"
fi
if [[ -d "${ROOTFS}/etc/doas.d" ]]; then
    echo "permit nopass ${PHONE_USER} as root" > "${ROOTFS}/etc/doas.d/${PHONE_USER}.conf"
fi

# Cài SSH public key
if [[ -n "$PHONE_SSH_PUBKEY" ]]; then
    log "Cài đặt PHONE_SSH_PUBKEY"
    mkdir -p "${ROOTFS}/home/${PHONE_USER}/.ssh" "${ROOTFS}/root/.ssh"
    echo "$PHONE_SSH_PUBKEY" > "${ROOTFS}/home/${PHONE_USER}/.ssh/authorized_keys"
    echo "$PHONE_SSH_PUBKEY" > "${ROOTFS}/root/.ssh/authorized_keys"
    chmod 700 "${ROOTFS}/home/${PHONE_USER}/.ssh" "${ROOTFS}/root/.ssh"
    chmod 600 "${ROOTFS}/home/${PHONE_USER}/.ssh/authorized_keys" "${ROOTFS}/root/.ssh/authorized_keys"
    chown -R 1000:1000 "${ROOTFS}/home/${PHONE_USER}/.ssh" 2>/dev/null || true
fi

# Bật sshd (OpenRC hoặc systemd)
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
# Trước đây lỗi exit 127 xảy ra vì gọi `/usr/bin/abuild` trên host hoặc trong
# chroot không có abuild. Ở đây nếu bật USE_ABUILD_IN_CHROOT=1, ta cài abuild
# vào CHÍNH rootfs rồi gọi qua chroot, không gọi trên host.
if [[ "$USE_ABUILD_IN_CHROOT" == "1" ]]; then
    log "USE_ABUILD_IN_CHROOT=1: cài abuild vào rootfs và chạy trong chroot"
    "${APK_CMD[@]}" add --root "$ROOTFS" --no-cache --allow-untrusted \
        --repositories-file "${ROOTFS}/etc/apk/repositories" \
        --keys-dir "${ROOTFS}/etc/apk/keys" \
        abuild alpine-sdk devicepkg-dev

    # Kiểm tra abuild tồn tại trong rootfs trước khi gọi
    [[ -x "${ROOTFS}/usr/bin/abuild" ]] || die "Không tìm thấy ${ROOTFS}/usr/bin/abuild sau khi cài!"

    # Nếu kiến trúc khác host, cần qemu-user-static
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

# Đảm bảo có /etc/resolv.conf
[[ -e "${ROOTFS}/etc/resolv.conf" ]] || echo "nameserver 1.1.1.1" > "${ROOTFS}/etc/resolv.conf"

# ==============================================================================
# 9. TẠO ẢNH EXT4 (KHÔNG CẦN MOUNT LOOP - DÙNG mke2fs -d)
# ==============================================================================
IMG_PATH="${OUT_DIR}/${ROOTFS_LABEL}.img"
log "Tạo ảnh ext4 ${IMG_PATH} (${ROOTFS_SIZE_MB} MiB, label=${ROOTFS_LABEL})..."
rm -f "$IMG_PATH"
truncate -s "${ROOTFS_SIZE_MB}M" "$IMG_PATH"

# mke2fs hỗ trợ -d để copy trực tiếp thư mục vào ảnh, tránh lỗi mount loop trong CI
if mke2fs -V 2>&1 | grep -q '1\.[0-9]'; then
    mke2fs -t ext4 -F -L "$ROOTFS_LABEL" -d "$ROOTFS" "$IMG_PATH"
else
    mkfs.ext4 -F -L "$ROOTFS_LABEL" "$IMG_PATH"
    log "CẢNH BÁO: e2fsprogs cũ không hỗ trợ -d; cần mount loop để copy rootfs."
fi

# Nén tùy chọn nếu có zstd/gzip
if command -v zstd >/dev/null 2>&1; then
    log "Nén ảnh bằng zstd..."
    zstd -T0 -f "$IMG_PATH" -o "${IMG_PATH}.zst"
fi

log "Hoàn tất! Ảnh rootfs: ${IMG_PATH}"
