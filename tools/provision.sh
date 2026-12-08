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
  . "$TAKWERX_APP/lib/market.sh"
fi

# --- Defaults ----------------------------------------------------------------

ENROLL_URL=''
PREFS_URL=''
SEED_CONF=''
# Answer ATAK's first-run EULA and Android's permission prompts from the host.
# Emulator-only, and off by default: it accepts a licence on your behalf.
ACCEPT_EULA=''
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
    --accept-eula) ACCEPT_EULA=1; shift ;;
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

# First run is a HUMAN gate: ATAK shows an "EULA Acceptance" dialog and nothing
# proceeds until someone taps "I agree." on the device. The old loop was 120
# iterations and died with a bare "did not complete first run after 120 s" - which
# reads like a hang, not like "go tap the screen". A person who has to find the
# emulator window, read a licence and tap is not reliably done inside two minutes.
# So: say plainly what we are waiting on, and give them EULA_WAIT_S to do it.
# (2026-12-07: this timeout fired on a real run while the dialog sat untouched.)
if [ -n "$ACCEPT_EULA" ]; then
  atak_accept_eula
fi

step "provision: waiting for ATAK first run (EULA)"
prefs="/data/data/$ATAK_PACKAGE/shared_prefs/${ATAK_PACKAGE}_preferences.xml"
atak_launch

# Answer the first-run chain ourselves before falling back to the human wait
# below. The EULA is the one dialog that must be cleared for anything else to
# work - it gates plugin loading, not just the map - so tapping "I agree." by
# text here is what makes an unattended provision possible at all. If the table
# does not recognise what is on screen, the loop below still waits for a person.
atak_dismiss_first_run || true

: "${EULA_WAIT_S:=900}"
: "${ATAK_RELAUNCH_MAX:=5}"
eula_deadline=$(( $(date +%s) + EULA_WAIT_S ))
eula_nagged=0
relaunches=0
while :; do
  if adb_sh "grep -q 'name=\"AgreedToEULA\" value=\"true\"' $prefs 2>/dev/null && echo yes" 2>/dev/null | grep -q yes; then
    ok "ATAK is past first run"
    break
  fi

  [ "$(date +%s)" -lt "$eula_deadline" ] || {
    if [ "$relaunches" -gt 0 ]; then
      die "ATAK did not get past first run within ${EULA_WAIT_S}s, across $relaunches relaunch(es). Check 'adb logcat -b crash', then re-run."
    fi
    die "ATAK is still on the EULA screen after ${EULA_WAIT_S}s. Accept it on the device, then re-run."
  }

  # This loop used to assume the only reason the EULA is unanswered is that
  # nobody has tapped it yet. ATAK can also be gone: on 2026-12-07 something
  # force-stopped it mid-provision and the poll sat here against a dead app,
  # printing nothing, with the launcher on screen - the wait is bounded, so it
  # would eventually have died, but after 900s and blaming a EULA that was not
  # being shown. Waiting on a process that does not exist is never right.
  #
  # Only "stopped" acts. "unknown" means adb did not answer, which is not
  # evidence ATAK died, so it falls through and waits like before.
  if [ "$(atak_pid_state)" = stopped ]; then
    if [ "$relaunches" -ge "$ATAK_RELAUNCH_MAX" ]; then
      die "ATAK stopped $relaunches times without getting past first run. Check 'adb logcat -b crash', then re-run."
    fi
    relaunches=$(( relaunches + 1 ))
    warn "ATAK is not running - relaunching ($relaunches/${ATAK_RELAUNCH_MAX})"
    if atak_relaunch; then
      # It restarted on the dialog it died on, so answer the chain again.
      atak_dismiss_first_run || true
    else
      warn "ATAK did not come back up; will keep trying until the deadline"
    fi
    continue
  fi

  if [ "$eula_nagged" -eq 0 ]; then
    warn "ATAK is showing its EULA. Accept it on the device ('I agree.') to continue."
    warn "Waiting up to ${EULA_WAIT_S}s; override with EULA_WAIT_S=<seconds>."
    eula_nagged=1
  fi
  sleep 2
done

# A clean install shows a first-run device-setup wizard that owns the screen.
# tak:// links fired behind it are accepted but their dialogs never render.
atak_dismiss_setup_wizard || true

step "provision: installing plugins from the Market"
if [ -n "$PLUGINS" ]; then
  IFS=',' read -ra plugin_list <<< "$PLUGINS"
  for plugin in "${plugin_list[@]}"; do
    plugin=$(printf '%s' "$plugin" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    [ -n "$plugin" ] || continue
    # Run the CLI's own market_plugin_install rather than a copy. It lives in `takwerx`
    # (it is what `takwerx market install NAME` runs) and checks things a copy here would
    # drift away from: the APK's TAK Product Center signature, the version already on the
    # device, and Android's install refusals. It is a separate process because provision.sh
    # cannot source the CLI, and it calls die() on failure — which must not abort a
    # provision run that has ATAK installed and enrolled, so a bad plugin only warns.
    "$TAKWERX_APP/takwerx" market install "$plugin" || warn "Plugin \"$plugin\" was not installed; provisioning continued"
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
  # Log the path only - the query string holds values we do not want in a log.
  say "Sending to ATAK: ${PREFS_URL%%\?*}"
  # Confirms the dialog and checks the prefs actually changed, instead of
  # sleeping 8 seconds and hoping. Replaces tak_link_open, 2026-12-07.
  tak_link_confirm "$PREFS_URL" prefs
fi

if [ -n "$SEED_CONF" ]; then
  step "provision: seeding preferences and basemaps"
  bash "$TAKWERX_APP/tools/seed.sh" --conf "$SEED_CONF"
fi

ok "provision complete (ATAK $(atak_version))"
