#!/usr/bin/env python3
"""Assemble the research record and a readable local document, using stdlib only."""
from collections import Counter
from datetime import date
from html import escape
from pathlib import Path
import json
import re

BASE = Path(__file__).resolve().parent


def read_json(path):
    return json.loads(path.read_text())


settings = read_json(BASE / "lienquan-settings-catalog.json")
inspection = BASE / "mumu-inspection"
postlogin = read_json(inspection / "lienquan-postlogin-findings.json")
runtime_static = read_json(inspection / "runtime-static.json")
google_static = read_json(inspection / "google-static.json")
guest = read_json(inspection / "guest-readonly-state.json")
papers = []
for area in ("integrity", "profiles", "graphics", "memory"):
    bundle = read_json(BASE / "papers" / area / "reading-notes.json")
    for entry in bundle["papers"]:
        item = dict(entry)
        item["research_area"] = area
        item.setdefault("work_family", item["id"])
        if item["id"] in {
            "samper-remote-attestation-image-sharing-2024-2057",
            "niemi-platform-attestation-consumer-devices-2023",
            "droidunpack-ndss-2018",
        }:
            item["read_class"] = "selected_sections_or_indexed_text"
        elif item["id"] == "macdonald-attestlens-2026":
            item["read_class"] = "complete_available_abridged_author_report"
        else:
            item["read_class"] = "full_primary_text"
        papers.append(item)

sources = {
    "google_verdicts": {"title": "Google Play Integrity verdicts", "url": "https://developer.android.com/google/play/integrity/verdicts"},
    "google_overview": {"title": "Play Integrity overview", "url": "https://developer.android.com/google/play/integrity/overview"},
    "google_standard": {"title": "Standard Play Integrity requests", "url": "https://developer.android.com/google/play/integrity/standard"},
    "google_certification": {"title": "Play Protect certification", "url": "https://support.google.com/googleplay/answer/7165974?hl=en"},
    "google_key_attestation": {"title": "Hardware-backed key attestation", "url": "https://developer.android.com/privacy-and-security/security-key-attestation"},
    "android_attestation_fields": {"title": "Key and ID attestation / RootOfTrust", "url": "https://source.android.com/docs/security/features/keystore/attestation"},
    "gpgpc_integrity": {"title": "Integrity protection for Google Play Games on PC", "url": "https://developer.android.com/games/playgames/integrity"},
    "gpgpc_developer": {"title": "Google Play Games Developer Emulator", "url": "https://developer.android.com/games/playgames/emulator"},
    "avf_security": {"title": "Android Virtualization Framework security", "url": "https://source.android.com/docs/core/virtualization/security"},
    "microdroid": {"title": "Microdroid and per-VM attestation", "url": "https://source.android.com/docs/core/virtualization/microdroid"},
    "avd": {"title": "AVD profiles, images and root", "url": "https://developer.android.com/studio/run/managing-avds"},
    "emulator_acceleration": {"title": "Android Emulator acceleration", "url": "https://developer.android.com/studio/run/emulator-acceleration"},
    "android_selinux": {"title": "SELinux on Android", "url": "https://source.android.com/docs/security/features/selinux"},
    "linux_memory": {"title": "Linux process memory API", "url": "https://man7.org/linux/man-pages/man2/process_vm_readv.2.html"},
    "gfxstream": {"title": "AOSP gfxstream", "url": "https://android.googlesource.com/platform/hardware/google/gfxstream/+/refs/heads/main/README.md"},
    "angle": {"title": "ANGLE upstream", "url": "https://chromium.googlesource.com/angle/angle/"},
    "metal_families": {"title": "Metal feature sets", "url": "https://developer.apple.com/metal/feature-sets/"},
    "frame_pacing": {"title": "Android frame pacing", "url": "https://developer.android.com/games/sdk/frame-pacing"},
    "mumu_root": {"title": "MuMu Mac root manager support", "url": "https://www.mumuplayer.com/blog/how-to-use-magisk-on-mac.html"},
    "mumu_config": {"title": "MuMu Mac developer configuration", "url": "https://www.mumuplayer.com/help/mac/developer-support-function.html"},
    "garena_policy": {"title": "Garena policy effective 1 January 2026", "url": "https://lienquan.garena.vn/cap-nhat-cac-hanh-vi-bi-xu-phat-va-thoi-han-khoa-tu-1-1-2026/"},
    "garena_graphics": {"title": "Liên Quân July 2026 graphics settings", "url": "https://lienquan.garena.vn/chi-tiet-ban-cap-nhat-ngay-hoi-lien-quan-08-07-2026/"},
    "lienquan_store": {"title": "Garena Liên Quân Mobile on Google Play", "url": "https://play.google.com/store/apps/details?hl=vi&id=com.garena.game.kgvn"},
    "tencent_ace_java": {"title": "Tencent ACE Java integration", "url": "https://cloud.tencent.com/document/product/654/14479"},
    "tencent_ace_features": {"title": "Tencent ACE features", "url": "https://intl.cloud.tencent.com/document/product/1018/30303?lang=en"},
    "garena_client_security": {"title": "Garena unofficial-client security notice", "url": "https://lienquan.garena.vn/thong-bao-ve-viec-xu-ly-client-khong-chinh-thuc-tai-viet-nam/"},
}

