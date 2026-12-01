#!/usr/bin/env bash
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/sdk/build-tools/36.0.0" "$WORK/sdk/platforms/android-36"
touch "$WORK/sdk/platforms/android-36/android.jar"
export PATH="$WORK/bin:$PATH" ANDROID_SDK_ROOT="$WORK/sdk" ADB_BIN="$WORK/bin/adb" TEST_LOG="$WORK/calls"

ruby -rjson -rbase64 -e '
  data = {
    "android.app.extra.PROVISIONING_DEVICE_ADMIN_COMPONENT_NAME" => "com.taksolutions.atlasmdm/.admin.MdmDeviceAdminReceiver",
    "android.app.extra.PROVISIONING_DEVICE_ADMIN_PACKAGE_DOWNLOAD_LOCATION" => "http://atlas.example/agent.apk",
    "android.app.extra.PROVISIONING_DEVICE_ADMIN_SIGNATURE_CHECKSUM" => Base64.urlsafe_encode64(["11" * 32].pack("H*"), padding: false),
    "android.app.extra.PROVISIONING_ADMIN_EXTRAS_BUNDLE" => {"server_url" => "https://atlas.example:8449", "enrollment_token" => "test-secret-not-a-real-token", "bundle_signing_public_key" => "test-key"}
  }
  File.write(ARGV[0], JSON.pretty_generate(data))
' "$WORK/valid.json"

cat > "$WORK/bin/adb" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TEST_LOG"
shift 2
case "$*" in
  get-state) echo device ;;
  'shell id -u') echo 0 ;;
  'shell dpm list-owners') echo "${TEST_OWNERS:-no owners}" ;;
  'shell pm list packages com.taksolutions.atlasmdm') printf '%s' "${TEST_INSTALLED:-}" ;;
  'shell mktemp -d '*) echo /data/local/tmp/takwerx-atlas.test ;;
esac
EOF
cat > "$WORK/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo curl >> "$TEST_LOG"
while [ "$#" -gt 0 ]; do
  if [ "$1" = -o ]; then shift; printf apk > "$1"; fi
  shift
done
EOF
cat > "$WORK/sdk/build-tools/36.0.0/apksigner" <<'EOF'
#!/usr/bin/env bash
printf 'Signer #1 certificate SHA-256 digest: %s\n' "${TEST_SIGNER:-$(printf '11%.0s' {1..32})}"
EOF
cat > "$WORK/sdk/build-tools/36.0.0/aapt" <<'EOF'
#!/usr/bin/env bash
printf "package: name='%s'\n" "${TEST_PACKAGE:-com.taksolutions.atlasmdm}"
EOF
cat > "$WORK/bin/javac" <<'EOF'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  if [ "$1" = -d ]; then shift; touch "$1/AtlasProvisionProbe.class"; fi
  shift
done
EOF
cat > "$WORK/sdk/build-tools/36.0.0/d8" <<'EOF'
#!/usr/bin/env bash
touch "$2/classes.dex"
EOF
chmod +x "$WORK/bin/adb" "$WORK/bin/curl" "$WORK/bin/javac" "$WORK/sdk/build-tools/36.0.0/apksigner" "$WORK/sdk/build-tools/36.0.0/aapt" "$WORK/sdk/build-tools/36.0.0/d8"

run() { bash "$REPO/tools/atlas-enroll-poc.sh" "$@" > "$WORK/out" 2>&1; }
run --check "$WORK/valid.json"
ruby -rjson -e 'd=JSON.parse(File.read(ARGV[0])); d["android.app.extra.PROVISIONING_DEVICE_ADMIN_PACKAGE_DOWNLOAD_LOCATION"]="https://other.example/agent.apk"; File.write(ARGV[1], JSON.dump(d))' "$WORK/valid.json" "$WORK/invalid.json"
if run --check "$WORK/invalid.json"; then echo 'Accepted an agent URL on a different host' >&2; exit 1; fi
export TEST_OWNERS='1 owner:'
if run "$WORK/valid.json"; then echo 'Accepted an existing owner' >&2; exit 1; fi
if grep -q curl "$TEST_LOG"; then echo 'Downloaded before checking the existing owner' >&2; exit 1; fi
unset TEST_OWNERS
export TEST_INSTALLED='package:com.taksolutions.atlasmdm'
if run "$WORK/valid.json"; then echo 'Accepted an existing ATLAS agent' >&2; exit 1; fi
if grep -q curl "$TEST_LOG"; then echo 'Downloaded before checking the existing agent' >&2; exit 1; fi
unset TEST_INSTALLED
TEST_SIGNER=$(printf '22%.0s' {1..32})
export TEST_SIGNER
if run "$WORK/valid.json"; then echo 'Accepted the wrong APK signer' >&2; exit 1; fi
if grep -q ' install ' "$TEST_LOG"; then echo 'Installed an unverified APK' >&2; exit 1; fi
unset TEST_SIGNER
export TEST_PACKAGE=other.package
if run "$WORK/valid.json"; then echo 'Accepted the wrong APK package' >&2; exit 1; fi
if grep -q ' install ' "$TEST_LOG"; then echo 'Installed an APK with the wrong package' >&2; exit 1; fi
unset TEST_PACKAGE
run "$WORK/valid.json"
grep -q 'shell dpm set-device-owner' "$TEST_LOG"
grep -q 'AtlasProvisionProbe' "$TEST_LOG"
if grep -q 'test-secret-not-a-real-token' "$WORK/out" "$TEST_LOG"; then echo 'Exposed provisioning token' >&2; exit 1; fi
: > "$TEST_LOG"
cli_output=$(bash "$REPO/takwerx" atlas enroll --check "$WORK/valid.json" 2>&1)
printf '%s\n' "$cli_output" | grep -q 'ATLAS provisioning payload is valid'
[ ! -s "$TEST_LOG" ] || { echo 'Validation-only command touched Android' >&2; exit 1; }
old_output=$(bash "$REPO/takwerx" enroll 2>&1 || true)
printf '%s\n' "$old_output" | grep -q "Usage: takwerx enroll 'tak://...'"
echo 'ATLAS PoC tests passed'