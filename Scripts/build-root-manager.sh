#!/usr/bin/env bash
set -euo pipefail

# Build the native MeoMeoRoot consent UI without Gradle, AndroidX, network
# access, or a host-side runtime dependency. The product image installs this
# app as a platform-signed privileged APK. Passing the image's platform key and
# certificate is therefore the normal path; the development-key fallback is
# useful only for local compile/package inspection.

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd "$script_dir/.." && pwd)"
source_dir="$repo_dir/GuestOS/device/meomeo/meomeo_arm64/MeoMeoRoot/RootManager"
shared_ui_source="$repo_dir/GuestTools/MeoMeoUI/src"

output_apk=""
platform_key="${MEOMEO_PLATFORM_KEY:-}"
platform_cert="${MEOMEO_PLATFORM_CERT:-}"
expected_cert_sha256="${MEOMEO_EXPECTED_CERT_SHA256:-}"
# Keep explicit CLI/environment overrides authoritative.  When neither
# override is supplied, the source manifest below is the single version
# authority used by this build script.
root_version_code="${MEOMEO_ROOT_VERSION_CODE:-}"
root_version_name="${MEOMEOPLAYER_ROOT_VERSION_NAME:-}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --output)
            [[ $# -ge 2 ]] || { echo "--output requires a path" >&2; exit 2; }
            output_apk="$2"
            shift 2
            ;;
        --platform-key)
            [[ $# -ge 2 ]] || { echo "--platform-key requires a path" >&2; exit 2; }
            platform_key="$2"
            shift 2
            ;;
        --platform-cert)
            [[ $# -ge 2 ]] || { echo "--platform-cert requires a path" >&2; exit 2; }
            platform_cert="$2"
            shift 2
            ;;
        --expected-cert-sha256)
            [[ $# -ge 2 ]] || { echo "--expected-cert-sha256 requires a digest" >&2; exit 2; }
            expected_cert_sha256="$2"
            shift 2
            ;;
        --version-code)
            [[ $# -ge 2 ]] || { echo "--version-code requires an integer" >&2; exit 2; }
            root_version_code="$2"
            shift 2
            ;;
        --version-name)
            [[ $# -ge 2 ]] || { echo "--version-name requires a value" >&2; exit 2; }
            root_version_name="$2"
            shift 2
            ;;
        --help|-h)
            sed -n '3,12p' "$0"
            exit 0
            ;;
        -* )
            echo "unknown option: $1" >&2
            exit 2
            ;;
        *)
            [[ -z "$output_apk" ]] || { echo "only one output path may be supplied" >&2; exit 2; }
            output_apk="$1"
            shift
            ;;
    esac
done

manifest_path="$source_dir/AndroidManifest.xml"
[[ -f "$manifest_path" ]] || {
    echo "Root manager manifest is missing: $manifest_path" >&2
    exit 2
}
[[ -d "$shared_ui_source" ]] || {
    echo "Shared MeoMeoUI foundation is missing: $shared_ui_source" >&2
    exit 2
}
if [[ -z "$root_version_code" || -z "$root_version_name" ]]; then
    # The manifest is source-controlled input. Flattening its XML attributes
    # lets this small native build script read the canonical version without
    # adding Python/Gradle as a host dependency.
    manifest_xml="$(tr '\n' ' ' < "$manifest_path")" || {
        echo "Could not read the Root manager manifest: $manifest_path" >&2
        exit 2
    }
    version_code_matches="$(printf '%s\n' "$manifest_xml" | grep -o 'android:versionCode="[^"]*"' | wc -l | tr -d '[:space:]')"
    version_name_matches="$(printf '%s\n' "$manifest_xml" | grep -o 'android:versionName="[^"]*"' | wc -l | tr -d '[:space:]')"
    [[ "$version_code_matches" == 1 && "$version_name_matches" == 1 ]] || {
        echo "Root manager manifest must declare exactly one versionCode and versionName: $manifest_path" >&2
        exit 2
    }
    manifest_version_code="$(printf '%s\n' "$manifest_xml" | sed -nE 's/.*android:versionCode="([^"]+)".*/\1/p')"
    manifest_version_name="$(printf '%s\n' "$manifest_xml" | sed -nE 's/.*android:versionName="([^"]+)".*/\1/p')"
    [[ -n "$root_version_code" ]] || root_version_code="$manifest_version_code"
    [[ -n "$root_version_name" ]] || root_version_name="$manifest_version_name"
fi

[[ "$root_version_code" =~ ^[1-9][0-9]*$ ]] || {
    echo "The root manager version code must be a positive integer: $root_version_code" >&2
    exit 2
}
[[ -n "$root_version_name" ]] || {
    echo "The root manager version name must be non-empty" >&2
    exit 2
}

sdk_dir="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Library/Android/sdk}}"
[[ -d "$sdk_dir" ]] || { echo "Android SDK not found: $sdk_dir" >&2; exit 2; }
build_tools_dir="$(find "$sdk_dir/build-tools" -mindepth 1 -maxdepth 1 -type d -print 2>/dev/null | sort | tail -n 1)"
platform_jar="$(find "$sdk_dir/platforms" -mindepth 2 -maxdepth 2 -type f -name android.jar -print 2>/dev/null | sort | tail -n 1)"
[[ -n "$build_tools_dir" && -n "$platform_jar" ]] || {
    echo "Android SDK build-tools/platform android.jar not found under: $sdk_dir" >&2
    exit 2
}

aapt2="$build_tools_dir/aapt2"
d8="$build_tools_dir/d8"
apksigner="$build_tools_dir/apksigner"
zipalign="$build_tools_dir/zipalign"
for tool in "$aapt2" "$d8" "$apksigner" "$zipalign"; do
    [[ -x "$tool" ]] || { echo "Required Android build tool is missing: $tool" >&2; exit 2; }
done
command -v javac >/dev/null 2>&1 || { echo "javac is required" >&2; exit 2; }
command -v keytool >/dev/null 2>&1 || { echo "keytool is required" >&2; exit 2; }
command -v zip >/dev/null 2>&1 || { echo "zip is required" >&2; exit 2; }

output_apk="${output_apk:-$repo_dir/.build/MeoMeoRoot/MeoMeoRoot.apk}"
output_dir="$(dirname "$output_apk")"
mkdir -p "$output_dir"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/meomeo-root.XXXXXX")"
cleanup() { rm -rf "$work_dir"; }
trap cleanup EXIT
classes_dir="$work_dir/classes"
dex_dir="$work_dir/dex"
gen_dir="$work_dir/generated"
mkdir -p "$classes_dir" "$dex_dir" "$gen_dir"

# Link resources before compiling Java so source code can use the generated
# application R class for public style resources.  The same linked APK is
# populated with classes.dex below; keeping this in the existing aapt2/d8
# pipeline avoids introducing Gradle or an external runtime dependency.
unsigned_apk="$work_dir/unsigned.apk"
resource_args=()
if [[ -d "$source_dir/res" ]]; then
    "$aapt2" compile --dir "$source_dir/res" -o "$work_dir/resources.zip"
    resource_args=(-R "$work_dir/resources.zip")
fi
"$aapt2" link \
    --manifest "$manifest_path" \
    --min-sdk-version 31 \
    --target-sdk-version 36 \
    --version-code "$root_version_code" \
    --version-name "$root_version_name" \
    --replace-version \
    --auto-add-overlay \
    -I "$platform_jar" \
    --java "$gen_dir" \
    -o "$unsigned_apk" \
    "${resource_args[@]}"

java_sources=()
while IFS= read -r source_file; do
    java_sources+=("$source_file")
done < <(find "$source_dir/src" -type f -name '*.java' -print | sort)
while IFS= read -r source_file; do
    java_sources+=("$source_file")
done < <(find "$shared_ui_source" -type f -name '*.java' -print | sort)
[[ "${#java_sources[@]}" -gt 0 ]] || { echo "Root manager Java sources are missing" >&2; exit 1; }
generated_sources=()
while IFS= read -r source_file; do
    generated_sources+=("$source_file")
done < <(find "$gen_dir" -type f -name '*.java' -print | sort)

javac -source 8 -target 8 -Xlint:-options -classpath "$platform_jar" \
    -d "$classes_dir" "${java_sources[@]}" "${generated_sources[@]}"
class_files=()
while IFS= read -r class_file; do
    class_files+=("$class_file")
done < <(find "$classes_dir" -type f -name '*.class' -print)
[[ "${#class_files[@]}" -gt 0 ]] || { echo "javac produced no class files" >&2; exit 1; }

"$d8" --lib "$platform_jar" --min-api 31 --output "$dex_dir" "${class_files[@]}"
(cd "$dex_dir" && zip -q -j "$unsigned_apk" classes.dex)
aligned_apk="$work_dir/aligned.apk"
"$zipalign" -f 4 "$unsigned_apk" "$aligned_apk"

if [[ -n "$platform_key" || -n "$platform_cert" ]]; then
    [[ -n "$platform_key" && -n "$platform_cert" ]] || {
        echo "--platform-key and --platform-cert must be supplied together." >&2
        exit 2
    }
    [[ -f "$platform_key" && -f "$platform_cert" ]] || {
        echo "Platform signing key/certificate is missing." >&2
        exit 2
    }
    "$apksigner" sign --key "$platform_key" --cert "$platform_cert" \
        --out "$output_apk" "$aligned_apk"
else
    keystore="$output_dir/meomeoplayer-root.keystore"
    store_password="meomeoplayer"
    if [[ ! -f "$keystore" ]]; then
        keytool -genkeypair -keystore "$keystore" -storepass "$store_password" \
            -keypass "$store_password" -alias meomeoplayer \
            -dname 'CN=MeoMeoPlayer Root,O=MeoMeoPlayer,C=US' \
            -keyalg RSA -keysize 2048 -validity 10000 -noprompt >/dev/null 2>&1
    fi
    "$apksigner" sign --ks "$keystore" --ks-pass pass:"$store_password" \
        --key-pass pass:"$store_password" --out "$output_apk" "$aligned_apk"
fi

cert_report="$output_apk.certificate.txt"
"$apksigner" verify --verbose --print-certs "$output_apk" >"$cert_report"
if [[ -n "$expected_cert_sha256" ]]; then
    normalized_expected="${expected_cert_sha256//:/}"
    normalized_expected="$(printf '%s' "$normalized_expected" | tr '[:upper:]' '[:lower:]')"
    actual_cert_sha256="$(sed -n -E 's/^[[:space:]]*Signer #[0-9]+ certificate SHA-256 digest:[[:space:]]*//p' "$cert_report" | head -n 1 | tr -d ':' | tr '[:upper:]' '[:lower:]')"
    [[ "$actual_cert_sha256" == "$normalized_expected" ]] || {
        echo "The built APK certificate does not match the expected SHA-256 digest." >&2
        cat "$cert_report" >&2
        exit 1
    }
fi
shasum -a 256 "$output_apk" | awk '{print $1}' >"$output_apk.sha256"
"$aapt2" dump badging "$output_apk" >"$output_apk.badging.txt"
printf '%s\n' "$output_apk"