local_observations = [
    {
        "subject_vi": "CPU và virtual machine",
        "observed_vi": "Bản cài MuMu 1.9.2/build 1009002000 có QEMU AArch64 8.0.4, liên kết Hypervisor.framework, HVF symbols và tham số -accel hvf. Guest được đọc trực tiếp là ARM64, Android release 12/API 32, kernel 4.19, page 4 KiB.",
        "limit_vi": "Bằng chứng binary xác nhận stack có HVF; chưa trace từng vCPU hoặc benchmark instance.",
        "records": ["runtime-static.json", "guest-readonly-state.json"],
    },
    {
        "subject_vi": "Root trong cùng guest đang mở game",
        "observed_vi": "ADB shell trả UID 0, context u:r:su:s0; SELinux Permissive. Liên Quân 1.64.1.7/com.garena.game.kgvn ở topResumedActivity và cùng process đã được đọc danh sách thư viện từ /proc/PID/maps.",
        "limit_vi": "Đã xác nhận ADB root và đọc metadata mappings. Chưa đọc byte RAM game, chưa xác nhận app-facing su manager, chưa tự đăng nhập hoặc chơi trận.",
        "records": ["guest-readonly-state.json", "lienquan-live-metadata.json", "lienquan-runtime-modules.json"],
    },
    {
        "subject_vi": "Model và cấu hình theo app",
        "observed_vi": "Preset có 14 brand/58 model. Guest đang khai báo Xiaomi 2308CPXD0C. Đã đọc trực tiếp app-device-prop-android12.config/app-device-prop.config trong guest: file Android 12 có rule Samsung cho Play Store/Google, cùng rule riêng cho một số package Tencent. File Samsung có bộ model/fingerprint/build/SoC properties.",
        "limit_vi": "Đã xác nhận file cấu hình tồn tại trong guest; chưa trace giá trị mà từng app thực sự nhận, rule precedence hay remote fetch. Không có rule literal/candidate regex match cho kgvn trong hai file đã đọc, nhưng cơ chế khác vẫn chưa được loại trừ.",
        "records": ["guest-property-configs.json", "google-static.json", "runtime-static.json", "guest-readonly-state.json"],
    },
    {
        "subject_vi": "Renderer và Metal",
        "observed_vi": "libRenderer có Goldfish-style Vulkan decoder, ANGLE, MoltenVK, Metal/IOSurface linkage, ASTC native/fallback và các graphics/input settings.",
        "limit_vi": "Chưa trace backend đang chọn, capability cụ thể của M3 Pro, frame time hoặc độ trễ input.",
        "records": ["runtime-static.json"],
    },
    {
        "subject_vi": "Lớp bảo mật trong Liên Quân",
        "observed_vi": "APK có com.gamesafe.ano.AnoSdk; class initializer gọi loadLibrary(anogs). Process thực đã nạp libanogs.so/libanort.so. Wrapper có init, setUserInfo, getReportData, onRecvData và game-status lifecycle.",
        "limit_vi": "Đây là đầu mối cụ thể cho security SDK, chưa xác định nhánh gây thông báo hạn chế hoặc rule server quyết định cho qua.",
        "records": ["lienquan-postlogin-findings.json", "anosdk-smali.txt", "lienquan-runtime-modules.json"],
    },
    {
        "subject_vi": "Google và nguồn gốc bản cài",
        "observed_vi": "Google Play/GMS có trong guest. Chưa lấy integrity token hoặc đọc certification screen. Outer/nested bundle có signature Authority LOVE, không có TeamIdentifier; seal verification pass, Gatekeeper assessment reject.",
        "limit_vi": "Kết luận này áp dụng cho bản cài local đang kiểm tra; stock NetEase provenance chưa xác minh độc lập. Signing không chứng minh cơ chế bypass. GMS/model/release-keys không tự xác nhận verdict Google.",
        "records": ["google-static.json", "runtime-static.json", "guest-readonly-state.json"],
    },
]

