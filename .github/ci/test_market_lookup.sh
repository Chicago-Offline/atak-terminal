#!/usr/bin/env bash
# Market plugin lookup test (ops #1274). Run it the same way CI does:
#   bash .github/ci/test_market_lookup.sh
#
# `market_install` found the Market release through api.github.com with no token. GitHub gives
# that API 60 calls an hour per address, and a shared address (office, hotspot, VPN) runs out. The
# answer is then HTTP 403 "API rate limit exceeded", and takwerx printed "Could not reach GitHub",
# so the install ended with no Market plugin and a retry in the same hour failed the same way.
# Now it reads the release from the github.com pages when the API fails, and says "GitHub is
# limiting requests" only when it really cannot get the release either way.
#
# This runs the real market_install and market_asset_url from ./takwerx with a fake curl (one
# mode per case), a fake adb and a fake download. Needs no network, no Android and no VM.
#   1. API rate-limited (403), github.com pages work: the Market for this ATAK is installed
#   2. API fine: the API answer is used and the web pages are not asked
#   3. API rate-limited and the pages fail: "GitHub is limiting requests", not "Could not reach"
#   4. nothing answers: "Could not reach GitHub"
#   5. API rate-limited, pages work, but the release has no build for this ATAK: "No Market build"
#   6. (ops #1319) the SHA-256 GitHub lists for the file is handed to the download, from the API and
#      from the web page (the file's own, not its neighbour's)
#   7. (ops #1319) a file that does not match the SHA-256 GitHub lists is refused, deleted, never installed
#   8. (ops #1319) a file listed with no SHA-256 is not installed
set -uo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
FAILS=0
check() { # check NAME COMMAND...
  local name=$1; shift
  if "$@" >"$WORK/out" 2>&1; then echo "ok   $name"; else echo "FAIL $name"; sed 's/^/       /' "$WORK/out"; FAILS=$((FAILS + 1)); fi
}

mkdir -p "$WORK/bin"
# A fake curl. FAKE_API is ok, limited or down; FAKE_WEB is ok or down. It handles the flags
# takwerx uses: -f (fail on HTTP errors, exit 22), -o FILE, -w FORMAT, and prints what a real
# curl would for the three github URLs. Every call is appended to $FAKE_LOG.
cat > "$WORK/bin/curl" <<'EOS'
#!/usr/bin/env bash
fail=0; out=''; fmt=''; url=''; prev=''
for a in "$@"; do
  case "$prev" in -o) out=$a ;; -w) fmt=$a ;; esac
  case "$a" in --*) ;; -*f*) fail=1 ;; esac
  case "$a" in http*) url=$a ;; esac
  prev=$a
done
echo "$url" >> "$FAKE_LOG"
emit() { # emit CODE BODY [EFFECTIVE_URL]
  local code=$1 body=$2 eff=${3:-$url}
  if [ "$fail" = 1 ] && [ "$code" -ge 400 ]; then exit 22; fi
  if [ -n "$out" ] && [ "$out" != /dev/null ]; then printf '%s' "$body" > "$out"; elif [ -z "$out" ]; then printf '%s' "$body"; fi
  fmt=${fmt//%\{http_code\}/$code}; fmt=${fmt//%\{url_effective\}/$eff}
  printf '%s' "$fmt"; exit 0
}
asset() { printf 'https://github.com/takwerx/takwerx-market/releases/download/v1.8/ATAK-Plugin-TakwerxMarket-1.8--%s-civ-release.apk' "$1"; }
case "$url" in
  https://api.github.com/repos/takwerx/takwerx-market/releases/latest)
    case "$FAKE_API" in
      ok)      emit 200 "{\"assets\":[{\"digest\": \"sha256:$sum57\",\"browser_download_url\": \"$(asset 5.7.0)\"},{\"digest\": \"sha256:$sum58\",\"browser_download_url\": \"$(asset 5.8.0)\"}]}" ;;
      nodigest) emit 200 "{\"assets\":[{\"digest\": null,\"browser_download_url\": \"$(asset 5.8.0)\"}]}" ;;
      limited) emit 403 '{"message":"API rate limit exceeded for 203.0.113.9. (But here is the good news: Authenticated requests get a higher rate limit.)"}' ;;
      *)       exit 6 ;;
    esac ;;
  https://github.com/takwerx/takwerx-market/releases/latest)
    [ "$FAKE_WEB" = ok ] || exit 6
    emit 200 '' https://github.com/takwerx/takwerx-market/releases/tag/v1.8 ;;
  https://github.com/takwerx/takwerx-market/releases/expanded_assets/v1.8)
    [ "$FAKE_WEB" = ok ] || exit 6
    if [ "${FAKE_PAGE_DIGESTS:-1}" = 1 ]; then
      emit 200 "<a href=\"/takwerx/takwerx-market/releases/download/v1.8/ATAK-Plugin-TakwerxMarket-1.8--5.7.0-civ-release.apk\">a</a>
