# MeoMeoPlayer Android emulator

Requested work is tracked in the [work queue](Documentation/WorkQueue.md).

Source được lưu tại repository **private**
[`iamducnhat/MeoMeoPlayer`](https://github.com/iamducnhat/MeoMeoPlayer), nhánh
được xác định bởi checkout hiện tại; dùng `git branch --show-current` khi cần
kiểm tra tên nhánh. App yêu cầu macOS 27 trở lên trên Apple Silicon.

Các đường dẫn tuyệt đối xuất hiện trong những mốc lịch sử bên dưới là evidence
riêng của máy build và không phải đường dẫn portable để sao chép. Các bản ghi
trong `Documentation/PrivateRecovery/` cũng là tài liệu recovery private; chúng
có thể được giữ trong repository private nhưng phải được loại hoặc sanitize
trước bất kỳ public staging nào. Hướng dẫn build portable nằm trong
[`Documentation/Build.md`](Documentation/Build.md).

**Đường phát hành AOSP riêng, ngày 30/10/2026:** source hỗ trợ bản build
`--aosp-only`, không nhận bundle Google, và chỉ cho cài gói có audit
`AOSP_ONLY`/`EXCLUDED_FROM_BUILD` ràng buộc với từng file image. Gói engineering
`NOT_PROVIDED` vẫn bị từ chối trong luồng cài bình thường. Đây là mốc source và
kiểm tra hợp đồng; trạng thái build/boot của artifact phát hành được ghi riêng,
không suy ra từ unit test. Bản Google Play đang dùng trên Mac được giữ nguyên.
Xem [ranh giới phát hành Android](Documentation/Releases/Android-Distribution.md).

**Bản sửa Vinhomes Resident ngày 30/10/2026:** GPU0046 xử lý lỗi truy cập
vector rỗng ở lớp dịch GLES làm pipeline đồ họa đứng lại. Bản sửa đã được cài
với Host GPU / ANGLE Metal, giữ nguyên APK và dữ liệu Android. Lượt theo dõi
20 phút cùng bốn chu kỳ mở lại không tái hiện lỗi; phiên chạy bình thường đã
hiện màn đăng nhập Resident, root UID 0 và Play Store trong cùng boot. MMAP
vẫn là transport bình thường. Xem [báo cáo GPU0046](Documentation/GPU0046-Vinhomes-Resident-QA.md)
để biết danh tính gói, cách kiểm tra và giới hạn còn lại.

**Mốc đồng bộ source 29/10/2026 và kiểm tra GPU0045 ngày 26/10/2026:**
checkout này đã có browser Android, Home và các app hệ thống thích ứng theo
viewport/font scale, sửa lifecycle của app từng instance, input chuột/touch,
và nút Rotate trên toolbar cùng phím tắt `⌘⌥R`.

Host GPU0045 đã được build và kiểm tra trên ANGLE Metal / Apple M3 Pro. Mười
lượt tải GPU, tổng cộng 1.200.133 ms, hoàn tất với 0 GL errors và 0 Metal
errors; không tái hiện engine crash/signal 11 trong phạm vi lượt đo. Các kiểm
tra cùng phiên bao gồm root ADB UID 0, Store mở và cuộn bằng host wheel, cùng
tap/wheel sau bốn orientation. Một cặp cảnh báo context preemption/restore
`EGL_BAD_MATCH` và các chẩn đoán cleanup vẫn còn. Đây là kết quả có giới hạn,
không phải bảo đảm ổn định mọi app hay 240 FPS. Xem
[GPU0045 runtime checkpoint](Documentation/GPU0045-20261026-QA.md).

Đường chạy bình thường của package GPU0045 được kiểm tra vẫn là **Host GPU
với MMAP display transport**; native IOSurface chưa được promote cho package
này. Hai lần copy pixel ở phía CPU vẫn tồn tại. Phân tích MuMu Pro 1.9.2 đã
xác nhận QEMU/HVF, renderer Metal và native input dispatcher; chi tiết và thứ
tự cải tiến nằm trong
[MuMu architecture review](Documentation/MuMu-Architecture-Review.md).
Các quan sát trên giữ ngày và package gốc, không phải một lượt đo mới ngày
29/10. Image chứa Google Play và dữ liệu Android vẫn được giữ ngoài Git.

**Mốc lịch sử ngày 21/10/2026:** Android 16 vẫn đang được hoàn thiện theo một
ngôn ngữ khách thống nhất, lấy Pixel Android 16 làm nền tảng và kết hợp nghiên
cứu iOS 26/27 cùng giao diện Huawei/HarmonyOS hiện hành; các glyph hệ thống dùng
Phosphor chính thức. Quyết định và giới hạn của hệ thống này được ghi trong
[GuestVisualDesign.md](Documentation/GuestVisualDesign.md), còn phạm vi Android
16 nằm trong [Android16-Expressive.md](Documentation/Android16-Expressive.md).

Lượt full AOSP cũ `56520` đã build xong với exit code 0. Lượt guest Linux source
cuối bắt đầu bằng `1c7b…` đã hoàn tất **246/246** trong khoảng **2:48**; download
hash còn đang chạy và image chưa được boot, nên chưa có runtime acceptance cho
image cuối. Home APK `091` mới chỉ có QA thực tế một phần: tám case đã được
chạy; UIAutomator case `c09` timeout ở 10 giây, còn lượt ADB bounded sau đó kết
thúc bằng `serial not found` sau 0.145 giây. Hai hiện tượng này chưa chứng minh
Android hoặc GPU bị deadlock; SystemUI mới và root-consent vẫn chưa được
runtime-accepted.

GUI native `0018r1` đã được launch trên Host GPU với IOSurface. Lượt quan sát
riêng đạt ít nhất **40.800 published frames**, **0 fence failures**, **0 fence
timeouts**, `cpu_readback_bytes=0` và **0 Metal errors**. Có một chẩn đoán
unstable context restore `12297` ở đầu lượt, nhưng frame vẫn tiếp tục được
publish sau đó. Bộ kiểm tra không biến các counter này thành claim 240 FPS,
visible scanout hoặc native acceptance. QA controller đã gửi graceful
authenticated gRPC `SHUTDOWN`, được chấp nhận lúc `16:50:15 UTC`; PID `67572`
đã biến mất trước `16:51`. Exact process exit code chưa được lưu bền vững.

[IOSurfaceCandidateRuntimeQA.md](Documentation/IOSurfaceCandidateRuntimeQA.md)
vẫn mô tả immutable build receipt với `runtime_launch=false`; đó là metadata
của candidate build, tách khỏi lượt live GUI `0018r1` đã launch. Formal native
900-second proof và candidate promotion vẫn đang chờ.

RootManager 0.5.2 đã cập nhật giao diện quản lý quyền theo hướng native Android
16: trạng thái tìm kiếm được giữ qua cấu hình, danh sách nhóm theo UID vẫn
được sắp xếp theo tên ứng dụng, cửa sổ consent cuộn theo viewport và font
scale, xử lý IME/inset có tính đến cả bàn phím lẫn navigation bar, còn
notification fallback dùng glyph Phosphor và nhãn caller đã resolve. APK
0.5.2 hiện là candidate build kiểm tra source/package; chưa được cài vào
guest và chưa được xem là runtime acceptance. Khóa ký platform của image không
nằm trong workspace này, nên artifact local chỉ dùng khóa kiểm tra riêng cho
đến khi pipeline image cung cấp cặp key/certificate đúng.

Xem thêm [chuẩn bị công khai mã nguồn](Documentation/OpenSource.md).

MeoMeoPlayer là ứng dụng SwiftUI native trên macOS Apple Silicon. Đường chạy
sản phẩm hiện tại dùng **một** gói hệ thống MeoMeo Android đã được kiểm tra,
`MeoMeoAndroid.meomeosystem`, thay vì cho người dùng chọn Android SDK, API,
system image hoặc host engine. Gói này phải bind cùng một host engine ARM64,
guest Linux AOSP `meomeo_arm64` userdebug, `platform-tools` và provenance của
biến thể đã chọn: Google prebake do operator cung cấp, hoặc AOSP-only có audit.
App chỉ cho start thiết bị sau khi `system.json`, inventory,
provenance và toàn bộ hash trong gói qua kiểm tra.

Thiết kế managed-only đã có trong source. Lượt b83 trước đây đã build/export/package
đầy đủ, cài canonical system và pass controlled Mac-side engineering smoke cho
Android boot, root broker/app-facing grant-revoke, memory, MMAP và Store launch.
Play account/service/Integrity, Liên Quân và final native UI vẫn là các product gate
riêng; host-engine source build và các smoke debug khác vẫn được ghi tách khỏi
commercial readiness.

## Đã có trong implementation

- UI native SwiftUI cho library, device settings, player, Runtime settings và
  developer tools. Runtime settings có một luồng install/refresh/reveal cho
  gói MeoMeo Android; không có product flow để chọn SDK hoặc image rời.
- `ManagedAndroidSystem` đọc một gói `.meomeosystem` bất biến, kiểm tra
  `system.json`, inventory file/symlink, product identity API 36 ARM64,
  provenance của guest/host và hash của engine, ADB, image. `AppModel` nạp gói
  ở `~/Library/Application Support/MeoMeoPlayer/Systems/MeoMeoAndroid.meomeosystem`
  (hoặc thư mục `ORBIT_DATA_DIR` khi development).
- `AndroidRuntime` tạo userdata/AVD riêng dưới thư mục instance nhưng bind
  host tool, guest image và ADB vào đúng gói đã kiểm tra. Một device mới chỉ
  start sau khi gói được verify; SDK discovery và image chooser chỉ còn để
  đọc/thu hồi một session SDK cũ đã tồn tại, không phải đường start mới.
- Đường hiển thị Host GPU hiện dùng IOSurface được chia sẻ với Metal khi
  package khai báo hỗ trợ transport đó. `DisplayBridge` nhận lease gắn với
  sequence và runtime, còn Metal giữ lease tới khi command buffer hoàn tất.
  gRPC có token phục vụ điều khiển và các đường chẩn đoán; MMAP/pipe vẫn có
  trong source cho transport khác. Việc có đường IOSurface chưa chứng minh
  mọi frame đã trình chiếu đúng hoặc GPU đã ổn định.
- Refresh rate đã nối từ cấu hình tới engine, MMAP và Android; giá trị hiệu
  lực giới hạn theo màn hình Mac đang kết nối khi khởi động. Phím mapping
  được kiểm tra rỗng/trùng trước khi lưu. Footer player theo kích thước frame
  thực tế sau khi xoay; kéo file không phải APK có thông báo lỗi.
- `ADBClient` chạy command theo serial/server port đã chọn, đọc root status,
  process, `/proc/<pid>/maps`, logcat và một lát cắt memory read-only có fence.
  Tab ADB trong Developer Tools kiểm tra endpoint của phiên hiện tại và cho
  sao chép lệnh Terminal đầy đủ. Xem [hướng dẫn ADB](Documentation/ADB.md).

Các đường code trên đã tồn tại và có unit/protocol coverage. Điều đó không
đồng nghĩa với việc gói managed đã boot thành công, root đã app-facing, Store
hoặc game đã hoạt động, hay dịch vụ bên ngoài đã chấp nhận runtime. Không có
claim MuMu parity trong project này.

## Runtime độc lập đang phát triển

Project đã có lõi Hypervisor.framework riêng trong `NativeRuntime/Hypervisor`,
module Swift `EmulatorNative` và CLI `MeoMeoRuntime` cho QEMU/HVF bring-up.
Lõi HVF đã chạy payload ARM64 tự build, xử lý UART MMIO và xác minh dữ liệu RAM
guest trên Apple Silicon. Đây là mốc bare-metal, không phải Android product
boot. QEMU 10.1.5 đã được build từ source và chạy qua UART, pause/resume, đọc
RAM và thoát VM qua QMP. Lớp ổ đĩa qcow2 riêng cũng đã ghi và đọc lại dữ liệu
trên VM thật, giữ nguyên hash ổ gốc.

Android host engine ARM64 đã được build từ source và đã qua một bài boot
Android thật với debug image: ADB UID 0, frame MMAP, native touch và đọc bộ nhớ
app kiểm thử tự sở hữu. Kết quả này tách khỏi gói managed. Linux AOSP
guest `meomeo_arm64` đã kiểm tra xong source AOSP Android 16 theo pinned
manifest và inventory 79 mục (run `352bb11d-dee7-48bc-b6a2-98b7196367a4`, source
SHA `ce69e82b0400d24e36b1ff211166d4f7c6e98e07728c728feece9fca3ed83291`) trên
workspace bền vững `/srv/meomeoplayer`. Hai policy gate hiện tại,
`//system/sepolicy:sepolicy_neverallows` và `//system/sepolicy:selinux_policy`,
đều đã pass. Lượt build incremental từ cache giữ lại sau lỗi capacity
`super.img` của lượt trước đã hoàn tất `8896/8896`; AOSP output và
`super.img` đã được tạo, với capacity proof khớp recipe product-only:
dynamic-partition group 3 GiB và super partition `3229614080` bytes.
Bằng chứng recipe và image nằm trong
`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AzureBuilder/state/partition-capacity-evidence-352bb11d-dee7-48bc-b6a2-98b7196367a4.json`.
Trạng thái hiện tại nằm trong
`output/native/persistent-rebuild.json`,
`output/native/health-check-20261016.json`
và `output/native/development-verification.json`;
lỗi capacity của lượt trước được giữ trong
`output/native/latest-guest-build-failure.json`.
Watcher đã xác minh local export lúc `2026-10-16T17:05:40.495967Z`: 20 emulator
inputs, `userdata.img` và 10 evidence hash entries đều đã được kiểm tra; pooled
archive có kích thước `959667943` bytes và SHA256
`6882529e85a9cd009b9b654ef424e02f8dcf67ebad92835c58addb2f038c5f5e`. Builder VM
đã được deallocate sau khi qua ownership graph và schedule guard, còn source/cache
được giữ lại. Lượt `352bb11d-dee7-48bc-b6a2-98b7196367a4` trước đã hoàn tất AOSP build/export
và package/system-verify; managed Android boot fence cũng đã pass. Smoke của lượt
`f5d244b1-1f0b-4b15-90f4-6323ef1e580b` tiếp tục xác nhận Android 16, SDK 36,
model `MeoMeoPlayer ARM64 Developer Device` và `1600x900`, nhưng root broker
thất bại vì SELinux AVC chặn `init -> meomeorootd unix_stream_socket listen`,
để `/dev/socket/meomeorootd` không tồn tại. Root, Store, memory và Play Integrity
không được claim từ lượt đó; cleanup đã hoàn tất và deallocation đã được xác minh.

Lượt trước `b83c7e63-2cd6-4373-8cc9-831f5b9de261` dùng source inventory 79 mục
(SHA `166fc1d0c18d2469df8cd27d038ef927785f0d77c02f395925ee562fcf31439f`) và 14
Google inputs đã xác minh từ donor `f0ccbe87-1b5d-47b0-9079-8059649a8d37`. Các
policy gates userdebug-only cho root app, daemon MLS trusted subject và
`meomeorootd_socket` MLS trusted object đã pass; AOSP hoàn tất `219/219` task với
exit code 0. Export b83 đã được xác minh với tree SHA
`7a182d69b56b951939dd0e309b25b74b60dbaaaf02cf7e6856b7661a1930ac3e`; package
`MeoMeoAndroid.meomeosystem`, system verification và canonical managed-system
install cũng pass (manifest SHA `f7aea733905bf3ca131e84098655c5064ca7d011bd21d57e877bde23b406d808`).

Managed smoke b83 và finish coordinator đã pass trong cùng boot
`6fbf79e3-76c2-4ac0-9fef-742092ffbbe7`: Android 16/SDK 36, model
`MeoMeoPlayer ARM64 Developer Device`, ADB UID 0, root broker, `su` UID 0,
ordinary RootProbe grant/revoke (app UID `10157`), fenced memory read 32 byte,
display MMAP `1600x900`, Store inventory và Store launch. Store đã hiện màn hình
unauthenticated sign-in trong cùng boot; điều đó không phải là Google account
sign-in hay service-side acceptance. Host graphics observation ghi nhận GLES/Vulkan
trên Apple M3 Pro, Vulkan qua MoltenVK và Metal for VkEmulation; đây là runtime
observation, không phải chứng nhận phần cứng hay Play Integrity.

Đây là engineering guest acceptance của managed package. Google sign-in, tải app,
service acceptance, Play Integrity và tương thích Liên Quân Mobile chưa chạy; vì
vậy commercial/product acceptance vẫn false. Cleanup đã pass. Builder VM đã được deallocate; sau đó dedicated resource group gồm 9
resource (VM, OS disk, network, shutdown schedule và hai transfer account) đã được
xoá và proof `deleted_verified` đã được ghi nhận. OS disk được giữ cho tới teardown;
local guest export/package/app vẫn còn, SonataHost không bị chạm. Bản delivery
reviewable nằm ở `output/native/meomeo-delivery-result.json`.

Lượt b87 trước đã có AOSP/export/package/system verification và smoke thực tế xác
nhận Android 16, SDK 36, boot fence, ADB UID 0, root broker, `su` UID 0, memory
probe 32 byte, display MMAP, Store inventory và Store launch trong cùng boot.
Smoke vẫn failed ở bước RootProbe app-facing sau grant: app UID `10156` không lấy
được UID 0 vì `Permission denied`; dmesg ghi AVC `{ write }` từ
`untrusted_app` tới `meomeorootd_socket` (`sock_file`). Vì vậy root app grant
chưa được claim, dù root broker/su trong harness đã pass. Google sign-in, service
acceptance và Play Integrity chưa chạy. Package b87 đã được cài qua official
handler vào Application Support để phục vụ phiên engineering D53; đây chưa phải
product acceptance.

Một isolated host-GPU smoke trên package b87 đã pass trong `38.216` giây với
graphics `host`, GLES thật được báo là Apple M3 Pro và đường Vulkan host qua
MoltenVK/Metal. Cùng boot đó, MMAP frame, root broker/su UID 0, Store inventory và
Store launch đều pass. RootProbe app và memory probe không được yêu cầu trong
hardware probe; Google sign-in, service acceptance và Play Integrity cũng không
chạy. Đây là evidence transport/graphics riêng, không nâng b83 thành managed
product acceptance. Report là
`/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AzureBuilder/state/host-gpu-probe-b87/managed-android-guest-smoke.json`.

Native D53 đã dừng sau phiên engineering trên image/package b87 cũ; phiên đó từng
quan sát khoảng 53 FPS với MeoHome và PlayStore sign-in. App executable SHA256 là
`7c2c512b87b2f4f604642f71759db6864ff29dc4973039dc0eea8351d32e4f22`, RuntimeBridge
SHA256 là `f8e87775f8abdf449ca0823060920f858afea42489d40cf6dcd80758d7746df3`.
Đây là evidence engineering của bundle b87 cũ, tách khỏi lượt build b83; bản ghi này
giữ lại trạng thái UI của thời điểm đó và không đại diện cho bundle UI final hiện đã cài.
13 test IdentityStore/DisplayBridge đã pass.
Không có claim Play Integrity hoặc commercial product readiness từ phiên này. Native
Metal bundle UI mới nhất đã cài và deep strict code-sign pass với executable SHA256
`0a64e5d7dab6aad87c82a86bffe8bb2af518088e5f3471ef8e091bbc7ac0777c`, RuntimeBridge
SHA256 `f8e87775f8abdf449ca0823060920f858afea42489d40cf6dcd80758d7746df3`; install
proof là `output/design/2026-10-17/live/install-proof.json`.
Bộ UI dùng 79 vector Phosphor Core 2.1.1 assets, regular cho navigation/utility,
filled cho transport/state, giữ app/Dock icon mặc định; toàn bộ asset khớp manifest,
đúng vector và license source. Live verification có 9 test, 0 lỗi và basic live checks
cho sidebar, settings, search, New Device, Pause/Resume, Recent Apps/Home và Stop.
Native b83 Player boot snapshot trước đó đã tới MeoHome bằng executable
`1549e131238c0282fad77148fc78454fcbe89bf4f0fbc6472989dc4da76c4067`, nhận frame
49–53 FPS và 52 FPS ở frame running cuối. Boot ID là
`4b027f40-804b-4242-9388-d5b25ad160f9`, epoch là
`94EC0834-3F44-442E-85DD-3642061DEE3B`; screenshot là
`output/design/2026-10-17/live/final-player-running.png`.
Bản UI final hiện đã cài có executable SHA256
`0a64e5d7dab6aad87c82a86bffe8bb2af518088e5f3471ef8e091bbc7ac0777c`; bản này bổ sung
unexpected-exit banner, nút Open Log màu trắng và sửa selected All Devices Phosphor icon
thành trắng trên nền xanh. Proof selected icon là
`output/design/2026-10-17/live/handoff-library.png`.
Live verification có 9 test, 0 lỗi và 28 render offscreen, gồm failure state light/dark.
Evidence nằm ở `output/design/2026-10-17/live/verification.json`
và `output/design/2026-10-17/live/native-boot.json`.
Executable final này chưa được boot lại cùng engine; boot snapshot đang được giữ riêng cho
executable trước `1549e131238c0282fad77148fc78454fcbe89bf4f0fbc6472989dc4da76c4067`.
Full VoiceOver, Increase Contrast/Reduce Transparency, Google sign-in/downloads,
Play Integrity và Liên Quân chưa được xác minh. `runtimeStability:
failed_metal_assertion_after_boot`; GFXstream GLES/Apple Metal teardown đã làm engine
SIGABRT sau boot snapshot với assertion `commit command buffer with uncommitted encoder`,
nên không claim handoff đang chạy. Log là
`output/design/2026-10-17/live/engine-metal-failure.log`, macOS crash report là
`/Users/nguyenducnhat/Library/Logs/DiagnosticReports/qemu-system-aarch64-headless-2026-10-17-092436.ips`,
và screenshot lỗi đã captured tại
`output/design/2026-10-17/live/engine-metal-failure.png`.
D53 đã được chuẩn bị với guest b83 và package đã cài qua canonical installer. 30 CLI installer/focused
tests và 13 Python RootAcceptance tests cũng đã pass; các kết quả đó không thay thế
Play Integrity hoặc commercial product acceptance. Các lệnh build, ranh giới host
engine/guest OS và báo cáo được mô tả trong [Documentation/NativeRuntime.md](Documentation/NativeRuntime.md).

## Cần chuẩn bị

- Chỉ macOS 27 trở lên trên Apple Silicon; không hỗ trợ phiên bản cũ hơn.
- Xcode và developer directory có `xcrun swift`, `codesign`.
- Một gói `MeoMeoAndroid.meomeosystem` đã được packager kiểm tra. Gói bình
  thường phải chứa host engine ARM64, Linux AOSP guest `meomeo_arm64`, ADB,
  boot inputs và build input Google prebake cùng provenance/hash tương ứng.
- Người build gói cần Linux AOSP output và các build input được mô tả trong
  [Documentation/ManagedAndroidSystem.md](Documentation/ManagedAndroidSystem.md).
  Đây là quy trình tạo distribution, không phải bước setup SDK trong app.
- RuntimeBridge Python relocatable được provision lần đầu bằng script bên
  dưới. Script không cài Python vào môi trường toàn cục.

Build input Google được prebake vào Linux guest theo provenance của package;
việc package có Google files không tự chứng minh Store functional, device
certification hoặc Play Integrity. Các mốc đó cần runtime/service evidence
riêng.

## Build và chạy

Từ thư mục repository:

```sh
Scripts/embed-python.sh
Scripts/build-app.sh --debug
open "$HOME/Library/Developer/MeoMeoPlayer/AppBuild/MeoMeoPlayer.app"
```

`Scripts/embed-python.sh` tải CPython macOS arm64 standalone cùng dependency
gRPC/protobuf cần cho RuntimeBridge. `Scripts/build-app.sh` chỉ build app; nó
không tải Android SDK, system image hay Google package. Sau khi mở app, vào
**Settings → Runtime → Install MeoMeo Android…** và chọn package
`.meomeosystem` đã được phát hành nội bộ. App kiểm tra package rồi mới bật
Start Device; không có thao tác chọn SDK/API/image thay thế.

Source implementation và app binary đã cài là hai trạng thái khác nhau. Nếu
app cũ vẫn đang cài hoặc đang mở, nó giữ code cũ cho đến khi bản build mới
được package và cài lại; thay đổi trong repository không tự biến thành hành vi
của app cũ.

Chi tiết packaging và kiểm tra môi trường nằm ở
[Documentation/Build.md](Documentation/Build.md). Mô tả settings, capability
và giới hạn identity nằm ở
[Documentation/SettingsSupport.md](Documentation/SettingsSupport.md).

Nếu đã bấm **Don’t Allow** trong hộp thoại của macOS, mở **MeoMeoPlayer →
Settings → Permissions**, hoặc **Help → Permissions & Access…**. Mục này có
nút mở Files & Folders, Microphone và Login Items trong System Settings,
kèm đường dẫn để tự tìm lại nếu macOS đổi cách mở trang. Khi lỗi truy cập
file có dấu hiệu bị macOS chặn, thông báo lỗi cũng có hướng dẫn tương ứng.
Các nút này không tự cấp quyền hay thay đổi lựa chọn của người dùng.

## Root, memory và bằng chứng runtime

Root là một requirement của runtime path, không phải một nhãn cấu hình. ADB
đọc identity thực tế của guest để báo UID, `ro.debuggable`, `adbd` và boot ID.
Lát cắt memory hiện tại là read-only: tối đa 1 MiB cho một request, yêu cầu
maps snapshot, PID/start-time, host session epoch, guest boot ID và vùng mapped
đọc được. Không có memory write, process injection hay unbounded dump API.

Artifact end-to-end của các bài runtime smoke là
`output/runtime-smoke/report.json`. Report
ghi `status`, `stage`, image, UID thực, kích thước frame, kết quả input,
memory và snapshot của lần chạy gần nhất. Chỉ coi một bước đã xác minh khi
report có kết quả của bước đó; chỉ coi toàn bộ bài smoke thành công khi
`status` là `passed`. Một report cũ trên SDK/debug image chỉ là evidence
engineering của đường host/guest tương ứng, không phải evidence cho package
managed hiện tại.

Liên Quân, Store và Play Integrity cần evidence riêng của đúng guest/package
đang chạy, không được suy ra từ bài smoke dùng app kiểm thử tự sở hữu.

Một lần kiểm tra ngày 15/10/2026 đã qua 38/38 test, gồm một bài tích hợp trên
guest API 36 debug đang chạy ổn định tại thời điểm kiểm tra. Trước đó, lúc boot mới, System UI của guest
đã hiện ANR (`executing service ... SystemUIService`); hộp thoại được chọn
Wait trước lần chạy thành công. Vì vậy kết quả này xác minh đường root,
display/input, memory và snapshot trên guest đang chạy, chưa xác minh boot
mới luôn ổn định. Chi tiết nằm trong `output/verification.json`.

Bộ kiểm tra đầy đủ ngày 16/10/2026 đã chạy 111 bài: 106 đạt, 5 bỏ qua có điều
kiện, không có lỗi. Báo cáo và đường dẫn log nằm trong
`output/native/development-verification.json`. Các bài tích hợp bỏ qua không
được tính là đã kiểm chứng trong lượt này. Source-built host engine boot và
giao diện Runtime sáng/tối đã đạt trong các lượt bật kiểm tra riêng.
Trạng thái source host engine và quy trình boot thử tiếp nối được ghi tại
`output/native/android-bringup-coordinator.json`; đây là evidence engineering
riêng. Kể cả coordinator `passed`, nó không xác nhận Linux AOSP guest,
managed package, Store hoặc product readiness.

## Identity và Play Integrity

Model preset, device label và IMEI mong muốn hiện là configuration intent/profile
data trong guest managed; chúng chưa được project tuyên bố là đã rewrite đầy
đủ Android framework, radio/HAL và mọi API mà app đọc từ một thiết bị thật.
Một chuỗi hợp lệ cũng không đồng nghĩa với identity allocation hay device
authenticity đã được xác minh.

Repository hiện chưa có Play Integrity proof, certificate/key provisioning của
thiết bị thật, hoặc kết quả server chấp nhận cho Liên Quân Mobile. Không được
dùng README, settings catalog hoặc architecture blueprint để suy ra một
verdict Google hay một kết quả đăng nhập game. Thư mục `architecture/` là bản
thiết kế/hợp đồng hệ thống; implementation và runtime artifacts mới là nguồn
để đánh giá trạng thái thực tế.

## Phạm vi tài sản

Project không phân phối raw Android SDK/system images, MuMuPlayer
binary/proprietary assets, Google credential, attestation key material hoặc
Play Integrity credential. Một managed package chỉ được tạo từ các build input
được provenance ghi nhận; package presence không phải certification. Build
local tạo development artifact và không đưa ra claim Developer ID,
notarization, App Store, MuMu parity hay production attestation.
