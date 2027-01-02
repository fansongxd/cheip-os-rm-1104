# Lumia 950 (talkman): thử postmarketOS từ thẻ microSD

Mục đích: khởi động initramfs thật và rootfs từ **thẻ microSD**, không thay phân vùng nào của điện thoại.
Workflow `Build microSD image (Lumia 950 talkman)` chỉ tạo **một file ảnh để tải về**. Nó không ghi gì lên điện thoại.

> **Chưa kiểm chứng trên máy thật:** UEFI/GRUB của máy có đọc được thẻ microSD không; kernel có thấy khe thẻ không;
> `pmos.debug-shell` có chạy với initramfs này không; rootfs có tự bật mạng USB không.
> Nếu GRUB không thấy thẻ, các mục bên dưới sẽ báo lỗi ngay ở menu và máy vẫn khởi động được vào mục cũ.

## Bước 1: tạo ảnh (trên GitHub, không ghi gì lên máy)

1. Có sẵn một lần chạy thành công của `Build initramfs (pmOS talkman)` và một của `Build rootfs (Lumia 950 talkman)`.
   Số **run ID** là số ở cuối địa chỉ trang của lần chạy (`.../actions/runs/<số>`).
2. Actions -> `Build microSD image (Lumia 950 talkman)` -> Run workflow, điền hai run ID.
3. Tải artifact `talkman-sd-image-N`: `talkman-sd.img.xz`, `grub-talkman-sd.cfg`, `SHA256SUMS`.
   Kiểm tra: `sha256sum -c SHA256SUMS`.

Cần thẻ tối thiểu khoảng 3,4 GB (ghi trong `build.log`); thẻ 8 GB trở lên là thoải mái.

## Bước 2: ghi ảnh vào thẻ (**xóa sạch thẻ**)

**Rút cáp điện thoại khỏi máy tính trước.** Nếu điện thoại đang ở chế độ Mass Storage, nó cũng hiện như một ổ đĩa và ghi nhầm vào đó sẽ hỏng máy.

Linux: cắm thẻ rồi xem ổ nào là thẻ (dung lượng đúng, không có EFIESP/MainOS/DPP):

```bash
lsblk -o NAME,SIZE,MODEL,TRAN,RM,PARTLABEL
xzcat talkman-sd.img.xz | sudo dd of=/dev/sdX bs=4M conv=fsync status=progress
```

Windows/macOS: dùng balenaEtcher (mở được `.xz`) và chọn đúng thẻ.

Sau khi ghi, thẻ có hai phân vùng: `pmOS_boot` (FAT32: `Image`, `initramfs`, dtb) và `pmOS_root` (ext4).
Phần ext4 nhỏ hơn thẻ; để dùng hết dung lượng, sau khi vào được hệ thống chạy `resize2fs` trên phân vùng root.

## Bước 3: thêm mục GRUB (**đây là bước ghi lên điện thoại**)

Mục khởi động hiện tại (`talkman kernel debug`) giữ nguyên. Thêm hai mục trong `grub-talkman-sd.cfg` vào cuối
`grub.cfg` trên EFIESP. Đây là một file văn bản; bạn đã ghi file này trước đây.

1. **Sao lưu `grub.cfg` cũ** ra máy tính trước khi sửa.
2. Chỉ sửa file văn bản đó. Không đổi `UEFI.elf`, BootShim, BCD hay phân vùng nào khác.
3. Hai mục tìm phân vùng theo **nhãn** `pmOS_boot`, nên thẻ có thể nằm trên ổ nào cũng được.

## Bước 4: thử theo thứ tự

1. Chọn mục `postmarketOS talkman (SD) - debug shell`. Chỉ cần thấy initramfs thật chạy (không còn dòng "static initramfs").
2. Nếu có mạng USB: máy tính nhận giao diện mạng, `172.16.42.1`. Vào được shell thì xem `ls /dev/mmcblk*` và `blkid`.
3. Chọn mục `postmarketOS talkman (SD)` để khởi động hẳn vào rootfs.

Quay về như cũ bất cứ lúc nào: rút thẻ và chọn mục `talkman kernel debug`, hoặc chép lại `grub.cfg` đã sao lưu.

## Giới hạn đã biết

- `vmlinuz` của pmOS là gzip; workflow giải nén thành `Image` và từ chối nếu không thấy chữ ký arm64 `ARMd`. GRUB arm64 không nạp được file gzip.
- Kernel và rootfs phải cùng một bản (mặc định 6.18.66); workflow cảnh báo nếu lệch, nhưng không dừng.
- Rootfs này không có tài khoản đăng nhập bằng mật khẩu nếu lúc dựng bạn không đặt (xem `docs/TALKMAN-ROOTFS.md`).
- Bản kernel 6.18.66 là bản của một cá nhân (`ankitsagwekar/linux-talkman`), không phải của postmarketOS; chữ ký của nó là khóa cục bộ.
