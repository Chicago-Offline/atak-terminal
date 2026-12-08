#!/usr/bin/env bash
# lib/market.sh - TAKWERX Market plugin: locate, verify and install.
#
# These lived in the takwerx CLI script until 2026-12-07. tools/provision.sh runs
# as a SEPARATE bash process (cmd_provision does: android_up; bash tools/provision.sh),
# so every function defined in the CLI was out of scope there - provision.sh died with
# "android_up: command not found", and then "market_install: command not found" one
# step later. Anything two entry points need belongs in lib/, which both source.

# A plugin installed before ATAK's first run gets no "should load" entry and is skipped;
# one installed, or installed again, while ATAK runs is registered and ATAK offers to
# load it (2026-09-26, both measured). So on a first install the Market goes in before
# ATAK starts, and this waits in the background for ATAK to get past its first run (its
# preferences file exists and the loading screen is gone), then installs the Market
# again over itself. No restart of ATAK, and the user sees ATAK's own question.
market_register_after_first_run() {
  local apk; apk=$(config_get MARKET_APK ""); [ -f "$apk" ] || return 0
  (
    local prefs=/data/data/$ATAK_PACKAGE/shared_prefs/${ATAK_PACKAGE}_preferences.xml i windows
    "$ADB" -s "$ADB_ENDPOINT" root >/dev/null 2>&1 || exit 0
    with_timeout 30 "$ADB" -s "$ADB_ENDPOINT" wait-for-device >/dev/null 2>&1 || true
    for i in $(seq 1 400); do
      sleep 3
      atak_running || continue
      # Past the EULA, which ATAK records as AgreedToEULA=true. Only waiting for the prefs
      # file reinstalled the Market on the EULA screen, and ATAK never asked (Windows,
      # 2026-09-27).
      adb_sh "grep -q 'name=\"AgreedToEULA\" value=\"true\"' $prefs && echo yes" 2>/dev/null | grep -q yes || continue
      windows=$(adb_sh dumpsys window windows 2>/dev/null || true)
      [[ $windows == *"ATAK Loading"* ]] && continue
      sleep 10
      "$ADB" -s "$ADB_ENDPOINT" install -r -g "$apk" >/dev/null 2>&1 && log "Market installed again after ATAK's first run, so ATAK registers it"
      exit 0
    done
  ) >/dev/null 2>&1 &
  disown 2>/dev/null || true
}

