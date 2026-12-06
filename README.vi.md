# MeoMeoPlayer

[English](README.md) · **Tiếng Việt** · [简体中文](README.zh-CN.md) · [日本語](README.ja.md) · [한국어](README.ko.md)

MeoMeoPlayer là ứng dụng macOS native để chạy Android 16 ARM64 trên Mac Apple Silicon. Thư viện thiết bị và từng thiết bị Android chạy thành các app riêng, với dữ liệu, cài đặt và biểu tượng Dock tách biệt.

| Thư viện thiết bị | Cửa sổ player |
| --- | --- |
| ![Thư viện thiết bị MeoMeoPlayer ở dạng danh sách](Documentation/Screenshots/device-library.jpg) | ![Cửa sổ MeoMeoPlayer với menu More đang mở](Documentation/Screenshots/player-window.jpg) |

## Tính năng

- Quản lý thiết bị trong thư viện với Favorites, Recents, chế độ lưới hoặc danh sách, sắp xếp và thao tác nhiều thiết bị.
- Clone thiết bị đã dừng, gồm các app đã cài và dữ liệu.
- Mở từng thiết bị trong cửa sổ player riêng. Toolbar có Back, Home, Recent Apps, Capture và Game Controls.
- Menu More chứa cài APK, xoay màn hình, Files & Media, Macros và cài đặt player. Có thể hiện hoặc ẩn status bar.
- Cấu hình CPU, bộ nhớ, kích thước màn hình, mật độ điểm ảnh và tần số quét cho từng thiết bị.
- Gán bàn phím và chuột vào touch control, lưu profile theo game, ghi, sửa và phát lại macro.
- Khi có, hiển thị ảnh màn hình đã lưu gần nhất trong dòng hoặc ô thiết bị.
- Thả APK lên player đang chạy để cài. Thả tệp khác để sao chép vào thư mục `Downloads/MeoMeoPlayer` trên Android.
- Bật Shared Folder tùy chọn trong Files & Media, rồi chọn thư mục trên Mac để chủ động sao chép tệp.
- Chụp ảnh/quay màn hình và lưu hoặc khôi phục snapshot của thiết bị.
- Mở ADB và công cụ chẩn đoán runtime cho từng thiết bị.

## Yêu cầu

- Mac Apple Silicon chạy macOS 27 trở lên.
- Để build từ source: Xcode 27 với macOS 27 SDK, Android SDK 36 có `aapt2` và `apksigner`, RuntimeBridge Python đã được provision, cùng APK MeoMeo Home và MeoMeo Root đã ký bằng platform key hiện hành.
- Để tạo và khởi động thiết bị: cung cấp gói hệ thống MeoMeo Android đã xác minh dạng `.meomeosystem` trong **MeoMeoPlayer → Settings → Runtime**.

## Build từ source

Sau khi chuẩn bị các build input trên máy, chạy từ thư mục gốc repository:

```sh
Scripts/embed-python.sh
Scripts/build-app.sh --debug
open "$HOME/Library/Developer/MeoMeoPlayer/AppBuild/MeoMeoPlayer.app"
```

Lệnh build app sử dụng APK và Python runtime đã chuẩn bị. Hãy chuẩn bị Android APK và gói `.meomeosystem` riêng. Xem [Build và đóng gói](Documentation/Build.md) để biết yêu cầu và cách ký.

Để chỉ biên dịch sản phẩm Swift, không đóng gói app:

```sh
swift build --product MeoMeoPlayer
```

[Build và đóng gói](Documentation/Build.md) · [ADB](Documentation/ADB.md) · [Thông báo phần mềm bên thứ ba](THIRD_PARTY_NOTICES.md) · [Giấy phép MIT](LICENSE)