<span>sha256:$sum57</span>
<a href=\"/takwerx/takwerx-market/releases/download/v1.8/ATAK-Plugin-TakwerxMarket-1.8--5.8.0-civ-release.apk\">b</a>
<span>sha256:$sum58</span>
<a href=\"/takwerx/takwerx-market/archive/refs/tags/v1.8.zip\">Source</a>"
    else   # the 5.8.0 file has no digest; its neighbour (5.7.0, listed first) has one
      emit 200 "<a href=\"/takwerx/takwerx-market/releases/download/v1.8/ATAK-Plugin-TakwerxMarket-1.8--5.7.0-civ-release.apk\">a</a>
<span>sha256:$sum57</span>
<a href=\"/takwerx/takwerx-market/releases/download/v1.8/ATAK-Plugin-TakwerxMarket-1.8--5.8.0-civ-release.apk\">b</a>
<a href=\"/takwerx/takwerx-market/archive/refs/tags/v1.8.zip\">Source</a>"
    fi ;;
  https://mapdepot.takwerx.org/depot/*.CIV/product.inf)
    [ "${FAKE_CATALOG_DOWN:-0}" = 0 ] || exit 6
    cp "$FAKE_CATALOG" "$out"; exit 0 ;;
  *.apk) printf 'not the file GitHub lists' > "$out"; exit 0 ;;
  *) echo "fake curl: unexpected URL $url" >&2; exit 7 ;;
esac
EOS
chmod +x "$WORK/bin/curl"

# A fake adb that accepts every install.
cat > "$WORK/adb" <<'EOS'
#!/usr/bin/env bash
case "$*" in *install*) echo "Success" ;; *) echo ok ;; esac
EOS
chmod +x "$WORK/adb"

# GitHub's own SHA-256 for each build, as the fake curl serves them.
sum57=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
sum58=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
export sum57 sum58
export HOME="$WORK/home" TAKWERX_ROOT="$WORK/home/.takwerx" ADB_BIN="$WORK/adb" FAKE_LOG="$WORK/curl.log"
mkdir -p "$HOME"
export PATH="$WORK/bin:$PATH"

# run_market ATAK_VERSION: runs the real market_install, prints its screen output and what it
# downloaded ("DOWNLOAD url"). Needs FAKE_API and FAKE_WEB in the environment.
run_market() {
  # shellcheck disable=SC2034  # the sourced libraries and market_install read these
  ( set -euo pipefail
    TAKWERX_APP=$REPO; TAKWERX_VERSION=$(cat "$REPO/VERSION")
    # shellcheck source=/dev/null
    . "$REPO/lib/common.sh"
    eval "$(awk '/^market_asset_url\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$REPO/takwerx")"
    eval "$(awk '/^market_install\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$REPO/takwerx")"
    ATAK=$1; atak_version() { echo "$ATAK"; }
    if [ -z "${REAL_DOWNLOAD:-}" ]; then download() { echo "DOWNLOAD $1 sha=${3:-none}"; }; fi
    config_set() { :; }
    ADB=$WORK/adb; ADB_ENDPOINT=fake; TAKWERX_CACHE=$WORK/cache; mkdir -p "$TAKWERX_CACHE"
    market_install ) 2>&1
}

APK58='releases/download/v1.8/ATAK-Plugin-TakwerxMarket-1.8--5.8.0-civ-release.apk'

