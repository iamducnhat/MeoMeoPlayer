# Kết nối ADB với MeoMeoPlayer

MeoMeoPlayer tạo một ADB server riêng cho từng Android guest đang chạy. Server
này chỉ nghe trên loopback của Mac và guest được đăng ký tự động. Vì vậy hãy
dùng lệnh do **Developer Tools** tạo cho đúng phiên hiện tại; không dùng
`adb connect localhost` để thay thế.

## Lấy đúng lệnh từ giao diện

1. Mở **Library**, khởi động device, rồi mở cửa sổ **Player**.
2. Mở **Developer Tools…** và chọn tab **ADB connection**.
3. Bấm **Refresh connection** sau khi guest đã boot xong.
4. Trong **Use ADB from Terminal**, bấm **Copy** ở lệnh cần dùng và dán
   nguyên văn vào Terminal.

Hai lệnh mà UI cung cấp là **List devices** và **Open an Android shell**. UI
đưa vào đó đúng ADB binary, host, private port và serial của instance đang
chọn. Nếu một giá trị hiện là `—` hoặc lệnh bị vô hiệu hóa, guest chưa có
endpoint dùng được.

## Ý nghĩa các tham số

| Tham số | Ý nghĩa |
| --- | --- |
| `-H` | Host của ADB server riêng. Trong luồng bình thường đây là loopback; giữ nguyên giá trị do UI copy. |
| `-P` | Private port được cấp cho đúng phiên chạy hiện tại. Port có thể thay đổi sau khi stop/start hoặc đổi instance; không lưu một port cố định vào script. |
| `-s` | Serial của Android guest. Dùng serial này để một shell không thể vô tình trỏ sang instance khác. |

> Mẫu dưới đây chỉ mô tả hình dạng lệnh. Các placeholder phải được thay bằng
> giá trị từ nút **Copy**; không tự đoán port hoặc serial:

```sh
<adb> -H <host> -P <private-port> devices -l
<adb> -H <host> -P <private-port> -s <serial> shell
<adb> -H <host> -P <private-port> -s <serial> shell getprop ro.product.model
```

Lệnh được UI copy đã quote từng token theo shell. Không sửa phần quote, ghép
thêm `adb connect`, hoặc bỏ `-H`, `-P`, `-s` khi chạy lệnh shell.

## Khi Developer Tools báo offline

- Kiểm tra device đang ở trạng thái **Running** trong Library. Endpoint chỉ
  tồn tại trong lúc session đó còn chạy.
- Đóng shell cũ, quay lại **ADB connection**, rồi bấm **Refresh connection**.
- Nếu vừa stop/start hoặc load snapshot, hãy dùng lại lệnh mới; endpoint và
  serial cũ có thể đã hết hạn để tránh gửi lệnh sang session khác.
- Nếu page mở trước khi guest boot, chờ guest chạy rồi refresh. Khi chưa có
  endpoint, UI sẽ hiện hướng dẫn thay vì sinh một port giả.
- Khi app báo lỗi quyền macOS, dùng đường dẫn sửa quyền ngay trong banner của
  app rồi refresh. Không cần mở ADB ra mạng LAN.

Không chạy `adb kill-server` theo thói quen: lệnh đó có thể làm gián đoạn các
Android tool khác trên Mac. Nếu cần dùng ADB ngoài UI, hãy lấy nguyên lệnh từ
**Copy** của session hiện tại và chỉ chạy khi device vẫn đang Running.

App tự khởi tạo daemon bằng listen socket cục bộ `-L tcp:<private-port>`.
Các lệnh kết nối sau đó dùng `-H 127.0.0.1 -P <private-port>`.
ADB xem host-qualified socket là kết nối tới server có sẵn; vì vậy việc pin
host cho lệnh client và việc khởi tạo daemon là hai bước khác nhau. Luồng
khởi tạo đã được kiểm tra với biến môi trường ADB trỏ sai và xác nhận listener
chỉ bind `127.0.0.1`.

## Root và ADB

ADB transport và quyền root là hai lớp khác nhau. Developer Tools hiển thị
trạng thái authority của ADB; một shell có thể vẫn là shell thường dù guest có
root bridge cho tác vụ được cấp phép. Root controls và memory inspection phải
giữ session fence (epoch/boot ID) của cùng instance. Vì vậy không xem việc
`adb shell` kết nối được là bằng chứng rằng mọi lệnh đều chạy root hoặc có thể
đọc bộ nhớ của tiến trình bất kỳ.