layers = [
    {
        "id": "profile", "name_vi": "Thuộc tính và model thiết bị",
        "signals_vi": "Model, brand, form factor, display/DPI, locale, sensor list, API/ABI và capabilities.",
        "authority_vi": "Android image, virtual devices và profile do mình triển khai.",
        "capability_vi": "Có thể xây profile nhất quán và cho người dùng chọn. Tên model không cấp firmware OEM hoặc chứng nhận Google.",
        "source_ids": ["avd", "mumu_config"],
    },
    {
        "id": "behavior", "name_vi": "Hành vi và khả năng thực thi",
        "signals_vi": "Đồ họa, cảm biến, input, timing, bộ nhớ, trạng thái root và các API mà app quan sát.",
        "authority_vi": "Guest kernel/framework, hypervisor và driver/renderer.",
        "capability_vi": "Có thể cải thiện độ đúng và độ ổn định. Không có lời hứa không thể bị mọi detector phân biệt với thiết bị vật lý.",
        "source_ids": ["emulator_acceleration", "android_selinux"],
        "paper_ids": ["petsas-eurosec-2014", "garfinkel-hotos-2007", "trinity-tocs-2024"],
    },
    {
        "id": "hardware_evidence", "name_vi": "Chứng thực có nguồn tin cậy",
        "signals_vi": "Key attestation, secure boot measurements, bootloader/image state, trusted root và freshness.",
        "authority_vi": "Root of trust, provisioning và verifier chấp nhận chuỗi đó.",
        "capability_vi": "Có thể triển khai API/chuỗi cho dịch vụ do mình kiểm soát. Tự ký một chain không làm Google hoặc Garena tin chain đó.",
        "source_ids": ["google_key_attestation", "android_attestation_fields"],
        "paper_ids": ["aldoseri-android-attestation-symbolic-2023", "prunster-fides-2019"],
    },
    {
        "id": "google_verdict", "name_vi": "Google Play Integrity verdict",
        "signals_vi": "App recognition, account license, device verdict, request binding và các environment/risk signals được bật.",
        "authority_vi": "Google đánh giá; server của app xác minh và sử dụng kết quả.",
        "capability_vi": "Có thể tích hợp và hiển thị kết quả thật đúng app/request. Emulator không tự cấp được DEVICE/STRONG/VIRTUAL verdict.",
        "source_ids": ["google_overview", "google_verdicts", "google_standard", "gpgpc_integrity"],
    },
    {
        "id": "service_acceptance", "name_vi": "Dịch vụ quyết định chấp nhận",
        "signals_vi": "Chính sách của server, trạng thái client/account và các hệ thống riêng ngoài Play Integrity.",
        "authority_vi": "Chủ dịch vụ hoặc nhà phát hành game.",
        "capability_vi": "Liên Quân thực tế nạp Ano SDK/native security modules. Nguồn chính xác của thông báo sau đăng nhập và việc game có dùng Play Integrity vẫn chưa xác định; quyết định chấp nhận phải khảo sát ở chính lớp game.",
        "source_ids": ["google_verdicts", "tencent_ace_java", "garena_client_security"],
        "paper_ids": ["macdonald-attestlens-2026", "ibrahim-safetynot-2021"],
    },
]

