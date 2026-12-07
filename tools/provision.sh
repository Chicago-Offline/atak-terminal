#!/usr/bin/env bash
# tools/provision.sh — full ATAK Terminal provisioning for a named profile.
#
# Usage (via the takwerx CLI):
#   takwerx provision [--enroll URL] [--seed FILE] [--plugins PLUGIN,...]
#
# Or standalone (sources takwerx lib):
#   bash tools/provision.sh [--enroll 'tak://...'] [--seed tools/seed-default.conf]
#
# Workflow:
#   1. Bring Android up (android_up)
#   2. Ensure ATAK is installed; if not, die with guidance
#   3. Wait for ATAK's first run (AgreedToEULA pref) so the Market plugin sticks
#   4. Install plugins from the Market (all 7 chioff defaults, or --plugins list)
#   5. Enroll from a tak:// link if --enroll supplied
#   6. Seed preferences and basemaps if --seed supplied
#
# Separating enroll from provision lets you provision a shared "base" image and then
# issue per-user enroll URLs — the one-liner: takwerx provision --enroll 'tak://...'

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
fi

# --- Defaults ----------------------------------------------------------------

ENROLL_URL=''
PREFS_URL=''
SEED_CONF=''
# Comma-separated Market plugin names; empty = install all Market defaults
PLUGINS=''

# --- Argument parsing --------------------------------------------------------

# A tak:// URL carries a bearer token in its query string, and anything passed as
# an argument is visible to every user on the box via `ps`, then kept in shell
# history. Both flags therefore also accept a FILE holding the URL (mode 600).
resolve_tak_url() {
  local arg=$1 url
  case "$arg" in tak://*) printf '%s' "$arg"; return 0 ;; esac
  if [ -f "$arg" ]; then
    case "$arg" in
      *.png|*.jpg|*.jpeg) printf '%s' "$arg"; return 0 ;;  # QR image; enroll() decodes it
    esac
    url=$(grep -m1 '^tak://' "$arg" || true)
    [ -n "$url" ] || die "No tak:// URL found in $arg"
    printf '%s' "$url"; return 0
  fi
  die "Not a tak:// URL, a file containing one, or a QR image: $arg"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --enroll)    ENROLL_URL=$2; shift 2 ;;
    --prefs-url) PREFS_URL=$2;  shift 2 ;;
    --seed)   SEED_CONF=$2;  shift 2 ;;
    --plugins) PLUGINS=$2;   shift 2 ;;
    --) shift; break ;;
    -*) die "Unknown option: $1" ;;
    *)  break ;;
  esac
done

# --- Validation --------------------------------------------------------------

if [ -n "$ENROLL_URL" ]; then
  ENROLL_URL=$(resolve_tak_url "$ENROLL_URL")
fi

if [ -n "$PREFS_URL" ]; then
  PREFS_URL=$(resolve_tak_url "$PREFS_URL")
  case "$PREFS_URL" in
    *com.atakmap.app/preference*) ;;
    *) die "--prefs-url must be a tak://com.atakmap.app/preference link" ;;
  esac
fi

if [ -n "$SEED_CONF" ]; then
  [ -f "$SEED_CONF" ] || die "Seed config not found: $SEED_CONF"
fi

# --- Main --------------------------------------------------------------------

step "provision: bringing Android up"
android_up

atak_installed || die "ATAK is not installed. Run: takwerx apk"

step "provision: waiting for ATAK first run (EULA)"
prefs="/data/data/$ATAK_PACKAGE/shared_prefs/${ATAK_PACKAGE}_preferences.xml"
atak_launch
for i in $(seq 1 120); do
  if adb_sh "grep -q 'name=\"AgreedToEULA\" value=\"true\"' $prefs 2>/dev/null && echo yes" 2>/dev/null | grep -q yes; then
    ok "ATAK is past first run"
    break
  fi
  [ "$i" -lt 120 ] || die "ATAK did not complete first run after 120 s"
  sleep 1
done

step "provision: installing plugins from the Market"
if [ -n "$PLUGINS" ]; then
  IFS=',' read -ra plugin_list <<< "$PLUGINS"
  for plugin in "${plugin_list[@]}"; do
    plugin=$(printf '%s' "$plugin" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    [ -n "$plugin" ] || continue
    market_plugin_install "$plugin"
  done
else
  # Install all Market defaults for this ATAK version
  market_install
fi

if [ -n "$ENROLL_URL" ]; then
  step "provision: enrolling ATAK"
  enroll "$ENROLL_URL"
  ok "Enroll link sent — complete the cert download prompt inside ATAK"
fi

# Preference links are applied AFTER enrolment on purpose: repoStartupSync and
# atakUpdateServerUrl describe the server this device just enrolled with, and the
# enrolment flow itself rewrites connection preferences. Applying them first lets
# enrolment overwrite them.
if [ -n "$PREFS_URL" ]; then
  step "provision: applying preference link"
  # ATAK registers the whole tak: scheme to ATAKActivity (VIEW), so a preference
  # link rides the same intent path as an enrolment link.
  tak_link_open "$PREFS_URL"
  # Log the path only - the query string holds values we do not want in a log.
  ok "Sent to ATAK: ${PREFS_URL%%\?*}"
  sleep 8
fi

if [ -n "$SEED_CONF" ]; then
  step "provision: seeding preferences and basemaps"
  bash "$TAKWERX_APP/tools/seed.sh" --conf "$SEED_CONF"
fi

ok "provision complete (ATAK $(atak_version))"