t_limited_web_ok() {
  : > "$FAKE_LOG"
  local o; o=$(FAKE_API=limited FAKE_WEB=ok run_market 5.8.0.1)
  grep -qF "DOWNLOAD https://github.com/takwerx/takwerx-market/$APK58" <<<"$o" || { echo "did not download the 5.8.0 Market:"; echo "$o"; return 1; }
  grep -q 'Market 1.8 installed' <<<"$o" || { echo "did not install the Market:"; echo "$o"; return 1; }
  ! grep -q 'Could not reach' <<<"$o" || { echo "still says Could not reach GitHub:"; echo "$o"; return 1; }
}
check "API rate-limited (403), github.com pages work: the Market is installed" t_limited_web_ok

t_api_ok() {
  : > "$FAKE_LOG"
  local o; o=$(FAKE_API=ok FAKE_WEB=down run_market 5.7.0.3)
  grep -qF "DOWNLOAD https://github.com/takwerx/takwerx-market/releases/download/v1.8/ATAK-Plugin-TakwerxMarket-1.8--5.7.0-civ-release.apk" <<<"$o" || { echo "did not download the 5.7.0 Market:"; echo "$o"; return 1; }
  ! grep -q 'expanded_assets\|github.com/takwerx/takwerx-market/releases/latest' "$FAKE_LOG" || { echo "asked the web pages though the API answered:"; cat "$FAKE_LOG"; return 1; }
}
check "API answers: its answer is used, the web pages are not asked" t_api_ok

t_limited_both() {
  local o; o=$(FAKE_API=limited FAKE_WEB=down run_market 5.8.0.1)
  grep -q "GitHub is limiting requests from your address; run 'takwerx market' again in an hour" <<<"$o" || { echo "wrong message:"; echo "$o"; return 1; }
  ! grep -q 'Could not reach' <<<"$o" || { echo "says Could not reach GitHub for a rate limit:"; echo "$o"; return 1; }
}
check "API rate-limited and the pages fail: says GitHub is limiting requests" t_limited_both

t_down() {
  local o; o=$(FAKE_API=down FAKE_WEB=down run_market 5.8.0.1)
  grep -q "Could not reach GitHub; run 'takwerx market' when online" <<<"$o" || { echo "wrong message:"; echo "$o"; return 1; }
  ! grep -q 'limiting' <<<"$o" || { echo "blames a rate limit when nothing answered:"; echo "$o"; return 1; }
}
check "nothing answers: says Could not reach GitHub" t_down

t_nobuild() {
  local o; o=$(FAKE_API=limited FAKE_WEB=ok run_market 5.9.0.1)
  grep -q 'No Market build for ATAK 5.9.0 in the latest release' <<<"$o" || { echo "wrong message:"; echo "$o"; return 1; }
}
check "pages work but the release has no build for this ATAK: says No Market build" t_nobuild

t_sha_passed() {
  local o
  o=$(FAKE_API=ok FAKE_WEB=down run_market 5.8.0.1)
  grep -qF "$APK58 sha=$sum58" <<<"$o" || { echo "the API's SHA-256 was not passed to the download:"; echo "$o"; return 1; }
  o=$(FAKE_API=limited FAKE_WEB=ok run_market 5.7.0.3)
  grep -qF "5.7.0-civ-release.apk sha=$sum57" <<<"$o" || { echo "the page's SHA-256 for 5.7.0 was not passed to the download (neighbour's?):"; echo "$o"; return 1; }
  o=$(FAKE_API=limited FAKE_WEB=ok run_market 5.8.0.1)
  grep -qF "$APK58 sha=$sum58" <<<"$o" || { echo "the page's SHA-256 for 5.8.0 was not passed to the download:"; echo "$o"; return 1; }
}
check "the SHA-256 GitHub lists (API and page) is passed to the download, the file's own" t_sha_passed

