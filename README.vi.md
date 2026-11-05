# MeoMeoPlayer

[English](README.md) · **Tiếng Việt** · [简体中文](README.zh-CN.md) · [日本語](README.ja.md) · [한국어](README.ko.md)

MeoMeoPlayer là trình giả lập Android 16 ARM64 cho Mac dùng Apple Silicon, yêu cầu macOS 27 trở lên. Ứng dụng quản lý và cửa sổ của từng máy ảo tách riêng. Mỗi máy có dữ liệu, cấu hình và icon Dock riêng.

Đây là bản alpha. Bộ phát hành gồm ứng dụng macOS và image Android AOSP. Image có root, MeoMeo Home, Browser, Files và Settings; không kèm Google Play Store hay Google Play services.

[Tải bản phát hành](https://github.com/iamducnhat/MeoMeoPlayer/releases) · [Hướng dẫn build](Documentation/Build.md) · [Hướng dẫn ADB](Documentation/ADB.md)

## Tính năng

- Tạo và quản lý nhiều máy Android, đặt tên và cấu hình riêng cho từng máy.
- Chạy bằng Host GPU qua ANGLE Metal. CPU ảo dùng tăng tốc phần cứng trên Apple Silicon.
- Root và ứng dụng quản lý quyền root, với luồng cấp và thu hồi quyền cho ứng dụng.
- ADB dùng đúng serial và cổng riêng của từng phiên chạy. Developer Tools có logcat, danh sách process và đọc bộ nhớ giới hạn ở chế độ chỉ đọc, tối đa 1 MiB mỗi lần.
- Điều khiển bằng bàn phím, chuột, touch và wheel; editor key mapping có profile riêng. Một số kiểu mapping nâng cao và tay cầm vẫn cần kiểm tra trên thiết bị thật.
- Macro ghi và phát lại thao tác, lưu thành script có thể sửa, đặt số lần lặp và dừng khi đang chạy.
- Chỉnh CPU, RAM, độ phân giải, DPI và refresh rate. Toolbar có Back, Home, Recent Apps và Rotate; phím tắt xoay là `⌘⌥R`.
- Home có tìm kiếm ứng dụng, app drawer và dock chỉ hiện ở màn hình chính. Browser dùng Android WebView. Ứng dụng người dùng có thể mở App info và gỡ cài đặt.
- Cài APK từ Mac. Các phần quản lý máy và Settings dùng control SwiftUI native; icon ứng dụng dùng bộ Icon Composer riêng của MeoMeoPlayer.

Key mapping và macro đã có trong ứng dụng. Chưa có kiểm tra đầy đủ cho mọi kiểu điều khiển, gamepad, gesture trackpad và bộ gõ IME. Chi tiết từng nhóm nằm trong [bảng hỗ trợ tính năng](Documentation/SettingsSupport.md).

## So sánh bản Mac

| Hạng mục | MeoMeoPlayer | MuMuPlayer for Mac | BlueStacks Air |
| --- | --- | --- | --- |
| Nền tảng | Apple Silicon, macOS 27+ | Apple Silicon | Apple Silicon |
| Nhiều máy ảo | Máy và dữ liệu độc lập | Có quản lý và clone máy | Có quản lý và clone máy |
| Bàn phím và chuột | Editor và profile riêng; một số control nâng cao còn đang kiểm tra | Mapping tùy chỉnh và scheme cho game | Control có sẵn và tùy chỉnh |
| CPU, RAM, độ phân giải, DPI | Có cấu hình cho từng máy | Có | Có |
| Google Play trong bộ tải | Không, image phát hành là AOSP | Có | Có |
| Giá | Chưa công bố giá thương mại | Thuê bao sau 7 ngày dùng thử; giá hiển thị khi mua | Miễn phí |

Thông tin đối chiếu ngày 04/11/2026: [MuMu cho Mac](https://www.mumuplayer.com/help/mac/play-android-games-on-macbook-with-mumuplayer-pro.html), [cấu hình và multi-instance MuMu](https://www.mumuplayer.com/help/mac/multi-instance.html), [mapping MuMu](https://www.mumuplayer.com/help/mac/use-keyboard-mouse-gamepad.html), [gói thành viên MuMu](https://www.mumuplayer.com/help/mac/free-trial-and-membership.html), [BlueStacks Air](https://www.bluestacks.com/mac), [multi-instance BlueStacks Air](https://support.bluestacks.com/hc/en-us/articles/34711762593037-How-to-create-and-manage-instances-using-the-Multi-instance-Manager-on-BlueStacks-Air), [Google Play trên BlueStacks Air](https://www.bluestacks.com/blog/bluestacks-exclusives/bsair-reddit-discussions-about-android-on-mac-en.html).

MeoMeoPlayer chưa có bảng giá, gói Pro hoặc thuê bao trong sản phẩm. Repository hiện private. Các điều khoản của thành phần bên thứ ba nằm trong [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Hiệu năng đã đo

Các lượt dưới đây chạy trên Apple M3 Pro với Host GPU / ANGLE Metal. Chúng dùng những image và bài thử khác nhau, nên không phải benchmark đối chứng với MuMu hoặc BlueStacks Air.

| Bài thử | Kết quả |
| --- | --- |
| Cold boot Android 16 AOSP V27, 1600 × 900 | Frame đầu tiên sau khoảng 52,1 giây tính từ đầu bài kiểm tra |
| Theo dõi V27 sau kiểm tra giao diện | 900 giây, 180 mẫu, không có ANR ở các process được theo dõi trong lượt này |
| DPI và cỡ chữ V27 | DPI 120/320/640, chữ 200%, kết hợp DPI 640 với chữ 200%; khôi phục đúng cấu hình ban đầu |
| Tải GPU0045 | 10 lượt × 120 giây, tổng khoảng 20 phút; 0 GL errors và 0 Metal errors trong phạm vi đo |
| Vinhomes Resident với GPU0046 | Khoảng 20 phút và 4 chu kỳ mở lại; không tái hiện lỗi đồ họa đã sửa. Lượt kiểm tra dừng ở màn đăng nhập |

Đường hiển thị thông thường vẫn dùng MMAP và có copy pixel phía CPU. IOSurface là nhánh thử nghiệm, chưa thay thế đường mặc định. Chưa có kết quả xác nhận 240 FPS trong game, độ trễ tương đương native hoặc mức RAM thấp hơn các trình giả lập khác.

Báo cáo: [GPU0045](Documentation/GPU0045-20261026-QA.md), [GPU0046](Documentation/GPU0046-Vinhomes-Resident-QA.md), [kết quả Android V27](Documentation/WorkQueue.md).

## Cài đặt và sử dụng

1. Tải bộ MeoMeoPlayer cho macOS 27 / Apple Silicon từ trang Releases, rồi kiểm tra checksum đi kèm.
2. Mở DMG và kéo `MeoMeoPlayer.app` vào `/Applications` trước khi chạy app. DMG chứa app cùng image Android AOSP đã nhúng.
3. Mở MeoMeoPlayer. Nếu chưa cài system Android chính, manager sẽ cài image AOSP đã nhúng. System hiện có, kể cả image Google riêng của bạn, được giữ nguyên. Nếu system hiện có không hợp lệ, bạn cần chọn thao tác sửa chữa; app không tự thay thế system. Bước cài này không tự khởi động VM. Sau đó tạo máy Android và chọn Start.
4. Cài APK hoặc mở Browser trong Android. Dùng toolbar để Back, Home, Recent Apps và xoay màn hình.
5. Để dùng ADB, mở Developer Tools → ADB và sao chép lệnh của phiên hiện tại. Dùng đúng cổng và serial mà ứng dụng cung cấp.

Bản alpha được ký ad-hoc và chưa notarize. Gói phát hành không chứa tài khoản, userdata của máy đang dùng hay khóa ADB. Root không tự cung cấp Play Protect certification, Play Integrity hoặc khả năng chạy mọi game/app.

## Lỗi còn biết

- Một số cold boot gặp ANR của Phone khi khởi tạo SIM/telephony. Lượt IOSurface V27 đã dừng ở bước này trước khi bắt đầu bài tải GPU.
- Ở DPI 640, notification shelf có thể đè lên footer Quick Settings. Một số thumbnail Recent Apps còn có dải lệch sau khi đổi DPI.
- Cảm giác resize, độ trễ nhập liệu, controller và IME vẫn cần kiểm tra thêm trên máy thật. Khả năng chạy ứng dụng phụ thuộc từng app và image.

[Work queue](Documentation/WorkQueue.md) ghi các lỗi và kết quả kiểm tra. [Hướng dẫn đóng góp UI macOS](Documentation/macOS-27-UI-Guidelines.md) quy định cách sửa phần host. Hướng phát hành Android và source đi kèm được mô tả trong [Android distribution](Documentation/Releases/Android-Distribution.md).

## Các bản dịch README

Tiếng Anh là bản tham chiếu. Khi cập nhật bản dịch, giữ thống nhất trạng thái tính năng, số liệu, giới hạn và liên kết nguồn với bản tiếng Anh. Các liên kết ngôn ngữ ở đầu trang chỉ đổi README, không đổi ngôn ngữ giao diện ứng dụng.