# Latest Market release carries one APK per ATAK version; pick the one for the installed ATAK.
#
# market_asset_url VER prints the download URL of the Market APK for ATAK VER. It asks GitHub's
# API first. The API gives 60 calls an hour per address with no token, and a shared address
# (office, hotspot, VPN) runs out (ops #1274). Then it reads the same release from the github.com
# pages, which that limit does not cover: /releases/latest redirects to the tag, and the tag's
# expanded_assets page lists the APKs. Both also give each file's SHA-256 (GitHub computes it at
# upload), which `download` checks before anything installs it (ops #1319): the APK goes into ATAK
# with -g, and a file that is not the one GitHub lists must never get that far.
# Prints "URL SHA256". Return codes: 0 found, 1 the release has no build for this ATAK, 2 GitHub is
# limiting requests from this address, 3 GitHub did not answer, 4 the file is listed with no SHA-256.
market_asset_url() {
  local ver=$1 repo=takwerx/takwerx-market body code tag page href url sha
  body=$(mktemp "${TMPDIR:-/tmp}/takwerx-market.XXXXXX")
  code=$(curl -sSL --max-time 20 -o "$body" -w '%{http_code}' "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null) || code=000
  if [ "$code" = 200 ]; then
    # The asset's "digest" comes just before its "browser_download_url"; one token per line keeps
    # that order whether the JSON is pretty-printed or not.
    url=$(grep -oE '"(digest|browser_download_url)": *"[^"]*"' "$body" | awk -v suf="--$ver-civ-release.apk\"" '
      /^"digest"/ { d = $0; sub(/^"digest": *"/, "", d); sub(/"$/, "", d); sub(/^sha256:/, "", d); next }
      /^"browser_download_url"/ { u = $0; sub(/^"browser_download_url": *"/, "", u)
        if (substr(u, length(u) - length(suf) + 1) == suf) { sub(/"$/, "", u); print u, d; exit }
        d = "" }')
    rm -f "$body"
    [ -n "$url" ] || return 1
    sha=${url##* }
    [[ $sha =~ ^[0-9a-f]{64}$ ]] || return 4
    printf '%s\n' "$url"; return 0
  fi
  local limited=0
  if [ "$code" = 429 ] || { [ "$code" = 403 ] && grep -qi 'rate limit' "$body" 2>/dev/null; }; then limited=1; fi
  rm -f "$body"
  log "market: API answered HTTP $code; reading the release page instead"
  tag=$(curl -fsSL --max-time 20 -o /dev/null -w '%{url_effective}' "https://github.com/$repo/releases/latest" 2>/dev/null) || tag=''
  tag=${tag##*/releases/tag/}
  if [ -n "$tag" ] && [[ $tag != *[!A-Za-z0-9._-]* ]]; then
    if page=$(curl -fsSL --max-time 20 "https://github.com/$repo/releases/expanded_assets/$tag" 2>/dev/null); then
      # The asset's SHA-256 is the first one after its link and before the next asset's link.
      href=$(printf '%s\n' "$page" | awk -v suf="--$ver-civ-release.apk\"" '
        n = index($0, "href=\"") { if (h != "") exit; if (index($0, suf)) { h = substr($0, n + 6); sub(/".*/, "", h) } next }
        h != "" && match($0, /sha256:[0-9a-f]+/) { print h, substr($0, RSTART + 7, RLENGTH - 7); done = 1; exit }
        END { if (!done && h != "") print h }' || true)
      if [ -n "$href" ]; then
        sha=${href##* }
        [[ $sha =~ ^[0-9a-f]{64}$ ]] || return 4
        printf 'https://github.com%s\n' "$href"; return 0
      fi
      return 1   # the page answered, so GitHub is reachable: only this ATAK has no build
    fi
  fi
  [ "$limited" = 1 ] && return 2
  return 3
}

# market_catalog_fetch VER prints the path of the cached product.inf for ATAK VER.
# One fetch per run; the file is small (~16 KB) and the Market itself refuses anything larger
# than 1 MiB, so the same cap applies here.
market_catalog_fetch() {
  local ver=$1 dest="$TAKWERX_CACHE/catalog-$ver.CIV.inf"
  if [ ! -s "$dest" ]; then
    curl -fsSL --max-time 30 --max-filesize 1048576 \
      -o "$dest.part" "$MARKET_CATALOG_BASE/$ver.CIV/product.inf" 2>/dev/null \
      || { rm -f "$dest.part"; return 1; }
    mv "$dest.part" "$dest"
  fi
  printf '%s\n' "$dest"
}

# market_plugin_install NAME: install one Market plugin by package name ("com.atakmap.android.
# evaczone.plugin") or by the label the Market shows ("Evac Zone"), case-insensitively.
#
# This does NOT drive the Market's UI. A Market install hands the APK to Android's package
# installer, which puts up its own install/load/done screens - three taps that cannot be
# scripted reliably (measured 2026-12-07: installerPackageName=com.google.android.packageinstaller,
# originatingPackageName=com.atakmap.app.civ). The catalog rows carry the same absolute GitHub
# release URL and SHA-256 the Market would use, so this fetches and installs the APK directly
# and then answers ATAK's load question the way market_install does.
#
# product.inf columns (its own header line says so):
#   1 platform  2 type  3 package  4 label  5 version  6 revision  7 apk  8 icon
#   9 description  10 apk sha-256  11 os requirement  12 tak prereq  13 apk size
market_plugin_install() {
  local want=$1 ver inf row n pkg label url sha apk
  ver=$(atak_version | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+' || true)
  if [ -z "$ver" ]; then warn "ATAK is not installed; plugins are installed after ATAK"; return 0; fi
  inf=$(market_catalog_fetch "$ver") || {
    warn "Could not read the Market catalog for ATAK $ver ($MARKET_CATALOG_BASE/$ver.CIV/product.inf)"
    return 0
  }
  # Exact match on package or label first; only fall back to a substring so that "Evac" works
  # but "Grid" cannot silently install the wrong plugin.
  row=$(awk -F, -v w="$want" 'BEGIN{ lw=tolower(w) } $1=="Android" && $2=="plugin" &&
        (tolower($3)==lw || tolower($4)==lw) { print; exit }' "$inf")
  if [ -z "$row" ]; then
    n=$(awk -F, -v w="$want" 'BEGIN{ lw=tolower(w) } $1=="Android" && $2=="plugin" &&
        (index(tolower($3),lw) || index(tolower($4),lw)) { c++ } END{ print c+0 }' "$inf")
    if [ "$n" -eq 1 ]; then
      row=$(awk -F, -v w="$want" 'BEGIN{ lw=tolower(w) } $1=="Android" && $2=="plugin" &&
            (index(tolower($3),lw) || index(tolower($4),lw)) { print; exit }' "$inf")
    elif [ "$n" -gt 1 ]; then
      warn "\"$want\" matches $n plugins in the ATAK $ver catalog; name one of them:"
      awk -F, -v w="$want" 'BEGIN{ lw=tolower(w) } $1=="Android" && $2=="plugin" &&
          (index(tolower($3),lw) || index(tolower($4),lw)) { printf "    %s (%s)\n", $4, $3 }' "$inf" >&2
      return 0
    else
      warn "No plugin named \"$want\" in the ATAK $ver catalog. Available:"
      awk -F, '$1=="Android" && $2=="plugin" { printf "    %s (%s)\n", $4, $3 }' "$inf" | sort >&2
      return 0
    fi
  fi
  pkg=$(printf '%s' "$row" | cut -d, -f3)
  label=$(printf '%s' "$row" | cut -d, -f4)
  url=$(printf '%s' "$row" | cut -d, -f7)
  sha=$(printf '%s' "$row" | cut -d, -f10)
  # A row may list the APK relative to the catalog, the way the icons are listed.
  case "$url" in
    https://*) ;;
    http://*|*://*) warn "Refused $label: the catalog lists it at $url, which is not https"; return 0 ;;
    *) url="$MARKET_CATALOG_BASE/$ver.CIV/$url" ;;
  esac
  if ! [[ $sha =~ ^[0-9a-f]{64}$ ]]; then
    warn "Refused $label: the catalog lists no SHA-256 for its APK, so it cannot be checked"
    return 0
  fi
  step "$label ($pkg) for ATAK $ver"
  apk="$TAKWERX_CACHE/$(basename "$url")"
  download "$url" "$apk" "$sha" "the Market catalog lists"
  "$ADB" -s "$ADB_ENDPOINT" install -r -g "$apk" >/dev/null || { warn "$label install failed"; return 0; }
  ok "$label $(printf '%s' "$row" | cut -d, -f5 | awk '{print $1}') installed"
  # Installed is not loaded: ATAK leaves a sideloaded plugin inert until its "should load"
  # entry exists and it has been restarted.
  if atak_plugin_enable "$pkg"; then
    # ATAK loads no plugin at all until the EULA is accepted, so verifying against a
    # first-run screen just burns the timeout watching a blocked app. Clear the chain
    # first; on a device that is already past it this costs one dump and returns.
    atak_dismiss_first_run || true
    atak_plugin_load_verify "$pkg" || true
  fi
}

market_install() {
  local ver url sha apk rc=0
  ver=$(atak_version | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+' || true)
  if [ -z "$ver" ]; then warn "ATAK is not installed; Market is installed after ATAK"; return 0; fi
  step "TAKWERX Market plugin for ATAK $ver"
  url=$(market_asset_url "$ver") || rc=$?
  case "$rc" in
    0) ;;
    1) warn "No Market build for ATAK $ver in the latest release"; return 0 ;;
    2) warn "GitHub is limiting requests from your address; run 'takwerx market' again in an hour"; return 0 ;;
    4) warn "GitHub lists no SHA-256 for the Market plugin, so it cannot be checked and was not installed"; return 0 ;;
    *) warn "Could not reach GitHub; run 'takwerx market' when online"; return 0 ;;
  esac
  sha=${url##* }; url=${url% *}
  apk="$TAKWERX_CACHE/$(basename "$url")"
  download "$url" "$apk" "$sha" "GitHub lists"
  "$ADB" -s "$ADB_ENDPOINT" install -r -g "$apk" >/dev/null || { warn "Market install failed"; return 0; }
  config_set MARKET_APK "$apk"
  ok "Market $(basename "$apk" | sed -nE 's/.*Market-([0-9.]+)--.*/\1/p') installed"
  # Installed is not loaded. ATAK leaves a freshly sideloaded plugin inert behind an
  # unanswered load prompt, and an unloaded Market has no UI and can install nothing.
  if atak_plugin_enable "$MARKET_PACKAGE"; then
    # Same trap as market_plugin_install: on a fresh device this runs while the EULA
    # is still up, and ATAK loads nothing until it is accepted. Verified 2026-12-07,
    # where this warned at 60s against a perfectly good install.
    atak_dismiss_first_run || true
    atak_plugin_load_verify "$MARKET_PACKAGE" || true
  fi
}
