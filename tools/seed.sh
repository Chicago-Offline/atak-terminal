#!/usr/bin/env bash
# tools/seed.sh — seed ATAK preferences and Map Depot basemaps on a running terminal.
#
# Usage (via the takwerx CLI):
#   takwerx seed [--conf FILE] [--dry-run]
#
# Or standalone (sources takwerx lib):
#   bash tools/seed.sh [--conf tools/seed-default.conf] [--dry-run]
#
# Seed file grammar (one directive per line; # comments ok; whitespace-aligned):
#   bool    KEY true|false
#   int     KEY 7
#   string  KEY some value with spaces
#   key     PROVIDER /path/to/keyfile      # -> pref mapdepot.key.PROVIDER (mode 600)
#   basemap DEPOT_ID                       # fetch from Map Depot, substitute {$key}, push
#   plugin  NAME                           # Market plugin, by the name `takwerx market list`
#                                          # shows (e.g. Atmosphere). Already-installed is a
#                                          # no-op. Skipped during --emit-hat: a hat carries
#                                          # preferences only, never an APK.
#
# ATAK is force-stopped before the prefs file is rewritten, then relaunched. The
# prefs backup is written to $TAKWERX_STATE/atak-prefs.bak.xml.
#
# Relay (chioff) — 2026-12-07

set -euo pipefail
# Sourced in the same order the takwerx CLI uses: host-*.sh defines SCRCPY_DIR,
# which android.sh reads at source time (android.sh:9). Sourcing android before
# host died with "SCRCPY_DIR: unbound variable" under set -u (2026-12-07).
# When invoked through `takwerx seed`/`takwerx provision` the libs are already
# loaded, so only re-source for a standalone `bash tools/<script>.sh` run.
if [ -z "${TAKWERX_APP:-}" ]; then
  SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  TAKWERX_APP=$(cd "$SCRIPT_DIR/.." && pwd)
  . "$TAKWERX_APP/lib/common.sh"
  case "$HOST_OS" in
    macos) . "$TAKWERX_APP/lib/host-macos.sh" ;;
    linux) . "$TAKWERX_APP/lib/host-linux.sh" ;;
  esac
  . "$TAKWERX_APP/lib/vm.sh"
  . "$TAKWERX_APP/lib/android.sh"
  . "$TAKWERX_APP/lib/emulator.sh"
  # market-catalog before market: market.sh's installer calls mc_* helpers.
  . "$TAKWERX_APP/lib/market-catalog.sh"
  . "$TAKWERX_APP/lib/market.sh"
fi

# --- Options -----------------------------------------------------------------

SEED_CONF="${TAKWERX_APP}/tools/seed-default.conf"
DRY_RUN=0
EMIT_HAT=''

while [ $# -gt 0 ]; do
  case "$1" in
    --conf)     SEED_CONF="${2:?}"; shift 2 ;;
    --emit-hat) EMIT_HAT="${2:?}"; shift 2 ;;
    --dry-run)  DRY_RUN=1; shift ;;
    --) shift; break ;;
    -*) die "Unknown option: $1" ;;
    *)  break ;;
  esac
done

[ -f "$SEED_CONF" ] || die "Seed config not found: $SEED_CONF"

# --- Constants ---------------------------------------------------------------

DEPOT=https://mapdepot.takwerx.org
MAPSRC=/sdcard/atak/imagery/mobile/mapsources
PREFS_REMOTE="/data/data/$ATAK_PACKAGE/shared_prefs/${ATAK_PACKAGE}_preferences.xml"
BAK="${TAKWERX_STATE}/atak-prefs.bak.xml"

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# --- Parse seed file ---------------------------------------------------------

PREF_SPEC="$TMP/prefs.tsv"; : > "$PREF_SPEC"
BASEMAPS="$TMP/basemaps.txt"; : > "$BASEMAPS"
PLUGINS="$TMP/plugins.txt"; : > "$PLUGINS"