findings = [
    {
        "id": "F8", "kind": "local_runtime_and_static_observation",
        "text_vi": "MuMu đang cài có stack QEMU/HVF, Android ARM64/API 32, ADB root thực và model profile. Root shell cùng tồn tại với process Liên Quân ở foreground; việc qua cổng sau đăng nhập/chơi được là kết quả người dùng báo, chưa được nghiên cứu tự tái hiện.",
        "local_records": ["runtime-static.json", "guest-readonly-state.json", "lienquan-live-metadata.json"],
    },
    {
        "id": "F9", "kind": "local_static_observation",
        "text_vi": "MuMu có cấu hình property theo package, ngoài model global. Đã đọc được file config thực trong guest với rule cho Google/Play Store và một số game Tencent; hai file đã đọc không có rule/candidate regex match cho com.garena.game.kgvn. Chưa trace rule được áp dụng trong process. Đây là cơ chế tương thích cụ thể, chưa phải lời giải Google attestation hay cổng Liên Quân.",
        "local_records": ["guest-property-configs.json", "google-static.json"],
        "source_ids": ["mumu_config"],
    },
    {
        "id": "F10", "kind": "local_security_sdk_observation",
        "text_vi": "Bản game 1.64.1.7 có AnoSdk trong DEX và đã nạp libanogs/libanort trong process thực. Wrapper có init/user-info/report/receive. Tài liệu Tencent ACE mô tả kiến trúc gửi user context sau login và báo cáo security scans, nhưng dùng thế hệ TP2/tersafe2 cũ; không được đồng nhất mọi chi tiết với phiên Ano đang cài.",
        "local_records": ["lienquan-postlogin-findings.json", "anosdk-smali.txt"],
        "source_ids": ["tencent_ace_java", "tencent_ace_features"],
    },
    {
        "id": "F1", "kind": "engineering_capability",
        "text_vi": "Mình có thể triển khai Android ARM64 có root, dịch vụ đọc bộ nhớ và controller macOS trong cùng phiên chạy; profile thiết bị và các settings nằm trong lớp phần mềm kiểm soát được.",
        "source_ids": ["avd", "android_selinux", "linux_memory", "emulator_acceleration"],
    },
    {
        "id": "F2", "kind": "official_requirement",
        "text_vi": "DEVICE trên Android 13+ yêu cầu thiết bị genuine/certified, bằng chứng phần cứng của bootloader khóa và image nhà sản xuất được chứng nhận. Đây không phải thuộc tính model có thể đặt trong settings.",
        "source_ids": ["google_verdicts", "google_key_attestation"],
    },
    {
        "id": "F3", "kind": "research_boundary",
        "text_vi": "Không tìm thấy con đường công khai được hỗ trợ để hứa root và đọc bộ nhớ tùy ý cùng phiên trong emulator Mac tự xây, đồng thời luôn nhận Google DEVICE/STRONG như thiết bị thật. Đây là kết quả khảo sát có giới hạn, không phải định lý rằng mọi attestation experiment đều bất khả thi.",
        "source_ids": ["google_verdicts", "gpgpc_integrity", "gpgpc_developer"],
        "paper_ids": ["aldoseri-android-attestation-symbolic-2023", "prunster-fides-2019", "ibrahim-safetynot-2021"],
    },
    {
        "id": "F4", "kind": "official_requirement",
        "text_vi": "VIRTUAL hiện được tài liệu hóa cho Google Play Games on PC. Google Developer Emulator cũng được ghi rõ không trả về VIRTUAL; đây không phải một đường tắt cho custom Mac emulator có root.",
        "source_ids": ["gpgpc_integrity", "gpgpc_developer"],
    },
    {
        "id": "F5", "kind": "engineering_inference",
        "text_vi": "Host VMI giúp đọc/tái dựng bộ nhớ, không thay guest root và không tạo chữ ký của Google. pKVM bảo vệ bộ nhớ pVM khỏi host; cấp host quyền đọc mọi page từ bỏ thuộc tính bảo mật đó. AVF/DICE attestation không tự trở thành Play Integrity.",
        "source_ids": ["avf_security", "microdroid"],
        "paper_ids": ["sok-introspection-trust-semantic-gap-2014", "droidscope-usenix-security-2012"],
    },
    {
        "id": "F6", "kind": "target_unknown",
        "text_vi": "Chưa có bằng chứng riêng rằng Liên Quân VN hiện gọi hoặc bắt buộc một verdict Play Integrity cụ thể. Không tìm thấy namespace Play Integrity/SafetyNet/AppCheck trong 5 DEX đã scan, nhưng native/dynamic/transitive code vẫn chưa được loại trừ. Exact message chưa được truy đến resource/branch/response; không gọi nó là lỗi Play Integrity chỉ dựa vào thời điểm sau login.",
        "source_ids": ["lienquan_store", "google_verdicts"],
        "local_records": ["lienquan-postlogin-findings.json", "lienquan-static-strings.json"],
        "paper_ids": ["macdonald-attestlens-2026"],
    },
    {
        "id": "F7", "kind": "engineering_design",
        "text_vi": "Phiên chơi giữ HVF/ARM64 và memory sampler theo vùng, có rate limit/backpressure. Taint, instruction tracing và full-memory graph là công cụ phân tích bổ sung ngoài đường xử lý khung hình; root và reader vẫn ở phiên live.",
        "source_ids": ["emulator_acceleration", "linux_memory"],
        "paper_ids": ["decaf-issta-2014", "panda-cucs-023-14", "deepmem-ccs-2018"],
    },
]

all_urls = {s["url"] for s in sources.values()}
all_urls.update(s["url"] for s in settings["sources"].values())
all_urls.update(p[k] for p in papers for k in ("landing_url", "pdf_url") if p.get(k))

