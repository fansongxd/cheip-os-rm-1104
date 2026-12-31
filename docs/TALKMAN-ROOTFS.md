# Dựng rootfs Lumia 950 (microsoft-talkman) không cần pmbootstrap

Mục tiêu: tạo `microsoft-talkman-root.img` (ext4, nhãn `pmOS_root`, aarch64) từ Alpine minirootfs +
`apk`, rồi nạp vào phân vùng `pmOS_root` đã có. Không dùng `pmbootstrap`, nên không dính lỗi
`Key provides specified twice in block` (lỗi đó nằm ở bộ đọc APKINDEX của pmbootstrap 3.12.1; `apk` đọc index riêng).

> Mọi thứ ở đây **chưa chạy trên phần cứng thật**. Xem bảng "Đã kiểm chứng / chưa" ở cuối.

## File tạo mới (không sửa file nào có sẵn)

| File | Việc |
|---|---|
| `scripts/build-talkman-rootfs.sh` | Dựng ảnh: minirootfs -> `apk` (qemu) -> gói thiết bị -> (kernel) -> `mke2fs -d` |
| `scripts/verify-talkman-rootfs.sh` | Kiểm tra chỉ-đọc: `e2fsck -fn`, `file -s`, `/sbin/init`, initramfs, file của gói thiết bị |
| `.github/workflows/build-rootfs-talkman.yml` | Chạy hai script trên GitHub Actions, đưa ảnh ra artifact |
| `docs/TALKMAN-ROOTFS.md` | Tài liệu này |

Script đọc `device-microsoft-talkman/` (APKBUILD và các file nguồn) nhưng **không sửa nó**: nó chép vào thư mục tạm.
Nó **không** đụng `shell/`, `kernel/`, `release.yml`, `kernel-debug-talkman.yml`.

## Cách hoạt động

1. Tải Alpine minirootfs aarch64 (kiểm sha256), chạy qua qemu-user.
2. Dựng gói **thật** `device-microsoft-talkman` bằng `abuild` từ APKBUILD của bạn (nên mọi file đi đúng chỗ
   như `devicepkg_package` đặt; tôi không đoán đường dẫn). Script in danh sách file trong apk để bạn xem.
3. Cài gói nền (`postmarketos-base`, `postmarketos-base-systemd`, `postmarketos-initramfs`, NetworkManager, sshd...).
4. **Chỗ giữ cho kernel:** nếu có `KERNEL_APK` thì cài nó trước gói thiết bị, `mkinitfs` chạy trong chroot và
   sinh `initramfs`; script chép `vmlinuz`, `initramfs`, `*.dtb` ra `out/boot/`.
   Nếu **không** có kernel: bỏ dòng phụ thuộc kernel khỏi **bản sao tạm** của APKBUILD để gói thiết bị cài được;
   ảnh không có kernel, `out/boot/` chỉ có `NO-KERNEL.txt`.
5. Tạo user, hostname, `fstab` (`LABEL=pmOS_root`, `LABEL=pmOS_boot`), khóa root, bật dịch vụ.
6. `mke2fs -t ext4 -L pmOS_root -d <cây thư mục>`, rồi chạy `verify-talkman-rootfs.sh`.

## Chạy

**CI:** Actions -> "Build rootfs (Lumia 950 talkman)" -> Run workflow. Điền `phone_user`, `phone_ssh_pubkey`
(khóa **công khai**). Kernel: đặt `.apk` vào `talkman/apk/` hoặc điền `kernel_apk_url` + `kernel_apk_sha256`.
Mật khẩu (tùy chọn) đặt trong secret `PHONE_PASSWORD_HASH` (tạo bằng `openssl passwd -6`); workflow từ chối
nếu repo công khai, vì ai đăng nhập GitHub cũng tải được artifact.

**Máy Linux:**

```bash
sudo apt install qemu-user-static binfmt-support e2fsprogs file curl python3
sudo -E env PHONE_USER=lumia PHONE_SSH_PUBKEY="$(cat ~/.ssh/id_ed25519.pub)" \
     KERNEL_APK=/đường/dẫn/linux-postmarketos-qcom-msm8994-6.18.66-r2.apk \
     bash scripts/build-talkman-rootfs.sh
```

Khóa apk của pmOS: tốt nhất đặt `PMOS_KEYS_DIR=<thư mục có file *.pub của pmOS>`. Nếu không, script lấy gói
`postmarketos-keys` một lần bằng `--allow-untrusted` qua https (tin lần đầu) và cảnh báo.

## Các điểm cần bạn kiểm tra trước khi tin ảnh này

- **Thiếu file nguồn:** thư mục bạn tải lên chỉ có một phần. Còn cần `talkman-display-off.c`,
  `talkman-panel-off.timer`, `talkman-charge-limit.conf`, `talkman-venus.conf`, `90-talkman-bluetooth-off.rules`.
  Script dừng và nêu tên file thiếu.
- **Tên gói kernel:** APKBUILD phụ thuộc `linux-postmarketos-qcom-msm8994`, còn bạn gọi là `linux-talkman`.
  Nếu tên file `.apk` khác, script cảnh báo; nếu không khớp, `apk` có thể kéo kernel của kho pmOS (không có patch của bạn).
- **Phiên bản kernel:** bạn nói r2, README ghi r3. Giới hạn sạc 80 % cần r3 trở lên; với r2, dịch vụ chỉ in
  "charge limit not available" rồi thoát (script của bạn tự xử lý).