t_mismatch() {
  local o rc
  o=$(FAKE_API=ok FAKE_WEB=down REAL_DOWNLOAD=1 run_market 5.8.0.1); rc=$?
  [ "$rc" -ne 0 ] || { echo "a file that does not match was accepted:"; echo "$o"; return 1; }
  grep -q 'Refused ATAK-Plugin-TakwerxMarket-1.8--5.8.0-civ-release.apk' <<<"$o" || { echo "no refusal message:"; echo "$o"; return 1; }
  grep -q 'but GitHub lists' <<<"$o" || { echo "the message blames versions.env:"; echo "$o"; return 1; }
  ! grep -q 'Market 1.8 installed' <<<"$o" || { echo "installed it anyway:"; echo "$o"; return 1; }
  [ ! -e "$WORK/cache/ATAK-Plugin-TakwerxMarket-1.8--5.8.0-civ-release.apk" ] || { echo "the refused file was kept in the cache"; return 1; }
}
check "a file that does not match GitHub's SHA-256 is refused and deleted" t_mismatch

t_nodigest() {
  local o
  o=$(FAKE_API=nodigest FAKE_WEB=down run_market 5.8.0.1)
  grep -q 'lists no SHA-256' <<<"$o" || { echo "wrong message (API, digest null):"; echo "$o"; return 1; }
  ! grep -q 'DOWNLOAD' <<<"$o" || { echo "downloaded a file with no SHA-256:"; echo "$o"; return 1; }
  o=$(FAKE_API=limited FAKE_WEB=ok FAKE_PAGE_DIGESTS=0 run_market 5.8.0.1)
  grep -q 'lists no SHA-256' <<<"$o" || { echo "wrong message (page, no digest; the neighbour's is not used):"; echo "$o"; return 1; }
  ! grep -q 'DOWNLOAD' <<<"$o" || { echo "downloaded a file with no SHA-256 (page):"; echo "$o"; return 1; }
}
check "a file listed with no SHA-256 is not installed, and a neighbour's SHA-256 is never used" t_nodigest

export FAKE_CATALOG="$WORK/catalog"
eval "$(awk '/^market_version_newer\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$REPO/takwerx")"
t_versions() {
  local rc
  market_version_newer '1.10 () - [5.8.0]' '1.9 () - [5.8.0]' || return 1
  market_version_newer 1.2.1 1.2 || return 1
  market_version_newer 1.2 1.2.0 && return 1
  market_version_newer 1.2 1.3 && return 1
  market_version_newer 1.2-beta 1.2; rc=$?
  [ "$rc" -eq 2 ] || return 1
  market_version_newer 99999999999999999999 100000000000000000000 && return 1
  market_version_newer 99999999999999999999 99999999999999999998 || return 1
  return 0
}
check "plugin versions compare numerically and refuse unknown formats" t_versions
catalog_row() {
  printf 'Android,plugin,%s,%s,1.0,1,%s,icon,description,%s,21,%s,100\n' "$@"
}
run_catalog() {
  # shellcheck disable=SC2034
  ( set -euo pipefail
    TAKWERX_APP=$REPO; TAKWERX_VERSION=$(cat "$REPO/VERSION")
    . "$REPO/lib/common.sh"
    eval "$(awk '/^market_plugin_install\(\) \(/{p=1} p{print} p&&/^\)/{exit}' "$REPO/takwerx")"
    atak_version() { echo "${ATAK_VERSION:-5.8.0.5}"; }
    if [ "${REAL_DOWNLOAD:-0}" != 1 ]; then
      download() { echo "DOWNLOAD $1 SHA $3"; [ "${REJECT_DOWNLOAD:-0}" = 0 ] || exit 1; }
    fi
    plugin_install() { echo "INSTALL $1"; }
    runtime() { echo "${FAKE_RUNTIME:-emulator}"; }
    emu_plugins_enable() { echo ENABLE; }
    market_plugin_install "$1" ) 2>&1
}