study = {
    "schema_version": 1,
    "date": "2026-10-15",
    "status": "research_and_bounded_local_inspection_complete_implementation_not_started",
    "user_requirements": {
        "host": "MacBook Pro M3 Pro, 18 GB RAM (user supplied)",
        "target": "Garena Liên Quân Mobile Vietnam",
        "expected_package_from_store": "com.garena.game.kgvn",
        "observed_runtime_package": "com.garena.game.kgvn",
        "observed_game_version": "1.64.1.7 / 176857764",
        "root_required": True,
        "process_memory_read_required": True,
        "same_live_session_required": True,
        "primary_goal": "Liên Quân accepts the same rooted live session through its post-login security gate; investigate whether acceptance requires real-device classification, Play Integrity, or other game-side checks.",
        "reported_gate_message": "access temporary restricted",
        "reported_mumu_result": "User reports that MuMu can play; independent gameplay reproduction not performed.",
        "additional_goal": "Playable experience, selectable model profiles and comprehensive settings including niche users.",
        "separate_profiles_satisfy_requirement": False,
    },
    "summary_vi": "Có thể phát triển emulator Apple Silicon có root, đọc process memory cùng phiên, model profiles và các tính năng dùng hằng ngày. Bản MuMu local cho thấy stack QEMU/HVF, root-ADB thực, graphics bridge và per-app property config. Liên Quân nạp Ano security SDK; cơ chế quyết định thông báo sau login chưa được xác định. Vì vậy, phần VM/root/memory/profile là khả năng triển khai cụ thể; việc phiên mới tự xây qua đúng cổng game và được coi là thiết bị vật lý vẫn là bài toán chưa giải xong, không được thay bằng một lời hứa Google verdict.",
    "research_stats": {
        "documents": len(papers),
        "distinct_work_families": len({p["work_family"] for p in papers}),
        "reading_classes": dict(Counter(p["read_class"] for p in papers)),
        "settings_groups": len(settings["groups"]),
        "settings": sum(len(g["settings"]) for g in settings["groups"]),
        "unique_source_urls": len(all_urls),
        "counts_note": "Trinity 2022 and 2024 are two publications in one research family. AttestLens version read is the abbreviated author report, not the complete WiSec publication. Three records contain selected-section/indexed readings.",
    },
    "trust_layers": layers,
    "findings": findings,
    "local_observations": local_observations,
    "local_inspection_records": {
        "runtime_static": "mumu-inspection/runtime-static.json",
        "google_and_property_static": "mumu-inspection/google-static.json",
        "guest_state": "mumu-inspection/guest-readonly-state.json",
        "guest_property_configs": "mumu-inspection/guest-property-configs.json",
        "game_postlogin": "mumu-inspection/lienquan-postlogin-findings.json",
        "api_wrapper": "mumu-inspection/anosdk-smali.txt",
        "apk_hashes": "mumu-inspection/lienquan-apk-inventory.json",
    },
    "sources": sources,
    "papers": papers,
    "settings_catalog": str(BASE / "lienquan-settings-catalog.json"),
    "proposed_architecture": {
        "live_guest": "One controlled ARM64 Android VM with root and a dedicated memory-reader SELinux domain/capabilities.",
        "host": "Native macOS controller, HVF-compatible runtime, renderer and input bridge.",
        "model_profiles": "Coherent global and versioned per-app compatibility profiles, with effective-value diagnostics. Image-derived ABI/build/patch and trust information remain sourced.",
        "memory": "Region-based process reader, timestamped partial-read handling, bounded chunks, rate/time budgets and asynchronous streaming; optional host VMI with image-specific profiles.",
        "google_integration": "A separately confirmed Google component/licensing/provisioning path; diagnostics describe genuine per-app/request results, not an editable pass flag.",
        "profile_example": settings["initial_candidate"],
        "unbenchmarked": True,
    },
    "unresolved": [
        "Resource, nhánh client hoặc response server sinh thông báo sau login; đã thấy Ano SDK, chưa xác định nguồn chính xác của lỗi.",
        "MuMu được chấp nhận là emulator hay được phân loại là thiết bị vật lý, và các tín hiệu nào quyết định điều đó trong phiên Liên Quân.",
        "Việc game có gọi Play Integrity và có bắt buộc verdict nào hay không.",
        "Con đường provisioning/chấp thuận Google cho VM có root này; khảo sát chưa tìm thấy route hỗ trợ công khai.",
        "Các giá trị property thực sự trả về cho từng app và thứ tự ưu tiên của các rule; config tồn tại chưa đủ xác định rule active.",
        "Nguồn gốc stock NetEase của bản MuMu local chưa được xác minh độc lập.",
        "Hiệu năng game và overhead reader trên đúng biến thể CPU/GPU M3 Pro của người dùng.",
    ],
    "implementation_order": [
        {"step": 1, "deliverable": "Guest ARM64/HVF có root control và process reader trong cùng VM; kiểm tra byte reads trước bằng process thử do mình tạo và các vùng nhớ xác định."},
        {"step": 2, "deliverable": "Lát cắt Liên Quân gồm Android image, renderer, touch mapping và cổng sau đăng nhập. Cơ chế cổng vẫn là phần nghiên cứu chưa giải xong; chưa có chức năng bảo đảm pass."},
        {"step": 3, "deliverable": "Model/profile compiler với rule theo app có version, công cụ xem profile hiệu lực và giới hạn tài nguyên đo được cho M3 Pro 18 GB."},
        {"step": 4, "deliverable": "Ứng dụng Mac, nhiều instance, clone/rollback, chia sẻ file, camera/audio/sensors, input và các settings chi tiết trong catalog."},
    ],
    "not_performed": ["No agent-initiated game login or match", "No third-party process memory bytes read or debugger attached; /proc/PID/maps metadata only", "No Play Integrity token acquired", "No certification/provisioning or root/model change", "No emulator implementation"],
}

paper_ids = {p["id"] for p in papers}
assert len(paper_ids) == len(papers)
for record in layers + findings:
    assert set(record.get("source_ids", [])) <= set(sources)
    assert set(record.get("paper_ids", [])) <= paper_ids

