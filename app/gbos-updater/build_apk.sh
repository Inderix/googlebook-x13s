#!/usr/bin/env bash
# =============================================================================
# build_apk.sh — Zero-Gradle, pure Android SDK builder for GbosUpdater.apk
#
# Uses aapt2 + javac + d8 + zipalign + apksigner from ANDROID_HOME / ANDROID_SDK_ROOT
# (or ~/Android/Sdk). Signs consistently with APK Signature Scheme v2/v3.
# =============================================================================

set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_APK="$APP_DIR/GbosUpdater.apk"
WORK_DIR="$APP_DIR/.build"

while [ $# -gt 0 ]; do
    case "$1" in
        --out)      OUT_APK="$2"; shift 2 ;;
        --work-dir) WORK_DIR="$2"; shift 2 ;;
        *) echo "Unknown arg: $1" >&2; exit 1 ;;
    esac
done

# Locate Android SDK
SDK_DIR="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [ -z "$SDK_DIR" ] || [ ! -d "$SDK_DIR" ]; then
    for cand in "$HOME/Android/Sdk" "/usr/local/lib/android/sdk" "/opt/android-sdk"; do
        if [ -d "$cand/build-tools" ] && [ -d "$cand/platforms" ]; then
            SDK_DIR="$cand"
            break
        fi
    done
fi
[ -n "$SDK_DIR" ] && [ -d "$SDK_DIR/build-tools" ] || {
    echo "[FAIL] Android SDK not found (set ANDROID_HOME or install build-tools + android-35)." >&2
    exit 1
}

BT_VER="$(ls -1 "$SDK_DIR/build-tools" | sort -V | tail -n1)"
BT_DIR="$SDK_DIR/build-tools/$BT_VER"

ANDROID_JAR=""
for plat in android-35 android-36 android-37.0 android-34; do
    if [ -f "$SDK_DIR/platforms/$plat/android.jar" ]; then
        ANDROID_JAR="$SDK_DIR/platforms/$plat/android.jar"
        break
    fi
done
if [ -z "$ANDROID_JAR" ]; then
    ANDROID_JAR="$(find "$SDK_DIR/platforms" -maxdepth 2 -name android.jar | sort -V | tail -n1 || true)"
fi
[ -n "$ANDROID_JAR" ] && [ -f "$ANDROID_JAR" ] || {
    echo "[FAIL] No android.jar found in $SDK_DIR/platforms" >&2
    exit 1
}

AAPT2="$BT_DIR/aapt2"
D8="$BT_DIR/d8"
ZIPALIGN="$BT_DIR/zipalign"
APKSIGNER="$BT_DIR/apksigner"
for tool in "$AAPT2" "$D8" "$ZIPALIGN" "$APKSIGNER"; do
    [ -x "$tool" ] || { echo "[FAIL] Missing SDK tool: $tool" >&2; exit 1; }
done

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/res_flat" "$WORK_DIR/gen" "$WORK_DIR/classes" "$WORK_DIR/dex" "$(dirname "$OUT_APK")"

# 1. Compile & link Android resources
"$AAPT2" compile --dir "$APP_DIR/res" -o "$WORK_DIR/res_flat/res.zip"
"$AAPT2" link \
    -o "$WORK_DIR/unaligned.apk" \
    -I "$ANDROID_JAR" \
    --manifest "$APP_DIR/AndroidManifest.xml" \
    --java "$WORK_DIR/gen" \
    --min-sdk-version 34 \
    --target-sdk-version 35 \
    "$WORK_DIR/res_flat/res.zip"

# 2. Compile Java sources against android.jar
mapfile -t JAVA_SRCS < <(find "$APP_DIR/src" "$WORK_DIR/gen" -name '*.java' | sort)
javac \
    --release 11 \
    -classpath "$ANDROID_JAR" \
    -d "$WORK_DIR/classes" \
    "${JAVA_SRCS[@]}"

# 3. Convert bytecode -> DEX
mapfile -t CLASS_FILES < <(find "$WORK_DIR/classes" -name '*.class' | sort)
"$D8" --min-api 34 --lib "$ANDROID_JAR" --output "$WORK_DIR/dex" "${CLASS_FILES[@]}"

# 4. Inject classes.dex into APK and 4-byte align
python3 - "$WORK_DIR/unaligned.apk" "$WORK_DIR/dex/classes.dex" "$WORK_DIR/with_dex.apk" <<'PY'
import sys, zipfile
src_apk, dex_path, out_apk = sys.argv[1:4]
with zipfile.ZipFile(src_apk, "r") as zin, zipfile.ZipFile(out_apk, "w") as zout:
    for item in zin.infolist():
        data = zin.read(item.filename)
        zout.writestr(item, data)
    zi = zipfile.ZipInfo("classes.dex")
    zi.compress_type = zipfile.ZIP_DEFLATED
    zout.writestr(zi, open(dex_path, "rb").read())
PY

"$ZIPALIGN" -f -p 4 "$WORK_DIR/with_dex.apk" "$WORK_DIR/aligned.apk"

# 5. Sign with APK Signature Scheme v2/v3 using configured or deterministic project keystore
KEYSTORE="${GBOS_UPDATER_KEYSTORE:-$APP_DIR/gbos-updater-public.jks}"
KEY_ALIAS="${GBOS_UPDATER_KEY_ALIAS:-gbos-updater}"
KEY_PASS="${GBOS_UPDATER_KEY_PASS:-gbos-x13s-updater}"

if [ ! -f "$KEYSTORE" ]; then
    keytool -genkeypair \
        -keystore "$KEYSTORE" \
        -storetype PKCS12 \
        -storepass "$KEY_PASS" \
        -keypass "$KEY_PASS" \
        -alias "$KEY_ALIAS" \
        -keyalg RSA \
        -keysize 2048 \
        -validity 10000 \
        -dname "CN=Googlebook OS X13s Updater, O=googlebook-x13s, C=US" \
        >/dev/null 2>&1
fi

"$APKSIGNER" sign \
    --ks "$KEYSTORE" \
    --ks-key-alias "$KEY_ALIAS" \
    --ks-pass "pass:$KEY_PASS" \
    --key-pass "pass:$KEY_PASS" \
    --v1-signing-enabled true \
    --v2-signing-enabled true \
    --v3-signing-enabled true \
    --out "$OUT_APK" \
    "$WORK_DIR/aligned.apk"

"$APKSIGNER" verify --verbose "$OUT_APK" >/dev/null
echo "[ OK ] Built & signed $OUT_APK ($(du -h "$OUT_APK" | awk '{print $1}'))"
