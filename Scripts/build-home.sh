#!/usr/bin/env bash
set -euo pipefail

# Build the native MeoMeoPlayer guest HOME launcher without Gradle, AndroidX,
# a network fetch, or a host-side runtime dependency.
# Usage:
#   Scripts/build-home.sh [output-apk]
#   Scripts/build-home.sh --output output.apk
#   Scripts/build-home.sh --output output.apk \
#       --platform-key /path/to/platform.pk8 \
#       --platform-cert /path/to/platform.x509.pem
#   Scripts/build-home.sh --qa-diagnostics --output qa-home.apk
#
# The default generated keystore is a development key. A platform-signed
# system APK must be rebuilt with the exact signing lineage supplied by the
# managed Android image; this script never invents that match. The optional
# expected certificate digest turns the check into a hard build failure.

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd "$script_dir/.." && pwd)"
source_dir="$repo_dir/GuestTools/MeoMeoHome"
shared_ui_source="$repo_dir/GuestTools/MeoMeoUI/src"

output_apk=""
platform_key="${MEOMEO_PLATFORM_KEY:-}"
platform_cert="${MEOMEO_PLATFORM_CERT:-}"
expected_cert_sha256="${MEOMEO_EXPECTED_CERT_SHA256:-}"
qa_diagnostics=0
# The checked-in manifest is the canonical release source.  Environment and
# command-line overrides remain available for fixtures and controlled recovery
# builds, but the default cannot silently drift behind the guest product.
manifest_version_code="$(sed -n 's/^[[:space:]]*android:versionCode="\([^"]*\)".*/\1/p' "$source_dir/AndroidManifest.xml")"
manifest_version_name="$(sed -n 's/^[[:space:]]*android:versionName="\([^"]*\)".*/\1/p' "$source_dir/AndroidManifest.xml")"
if [[ ! "$manifest_version_code" =~ ^[1-9][0-9]*$ || -z "$manifest_version_name" ]]; then
    echo "The Home manifest must declare one positive versionCode and one non-empty versionName." >&2
    exit 2
fi
home_version_code="${MEOMEO_HOME_VERSION_CODE:-$manifest_version_code}"
home_version_name="${MEOMEOPLAYER_HOME_VERSION_NAME:-$manifest_version_name}"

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
        --qa-diagnostics)
            qa_diagnostics=1
            shift
            ;;
        --version-code)
            [[ $# -ge 2 ]] || { echo "--version-code requires an integer" >&2; exit 2; }
            home_version_code="$2"
            shift 2
            ;;
        --version-name)
            [[ $# -ge 2 ]] || { echo "--version-name requires a value" >&2; exit 2; }
            home_version_name="$2"
            shift 2
            ;;
        --help|-h)
            sed -n '3,16p' "$0"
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

[[ "$home_version_code" =~ ^[1-9][0-9]*$ ]] || {
    echo "The launcher version code must be a positive integer: $home_version_code" >&2
    exit 2
}

sdk_dir="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Library/Android/sdk}}"
if [[ ! -d "$sdk_dir" ]]; then
    echo "Android SDK not found: $sdk_dir" >&2
    exit 2
fi

if [[ ! -d "$shared_ui_source/dev/meomeoplayer/ui" ]]; then
    echo "Shared MeoMeoUI foundation is missing: $shared_ui_source" >&2
    exit 2
fi

build_tools_dir="$(find "$sdk_dir/build-tools" -mindepth 1 -maxdepth 1 -type d -print 2>/dev/null | sort | tail -n 1)"
platform_jar="$(find "$sdk_dir/platforms" -mindepth 2 -maxdepth 2 -type f -name android.jar -print 2>/dev/null | sort | tail -n 1)"
if [[ -z "$build_tools_dir" || -z "$platform_jar" ]]; then
    echo "Android SDK build-tools/platform android.jar not found under: $sdk_dir" >&2
    exit 2
fi

aapt2="$build_tools_dir/aapt2"
d8="$build_tools_dir/d8"
apksigner="$build_tools_dir/apksigner"
zipalign="$build_tools_dir/zipalign"
for tool in "$aapt2" "$d8" "$apksigner" "$zipalign"; do
    if [[ ! -x "$tool" ]]; then
        echo "Required Android build tool is missing or not executable: $tool" >&2
        exit 2
    fi
done
if ! command -v javac >/dev/null 2>&1 || ! command -v keytool >/dev/null 2>&1 || ! command -v zip >/dev/null 2>&1; then
    echo "javac, keytool and zip are required to build MeoMeoHome." >&2
    exit 2
fi

output_apk="${output_apk:-$repo_dir/.build/MeoMeoHome/MeoMeoHome.apk}"
output_dir="$(dirname "$output_apk")"
mkdir -p "$output_dir"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/meomeo-home.XXXXXX")"
cleanup() {
    rm -rf "$work_dir"
}
trap cleanup EXIT

classes_dir="$work_dir/classes"
dex_dir="$work_dir/dex"
gen_dir="$work_dir/generated"
resource_args=()
mkdir -p "$classes_dir" "$dex_dir" "$gen_dir"

shared_ui_sources=()
while IFS= read -r shared_source; do
    shared_ui_sources+=("$shared_source")
done < <(find "$shared_ui_source" -type f -name '*.java' -print | sort)
if [[ "${#shared_ui_sources[@]}" -eq 0 ]]; then
    echo "Shared MeoMeoUI foundation has no Java sources: $shared_ui_source" >&2
    exit 2
fi

# The checked-in build config is disabled.  The QA flag replaces only this
# source in the temporary compiler directory; it does not mutate the checkout
# or add a runtime preference/manifest switch to a normal Home APK.
qa_config_source="$source_dir/src/dev/meomeoplayer/home/HomeQaBuildConfig.java"
if [[ "$qa_diagnostics" -eq 1 ]]; then
    qa_config_source="$gen_dir/dev/meomeoplayer/home/HomeQaBuildConfig.java"
    mkdir -p "$(dirname "$qa_config_source")"
    cat > "$qa_config_source" <<'EOF'
package dev.meomeoplayer.home;

final class HomeQaBuildConfig {
    static final boolean ENABLED = true;

    private HomeQaBuildConfig() {
    }
}
EOF
fi

if [[ -d "$source_dir/res" ]]; then
    resources_zip="$work_dir/resources.zip"
    "$aapt2" compile --dir "$source_dir/res" -o "$resources_zip"
    resource_args=(-R "$resources_zip")
fi

javac \
    -source 8 \
    -target 8 \
    -Xlint:-options \
    -classpath "$platform_jar" \
    -d "$classes_dir" \
    "${shared_ui_sources[@]}" \
    "$qa_config_source" \
    "$source_dir/src/dev/meomeoplayer/home/GuestHomeBudget.java" \
    "$source_dir/src/dev/meomeoplayer/home/HomeQaDiagnostics.java" \
    "$source_dir/src/dev/meomeoplayer/home/MainActivity.java"

class_files=()
while IFS= read -r class_file; do
    class_files+=("$class_file")
done < <(find "$classes_dir" -type f -name '*.class' -print)
if [[ "${#class_files[@]}" -eq 0 ]]; then
    echo "javac produced no class files." >&2
    exit 1
fi

"$d8" \
    --lib "$platform_jar" \
    --min-api 23 \
    --output "$dex_dir" \
    "${class_files[@]}"

unsigned_apk="$work_dir/unsigned.apk"
"$aapt2" link \
    --manifest "$source_dir/AndroidManifest.xml" \
    --min-sdk-version 23 \
    --target-sdk-version 36 \
    --version-code "$home_version_code" \
    --version-name "$home_version_name" \
    --replace-version \
    --auto-add-overlay \
    -I "$platform_jar" \
    "${resource_args[@]}" \
    --java "$gen_dir" \
    -o "$unsigned_apk"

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
    "$apksigner" sign \
        --key "$platform_key" \
        --cert "$platform_cert" \
        --out "$output_apk" \
        "$aligned_apk"
else
    keystore="$output_dir/meomeoplayer-home.keystore"
    store_password="meomeoplayer"
    if [[ ! -f "$keystore" ]]; then
        keytool -genkeypair \
            -keystore "$keystore" \
            -storepass "$store_password" \
            -keypass "$store_password" \
            -alias meomeoplayer \
            -dname 'CN=MeoMeoPlayer Home,O=MeoMeoPlayer,C=US' \
            -keyalg RSA \
            -keysize 2048 \
            -validity 10000 \
            -noprompt \
            >/dev/null 2>&1
    fi

    "$apksigner" sign \
        --ks "$keystore" \
        --ks-pass pass:"$store_password" \
        --key-pass pass:"$store_password" \
        --out "$output_apk" \
        "$aligned_apk"
fi

cert_report="$work_dir/cert-report.txt"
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
echo "$output_apk"