(BASE / "lienquan-trust-study.json").write_text(json.dumps(study, ensure_ascii=False, indent=2) + "\n")


def e(value):
    if value is None:
        return "Chưa xác định"
    if isinstance(value, (dict, list)):
        value = json.dumps(value, ensure_ascii=False)
    return escape(str(value))


def citation_links(record):
    links = [f'<a href="{e(sources[s]["url"])}">{e(sources[s]["title"])}</a>' for s in record.get("source_ids", [])]
    links += [f'<a href="{e(next(p for p in papers if p["id"] == pid)["landing_url"])}">{e(pid)}</a>' for pid in record.get("paper_ids", [])]
    links += [f'<a href="mumu-inspection/{e(name)}">{e(name)}</a>' for name in record.get("local_records", [])]
    return "; ".join(links)


parts = ["""<!doctype html><html lang="vi"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Android emulator: Liên Quân, root và external trust</title>
<style>
:root{color-scheme:light dark}body{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;max-width:1120px;margin:40px auto;padding:0 24px;font-size:15px;line-height:1.65}h1{font-size:28px;line-height:1.25;font-weight:650;max-width:850px}p{max-width:94ch}a{color:LinkText;text-underline-offset:3px}table{border-collapse:collapse;width:100%;margin:18px 0 28px;font-size:13px}th,td{text-align:left;vertical-align:top;border-bottom:1px solid color-mix(in srgb,CanvasText 18%,transparent);padding:10px 9px;overflow-wrap:anywhere}th{font-weight:650}code,pre{font-family:ui-monospace,Menlo,monospace;font-size:12px;white-space:pre-wrap;overflow-wrap:anywhere}.meta{opacity:.72}.section{margin-top:36px;font-size:20px}details{margin:18px 0}summary{cursor:pointer;font-weight:600;line-height:1.5}small{font-size:12px}.table-wrap{overflow-x:auto}.paper{margin:24px 0 30px}.paper p{margin:6px 0}.status{font-weight:600}@media(max-width:600px){body{margin:24px auto;padding:0 14px}h1{font-size:23px}th,td{padding:8px 5px}table{font-size:12px}}@media print{body{max-width:none;margin:0;font-size:10pt}details{break-inside:avoid}a{color:inherit}table{font-size:8pt}.paper{break-inside:avoid}.section{break-after:avoid}summary{list-style:none}}
</style><body>""",
    "<h1>Android emulator cho Liên Quân: root, đọc RAM và được dịch vụ tin cậy</h1>",
    "<p class=meta>15/10/2026 · MacBook Pro M3 Pro, RAM 18 GB · Paper, nguồn chính thức và kiểm tra bản MuMu/game đang cài</p>",
    "<p><strong>Mục tiêu chính:</strong> qua lớp kiểm tra sau đăng nhập Liên Quân trong khi root và đọc bộ nhớ hoạt động ngay trong cùng phiên chơi. Người dùng báo thông báo <code>access temporary restricted</code> khi không qua. Việc lớp này có dùng Play Integrity hay đòi phân loại là điện thoại vật lý chưa được xác định. Hai profile riêng không đáp ứng yêu cầu.</p>",
    f'<p class=status>{e(study["summary_vi"])}</p>',
    f'<p>Corpus: {len(papers)} tài liệu, {study["research_stats"]["distinct_work_families"]} dòng nghiên cứu; {study["research_stats"]["settings"]} settings trong {len(settings["groups"])} nhóm. Các setting đều là thiết kế đề xuất, chưa được triển khai. Ghi chú đọc phân biệt bản gốc, bản rút gọn và các phần chỉ đọc được qua indexed text.</p>',
    "<p class=section><strong>MuMu và Liên Quân: bằng chứng thực tế vừa kiểm tra</strong></p>",
    "<table><thead><tr><th>Thành phần</th><th>Đã quan sát</th><th>Giới hạn</th></tr></thead><tbody>",
]
for observation in local_observations:
    links = "; ".join(f'<a href="mumu-inspection/{e(name)}">{e(name)}</a>' for name in observation["records"])
    parts.append(f'<tr><td><strong>{e(observation["subject_vi"])}</strong></td><td>{e(observation["observed_vi"])}<br><small>{links}</small></td><td>{e(observation["limit_vi"])}</td></tr>')