lineno=0
while IFS= read -r line || [ -n "$line" ]; do
  lineno=$((lineno + 1))
  line="${line%%#*}"
  # squeeze runs of whitespace — conf files are column-aligned for readability
  line=$(printf '%s' "$line" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/[[:space:]]+/ /g')
  [ -n "$line" ] || continue
  verb=$(printf '%s' "$line" | awk '{print $1}')
  rest=$(printf '%s' "$line" | cut -d' ' -f2-)
  case "$verb" in
    bool|int)
      k=$(printf '%s' "$rest" | awk '{print $1}')
      v=$(printf '%s' "$rest" | awk '{print $2}')
      [ -n "$k" ] && [ -n "$v" ] || die "line $lineno: $verb needs KEY VALUE"
      printf '%s\t%s\t%s\n' "$verb" "$k" "$v" >> "$PREF_SPEC" ;;
    string)
      k=$(printf '%s' "$rest" | awk '{print $1}')
      v=$(printf '%s' "$rest" | cut -d' ' -f2-)
      [ -n "$k" ] || die "line $lineno: string needs KEY VALUE"
      printf '%s\t%s\t%s\n' string "$k" "$v" >> "$PREF_SPEC" ;;
    key)
      prov=$(printf '%s' "$rest" | awk '{print $1}')
      kf=$(printf '%s' "$rest" | cut -d' ' -f2-)
      kf="${kf/#\~/$HOME}"
      if [ ! -f "$kf" ]; then
        warn "key file for '$prov' not found: $kf — skipping (basemaps needing it will fail)"
        continue
      fi
      perm=$(stat -f '%Lp' "$kf" 2>/dev/null || stat -c '%a' "$kf")
      [ "$perm" = "600" ] || warn "key file $kf is mode $perm — should be 600"
      kv=$(head -1 "$kf" | tr -d '[:space:]')
      [ -n "$kv" ] || die "key file $kf is empty"
      printf '%s\t%s\t%s\n' string "mapdepot.key.$prov" "$kv" >> "$PREF_SPEC"
      printf '%s' "$kv" > "$TMP/key.$prov" ;;
    basemap)
      printf '%s\n' "$(printf '%s' "$rest" | awk '{print $1}')" >> "$BASEMAPS" ;;
    plugin)
      # Catalog labels have spaces ("IPAWS Alerts"), so keep the whole rest.
      [ -n "$rest" ] || die "line $lineno: plugin needs NAME"
      printf '%s\n' "$rest" >> "$PLUGINS" ;;
    *) die "line $lineno: unknown directive '$verb'" ;;
  esac
done < "$SEED_CONF"

# --- Plan display ------------------------------------------------------------

step "seed plan from $(basename "$SEED_CONF")"
awk -F'\t' '{ v=$3; if ($2 ~ /^mapdepot\.key\./) v="<redacted>"; printf "    %-6s %-34s %s\n", $1, $2, v }' "$PREF_SPEC"
while read -r b; do [ -n "$b" ] && printf '    %-6s %s\n' basemap "$b"; done < "$BASEMAPS"
while read -r g; do [ -n "$g" ] && printf '    %-6s %s\n' plugin "$g"; done < "$PLUGINS"
echo

[ "$DRY_RUN" -eq 0 ] || { ok "dry run — nothing written"; exit 0; }

# --- Basemaps ----------------------------------------------------------------

if [ -s "$BASEMAPS" ]; then
  step "installing basemaps from the Map Depot catalog"
  curl -fsSL -m 60 "$DEPOT/catalog.json" -o "$TMP/catalog.json" \
    || die "Map Depot catalog fetch failed"
  adb_sh "mkdir -p $MAPSRC" >/dev/null 2>&1 || true
  while read -r id; do
    [ -n "$id" ] || continue
    printf '    %-34s ' "$id"
    meta=$(python3 - "$TMP/catalog.json" "$id" <<'PY'
import json, sys
cat = json.load(open(sys.argv[1])); want = sys.argv[2]
def walk(o):
    if isinstance(o, dict):
        if o.get("id") == want and "file" in o: yield o
        for v in o.values(): yield from walk(v)
    elif isinstance(o, list):
        for v in o: yield from walk(v)
for m in walk(cat):
    print("\t".join([m["file"], m.get("sha256",""), m.get("keyProvider",""), m.get("name", want)]))
    break
PY
)
    [ -n "$meta" ] || { printf '\033[31mnot in catalog\033[0m\n'; continue; }
    file=$(printf '%s' "$meta" | cut -f1)
    want_sha=$(printf '%s' "$meta" | cut -f2)
    kprov=$(printf '%s' "$meta" | cut -f3)
    curl -fsSL -m 60 "$DEPOT/$file" -o "$TMP/bm.xml" \
      || { printf '\033[31mdownload failed\033[0m\n'; continue; }
    if [ -n "$want_sha" ]; then
      got=$(shasum -a 256 "$TMP/bm.xml" | awk '{print $1}')
      [ "$got" = "$want_sha" ] || { printf '\033[31msha256 mismatch\033[0m\n'; continue; }
    fi
    if [ -n "$kprov" ]; then
      [ -f "$TMP/key.$kprov" ] \
        || { printf '\033[31mneeds a %s key — add a "key %s <file>" line\033[0m\n' "$kprov" "$kprov"; continue; }
      kv=$(cat "$TMP/key.$kprov")
      python3 - "$TMP/bm.xml" "$kv" <<'PY'
