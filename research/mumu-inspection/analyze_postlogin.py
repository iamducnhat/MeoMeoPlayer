#!/usr/bin/env python3
"""Assemble bounded, read-only evidence about this installed game's security SDK."""
from datetime import datetime
from hashlib import sha256
from pathlib import Path
import json
import re

BASE = Path(__file__).resolve().parent


def read_json(name):
    return json.loads((BASE / name).read_text())


smali_path = BASE / "anosdk-smali.txt"
smali = smali_path.read_text()
method_refs = []
for number, line in enumerate(smali.splitlines(), 1):
    if line.startswith(".method "):
        method_refs.append({"declaration": line, "line": number})

literal_context = []
library = BASE / "runtime-libraries/libanogs.so"
for match in re.finditer(rb"[\x20-\x7e]{4,}", library.read_bytes()):
    value = match.group().decode("ascii")
    if re.search(r"temporar|restrict|access", value, re.I):
        literal_context.append({"file_offset": hex(match.start()), "text": value[:1500]})

live_path = BASE / "lienquan-live-metadata.json"
data = {
    "schema": "lienquan-postlogin-evidence-v1",
    "assembled_at": datetime.now().astimezone().isoformat(),
    "scope": "The installed local MuMu artifact and Liên Quân package; read-only inspection.",
    "user_report": {
        "mumu_can_play": True,
        "restriction_after_login": True,
        "message_as_reported": "access temporary restricted",
        "independent_reproduction": False,
        "interpretation": "The acceptance target is this game's post-login security gate; a Google Play Integrity verdict is not established by the report.",
    },
    "live_game": read_json(live_path.name) if live_path.exists() else None,
    "guest_evidence": "guest-readonly-state.json",
    "guest_property_config_record": "guest-property-configs.json",
    "runtime_modules": read_json("lienquan-runtime-modules.json"),
    "apk_inventory": "lienquan-apk-inventory.json",
    "runtime_code_inventory": "runtime-code-modules.json",
    "sdk_wrapper": {
        "class": "com.gamesafe.ano.AnoSdk",
        "source_apk": "apk/base.apk",
        "disassembler": "Existing Android SDK apkanalyzer dex code",
        "disassembly_file": smali_path.name,
        "disassembly_sha256": sha256(smali_path.read_bytes()).hexdigest(),
        "method_declarations": method_refs,
        "observed_relations": [
            {"caller": "<clinit>", "callee": "java.lang.System.loadLibrary", "argument": "anogs", "line": 92},
            {"caller": "init(Context,int)", "callee": "native init(Object)", "argument": "AnoSdkInitInfo.game_id", "line": 181},
            {"caller": "setUserInfo(int,String)", "callee": "native setuserinfo(Object)", "argument": "AnoSdkUserInfo fields", "line": 365},
            {"caller": "getReportData()", "callee": "native getsdkantidata(Object)", "result": "byte array on success", "line": 144},
            {"caller": "onRecvData(byte[])", "callee": "native senddatatosdk(byte[],int)", "line": 288},
            {"caller": "onPause/onResume", "callee": "native setgamestatus(Object)", "line": 272},
        ],
        "limits": "These are actual wrapper bodies, not a runtime trace of their invocation or of the game's post-login branch. Most Unity game logic is native/IL2CPP and may use native SDK exports directly.",
    },
    "native_api_markers": [
        "AnoSDKInit", "AnoSDKInitEx", "AnoSDKSetUserInfo", "AnoSDKSetUserInfoWithLicense",
        "AnoSDKGetReportData", "AnoSDKGetReportData2", "AnoSDKGetReportData3",
        "AnoSDKGetReportData4", "AnoSDKOnRecvData", "AnoSDKOnRecvSignature",
        "AnoSDKOnPause", "AnoSDKOnResume",
    ],
    "native_markers_interpretation": "Printable native API names only. They agree with the Java wrapper's init/user-info/report/receive/lifecycle shape; they do not resolve report contents or server rules.",
    "bounded_namespace_scan": {
        "dex_files": 5,
        "namespaces_not_found": [
            "Lcom/google/android/play/core/integrity/",
            "Lcom/google/android/gms/safetynet/",
            "Lcom/google/firebase/appcheck/",
        ],
        "record": "lienquan-static-strings.json",
        "limit": "Absence in these DEX string tables does not exclude native, dynamically loaded, obfuscated, transitive or server-side integrity integration.",
    },
    "restriction_literal_search": {
        "exact_message_attributed": False,
        "apk_scan_record": "lienquan-static-strings.json",
        "libanogs_printable_context": literal_context,
        "interpretation": "The temporar/access/restrict fragments in libanogs are generic file/image/compiler diagnostics, not the reported access restriction message.",
        "limits": "Downloaded, compressed or encrypted resources, other native modules, localized text and server responses are not exhausted by this bounded scan.",
    },
    "primary_documentation": [
        {
            "url": "https://cloud.tencent.com/document/product/654/14479",
            "description": "Tencent ACE Java integration: initialize on game launch, submit user context after login, report security scan results.",
            "version_limit": "The public guide names an older TP2/tersafe2 SDK interface. It supports the architectural comparison, not exact equality to this shipped Ano SDK version.",
        },
        {
            "url": "https://intl.cloud.tencent.com/document/product/1018/30303?lang=en",
            "description": "Tencent ACE documents anti-tamper, anti-debug and virtual-device checks. It does not reveal this game's policy or whitelist.",
        },
    ],
    "conclusions": [
        {
            "classification": "observed",
            "text_vi": "Phiên MuMu kiểm tra có ADB UID 0 và SELinux Permissive; game ở foreground và đã nạp Ano SDK/native security modules.",
        },
        {
            "classification": "supported_inference",
            "text_vi": "Ano/TSS là đầu mối cụ thể để lần lớp bảo mật sau đăng nhập. Luồng init, user-info, report, receive phù hợp SDK bảo mật game; đây chưa phải attribution cho chính thông báo lỗi.",
        },
        {
            "classification": "not_established",
            "text_vi": "MuMu làm dịch vụ tin là điện thoại vật lý, Google DEVICE/STRONG pass, whitelist/đối tác giữa MuMu và Garena, hoặc một cơ chế bypass cụ thể đều chưa được xác lập.",
        },
    ],
    "remaining_questions": [
        "Which local resource/key or server response emits the exact restriction message?",
        "Which branch and signals decide acceptance for this Liên Quân client/server/account?",
        "Does a passing session classify MuMu as an accepted emulator or as a physical device?",
        "Does an independent new VM reproduce acceptance with its root reader active?",
        "What are the actual per-app Google verdicts, if Google integrity is invoked at all?",
    ],
    "not_performed": [
        "No login, match, game input or reproduction of a restriction",
        "No process memory bytes, ptrace/debugger attach or hooks",
        "No packet interception, certificate installation or token capture",
        "No patching, model/root change, signing change or emulator implementation",
    ],
}

output = BASE / "lienquan-postlogin-findings.json"
output.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n")
print(json.dumps({"output": str(output), "sdk_methods": len(method_refs), "literal_fragments": len(literal_context)}, ensure_ascii=False))