parts += [
    "</tbody></table>",
    "<p><strong>Luồng security SDK đọc được:</strong> <code>AnoSdk.&lt;clinit&gt; → loadLibrary(anogs)</code>; <code>init → native init</code>; <code>setUserInfo → native setuserinfo</code>; <code>getReportData → getsdkantidata</code>; <code>onRecvData → senddatatosdk</code>. Đây là quan hệ trong wrapper thực, chưa phải trace trình tự sau đăng nhập của game.</p>",
    "<p>MuMu chơi được theo quan sát người dùng là mốc tương thích có giá trị. Nó chưa cho biết server chấp nhận một emulator, không áp dụng một kiểm tra nào đó, hay phân loại thành điện thoại vật lý. Không tìm ra exact message trong bounded APK/native string scan; các mảnh từ temporar/access/restrict của libanogs chỉ là diagnostics thông thường.</p>",
    "<p class=section><strong>Các lớp tín hiệu và bên quyết định</strong></p>",
    "<div class=table-wrap><table><thead><tr><th>Lớp</th><th>Tín hiệu</th><th>Authority</th><th>Khả năng triển khai</th></tr></thead><tbody>",
]
for layer in layers:
    parts.append(f'<tr><td><strong>{e(layer["name_vi"])}</strong></td><td>{e(layer["signals_vi"])}</td><td>{e(layer["authority_vi"])}</td><td>{e(layer["capability_vi"])}</td></tr>')
parts.append("</tbody></table></div>")
parts.append("<p class=section><strong>Kết luận kỹ thuật và nguồn</strong></p>")
for finding in findings:
    parts.append(f'<p><strong>{e(finding["id"])}.</strong> {e(finding["text_vi"])}</p><p><small>{citation_links(finding)}</small></p>')
parts += [
    "<p class=section><strong>Kiến trúc giữ root và đọc RAM trong cùng phiên</strong></p>",
    "<pre>macOS controller / global + per-app profiles / graphics / input\n                          |\n                One ARM64 Android guest (HVF)\n                   |                    |\n              Game process       Root memory service\n                   |                    |\n             Ano/security SDK     Bounded range reader\n                   |                    |\n          Game/service backend      macOS memory tool\n                   |\n       Post-login acceptance decision\n\nGoogle Play services / verifier: separate possible path,\nnot established as this game's post-login mechanism.</pre>",
    "<p>Profile tùy chỉnh, quyền root và reader thuộc lớp mình kiểm soát. Google verifier và server game là các authority độc lập. Dữ liệu model, RAM hoặc một kết quả từ app kiểm tra của mình không đại diện cho quyết định của server Liên Quân.</p>",
    "<p><strong>Cấu hình khởi đầu được đề xuất:</strong> một VM, 4 vCPU, 4 GiB guest RAM, 1600×900, yêu cầu 60 FPS, root và memory service bật. Đây là candidate chưa benchmark; có thể tăng RAM hoặc thay image khi biết working set thực tế. M3 Pro dùng unified memory nên phải dành tài nguyên cho renderer và macOS.</p>",
    "<p>Memory reader dùng các vùng được chọn, chunks và rate limit. Double sampling chỉ giảm/phát hiện một số race; không bảo đảm một object đang thay đổi là snapshot nguyên tử. Full guest RAM, process virtual memory và ART objects là ba lớp dữ liệu khác nhau.</p>",
    "<p class=section><strong>Thứ tự triển khai có đầu ra cụ thể</strong></p><ol>",
    *(f'<li>{e(step["deliverable"])}</li>' for step in study["implementation_order"]),
    "</ol><p>Cổng sau đăng nhập phải được giải quyết trong lát cắt Liên Quân đầu tiên, trước khi mở rộng toàn bộ giao diện và settings. Nghiên cứu hiện chưa cung cấp một implementation đã qua cổng đó.</p>",
    "<p class=section><strong>Settings: điều khiển được, phụ thuộc tích hợp và trạng thái chỉ đọc</strong></p>",
    "<p>Chọn model tạo simulated profile nhất quán. Android version/ABI/page size đi theo image phù hợp; patch, boot state, certificate và verdict hiển thị nguồn gốc/trạng thái thật. Trong catalog, <code>read_only_status</code> là kết quả quan sát, không phải nút cấp chứng nhận.</p>",
    "<table><thead><tr><th>Nhóm</th><th>Số</th><th>Ví dụ</th></tr></thead><tbody>",
]
for group in settings["groups"]:
    examples = "; ".join(s["label_vi"] for s in group["settings"][:4])
    parts.append(f'<tr><td>{e(group["title_vi"])}</td><td>{len(group["settings"])}</td><td>{e(examples)}</td></tr>')
parts.append("</tbody></table>")
parts.append("<p class=section><strong>Paper: nội dung đã đọc, kết quả và giới hạn áp dụng</strong></p>")
for n, paper in enumerate(papers, 1):
    parts += [
        '<div class=paper>',
        f'<p><strong>{n}. <a href="{e(paper["landing_url"])}">{e(paper["title"])}</a></strong> ({paper["year"]})</p>',
        f'<p class=meta>{e(", ".join(paper["authors"]))} · {e(paper["venue"])} · {e(paper["publication_type"])}</p>',
        f'<p><strong>Đã đọc:</strong> {e(paper.get("version_read", paper["reading_depth"]))} {e("; ".join(paper["sections_read"]))}.</p>',
        f'<p><strong>Kết quả:</strong> {e(paper["findings_vi"])}</p>',
        f'<p><strong>Giới hạn:</strong> {e(paper["limits_vi"])}</p>',
        f'<p><strong>Áp dụng vào thiết kế:</strong> {e(paper["design_implication_vi"])}</p>',
        (f'<p><small><a href="{e(paper["pdf_url"])}">Bản PDF hoặc bản tác giả đã tham khảo</a></small></p>'
         if paper.get("pdf_url") else '<p><small>Không có URL PDF truy cập được trong đợt đọc này; xem nguồn và giới hạn đọc ở trên.</small></p>'),
        '</div>',
    ]