t_catalog_install() {
  catalog_row com.atakmap.android.atmosphere.plugin Atmosphere 'https://github.com/takwerx/atmosphere/releases/download/v1/atmosphere.apk' "$sum58" 'com.atakmap.app@5.8.0.CIV' > "$FAKE_CATALOG"
  catalog_row com.atakmap.android.atmosphere.plugin Atmosphere 'https://github.com/takwerx/atmosphere/releases/download/v1/wrong.apk' "$sum57" 'com.atakmap.app@5.7.0.CIV' >> "$FAKE_CATALOG"
  local o; o=$(run_catalog atmosphere)
  grep -q "atmosphere.apk SHA $sum58" <<<"$o" && grep -q 'INSTALL ' <<<"$o" && grep -q ENABLE <<<"$o"
  o=$(FAKE_RUNTIME=redroid run_catalog com.atakmap.android.atmosphere.plugin)
  grep -q 'INSTALL ' <<<"$o" && ! grep -q ENABLE <<<"$o"
}
check "catalog install selects the matching ATAK version and enables emulator plugins" t_catalog_install

run_catalog_list() {
  # shellcheck disable=SC2034
  ( set -euo pipefail
    TAKWERX_APP=$REPO; TAKWERX_VERSION=$(cat "$REPO/VERSION")
    . "$REPO/lib/common.sh"
    eval "$(awk '/^market_list\(\) \(/{p=1} p{print} p&&/^\)/{exit}' "$REPO/takwerx")"
    atak_version() { echo "${ATAK_VERSION:-5.8.0.5}"; }
    market_list ) 2>&1
}
t_catalog_list() {
  catalog_row com.atakmap.android.atmosphere.plugin Atmosphere 'https://github.com/takwerx/atmosphere/releases/download/v1/atmosphere.apk' "$sum58" 'com.atakmap.app@5.8.0.CIV' > "$FAKE_CATALOG"
  catalog_row com.atakmap.android.other.plugin 'Other version' 'https://github.com/takwerx/other/releases/download/v1/other.apk' "$sum57" 'com.atakmap.app@5.7.0.CIV' >> "$FAKE_CATALOG"
  printf 'Android,app,com.atakmap.app.civ,ATAK,1.0,1,atak.apk,icon,description,%s,21,com.atakmap.app@5.8.0.CIV,100\n' "$sum58" >> "$FAKE_CATALOG"
  local o rc; o=$(run_catalog_list)
  grep -q 'Atmosphere.*com.atakmap.android.atmosphere.plugin' <<<"$o" && ! grep -q 'Other version\|com.atakmap.app.civ' <<<"$o" || return 1
  o=$(ATAK_VERSION=5.9.0.1 run_catalog_list); rc=$?
  [ "$rc" -ne 0 ] && grep -q 'No catalog plugins for ATAK 5.9.0' <<<"$o" || return 1
  o=$(FAKE_CATALOG_DOWN=1 run_catalog_list); rc=$?
  [ "$rc" -ne 0 ] && grep -q 'Could not reach' <<<"$o"
}
check "catalog listing filters by ATAK version and reports empty or unreachable catalogs" t_catalog_list

t_catalog_failures() {
  local o rc
  o=$(run_catalog missing); rc=$?
  [ "$rc" -ne 0 ] && grep -q 'No catalog plugin' <<<"$o" && ! grep -q 'DOWNLOAD\|INSTALL' <<<"$o" || return 1
  o=$(FAKE_CATALOG_DOWN=1 run_catalog atmosphere); rc=$?
  [ "$rc" -ne 0 ] && grep -q 'Could not reach' <<<"$o" || return 1
  catalog_row com.atakmap.android.atmosphere.plugin Atmosphere 'https://github.com/takwerx/atmosphere/releases/download/v1/atmosphere.apk' "$sum58" 'com.atakmap.app@5.8.0.CIV' >> "$FAKE_CATALOG"
  o=$(run_catalog atmosphere); rc=$?
  [ "$rc" -ne 0 ] && grep -q 'More than one' <<<"$o" && ! grep -q INSTALL <<<"$o" || return 1
  catalog_row com.atakmap.android.atmosphere.plugin Atmosphere 'https://evil.example/atmosphere.apk' "$sum58" 'com.atakmap.app@5.8.0.CIV' > "$FAKE_CATALOG"
  o=$(run_catalog atmosphere); rc=$?
  [ "$rc" -ne 0 ] && grep -q 'Untrusted APK URL' <<<"$o" && ! grep -q DOWNLOAD <<<"$o" || return 1
  catalog_row com.atakmap.android.atmosphere.plugin Atmosphere 'https://github.com/takwerx/atmosphere/releases/download/v1/atmosphere.apk' invalid 'com.atakmap.app@5.8.0.CIV' > "$FAKE_CATALOG"
  o=$(run_catalog atmosphere); rc=$?
  [ "$rc" -ne 0 ] && grep -q 'No valid SHA-256' <<<"$o" && ! grep -q DOWNLOAD <<<"$o" || return 1
  catalog_row com.atakmap.android.atmosphere.plugin Atmosphere 'https://github.com/takwerx/atmosphere/releases/download/v1/atmosphere.apk' "$sum58" 'com.atakmap.app@5.8.0.CIV' > "$FAKE_CATALOG"
  o=$(REJECT_DOWNLOAD=1 run_catalog atmosphere); rc=$?
  [ "$rc" -ne 0 ] && ! grep -q INSTALL <<<"$o" || return 1
  o=$(REAL_DOWNLOAD=1 run_catalog atmosphere); rc=$?
  [ "$rc" -ne 0 ] && grep -q 'the Market catalog lists' <<<"$o" && ! grep -q INSTALL <<<"$o"
}
check "catalog failures refuse unknown, ambiguous, untrusted or unchecked plugins" t_catalog_failures

