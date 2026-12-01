#!/usr/bin/env bash
set -euo pipefail
umask 077

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
MODE=enroll
if [ "${1:-}" = --check ]; then MODE=check; shift; fi
if [ "$#" -ne 1 ] || [ ! -f "$1" ]; then
  echo 'Usage: bash tools/atlas-enroll-poc.sh [--check] QR.png|payload.json' >&2
  exit 1
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/takwerx-atlas.XXXXXX")
DEVICE_DIR=''
OWNER_SET=0
ADB=${ADB_BIN:-$HOME/.takwerx/tools/scrcpy/adb}
DEVICE=${ATLAS_ADB_DEVICE:-emulator-5574}
export ANDROID_ADB_SERVER_PORT=5038 ADB_SERVER_SOCKET=tcp:127.0.0.1:5038
cleanup() {
  local result=$?
  if [ -n "$DEVICE_DIR" ]; then
    "$ADB" -s "$DEVICE" shell rm -f "$DEVICE_DIR/payload.json" "$DEVICE_DIR/probe.dex" >/dev/null 2>&1 || true
    "$ADB" -s "$DEVICE" shell rmdir "$DEVICE_DIR" >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK"
  if [ "$result" -ne 0 ] && [ "$OWNER_SET" = 1 ]; then
    echo 'Device Owner was set but provisioning did not finish; Android may need a reset before retrying.' >&2
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

case "$1" in
  *.[jJ][sS][oO][nN]) cp "$1" "$WORK/input" ;;
  *)
    [ "$(uname -s)" = Darwin ] || { echo 'QR image decoding requires macOS' >&2; exit 1; }
    osascript -l JavaScript "$REPO/lib/qr-decode.js" "$1" > "$WORK/input"
    ;;
esac

ruby -rjson -ruri -rbase64 -e '
  begin
    raw = File.binread(ARGV[0], 16385)
    raise "payload is too large" if raw.bytesize > 16384
    data = JSON.parse(raw)
    extras = data.fetch("android.app.extra.PROVISIONING_ADMIN_EXTRAS_BUNDLE")
    raise "invalid admin component" unless data.fetch("android.app.extra.PROVISIONING_DEVICE_ADMIN_COMPONENT_NAME") == "com.taksolutions.atlasmdm/.admin.MdmDeviceAdminReceiver"
    raise "invalid admin extras" unless extras.is_a?(Hash) && extras.all? { |key, value| key.is_a?(String) && value.is_a?(String) }
    %w[server_url enrollment_token bundle_signing_public_key].each { |key| raise "missing #{key}" if extras[key].to_s.empty? }
    server = URI.parse(extras.fetch("server_url"))
    download = URI.parse(data.fetch("android.app.extra.PROVISIONING_DEVICE_ADMIN_PACKAGE_DOWNLOAD_LOCATION"))
    raise "invalid server URL" unless server.is_a?(URI::HTTPS) && server.host && !server.userinfo && !server.query && !server.fragment
    raise "invalid agent URL" unless [URI::HTTP, URI::HTTPS].include?(download.class) && download.host == server.host && !download.userinfo && !download.query && !download.fragment
    pin = data.fetch("android.app.extra.PROVISIONING_DEVICE_ADMIN_SIGNATURE_CHECKSUM")
    raise "invalid signer checksum" unless pin.match?(/\A[A-Za-z0-9_-]{43}\z/) && Base64.urlsafe_decode64(pin + "=").bytesize == 32
    File.write(ARGV[1], JSON.generate(data) + "\n")
    puts download.to_s
    puts pin
  rescue StandardError
    warn "Invalid ATLAS provisioning payload"
    exit 1
  end
' "$WORK/input" "$WORK/payload.json" > "$WORK/metadata"

if [ "$MODE" = check ]; then echo 'ATLAS provisioning payload is valid'; exit 0; fi

[[ $DEVICE =~ ^emulator-[0-9]+$ ]] || { echo 'Only Android Emulator serials are supported' >&2; exit 1; }
SDK=${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Library/Android/sdk}}
BUILD_TOOLS=${ATLAS_BUILD_TOOLS:-$SDK/build-tools/36.0.0}
ANDROID_JAR=${ATLAS_ANDROID_JAR:-$SDK/platforms/android-36/android.jar}
for tool in "$ADB" "$BUILD_TOOLS/apksigner" "$BUILD_TOOLS/aapt" "$BUILD_TOOLS/d8"; do
  [ -x "$tool" ] || { echo 'Missing adb or Android SDK build tools; see tools/atlas-enroll-poc.md' >&2; exit 1; }