parts.append("<p class=section><strong>Danh mục settings đầy đủ</strong></p>")
for group in settings["groups"]:
    parts.append(f'<details><summary>{e(group["title_vi"])} · {len(group["settings"])} mục</summary><p>{e(group["purpose"])}</p><div class=table-wrap><table><thead><tr><th>Setting</th><th>Loại / trạng thái</th><th>Candidate / phạm vi</th><th>Mục đích / phụ thuộc</th></tr></thead><tbody>')
    for setting in group["settings"]:
        parts.append(f'<tr><td><strong>{e(setting["label_vi"])}</strong><br><code>{e(setting["id"])}</code></td><td>{e(setting["control_class"])}<br>{e(setting["support_status"])}<br>{e(setting["hot_change"])}</td><td>{e(setting["default_candidate"])}<br><small>{e(setting["options_or_range"])}</small></td><td>{e(setting["purpose"])}<br><small>{e(setting["applicability"])}<br>{e(setting["depends_on"])}</small></td></tr>')
    parts.append('</tbody></table></div></details>')
parts += [
    "<p class=section><strong>Điểm còn chưa xác định</strong></p><ul>",
    *(f'<li>{e(x)}</li>' for x in study["unresolved"]),
    "</ul>",
    f'<p><small>Garena có chính sách emulator riêng tại <a href="{e(sources["garena_policy"]["url"])}">trang quy định hiện hành</a>. Chính sách của game và kết quả Google là hai lớp khác nhau; nghiên cứu này tập trung kiến trúc tín hiệu/trust, không coi kết quả của một lớp là chấp thuận của lớp kia.</small></p>',
    "<p class=meta>Trạng thái: nghiên cứu và kiểm tra local có giới hạn đã hoàn tất cho đợt này. Đã đọc metadata root/properties, APK, mã thư viện cài sẵn và danh sách mappings trong process. Chưa tạo emulator, chưa tự đăng nhập/chơi trận, chưa đọc byte bộ nhớ game, chưa lấy Play Integrity token và chưa thay đổi root/model/provisioning/chứng nhận.</p>",
    "</body></html>",
]
(BASE / "lienquan-trust-report.html").write_text("\n".join(parts) + "\n")

mermaid = '''flowchart TD
    HOST["MuMu local 1.9.2<br/>Host app và model presets"] --> QEMU["QEMU AArch64 / HVF<br/>Bằng chứng tĩnh"]
    QEMU --> GUEST["Android 12 / API 32 / ARM64<br/>Guest quan sát trực tiếp"]
    HOST --> RENDER["Renderer có ANGLE / MoltenVK / Metal<br/>Active path chưa trace"]
    PROPS["Global model và per-app property config<br/>Shipped rules, active values chưa trace"] --> GUEST
    GUEST --> ADB["ADB UID 0<br/>SELinux Permissive đã quan sát"]
    GUEST --> GAME["Liên Quân 1.64.1.7<br/>Foreground process đã quan sát"]
    GAME --> ANO["AnoSdk / libanogs / libanort<br/>Code và loaded modules đã quan sát"]
    ANO -. "luồng tới quyết định chưa trace" .-> GATE["Cổng sau đăng nhập<br/>User báo pass trên MuMu / lỗi nếu fail"]
    GAME -. "việc tích hợp chưa xác định" .-> GOOGLE["Google Play Integrity verifier"]
    READER["Thiết kế đề xuất: root process reader<br/>Cùng guest, đọc theo vùng và có rate limit"] -.-> GUEST
    READER -.-> MAC["Công cụ bộ nhớ macOS đề xuất"]
%% Solid relations summarize artifact/runtime observations, not every active call path.
%% Dashed relations are unresolved paths or unimplemented design.
'''
(BASE / "lienquan-trust-map.mmd").write_text(mermaid)

print(json.dumps({"papers": len(papers), "distinct_work_families": study["research_stats"]["distinct_work_families"], "reading_classes": study["research_stats"]["reading_classes"], "settings": study["research_stats"]["settings"], "groups": len(settings["groups"]), "source_urls": len(all_urls), "generated": ["lienquan-trust-study.json", "lienquan-trust-report.html", "lienquan-trust-map.mmd"]}, ensure_ascii=False))