- **Tên gói chưa kiểm:** `sudo-rs`, `openssh-server`, `networkmanager`. `postmarketos-base-systemd` có thật,
  nằm trong kho `systemd` riêng; URL kho đó (`PMOS_SYSTEMD_REPO`) là suy luận, chưa kiểm.

## Nạp lên máy: pmOS_boot + pmOS_root

Chỉ thay nội dung hai phân vùng `pmOS_boot` và `pmOS_root` (đã chia từ Data cũ). **Không** đụng EFIESP, DPP, MainOS.
**Không** dùng `pmbootstrap install --disk`. Mỗi bước **GHI** bên dưới sẽ ghi vào máy: dừng lại, đọc kỹ rồi mới chạy.

Điều kiện: đã có bản sao lưu đầy đủ (WPInternals -> Mass Storage -> `dd` toàn bộ eMMC), máy ở chế độ Mass Storage,
pin trên 50 %, dùng sạc tường khi khởi động thử.

**0. Kiểm file (không ghi vào máy)**

```bash
sha256sum -c SHA256SUMS
xz -dk microsoft-talkman-root.img.xz      # chỉ khi tải từ CI
bash scripts/verify-talkman-rootfs.sh microsoft-talkman-root.img boot
```

**1. Xác định đúng ổ đĩa (không ghi)**

```bash
lsblk -o NAME,SIZE,PARTLABEL,FSTYPE,MODEL,TRAN
```

Ổ của máy: khoảng 29 GB, `TRAN=usb`, có `EFIESP`, `MainOS`, `DPP`, `pmOS_boot`, `pmOS_root`.

```bash
DISK=/dev/sdX                       # sửa cho đúng, kiểm tra hai lần
sudo sgdisk -p "$DISK"              # chỉ đọc
BOOTP=${DISK}N; ROOTP=${DISK}M      # số phân vùng thấy trong sgdisk -p
[ "$(lsblk -no PARTLABEL "$BOOTP")" = pmOS_boot ] && [ "$(lsblk -no PARTLABEL "$ROOTP")" = pmOS_root ] && echo OK
[ "$(stat -c%s microsoft-talkman-root.img)" -le "$(sudo blockdev --getsize64 "$ROOTP")" ] && echo "ảnh vừa phân vùng"
```

Chưa thấy `OK` và `ảnh vừa phân vùng` thì **dừng**.

**2. GHI: phân vùng `pmOS_boot`**

```bash
sudo mount "$BOOTP" /mnt                   # đã có FAT sẵn: không cần mkfs
# lần đầu mới cần (xóa sạch phân vùng): sudo mkfs.vfat -F 32 -n pmOS_boot "$BOOTP"
for f in vmlinuz initramfs; do [ -f /mnt/$f ] && sudo cp -a /mnt/$f /mnt/$f.prev; done   # đường lùi cho mục "previous kernel"
sudo cp boot/vmlinuz boot/initramfs boot/*.dtb /mnt/
sync; sudo umount /mnt
```

Tên file phải khớp `update/grub-efiesp.cfg` của bạn (tôi chưa đọc file đó). GRUB trên EFIESP đã cài từ Phần 1 của README; bước này không đụng.

**3. GHI: phân vùng `pmOS_root`**

```bash
sudo dd if=microsoft-talkman-root.img of="$ROOTP" bs=4M conv=fsync status=progress
sudo e2fsck -f "$ROOTP" && sudo resize2fs "$ROOTP"
sudo blkid "$ROOTP"                        # phải có LABEL="pmOS_root"
```

**4. Khởi động**

Rút cáp, giữ nút nguồn cho tới khi máy rung. Ở menu Windows chọn **UEFI** -> GRUB -> mục kernel mới.
Cắm sạc tường và cáp USB vào PC: `ssh lumia@172.16.42.1`. Nếu không lên: chọn "previous kernel (fallback)",
hoặc `tools/recover-kernel.sh` ở chế độ Mass Storage, hoặc khôi phục bản sao lưu bằng `dd`.

## Đã kiểm chứng / chưa

| Phần | Trạng thái |
|---|---|
| Cú pháp bash của hai script, YAML của workflow | Đã kiểm (máy tôi) |
| `mke2fs -d` tạo ảnh ext4 nhãn `pmOS_root`, `e2fsck -fn` sạch, `debugfs` đi qua `/sbin -> usr/sbin` | Đã thử trên cây thư mục giả |
| `verify-talkman-rootfs.sh` báo PASS ở ảnh tốt, FAIL khi sai nhãn hoặc thiếu `/sbin/init` | Đã thử trên ảnh giả |
| Đọc `latest-releases.yaml` của Alpine | Chỉ thử với dữ liệu giả (2 thứ tự trường), chưa với file thật |
| Tải minirootfs, `apk add`, `abuild`, qemu-user, `mkinitfs` trong chroot | **Chưa chạy**: máy tôi không có mạng tới kho Alpine/pmOS và không có qemu |
| Tên gói, URL kho `systemd`, cách lấy khóa pmOS, `fstab` dùng `LABEL=` | **Chưa kiểm** |
| Đường dẫn file của gói thiết bị (do `devicepkg_package`) | Chưa kiểm; script in danh sách apk, verify cảnh báo nếu thiếu |
| Máy khởi động, USB networking, Wi-Fi, sạc trên ảnh này | **Chưa thử trên phần cứng** |
| Phiên bản kernel r2 so với r3, tên gói kernel | Cần bạn xác nhận |