done
[ -f "$ANDROID_JAR" ] || { echo 'Missing Android SDK platform jar; see tools/atlas-enroll-poc.md' >&2; exit 1; }
command -v javac >/dev/null || { echo 'A JDK is required' >&2; exit 1; }

[ "$("$ADB" -s "$DEVICE" get-state 2>/dev/null | tr -d '\r')" = device ] || { echo 'Emulator is not online' >&2; exit 1; }
[ "$("$ADB" -s "$DEVICE" shell id -u | tr -d '\r')" = 0 ] || { echo 'The emulator must already have root adb' >&2; exit 1; }
owners=$("$ADB" -s "$DEVICE" shell dpm list-owners | tr -d '\r')
[ "$owners" = 'no owners' ] || { echo 'Android already has an owner; it was not changed' >&2; exit 1; }
installed=$("$ADB" -s "$DEVICE" shell pm list packages com.taksolutions.atlasmdm | tr -d '\r')
[ -z "$installed" ] || { echo 'ATLAS agent is already installed; it was not changed' >&2; exit 1; }

url=$(sed -n '1p' "$WORK/metadata")
expected=$(sed -n '2p' "$WORK/metadata")
curl -fsS --max-time 120 --max-filesize 104857600 "$url" -o "$WORK/agent.apk"
"$BUILD_TOOLS/apksigner" verify --print-certs "$WORK/agent.apk" > "$WORK/signer" 2>/dev/null || { echo 'APK signature verification failed' >&2; exit 1; }
hex=$(sed -n 's/^Signer #1 certificate SHA-256 digest: //p' "$WORK/signer")
signers=$(grep -c '^Signer #[0-9]* certificate SHA-256 digest:' "$WORK/signer" || true)
actual=$(printf '%s' "$hex" | xxd -r -p | openssl base64 -A | tr '+/' '-_' | tr -d '=')
[ "$signers" = 1 ] && [ "$actual" = "$expected" ] || { echo 'APK signing certificate does not match the QR' >&2; exit 1; }
package=$("$BUILD_TOOLS/aapt" dump badging "$WORK/agent.apk" | sed -n "s/^package: name='\([^']*\)'.*/\1/p")
[ "$package" = com.taksolutions.atlasmdm ] || { echo 'APK package does not match the ATLAS agent' >&2; exit 1; }

mkdir "$WORK/dex"
javac -source 11 -target 11 -classpath "$ANDROID_JAR" -d "$WORK/dex" "$REPO/tools/AtlasProvisionProbe.java"
"$BUILD_TOOLS/d8" --output "$WORK/dex" "$WORK/dex/AtlasProvisionProbe.class"
DEVICE_DIR=$("$ADB" -s "$DEVICE" shell mktemp -d /data/local/tmp/takwerx-atlas.XXXXXX | tr -d '\r')
case "$DEVICE_DIR" in /data/local/tmp/takwerx-atlas.*) ;; *) DEVICE_DIR=''; echo 'Could not create private Android directory' >&2; exit 1 ;; esac
"$ADB" -s "$DEVICE" shell chmod 700 "$DEVICE_DIR"
"$ADB" -s "$DEVICE" push "$WORK/payload.json" "$DEVICE_DIR/payload.json" >/dev/null
"$ADB" -s "$DEVICE" push "$WORK/dex/classes.dex" "$DEVICE_DIR/probe.dex" >/dev/null
"$ADB" -s "$DEVICE" shell chmod 600 "$DEVICE_DIR/payload.json"
"$ADB" -s "$DEVICE" install "$WORK/agent.apk"
"$ADB" -s "$DEVICE" shell dpm set-device-owner com.taksolutions.atlasmdm/.admin.MdmDeviceAdminReceiver
OWNER_SET=1
"$ADB" -s "$DEVICE" shell -n "CLASSPATH=$DEVICE_DIR/probe.dex app_process /system/bin AtlasProvisionProbe $DEVICE_DIR/payload.json"
echo 'Provisioning started. Complete ATLAS permission prompts and verify enrollment in ATLAS.'