import sys
p, k = sys.argv[1], sys.argv[2]
s = open(p, encoding="utf-8").read()
if "{$key}" not in s: sys.exit("no {$key} slot in basemap XML")
open(p, "w", encoding="utf-8").write(s.replace("{$key}", k))
PY
    fi
    adb_ push "$TMP/bm.xml" "$MAPSRC/${id}.xml" >/dev/null 2>&1 \
      && printf '\033[32minstalled%s\033[0m\n' "$([ -n "$kprov" ] && echo " (key applied)")" \
      || printf '\033[31mpush failed\033[0m\n'
  done < "$BASEMAPS"
fi

# --- Emit a TAK Hats .pref instead of writing live prefs ---------------------
#
# TAK Hats (Hellikandra/ATAK-Plugin-Hats) reads one .pref per hat from
# /sdcard/atak/tools/hats/ and switches between them WITHOUT restarting ATAK.
# A hat cannot carry imagery or basemaps - the manual is explicit that map data,
# imagery and overlays stay on the device - so the basemap pass above still has
# to run once per device. A hat CAN carry any ATAK preference key, which is
# exactly what an overlay profile is made of.
#
# Format verified against ATAK's own data-package preference parser,
# macTAK dev/g1/headless/test/DataPackageSelfTest.java:
#   <preferences><preference version="1" name="GROUP">
#     <entry key="K" class="class java.lang.Boolean">true</entry>

if [ -n "$EMIT_HAT" ]; then
  HATDIR=/sdcard/atak/tools/hats
  out="$TMP/${EMIT_HAT}.pref"
  {
    printf '%s\n' '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
    printf '%s\n' '<preferences>'
    printf '  <preference version="1" name="com.atakmap.app_preferences">\n'
    while IFS=$'\t' read -r kind name value; do
      [ -n "$kind" ] || continue
      # NEVER put an API key in a hat. Hats are a sharing format (QR / file
      # handoff), and a key in one leaks the moment the hat is passed on. The
      # key is also useless there: a hat cannot carry basemaps, so the imagery
      # it would unlock is installed per-device by the basemap pass above.
      # Caught 2026-12-07 after the first emit wrote mapdepot.key.carto in clear.
      case "$name" in
        mapdepot.key.*) continue ;;
      esac
      case "$kind" in
        bool)   cls='class java.lang.Boolean' ;;
        int)    cls='class java.lang.Integer' ;;
        string) cls='class java.lang.String'  ;;
        *)      continue ;;
      esac
      esc=$(printf '%s' "$value" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g')
      printf '    <entry key="%s" class="%s">%s</entry>\n' "$name" "$cls" "$esc"
    done < "$PREF_SPEC"
    printf '  </preference>\n'
    printf '%s\n' '</preferences>'
  } > "$out"

  step "emitting hat '${EMIT_HAT}'"
  adb_sh "mkdir -p $HATDIR" >/dev/null 2>&1 || true
  adb_ push "$out" "$HATDIR/${EMIT_HAT}.pref" >/dev/null 2>&1 \
    || die "could not push hat to $HATDIR"
  ok "hat written: $HATDIR/${EMIT_HAT}.pref ($(grep -c '<entry' "$out") entries)"
  printf '    Open TAK Hats in ATAK and tap Refresh, then Wear to switch.\n'
  exit 0
fi

# --- Market plugins ----------------------------------------------------------
# After the --emit-hat exit on purpose: a hat is a preferences file, so a plugin
# line in a seed used for --emit-hat is silently irrelevant, not an error.
# Before the prefs pass on purpose: market_plugin_install relaunches ATAK, and the
# prefs pass force-stops it again anyway, so this ordering costs nothing.