run_catalog_update() {
  # shellcheck disable=SC2034
  ( set -euo pipefail
    TAKWERX_APP=$REPO; TAKWERX_VERSION=$(cat "$REPO/VERSION")
    . "$REPO/lib/common.sh"
    eval "$(awk '/^market_version_newer\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$REPO/takwerx")"
    eval "$(awk '/^market_update\(\) \(/{p=1} p{print} p&&/^\)/{exit}' "$REPO/takwerx")"
    atak_version() { echo 5.8.0.5; }
    adb_sh() {
      cat >/dev/null
      case "$*" in
        'pm list packages') printf '%s\n' "${FAKE_INSTALLED:-package:com.atakmap.android.atmosphere.plugin}" ;;
        'dumpsys package '*) printf '    versionName=%s\n' "${FAKE_VERSION:-0.9}" ;;
        *) return 1 ;;
      esac
    }
    download() { echo "DOWNLOAD $1 SHA $3"; [ "${REJECT_DOWNLOAD:-0}" = 0 ] || exit 1; }
    fake_adb() { echo "ADB $*"; [[ $* != *"${REJECT_PACKAGE:-no-such-package}"* ]]; }
    atak_running() { [ "${FAKE_RUNNING:-1}" = 1 ]; }
    atak_quit() { echo QUIT; }
    atak_launch() { echo RESTART; }
    runtime() { echo emulator; }
    emu_focus_fix() { :; }
    ADB=fake_adb; ADB_ENDPOINT=fake; TAKWERX_CACHE=$WORK/cache
    market_update "$1" </dev/null ) 2>&1
}
t_catalog_update() {
  local o rc
  catalog_row com.atakmap.android.atmosphere.plugin Atmosphere 'https://github.com/takwerx/atmosphere/releases/download/v1/atmosphere.apk' "$sum58" 'com.atakmap.app@5.8.0.CIV' > "$FAKE_CATALOG"
  catalog_row com.atakmap.android.traffic.plugin Traffic 'https://github.com/takwerx/traffic/releases/download/v1/traffic.apk' "$sum57" 'com.atakmap.app@5.8.0.CIV' >> "$FAKE_CATALOG"
  o=$(FAKE_INSTALLED=$'package:com.atakmap.android.atmosphere.plugin\npackage:com.atakmap.android.traffic.plugin' run_catalog_update all)
  [ "$(grep -c '^ADB .* --pkg ' <<<"$o")" = 2 ] && [ "$(grep -c '^QUIT$' <<<"$o")" = 1 ] && [ "$(grep -c '^RESTART$' <<<"$o")" = 1 ] || { echo "$o"; return 1; }
  o=$(FAKE_VERSION=1.0 run_catalog_update atmosphere)
  ! grep -q '^ADB\|^QUIT\|^RESTART' <<<"$o" && grep -q 'already current' <<<"$o" || return 1
  o=$(FAKE_VERSION=1.1 run_catalog_update atmosphere)
  ! grep -q '^ADB' <<<"$o" && grep -q 'already current or newer' <<<"$o" || return 1
  o=$(FAKE_VERSION=1.0-beta run_catalog_update atmosphere); rc=$?
  [ "$rc" -ne 0 ] && grep -q 'Cannot compare versions' <<<"$o" && ! grep -q '^ADB' <<<"$o" || return 1
  o=$(FAKE_INSTALLED=package:com.other.plugin run_catalog_update atmosphere); rc=$?
  [ "$rc" -ne 0 ] && grep -q 'not installed' <<<"$o" && ! grep -q '^ADB' <<<"$o" || return 1
  o=$(REJECT_PACKAGE=com.atakmap.android.atmosphere.plugin run_catalog_update atmosphere); rc=$?
  [ "$rc" -ne 0 ] && grep -q 'Android refused' <<<"$o" && grep -q '^RESTART$' <<<"$o" || return 1
  o=$(FAKE_RUNNING=0 run_catalog_update atmosphere)
  grep -q '^ADB .* --pkg com.atakmap.android.atmosphere.plugin' <<<"$o" && ! grep -q '^QUIT\|^RESTART' <<<"$o" || return 1
  catalog_row com.atakmap.app.civ ATAK 'https://github.com/takwerx/atak/releases/download/v1/atak.apk' "$sum58" 'com.atakmap.app@5.8.0.CIV' > "$FAKE_CATALOG"
  o=$(FAKE_INSTALLED=package:com.atakmap.app.civ run_catalog_update all); rc=$?
  [ "$rc" -ne 0 ] && grep -q 'Refusing to update ATAK' <<<"$o" && ! grep -q '^ADB' <<<"$o" || return 1
  catalog_row com.atakmap.android.atmosphere.plugin Atmosphere 'https://github.com/takwerx/atmosphere/releases/download/v1/atmosphere.apk' invalid 'com.atakmap.app@5.8.0.CIV' > "$FAKE_CATALOG"
  o=$(run_catalog_update atmosphere); rc=$?
  [ "$rc" -ne 0 ] && grep -q 'No valid SHA-256' <<<"$o" && ! grep -q '^ADB' <<<"$o"
}
check "updates only installed older plugins, rejects failures, and restarts ATAK once" t_catalog_update