if [ -s "$PLUGINS" ]; then
  while IFS= read -r pname; do
    [ -n "$pname" ] || continue
    step "market plugin: $pname"
    # Subshell: market_plugin_install exits on a bad name or a failed install, and
    # one unavailable plugin must not abandon the prefs the seed still has to write.
    if ( market_plugin_install "$pname" ); then
      :
    else
      warn "plugin '$pname' not installed — continuing with the rest of the seed"
    fi
  done < "$PLUGINS"
fi

# --- Preferences -------------------------------------------------------------

if [ -s "$PREF_SPEC" ]; then
  step "stopping ATAK so the prefs file can be rewritten safely"
  atak_quit
  sleep 3

  uid=$(adb_sh "stat -c %u /data/data/$ATAK_PACKAGE" 2>/dev/null | tr -d '[:space:]')
  gid=$(adb_sh "stat -c %g /data/data/$ATAK_PACKAGE" 2>/dev/null | tr -d '[:space:]')
  [ -n "$uid" ] || die "could not stat $ATAK_PACKAGE data dir — is adb root available?"

  adb_sh "cat $PREFS_REMOTE" > "$TMP/prefs.xml" 2>/dev/null || true
  [ -s "$TMP/prefs.xml" ] \
    || printf '%s\n' '<?xml version="1.0" encoding="utf-8" standalone="yes" ?>' \
                     '<map />' > "$TMP/prefs.xml"
  cp "$TMP/prefs.xml" "$TMP/prefs.bak.xml"

  python3 - "$TMP/prefs.xml" "$PREF_SPEC" <<'PY'
import sys, xml.etree.ElementTree as ET
prefs, spec = sys.argv[1], sys.argv[2]
tree = ET.parse(prefs); root = tree.getroot()
by = {(e.get("name"), e.tag): e for e in root}
changed = 0
for raw in open(spec, encoding="utf-8"):
    raw = raw.rstrip("\n")
    if not raw: continue
    kind, name, value = raw.split("\t", 2)
    tag = {"bool": "boolean", "int": "int", "string": "string"}[kind]
    # remove stale wrong-type entries to avoid ATAK ClassCastException
    for e in list(root):
        if e.get("name") == name and e.tag != tag:
            root.remove(e)
    e = by.get((name, tag))
    if e is None:
        e = ET.SubElement(root, tag); e.set("name", name)
    if tag == "string":
        if e.text != value: e.text = value; changed += 1
    else:
        if e.get("value") != value: e.set("value", value); changed += 1
ET.indent(tree, space="    ")
tree.write(prefs, encoding="utf-8", xml_declaration=True)
print(changed)
PY

  adb_ push "$TMP/prefs.xml" "/data/local/tmp/atakprefs_seed.xml" >/dev/null 2>&1 \
    || die "adb push of prefs failed"
  adb_sh "cp /data/local/tmp/atakprefs_seed.xml $PREFS_REMOTE \
    && chown $uid:$gid $PREFS_REMOTE \
    && chmod 660 $PREFS_REMOTE \
    && rm -f /data/local/tmp/atakprefs_seed.xml" >/dev/null 2>&1 \
    || die "prefs write-back failed on device"

  cp "$TMP/prefs.bak.xml" "$BAK" 2>/dev/null || true
  ok "prefs applied ($(wc -l < "$PREF_SPEC" | tr -d ' ') keys), backup at $BAK"
fi

# --- Restart + verify --------------------------------------------------------

step "restarting ATAK"
atak_launch
sleep 20

step "verifying on device"
adb_sh "grep -oE 'name=\"(weather\\.layer\\.quakes\\.[a-z]+|lastViewedLayer\\.[a-z]+)\" value=\"[^\"]*\"' \
  $PREFS_REMOTE 2>/dev/null" | sed 's/^/    /' || true
adb_sh "grep -o 'name=\"lastViewedLayer.name\">[^<]*' $PREFS_REMOTE 2>/dev/null" | sed 's/^/    /' || true
printf '    --- mapsources ---\n'
adb_sh "ls $MAPSRC 2>/dev/null" | sed 's/^/    /' || true
echo

ok "seed complete"