t_market_dispatch() {
  local o rc
  o=$(
    ( set -euo pipefail
      eval "$(awk '/^cmd_market\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$REPO/takwerx")"
      die() { echo "$*" >&2; exit 1; }
      android_up() { echo UP; }
      market_install() { echo MARKET; }
      market_list() { echo LIST; }
      market_plugin_install() { echo "PLUGIN $1"; }
      market_update() { echo "UPDATE $1"; }
      cmd_market "$@" ) 2>&1
  ); rc=$?
  if [ "$#" -eq 0 ]; then [[ $o == *MARKET* ]] && [[ $o != *PLUGIN* ]]; return; fi
  if [ "$1" = list ] && [ "$#" -eq 1 ]; then [[ $o == *LIST* ]]; return; fi
  if [ "$1" = install ] && [ "$#" -eq 2 ] && [ "$2" = 'Map Depot' ]; then [[ $o == *'PLUGIN Map Depot'* ]]; return; fi
  if [ "$1" = update ] && [ "$#" -eq 2 ] && [ "$2" = all ]; then [[ $o == *'UPDATE all'* ]]; return; fi
  [ "$rc" -ne 0 ] && [[ $o == *Usage* ]] && [[ $o != *UP* ]]
}
check "market without arguments keeps installing the Market app" t_market_dispatch
check "market list dispatches to catalog listing" t_market_dispatch list
check "market install forwards a quoted plugin name" t_market_dispatch install 'Map Depot'
check "market update forwards all" t_market_dispatch update all
check "invalid market arguments fail before Android starts" t_market_dispatch install

[ "$FAILS" -eq 0 ] || { echo "$FAILS check(s) failed"; exit 1; }
echo "all market-lookup checks passed"
