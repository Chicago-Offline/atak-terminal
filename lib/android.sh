#!/usr/bin/env bash
# shellcheck shell=bash
# Android: the redroid container in the VM, adb from the host, ATAK provisioning, the window.

# with_timeout SECONDS CMD...: SIGALRM survives exec, so a blackholed adb connection cannot hang us.
with_timeout() { perl -e 'alarm shift; exec @ARGV' "$@"; }

# Always the adb that ships with scrcpy, talking to takwerx's private server (see common.sh).
ADB="${ADB_BIN:-$SCRCPY_DIR/adb}"; export ADB
# With ADB_SERVER_SOCKET set (common.sh), adb treats the server as remote and refuses to
# start one ("cannot start server on remote host"): on a fresh Mac nothing ever listened
# on 5038 and `takwerx init` waited five minutes for a booted Android it could not see
# (MacBook, 2026-09-26). Started with the socket variable unset, on the private port.
#
# The server reads ADB_USB and ADB_EMU (common.sh) only when it starts, and it outlives
# takwerx: after `takwerx update` a v0.2.10 server kept scanning USB until the Mac rebooted
# (Studio, 2026-10-24). So a running server started without them is replaced, once.
adb_server_pid() {
  if command -v lsof >/dev/null 2>&1; then lsof -nP -iTCP:5038 -sTCP:LISTEN -t 2>/dev/null | head -n1
  else ss -ltnpH 'sport = :5038' 2>/dev/null | sed -nE 's/.*pid=([0-9]+).*/\1/p' | head -n1; fi
}
adb_server_ensure() {
  local pid env i
  pid=$(adb_server_pid)
  if [ -n "$pid" ]; then
    env=" $(ps eww -o command= -p "$pid" 2>/dev/null) "
    # ps shows the environment of the user's own processes only; never replace on a guess.
    if [[ $env == *" HOME="* ]] && [[ $env != *" ADB_USB=0 "* || $env != *" ADB_EMU=0 "* ]]; then
      log "adb: replacing the server on 5038 (pid $pid), started without ADB_USB=0 ADB_EMU=0"
      with_timeout 10 "$ADB" kill-server >/dev/null 2>&1 || true
      for i in 1 2 3 4 5 6 7 8 9 10; do [ -n "$(adb_server_pid)" ] || break; sleep 0.5; done
      if [ -n "$(adb_server_pid)" ]; then kill "$pid" 2>/dev/null || true; sleep 1; fi
    fi
  fi
  ( unset ADB_SERVER_SOCKET; ANDROID_ADB_SERVER_PORT=5038 with_timeout 20 "$ADB" start-server >/dev/null 2>&1 ) || true
}
adb_()   { "$ADB" -s "$ADB_ENDPOINT" "$@"; }
adb_sh() { with_timeout 30 "$ADB" -s "$ADB_ENDPOINT" shell "$@" | tr -d '\r'; }

android_state()  { with_timeout 10 "$ADB" -s "$ADB_ENDPOINT" get-state 2>/dev/null || true; }
android_online() { [ "$(android_state)" = device ]; }
android_booted() { [ "$(adb_sh getprop sys.boot_completed 2>/dev/null)" = 1 ]; }

# Connect over Lima's loopback forward and wait for Android to finish booting.
android_wait() {
  local deadline=$(( $(date +%s) + ${1:-300} )) state out restarted=0
  adb_server_ensure
  while [ "$(date +%s)" -lt "$deadline" ]; do
    state=$(android_state)
    if [ "$state" = device ] && android_booted; then return 0; fi
    if [ "$state" = offline ] || [ "$state" = device ]; then "$ADB" disconnect "$ADB_ENDPOINT" >/dev/null 2>&1 || true; fi
    out=$(with_timeout 15 "$ADB" connect "$ADB_ENDPOINT" 2>&1 || true)
    # macOS Local Network privacy: an adb server started earlier by another app may lack
    # permission to reach LAN addresses and fails with "No route to host". Ours will prompt once.
    if [ "$restarted" = 0 ] && printf '%s' "$out" | grep -q 'No route to host'; then
      warn "The running adb server cannot reach the LAN (macOS Local Network permission); restarting it"
      "$ADB" kill-server >/dev/null 2>&1 || true
      adb_server_ensure
      restarted=1
    fi
    sleep 3
  done
  return 1
}

container_exists()  { vm_run "podman container exists $CONTAINER_NAME" 2>/dev/null; }
container_running() { [ "$(vm_run "podman inspect -f '{{.State.Running}}' $CONTAINER_NAME 2>/dev/null" 2>/dev/null | tr -d '\r')" = true ]; }
image_present() { vm_run "podman image exists $REDROID_IMAGE" 2>/dev/null; }
image_pull() {
  step "Downloading Android ($REDROID_IMAGE, about 800 MB)"
  vm_run "podman pull $REDROID_IMAGE" || die "Could not pull $REDROID_IMAGE"
}

# ---- which image wrote the data (ops #1319) -----------------------------------------------
# The Android data lives in the takwerx-data volume and outlasts the container. A container
# is reused with `podman start`, so a new REDROID_IMAGE pin never reached an existing install,
# and nothing recorded which image had written the volume: a takwerx moved back to an older
# pin would have booted older Android code on data a newer one had migrated.
#   - every container carries the pin it was made from (label takwerx_image);
#   - a container made from another pin is replaced; the volume stays;
#   - config DATA_IMAGE names the pin that last made a container on the volume;
#   - a pin older than DATA_IMAGE is refused, never run.
# redroid_age IMAGE prints "ANDROID.BUILD" (14.0.0.240527) for a sortable tag such as
# redroid:14.0.0_64only-240527[@sha256:...]; nothing for a tag with no dated build (latest).
redroid_age() {
  local tag=${1%%@*}
  tag=${tag##*:}
  [[ $tag =~ ^([0-9]+(\.[0-9]+)*)_[A-Za-z0-9]+-([0-9]{6})$ ]] || return 1
  printf '%s.%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[3]}"
}
# redroid_older A B: A is a strictly older image than B. Unknown ages never count as older.
redroid_older() {
  local a b
  a=$(redroid_age "$1") || return 1
  b=$(redroid_age "$2") || return 1
  [ "$a" != "$b" ] && [ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | head -n1)" = "$a" ]
}
# Stops before anything is created from an image older than the one that wrote the data.
redroid_data_check() {
  local have; have=$(config_get DATA_IMAGE)
  [ -n "$have" ] || return 0
  # A volume deleted from outside takwerx (limactl delete) leaves no data to protect.
  vm_run "podman volume exists $VOLUME_NAME" 2>/dev/null || { config_unset DATA_IMAGE; return 0; }
  if redroid_older "$REDROID_IMAGE" "$have"; then
    die "The Android data was written by a newer Android image ($have). This takwerx pins an older one ($REDROID_IMAGE), and an older Android on newer data can corrupt it. Nothing was changed. Run 'takwerx update' to get the newer takwerx, or 'takwerx reset' to wipe Android's data and start clean"
  fi
}
# The image the container was made from: its label, else (a container made before the label
# existed) the image name podman recorded.
container_image() {
  local img
  img=$(vm_run "podman inspect -f '{{.Config.Labels.takwerx_image}}' $CONTAINER_NAME 2>/dev/null" 2>/dev/null | tr -d '\r')
  if [ -z "$img" ] || [ "$img" = "<no value>" ]; then
    img=$(vm_run "podman inspect -f '{{.ImageName}}' $CONTAINER_NAME 2>/dev/null" 2>/dev/null | tr -d '\r')
  fi
  printf '%s' "$img"
}
container_image_current() { [ "$(container_image)" = "$REDROID_IMAGE" ]; }

# Presets are "width height dpi". Layout room in dp is pixels * 160 / dpi, so lowering the
# dpi buys toolbar space without rendering more pixels.
display_geometry() {
  case "$1" in
    ultra)   printf '2960 1848 240' ;;   # Galaxy Tab S11 Ultra
    tablet)  printf '2560 1440 200' ;;   # default: same dp width as the Ultra, fewer pixels
    desktop) printf '2560 1440 160' ;;   # most toolbar room, small touch targets
    phone)   printf '1440 3120 450' ;;   # for checking phone layouts
    *) if [[ $1 =~ ^([0-9]+)x([0-9]+)@([0-9]+)$ ]]; then printf '%s %s %s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"; else return 1; fi ;;
  esac
}

# ---- LAN identity (bridged mode) --------------------------------------------------------
# Android gets its own MAC on a macvlan network over the VM's bridged interface, and a real
# DHCP lease from the LAN router. redroid snapshots eth0 as a static config when Android
# boots, so the lease is obtained inside the container's network namespace between
# `podman init` and `podman start`, and a udhcpc daemon in the VM keeps renewing it.
LAN_NETWORK=takwerx-lan
LAN_PARENT=lima0
LEASE_FILE=/run/takwerx-lease
UDHCPC_PID=/run/takwerx-udhcpc.pid
UDHCPC_SCRIPT=/usr/local/lib/takwerx/udhcpc.script

lan_network_ensure() {
  vm_run "podman network exists $LAN_NETWORK || podman network create -d macvlan -o parent=$LAN_PARENT --ipam-driver none $LAN_NETWORK >/dev/null"
}
# One locally administered MAC per install, so the router hands out the same lease every time.
android_mac() {
  local mac; mac=$(config_get ANDROID_MAC)
  if [ -z "$mac" ]; then
    mac=$(printf '02:54:41:%02x:%02x:%02x' $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256)))
    config_set ANDROID_MAC "$mac"
  fi
  printf '%s' "$mac"
}
lan_dns() { vm_run "resolvectl dns $LAN_PARENT 2>/dev/null" 2>/dev/null | tr -d '\r' | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n1 || true; }
lease_stop() { vm_run "if [ -f $UDHCPC_PID ]; then kill \$(cat $UDHCPC_PID) 2>/dev/null; rm -f $UDHCPC_PID; fi; rm -f $LEASE_FILE" >/dev/null 2>&1 || true; }
lease_acquire() {
  local ns
  ns=$(vm_run "podman inspect -f '{{.NetworkSettings.SandboxKey}}' $CONTAINER_NAME" 2>/dev/null | tr -d '\r')
  [ -n "$ns" ] || return 1
  # Without -f udhcpc daemonizes once bound and keeps renewing; -n makes it fail instead of wait;
  # -a ARP-probes the offered address and declines it if some other device already holds it.
  vm_run "rm -f $LEASE_FILE; nsenter --net=$ns busybox udhcpc -i eth0 -n -a -t 6 -T 3 -x hostname:ATAK -p $UDHCPC_PID -s $UDHCPC_SCRIPT >/dev/null 2>&1; test -s $LEASE_FILE"
}
lease_info() { vm_run "cat $LEASE_FILE 2>/dev/null" 2>/dev/null | tr -d '\r'; }
# Second opinion from the VM: its own macvlan child cannot answer this, so any reply is a
# foreign device holding the same address. Found the hard way with a router that leased an
# address a static device was already using.
lan_ip_conflict() { vm_run "busybox arping -I $LAN_PARENT -c 2 -w 2 $1 2>/dev/null | grep -q 'Unicast reply'"; }

# adb always goes through Lima's loopback forward: in NAT mode podman publishes 5555 there; in
# bridged mode a relay in the VM does, over a macvlan shim to the container. The Mac never
# opens a LAN connection for adb, so macOS's Local Network permission never comes into play
# (it was denied once mid-session here and took every adb server down with it).
ADB_ENDPOINT=127.0.0.1:5555

# The VM's own address on the bridged interface: source of the relayed adb connections.
vm_lan_ip() { vm_run "ip -4 -o addr show $LAN_PARENT 2>/dev/null" 2>/dev/null | tr -d '\r' | awk '{print $4}' | cut -d/ -f1 | head -n1; }

# A macvlan sibling interface on the VM, since a macvlan parent cannot talk to its children.
# It borrows the VM's own address as a /32 with a host route to the container.
lan_shim_ensure() {
  local ip=$1
  vm_run "ip link show takwerx-shim >/dev/null 2>&1 || ip link add takwerx-shim link $LAN_PARENT type macvlan mode bridge
    VMIP=\$(ip -4 -o addr show $LAN_PARENT | awk '{print \$4}' | cut -d/ -f1 | head -n1)
    ip addr replace \$VMIP/32 dev takwerx-shim && ip link set takwerx-shim up && ip route replace $ip/32 dev takwerx-shim src \$VMIP"
}

# redroid's adbd has no authentication. On the LAN, only the VM (the relay) may reach it.
adb_firewall() {
  [ "$(config_get CONTAINER_MODE nat)" = bridged ] || return 0
  local ips rules='' ip
  ips=$(vm_lan_ip)
  [ -n "$ips" ] || return 0
  for ip in $ips; do rules="$rules iptables -A takwerx -s $ip -j RETURN;"; done
  vm_run "podman exec $CONTAINER_NAME /system/bin/sh -c '
    iptables -N takwerx 2>/dev/null; iptables -F takwerx; $rules
    iptables -A takwerx -j DROP
    iptables -C INPUT -p tcp --dport 5555 -j takwerx 2>/dev/null || iptables -I INPUT 1 -p tcp --dport 5555 -j takwerx'" >/dev/null 2>&1 \
    || warn "Could not restrict adb to this Mac inside Android"
}

# Tools are never replaced under a running Android (ops #1319). Windows cannot delete the files
# of a running emulator, on Linux the emulator runs from the folder that is replaced, and a
# running VM keeps the Lima that started it. So when this run will replace a tool, Android is
# stopped first (a clean stop: ATAK saves, the data stays). TOOLS_STOPPED=1 tells init to start
# Android again afterwards.
TOOLS_STOPPED=0
# shellcheck disable=SC2034  # TOOLS_STOPPED is read by init_emulator in takwerx
tools_swap_guard() {
  TOOLS_STOPPED=0
  if [ "$(runtime)" = emulator ]; then
    emu_running || return 0
    if host_tools_stale || emu_tools_stale; then
      step "Stopping Android before its tools are replaced; it starts again after the update"
      emu_stop; TOOLS_STOPPED=1
    fi
  else
    vm_running || return 0
    host_tools_stale || return 0
    step "Stopping Android before its tools are replaced; it starts again after the update"
    if container_running; then container_stop; fi
    if lima_stale; then vm_stop; fi
    TOOLS_STOPPED=1
  fi
}

# ---- container lifecycle ------------------------------------------------------------------
# The 64-bit-only image: Apple Silicon cannot execute 32-bit ARM code, so the regular image's
# 32-bit zygote crash-loops and pins every CPU. use_memfd replaces ashmem, gone from kernels
# after 5.18. The binderfs nodes are bind-mounted because symlinks do not survive into
# podman's /dev and mknod'ed copies do not carry the binderfs inode the driver checks.
container_create() {
  local preset w h dpi mode common boot
  preset=$(config_get DISPLAY_PRESET tablet); mode=$(config_get NETWORK_MODE nat)
  read -r w h dpi <<<"$(display_geometry "$preset" || display_geometry tablet)"
  vm_run "podman volume exists $VOLUME_NAME || podman volume create $VOLUME_NAME >/dev/null"
  # Cap the container 1.5 GiB below the VM so Android's lmkd trims apps before the VM's OOM
  # killer reaches Lima's guest agent, which is what took the window down once.
  local capmb; capmb=$(vm_run "awk '/MemTotal/{print int(\$2/1024)-1536}' /proc/meminfo" 2>/dev/null | tr -d '\r'); [ "${capmb:-0}" -gt 2048 ] || capmb=2048
  # Pinned to all cores but one: Android is privileged and sets real-time priorities, and
  # under load (terrain from DTED on software GL) it starved sshd, the adb relay and the
  # position feeder and wedged the VM. One core stays the VM's own whatever Android does.
  local cpus cpuset=''
  cpus=$(config_get VM_CPUS 2)
  if [ "$cpus" -ge 2 ]; then cpuset="--cpuset-cpus=1-$((cpus - 1))"; fi
  common="--name $CONTAINER_NAME --label takwerx_image=$REDROID_IMAGE --privileged $cpuset --memory ${capmb}m -v $VOLUME_NAME:/data -v /dev/binderfs/binder:/dev/binder -v /dev/binderfs/hwbinder:/dev/hwbinder -v /dev/binderfs/vndbinder:/dev/vndbinder"
  local fps; fps=$(config_get MAX_FPS 60)
  boot="androidboot.redroid_width=$w androidboot.redroid_height=$h androidboot.redroid_dpi=$dpi androidboot.redroid_gpu_mode=guest androidboot.redroid_fps=$fps androidboot.use_memfd=true"
  if [ "$mode" = bridged ]; then
    if container_create_lan "$common" "$boot" "$preset: ${w}x${h} at ${dpi} dpi"; then return 0; fi
    warn "Android is running behind NAT instead; fix the LAN and run 'takwerx network bridged' again"
  fi
  step "Creating the Android instance ($preset: ${w}x${h} at ${dpi} dpi, NAT)"
  vm_run "podman run -d $common -p 127.0.0.1:5555:5555 $REDROID_IMAGE $boot >/dev/null" || die "Could not start the Android container"
  config_unset ANDROID_IP; config_set CONTAINER_MODE nat
}

container_create_lan() {
  local common=$1 boot=$2 desc=$3 mac dns ip lease
  step "Creating the Android instance ($desc, on the LAN)"
  lan_network_ensure || { warn "Could not create the macvlan network on $LAN_PARENT"; return 1; }
  mac=$(android_mac); dns=$(lan_dns); [ -n "$dns" ] || dns=1.1.1.1
  local attempt
  for attempt in 1 2; do
    vm_run "podman create $common --network $LAN_NETWORK --mac-address $mac --hostname ATAK $REDROID_IMAGE $boot androidboot.redroid_net_ndns=1 androidboot.redroid_net_dns1=$dns >/dev/null && podman init $CONTAINER_NAME >/dev/null" \
      || { warn "Could not create the LAN container"; container_remove; return 1; }
    if ! lease_acquire; then
      warn "No DHCP lease from the LAN within 20 seconds"
      container_remove; return 1
    fi
    lease=$(lease_info); ip=${lease%% *}
    if ! lan_ip_conflict "$ip"; then break; fi
    warn "Another device on the LAN already uses $ip; asking the router for a different address"
    container_remove
    if [ "$attempt" = 2 ]; then return 1; fi
    config_unset ANDROID_MAC; mac=$(android_mac)
  done
  vm_run "podman start $CONTAINER_NAME >/dev/null" || { warn "Could not start the LAN container"; container_remove; return 1; }
  lan_shim_ensure "$ip" || warn "Could not set up the VM-side path to Android; adb may not connect"
  config_set ANDROID_IP "$ip"; config_set CONTAINER_MODE bridged
  ok "Android is on the LAN at $ip (MAC $mac, DHCP from $(printf '%s' "$lease" | awk '{print $3}'), DNS $dns)"
}

# Widen the binderfs nodes and load uhid before every start; a rebooted VM gets them from the
# oneshot service and modules-load, but this costs nothing and removes two silent failure modes.
# Also survives an Ubuntu kernel upgrade: the modules-extra package (binder, uhid) is per
# kernel version, and a VM that rebooted into a new kernel has none until this installs it.
binder_ready() {
  vm_run 'set -e
    if [ ! -d "/lib/modules/$(uname -r)/kernel/drivers/android" ]; then
      DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 -qq install -y "linux-modules-extra-$(uname -r)" >/dev/null 2>&1
    fi
    modprobe binder_linux 2>/dev/null || true; modprobe uhid 2>/dev/null || true
    [ -e /dev/binderfs/binder ] || systemctl restart dev-binderfs.mount takwerx-binderfs.service 2>/dev/null || true
    test -e /dev/binderfs/binder && chmod 666 /dev/binderfs/binder /dev/binderfs/hwbinder /dev/binderfs/vndbinder'
}

container_start() {
  local mode; mode=$(config_get NETWORK_MODE nat)
  redroid_data_check
  if container_running; then
    if [ "$(config_get CONTAINER_MODE nat)" = "$mode" ] && container_image_current; then return 0; fi
    step "Network mode or Android image changed; recreating Android (the data stays)"
    container_stop
  fi
  binder_ready || die "binder is not available in the VM (takwerx doctor)"
  if container_exists; then
    # A bridged container gets a fresh network namespace on every start and so needs a fresh
    # lease before Android boots; a container built for the other mode is stale; so is one
    # built from another image pin (ops #1319). Recreate in each case.
    if [ "$mode" = bridged ] || [ "$(config_get CONTAINER_MODE nat)" != "$mode" ] || ! container_image_current; then
      container_remove
      container_make
    else
      step "Starting Android"
      vm_run "podman start $CONTAINER_NAME >/dev/null" || die "Could not start the Android container"
    fi
  else
    container_make
  fi
}
# container_create dies when it cannot make a container, so DATA_IMAGE is written only after one exists.
container_make() { container_create; config_set DATA_IMAGE "$REDROID_IMAGE"; }
# ATAK takes no quit from outside. Its QUITAPP action is registered on AtakBroadcast, ATAK's
# in-process bus (ATAKActivity.preLoadAssets), so `am broadcast` is delivered to nobody; that
# is all this function did until 2026-09-27, and callers carried on as if ATAK had exited
# (DECISIONS 2026-09-27). So ATAK's task is removed, as a user swiping it out of Recents
# does: Android runs onPause, onStop and onDestroy, ATAK shuts down as when it quits
# itself, and the process is killed after. A force-stop skips onDestroy, where ATAK marks
# its exit clean, so it asked "Load Plugins? ATAK exited uncleanly" after a stop in its
# first seconds, and again at every start until someone answered (2026-10-20). Force-stop
# stays the fallback: `am kill` spares a process with a foreground service, and ATAK keeps one.
atak_quit() {
  atak_running || return 0
  local task i
  task=$(adb_sh am stack list 2>/dev/null | awk -v p=" $ATAK_PACKAGE/" '/^RootTask id=/ { sub(/^RootTask id=/, ""); id = $1 } /taskId=/ && index($0, p) { print id; exit }')
  if [ -n "$task" ]; then
    adb_sh am stack remove "$task" >/dev/null 2>&1 || true
    for i in 1 2 3 4 5 6 7 8 9 10; do atak_running || return 0; sleep 1; done
  fi
  adb_sh am force-stop "$ATAK_PACKAGE" >/dev/null 2>&1 || true
  for i in 1 2 3 4 5; do atak_running || return 0; sleep 1; done
  warn "ATAK is still running after being stopped"
}
container_stop() {
  if container_running; then
    step "Stopping Android"
    # ATAK is stopped first (atak_quit: its own clean shutdown); then Android's
    # init ignores SIGTERM, so sync the filesystems and let podman kill it quickly. The kill
    # skips Android's own shutdown, so pending app-op grants (any the user gave inside
    # Android) are written first (atak_grant).
    atak_quit
    adb_sh appops write-settings >/dev/null 2>&1 || true
    adb_sh sync >/dev/null 2>&1 || true
    vm_run "podman stop -t 3 $CONTAINER_NAME >/dev/null 2>&1" || warn "Android stop reported an error"
  fi
  lease_stop
}
container_remove() { lease_stop; vm_run "podman rm -f $CONTAINER_NAME >/dev/null 2>&1 || true"; }
volume_remove()    { vm_run "podman volume rm -f $VOLUME_NAME >/dev/null 2>&1 || true"; config_unset DATA_IMAGE; }
container_logs()   { vm_run "podman logs --tail ${1:-200} $CONTAINER_NAME"; }

# scrcpy's HID keyboard needs /dev/uhid, which the container creates root-only. adb runs as the
# shell user, but podman can open it from the VM side; the node lives on the container's own /dev.
uhid_enable() { vm_run "podman exec $CONTAINER_NAME /system/bin/chmod 666 /dev/uhid" >/dev/null 2>&1 || true; }
uhid_usable() { adb_sh test -w /dev/uhid 2>/dev/null; }

# Idempotent Android settings for a desktop instance: never sleep, no lock screen, host timezone.
android_provision() {
  local tz w h dpi
  uhid_enable
  adb_firewall
  adb_sh settings put system screen_off_timeout 2147483647 >/dev/null 2>&1 || true
  adb_sh settings put global stay_on_while_plugged_in 7 >/dev/null 2>&1 || true
  adb_sh svc power stayon true >/dev/null 2>&1 || true
  adb_sh settings put secure immersive_mode_confirmations confirmed >/dev/null 2>&1 || true
  adb_sh locksettings set-disabled true >/dev/null 2>&1 || true
  # The Mac keyboard arrives as a hardware keyboard; keep Android's on-screen keyboard away.
  adb_sh settings put secure show_ime_with_hard_keyboard 0 >/dev/null 2>&1 || true
  tz=$(host_timezone)
  if [ -n "$tz" ]; then adb_sh setprop persist.sys.timezone "$tz" >/dev/null 2>&1 || true; fi
  read -r w h dpi <<<"$(display_geometry "$(config_get DISPLAY_PRESET tablet)" || display_geometry tablet)"
  atak_splash_apply "$w" "$h"
  # Gesture navigation: the tablet taskbar then auto-hides and ATAK gets the whole screen.
  # Only switched once, because the switch restarts the launcher.
  if ! adb_sh cmd overlay list 2>/dev/null | grep -q '\[x\] com.android.internal.systemui.navbar.gestural$'; then
    adb_sh cmd overlay enable com.android.internal.systemui.navbar.gestural >/dev/null 2>&1 || true
    adb_sh cmd overlay disable com.android.internal.systemui.navbar.threebutton >/dev/null 2>&1 || true
    sleep 3
  fi
  # A restart, and every bridged start, recreates the container; ATAK's grants are applied
  # again here as emu_provision does, so it never asks for all-files access (2026-10-20).
  if atak_installed; then atak_grant; fi
}

# ATAK shows atak/support/atak_splash.png (under 4096 px a side) in place of its own splash
# image: its own supported customisation, read at every start; nothing in ATAK is modified.
# ATAK stretches it to cover the screen and crops the rest, so 16:9 art on a 21:9 screen
# lost a quarter of its height ("cut off or zoomed in", 2026-09-26). The art is therefore
# fitted whole onto a canvas of the screen's own shape, black at the sides or top, with
# sips, which every Mac has. atak_splash_apply WIDTH HEIGHT of the Android screen.
atak_splash_apply() {
  local w=$1 h=$2 src="$TAKWERX_APP/assets/atak_splash.png" out aw ah want have
  [ -f "$src" ] || return 0
  [ "$w" -gt 0 ] && [ "$h" -gt 0 ] || return 0
  out="$TAKWERX_STATE/atak_splash-${w}x${h}.png"
  if [ "$HOST_OS" = linux ]; then
    # No sips here: ImageMagick fits the picture if the computer has it; without it Android
    # keeps ATAK's own splash screen, which is only a different picture.
    if [ ! -f "$out" ] || [ "$src" -nt "$out" ]; then
      local im=""
      if command -v magick >/dev/null 2>&1; then im="magick"; elif command -v convert >/dev/null 2>&1; then im="convert"; fi
      [ -n "$im" ] || { log "splash: ImageMagick is not installed; keeping ATAK's own splash"; return 0; }
      $im "$src" -resize "${w}x${h}" -background black -gravity center -extent "${w}x${h}" "$out" >/dev/null 2>&1 \
        || { log "splash: could not fit the picture"; rm -f "$out"; return 0; }
    fi
  elif [ ! -f "$out" ] || [ "$src" -nt "$out" ]; then
    aw=$(sips -g pixelWidth "$src" 2>/dev/null | awk '/pixelWidth/{print $2}')
    ah=$(sips -g pixelHeight "$src" 2>/dev/null | awk '/pixelHeight/{print $2}')
    [ -n "$aw" ] && [ -n "$ah" ] || { warn "Could not read the splash image"; return 0; }
    # Contain: scale by whichever side hits its limit first, then pad the other.
    if [ $(( aw * h )) -gt $(( w * ah )) ]; then
      sips -s format png --resampleWidth "$w" "$src" --out "$out.tmp" >/dev/null 2>&1
    else
      sips -s format png --resampleHeight "$h" "$src" --out "$out.tmp" >/dev/null 2>&1
    fi
    sips -p "$h" "$w" --padColor 000000 "$out.tmp" --out "$out" >/dev/null 2>&1 || { warn "Could not fit the splash to the screen"; rm -f "$out" "$out.tmp"; return 0; }
    rm -f "$out.tmp"
  fi
  want=$(md5 -q "$out" 2>/dev/null || md5sum "$out" | cut -d' ' -f1)
  # No file yet on a fresh device: md5sum fails, and under set -e a failing substitution
  # ends the whole command. Hence the || true (it did end `takwerx up`, 2026-09-26).
  have=$(adb_sh md5sum /sdcard/atak/support/atak_splash.png 2>/dev/null | cut -d' ' -f1 || true)
  [ "$want" = "$have" ] && return 0
  adb_sh mkdir -p /sdcard/atak/support >/dev/null 2>&1 || true
  adb_ push "$out" /sdcard/atak/support/atak_splash.png >/dev/null 2>&1 || warn "Could not install the splash screen"
}

atak_installed() { adb_sh pm path "$ATAK_PACKAGE" 2>/dev/null | grep -q '^package:'; }
atak_version()   { adb_sh dumpsys package "$ATAK_PACKAGE" 2>/dev/null | sed -nE 's/^ *versionName=(.*)$/\1/p' | head -n1; }
atak_running()   { adb_sh pidof "$ATAK_PACKAGE" >/dev/null 2>&1; }

# atak_pid_state: prints "running", "stopped" or "unknown".
#
# atak_running collapses two different answers into one. Callers run under
# `set -o pipefail`, so "the device says there is no pid" and "adb never
# answered" both come back non-zero. That is fine for `if atak_running`, but
# not for anything that ACTS on a negative - relaunching ATAK because a 30 s
# adb call timed out would restart an app that is running fine on a device
# that is merely busy.
#
# The device echoes its own verdict, so the marker can only come back if the
# shell really ran there; anything else (timeout, no device, garbage) is
# unknown. Same rule as ui_dump: a timeout is "unknown", not "nothing".
atak_pid_state() {
  local out
  out=$(with_timeout 30 "$ADB" -s "$ADB_ENDPOINT" shell \
        "pidof $ATAK_PACKAGE >/dev/null 2>&1 && echo ATAKRUN || echo ATAKSTOP" \
        2>/dev/null | tr -d '\r') || true
  case "$out" in
    *ATAKRUN*)  echo running ;;
    *ATAKSTOP*) echo stopped ;;
    *)          echo unknown ;;
  esac
}

# atak_relaunch: start ATAK and prove it came up. Returns 1 if it did not.
#
# atak_launch fires "am start" and returns 0 without looking, including when it
# cannot resolve the activity at all. When ATAK has been force-stopped mid-run
# that is not enough: on 2026-12-07 ActivityManager killed com.atakmap.app.civ
# ("stop ... due to from pid") and it took two explicit monkey launches to get
# it back, so a single unchecked am start would have reported a relaunch that
# never happened.
atak_relaunch() {
  local i
  atak_launch
  for i in 1 2 3 4 5; do
    sleep 2
    [ "$(atak_pid_state)" = running ] && return 0
  done
  # am start did not take. monkey goes through the launcher the way a tap does,
  # which is what actually revived it by hand.
  adb_sh "monkey -p $ATAK_PACKAGE -c android.intent.category.LAUNCHER 1" >/dev/null 2>&1 || true
  for i in 1 2 3 4 5; do
    sleep 2
    [ "$(atak_pid_state)" = running ] && return 0
  done
  return 1
}
atak_launch() {
  local act
  act=$(adb_sh cmd package resolve-activity --brief -c android.intent.category.LAUNCHER "$ATAK_PACKAGE" 2>/dev/null | tail -n1)
  [ -n "$act" ] || return 0
  adb_sh am start -n "$act" >/dev/null 2>&1 || true
}

atak_install() {
  local apk=$1
  [ -f "$apk" ] || die "APK not found: $apk"
  step "Installing $(basename "$apk") (a minute or two over adb)"
  "$ADB" -s "$ADB_ENDPOINT" install -r -g "$apk" >/dev/null || die "adb install failed for $apk"
  atak_grant
  config_set ATAK_APK "$apk"
  ok "ATAK $(atak_version) installed"
  if [ "$(runtime)" = emulator ]; then emu_dock_atak; fi
}

# Grants everything ATAK would otherwise ask for on first run, including the two that
# live outside the runtime-permission model: all-files access and installing APKs.
# The second is what lets the TAKWERX Market plugin update plugins from inside ATAK.
# One adb round trip: it also runs at every boot (emu_provision, android_provision), since
# ATAK asked for file access again after a restart on Windows (2026-09-27).
# Android keeps app-op changes in memory and writes appops.xml up to 30 minutes later, or at
# a clean shutdown; redroid is stopped with a kill, so a grant was lost with the container
# (2026-10-20, measured: no appops.xml on disk after install). write-settings writes it now.
atak_grant() {
  adb_sh "P=$ATAK_PACKAGE
    for op in MANAGE_EXTERNAL_STORAGE REQUEST_INSTALL_PACKAGES SYSTEM_ALERT_WINDOW; do appops set \$P \$op allow >/dev/null 2>&1; done
    for perm in ACCESS_FINE_LOCATION ACCESS_COARSE_LOCATION ACCESS_BACKGROUND_LOCATION POST_NOTIFICATIONS \
      READ_EXTERNAL_STORAGE WRITE_EXTERNAL_STORAGE CAMERA RECORD_AUDIO READ_PHONE_STATE \
      BLUETOOTH_CONNECT BLUETOOTH_SCAN NEARBY_WIFI_DEVICES; do pm grant \$P android.permission.\$perm >/dev/null 2>&1; done
    appops write-settings >/dev/null 2>&1; true" >/dev/null 2>&1 || true
}

plugin_install() {
  local apk=$1
  [ -f "$apk" ] || die "APK not found: $apk"
  step "Installing plugin $(basename "$apk")"
  "$ADB" -s "$ADB_ENDPOINT" install -r -g "$apk" >/dev/null || die "adb install failed for $apk"
  ok "Installed; if ATAK does not offer to load it, open Plugin Manager inside ATAK"
}

datapackage_install() {
  local zip=$1 name
  [ -f "$zip" ] || die "Not found: $zip"
  name=$(basename "$zip")
  step "Importing data package $name"
  adb_ push "$zip" "/sdcard/Download/$name" >/dev/null || die "adb push failed"
  adb_sh am start -a android.intent.action.VIEW -d "file:///sdcard/Download/$name" -t application/zip -p "$ATAK_PACKAGE" >/dev/null 2>&1 || true
  ok "Pushed to Download/$name; if ATAK did not import it, use Import Manager > Local SD"
}

# Enrolling from a TAK Portal QR code. The window has no camera, so ATAK cannot scan one;
# the Mac reads the picture instead and hands ATAK the tak:// link inside it, as tapping
# "Open" after a scan does (the same BROWSABLE VIEW intent portal's "Open in app" fires,
# DECISIONS 2026-09-26). Chrome will not open a tak:// link typed in its address bar.
qr_decode() {
  [ "$HOST_OS" = macos ] || die "Reading a QR picture needs macOS; give the tak:// link itself"
  osascript -l JavaScript "$TAKWERX_APP/lib/qr-decode.js" "$1" 2>/dev/null
}

# A single quote would end the quoting on Android's shell; no tak:// link carries one.
tak_link_open() {
  local url=$1
  case $url in tak://*) ;; *) die "Not a tak:// link: $url" ;; esac
  case $url in *"'"*) die "The link has a quote in it; not sending it" ;; esac
  adb_sh "am start -a android.intent.action.VIEW -d '$url' -p $ATAK_PACKAGE" >/dev/null 2>&1 \
    || die "Android did not take the link"
}

enroll() {
  local arg=$1 url
  if [ -f "$arg" ]; then
    url=$(qr_decode "$arg" | grep -m1 '^tak://' || true)
    [ -n "$url" ] || die "No tak:// QR code found in $arg"
  else
    url=$arg
  fi
  # Confirmed, not just sent: a link that ATAK refuses must fail the command,
  # not print a cheerful "Sent to ATAK" and leave an error dialog on the screen.
  tak_link_confirm "$url" enroll
}

display_apply() {
  local preset=$1 w='' h='' dpi=''
  read -r w h dpi <<<"$(display_geometry "$preset" || true)"
  [ -n "$w" ] || die "Unknown preset '$preset' (ultra, tablet, desktop, phone, or WIDTHxHEIGHT@DPI)"
  adb_sh wm size "${w}x${h}" >/dev/null || die "wm size failed"
  adb_sh wm density "$dpi" >/dev/null || die "wm density failed"
  config_set DISPLAY_PRESET "$preset"
  ok "Display $preset: ${w}x${h} at ${dpi} dpi, $((w*160/dpi))x$((h*160/dpi)) dp of layout room"
}

# The window. Mouse stays a normal desktop pointer with hover forwarded; right-click goes to
# Android as a secondary button; shift+right/middle/4th/5th map to back/home/switch/notifications.
# The keyboard is a real HID keyboard so ATAK sees hardware shortcuts.
window_open() {
  local bin="$SCRCPY_BIN"
  if [ "$HOST_OS" = macos ] && [ -x "${APP_DIR:-/nonexistent}/Contents/MacOS/scrcpy" ]; then bin="$APP_DIR/Contents/MacOS/scrcpy"; fi
  # uhid presents the Mac keyboard as a hardware keyboard, which is best at the machine. Over a
  # remote desktop (AnyDesk, Screen Sharing) keystrokes arrive as injected events without
  # scancodes and uhid forwards nothing; sdk injects text through adb and works everywhere.
  local keyboard kbflags
  keyboard=$(config_get KEYBOARD_MODE auto)
  if [ "$keyboard" = auto ]; then if uhid_usable; then keyboard=uhid; else keyboard=sdk; fi; fi
  kbflags=(--keyboard="$keyboard")
  [ "$keyboard" = sdk ] && kbflags+=(--prefer-text)
  step "Opening the ATAK window (keyboard: $keyboard)"
  # scrcpy exits 2 when adb drops the device. If that happens, reconnect and reopen once.
  local attempt rc started
  for attempt in 1 2; do
    started=$(date +%s)
    SCRCPY_SERVER_PATH="$SCRCPY_DIR/scrcpy-server" SCRCPY_ICON_PATH="$SCRCPY_DIR/scrcpy.png" ADB="$ADB" \
      "$bin" -s "$ADB_ENDPOINT" --window-title=ATAK \
        --mouse=sdk --mouse-bind=++++:bhsn "${kbflags[@]}" \
        --no-audio --max-fps="$(config_get MAX_FPS 60)" --video-bit-rate=8M "$@" && rc=0 || rc=$?
    if [ "$rc" != 2 ] || [ "$attempt" = 2 ]; then return "$rc"; fi
    # A deliberate `takwerx down` stops the VM; do not fight it. Anything else, bring it back.
    # The VM is still running for a while during a stop, hence the marker as well.
    [ -f "$TAKWERX_STATE/stopping" ] && return "$rc"
    vm_running || return "$rc"
    warn "The window lost its connection to Android; reconnecting"
    android_up || return "$rc"
    if atak_installed && ! atak_running; then atak_launch; fi
  done
}

# ---- position ----------------------------------------------------------------------------
# There is no GPS in the container, and ATAK 5.8 will not trust a mock provider. It does trust
# NMEA on UDP 4349, the input a Bluetooth or USB GPS uses, so a service in the VM streams GGA
# and RMC sentences for /etc/takwerx/location into the container once a second.
LOCATION_FILE=/etc/takwerx/location
location_set() {
  local lat=$1 lon=$2 acc=$3 source=$4
  config_set LOCATION "$lat,$lon"; config_set LOCATION_ACCURACY "$acc"; config_set LOCATION_SOURCE "$source"
  if [ "$(runtime)" = emulator ]; then
    if android_online; then emu_location_apply; fi
  else
    vm_run "mkdir -p /etc/takwerx && printf '%s %s %s\n' '$lat' '$lon' '$acc' >$LOCATION_FILE" || die "Could not store the position in the VM"
  fi
  ok "Position $lat, $lon (about $acc m, from $source). ATAK shows it as a GPS fix within a few seconds"
}
# The Mac's own Wi-Fi position, refreshed on every launch, because a laptop moves and a
# rough public-IP fix is 5 km wrong. Run from the app bundle this is also what raises
# macOS's "ATAK would like to use your location" prompt: Location Services is granted per
# responsible process, and the bundle is the one a user can actually grant -- which is why
# this lives on the launch path and not behind a terminal command.
#
# A position the user typed in by hand is never overwritten. A denial is silent and costs
# nothing: maclocation returns immediately with kCLErrorDenied, and whatever position is
# already set stays. Only a rough or previously-Mac-derived fix is upgraded.
location_refresh() {
  local src pos lat lon acc
  src=$(config_get LOCATION_SOURCE)
  case "$src" in you) return 0 ;; esac
  pos=$(mac_location) || return 0
  IFS=, read -r lat lon acc <<<"$pos"
  [[ $lat =~ ^-?[0-9]+(\.[0-9]+)?$ && $lon =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || return 0
  location_set "$lat" "$lon" "${acc:-50}" "$HOST_THIS"
}

location_off() {
  [ "$(runtime)" = emulator ] || vm_run "rm -f $LOCATION_FILE" >/dev/null 2>&1 || true
  config_unset LOCATION; config_unset LOCATION_ACCURACY; config_unset LOCATION_SOURCE
  ok "Position feed off; ATAK reports no GPS again shortly"
}
# Rough position from the public IP, a few kilometres at best; honest accuracy is reported.
ip_location() {
  local json
  json=$(curl -fsSL --max-time 10 https://ipinfo.io/json 2>/dev/null) || return 1
  printf '%s' "$json" | sed -nE 's/.*"loc": *"([-0-9.]+),([-0-9.]+)".*/\1,\2,5000/p' | head -n1 | grep .
}

# Moved out of the takwerx CLI 2026-12-07: tools/provision.sh runs in its own bash
# process and could not see them. Defined here, both the CLI and tools/*.sh get them.
require_installed() {
  if [ "$(runtime)" = emulator ]; then emu_installed || die "Not installed yet. Run: takwerx init"; return 0; fi
  [ -x "$LIMACTL" ] || die "Not installed yet. Run: takwerx init"
  vm_exists || die "No VM yet. Run: takwerx init"
}

# Bring Android up without opening the window; used by up, apk, plugin, market.
android_up() {
  if [ "$(runtime)" = emulator ]; then emu_up; return 0; fi
  require_installed
  vm_start
  container_start
  if ! android_online || ! android_booted; then
    step "Waiting for Android to boot"
    android_wait 300 || die "Android did not come up within 5 minutes. Try: takwerx logs --container"
  fi
  ok "Android is up"
  android_provision
}

# --- First-run automation (emulator only) ------------------------------------
#
# ATAK's first run is two human gates: its own EULA dialog, and Android's
# runtime permission prompts. On a throwaway emulator there is nobody to tap
# them, so --accept-eula answers both from the host.
#
# This agrees to a software licence on the operator's behalf, so it is
# deliberately awkward to reach: explicit flag only, and it refuses outright on
# anything that is not an emulator. Do not wire it into the default path.

# Write one key into ATAK's default SharedPreferences. Same approach seed.sh
# uses - stop the app, edit the XML off-device with a real parser, push it back
# with the original ownership - because Android rewrites the whole file on exit
# and will clobber any edit made while it is running.
atak_pref_put() {
  local kind=$1 key=$2 value=$3 prefs uid gid tmp
  prefs="/data/data/$ATAK_PACKAGE/shared_prefs/${ATAK_PACKAGE}_preferences.xml"
  uid=$(adb_sh "stat -c %u /data/data/$ATAK_PACKAGE" 2>/dev/null | tr -d '[:space:]')
  gid=$(adb_sh "stat -c %g /data/data/$ATAK_PACKAGE" 2>/dev/null | tr -d '[:space:]')
  [ -n "$uid" ] || die "cannot stat the $ATAK_PACKAGE data dir - is adb root available?"

  tmp=$(mktemp -d) || die "mktemp failed"
  adb_sh "cat $prefs" > "$tmp/p.xml" 2>/dev/null || true
  [ -s "$tmp/p.xml" ] \
    || printf '%s\n' '<?xml version="1.0" encoding="utf-8" standalone="yes" ?>' '<map />' > "$tmp/p.xml"

  python3 - "$tmp/p.xml" "$kind" "$key" "$value" <<'PY'
import sys, xml.etree.ElementTree as ET
path, kind, key, value = sys.argv[1:5]
tag = {"bool": "boolean", "int": "int", "string": "string"}[kind]
tree = ET.parse(path); root = tree.getroot()
for e in list(root):
    if e.get("name") == key and e.tag != tag:
        root.remove(e)          # stale wrong type -> ClassCastException in ATAK
e = next((x for x in root if x.get("name") == key and x.tag == tag), None)
if e is None:
    e = ET.SubElement(root, tag); e.set("name", key)
if tag == "string":
    e.text = value
else:
    e.set("value", value)
ET.indent(tree, space="    ")
tree.write(path, encoding="utf-8", xml_declaration=True)
PY
  # Without this the helper can die (bad kind, unparseable XML) and the unmodified file is
  # pushed back as if the write had worked - a silent no-op that reads as success.
  [ $? -eq 0 ] || { rm -rf "$tmp"; die "editing the prefs file failed for key $key"; }

  adb_ push "$tmp/p.xml" /data/local/tmp/atakpref_one.xml >/dev/null 2>&1 \
    || { rm -rf "$tmp"; die "adb push of the prefs file failed"; }
  rm -rf "$tmp"
  # shared_prefs/ does not exist until the app has run once and written a preference, so on a
  # freshly installed ATAK the copy below lands in a directory that is not there yet. Android
  # creates it 771 owned by the app, so match that; mkdir -p is a no-op once it exists.
  local dir=${prefs%/*} err
  err=$(adb_sh "mkdir -p $dir && chown $uid:$gid $dir && chmod 771 $dir && cp /data/local/tmp/atakpref_one.xml $prefs && chown $uid:$gid $prefs && chmod 660 $prefs && rm -f /data/local/tmp/atakpref_one.xml" 2>&1) \
    || die "writing the prefs file back on the device failed: ${err:-no error output}"
}

# pm only grants runtime ("dangerous") permissions and errors on the rest, so a
# per-permission failure is expected here and never fatal.
atak_grant_permissions() {
  local perms p granted=0
  perms=$(adb_sh "dumpsys package $ATAK_PACKAGE" 2>/dev/null \
    | sed -n '/requested permissions:/,/^  [a-zA-Z]* permissions:/p' \
    | grep -oE '[a-zA-Z.]*permission\.[A-Z_]+' | sort -u)
  if [ -z "$perms" ]; then
    warn "could not read the requested-permission list for $ATAK_PACKAGE"
    return 0
  fi
  for p in $perms; do
    adb_sh "pm grant $ATAK_PACKAGE $p" >/dev/null 2>&1 && granted=$((granted + 1))
  done
  ok "pre-granted $granted runtime permission(s) to $ATAK_PACKAGE"
}

atak_accept_eula() {
  [ "$(runtime)" = emulator ] \
    || die "--accept-eula is emulator-only. Accept the licence on the device itself."

  atak_grant_permissions

  # The prefs file does not exist until ATAK has run once: start it, let it
  # build its data dir, stop it, write the flag, let the caller start it again.
  step "accepting the ATAK EULA on your behalf (emulator)"
  atak_launch
  local i
  for i in $(seq 1 60); do
    adb_sh "test -d /data/data/$ATAK_PACKAGE/shared_prefs" >/dev/null 2>&1 && break
    [ "$i" -lt 60 ] || die "ATAK never created its data directory"
    sleep 1
  done
  sleep 2
  atak_quit
  sleep 3
  atak_pref_put bool AgreedToEULA true
  ok "EULA accepted (AgreedToEULA=true), permission prompts pre-granted"
}

# --- Proving a tak:// link actually landed -----------------------------------
#
# tak_link_open is fire-and-forget: it reports success the moment Android
# accepts the intent, which Android does even when ATAK then puts up a dialog
# nobody answers, or rejects the credentials outright. On 2026-12-07 a stale
# enrolment token produced a clean-looking provision run for exactly that
# reason - the link "sent", a "Registration failed / Invalid credentials"
# dialog sat on screen unread, and the script carried on reporting success.
#
# So: fire the link, wait for ATAK's dialog, answer it, then check something
# actually changed on the device. Anything less is a guess.

# uiautomator will not write the hierarchy to stdout dependably across API
# levels, so go via a file and cat it back.
# uiautomator waits for the UI to go idle before it will dump, and ATAK's map
# never does - the self marker blinks, the GPS readout ticks - so an unbounded
# dump blocks forever on the very screen we most want to inspect. On 2026-12-07
# this wedged provision.sh for minutes with no output at all, mid-poll.
#
# timeout is toybox's, running on the device, so it survives even if the dump
# hangs below adb. Do not reach for macOS timeout here: it is not installed.
# A timed-out dump is "unknown", not "nothing on screen"; return 1 and let the
# caller decide, rather than handing back an empty string that reads as idle.
ui_dump() {
  adb_sh "timeout ${UI_DUMP_TIMEOUT_S:-12} uiautomator dump /data/local/tmp/ui.xml" >/dev/null 2>&1 || return 1
  adb_sh "cat /data/local/tmp/ui.xml" 2>/dev/null
}

# Every text="..." in a dump, one per line. The hierarchy arrives as a single
# line, so this has to be a global match rather than a per-line one.
ui_texts() { grep -oE 'text="[^"]+"' | sed 's/^text="//; s/"$//'; }

# Centre of the first node matching $1, as "X Y", read from the dump file $2.
#
# Takes a FILE, not stdin: "python3 - ARG <<'PY'" hands the heredoc to the
# interpreter as the program, so sys.stdin is already exhausted by the time the
# program runs and sys.stdin.read() returns "". That silently parsed an empty
# document and reported "no Yes button" against a dialog that had one (2026-12-07).
ui_node_center() {
  python3 - "$1" "$2" <<'PY'
import re, sys
want = sys.argv[1]
with open(sys.argv[2], encoding='utf-8', errors='replace') as fh:
    xml = fh.read()
for node in re.findall(r'<node[^>]*>', xml):
    if want not in node:
        continue
    b = re.search(r'bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', node)
    if not b:
        continue
    x1, y1, x2, y2 = map(int, b.groups())
    print((x1 + x2) // 2, (y1 + y2) // 2)
    sys.exit(0)
sys.exit(1)
PY
}

ui_wait_for() {
  local needle=$1 secs=${2:-45} i dump
  for i in $(seq 1 "$secs"); do
    dump=$(ui_dump || true)
    case $dump in *"$needle"*) printf '%s' "$dump"; return 0 ;; esac
    sleep 1
  done
  return 1
}

#   tak_link_confirm URL prefs   - the preferences file must change
#   tak_link_confirm URL enroll  - ATAK must reach the server named in the link
tak_link_confirm() {
  local url=$1 kind=${2:-prefs} prefs xy dump dumpf pf host i seen=''
  prefs="/data/data/$ATAK_PACKAGE/shared_prefs/${ATAK_PACKAGE}_preferences.xml"

  if [ -n "${TAKWERX_NO_UI_CONFIRM:-}" ]; then
    warn "TAKWERX_NO_UI_CONFIRM set: firing the link blind, nothing will be verified"
    tak_link_open "$url"
    return 0
  fi
  ui_dump >/dev/null 2>&1 \
    || die "uiautomator is unavailable, so a link cannot be confirmed. Set TAKWERX_NO_UI_CONFIRM=1 to fire it blind and check ATAK yourself."

  adb_sh "logcat -c" >/dev/null 2>&1 || true
  tak_link_open "$url"

  # ATAK asks before applying anything that arrives over a link. The enrolment
  # and preference prompts are worded differently, so match the shared opening.
  dump=$(ui_wait_for 'Would you like to' "${LINK_DIALOG_WAIT_S:-45}") \
    || die "ATAK never asked about the link, so nothing was applied. Is ATAK in the foreground?"

  dumpf=$(mktemp) || die "mktemp failed"
  printf '%s' "$dump" > "$dumpf"
  xy=$(ui_node_center 'resource-id="android:id/button1"' "$dumpf" 2>/dev/null) \
    || xy=$(ui_node_center 'text="Yes"' "$dumpf" 2>/dev/null) \
    || { rm -f "$dumpf"; die "ATAK asked, but there is no Yes button in the dialog to tap"; }
  rm -f "$dumpf"
  adb_sh "input tap $xy" >/dev/null 2>&1 || die "could not tap Yes"

  case $kind in
    prefs)
      pf=$(mktemp) || die "mktemp failed"
      for i in $(seq 1 20); do
        adb_sh "cat $prefs" > "$pf" 2>/dev/null
        if tak_prefs_link_verify "$url" "$pf" >/dev/null 2>&1; then seen=1; break; fi
        sleep 1
      done
      tak_prefs_link_verify "$url" "$pf" | sed 's/^/    /' || true
      rm -f "$pf"
      [ -n "$seen" ] || die "Yes was tapped but the link's keys are not set on the device."
      ok "preference link applied, and every key in it is set on the device"
      ;;
    enroll)
      host=$(printf '%s' "$url" | sed -n 's/.*[?&]host=\([^&]*\).*/\1/p')
      [ -n "$host" ] || die "no host= in the enrolment link"
      # Proof is the CoT stream opening. Do NOT check cot_streams.xml: it still
      # reads <map /> on a device that is enrolled and pinging (2026-12-07).
      # Do not just grep logcat for the hostname either - a rejection names it too.
      for i in $(seq 1 "${ENROLL_WAIT_S:-60}"); do
        # -t bounds the read: a bare "logcat -d" dumps the entire ring buffer,
        # and doing that 60 times over made this loop crawl (2026-12-07).
        adb_sh "logcat -d -t 400" 2>/dev/null | grep -q "ssl:$host" && { seen=1; break; }
        case "$(ui_dump 2>/dev/null | ui_texts | tr '\n' '|')" in
          *"Registration failed"*|*"Invalid credentials"*|*"Enrollment failed"*)
            die "TAK Server rejected the enrolment. The token has most likely expired." ;;
        esac
        sleep 1
      done
      [ -n "$seen" ] || die "Yes was tapped but ATAK never opened a stream to $host"
      ok "enrolled: ATAK has a stream open to $host"
      ;;
    *) die "tak_link_confirm: unknown kind '$kind'" ;;
  esac
}
# Does the device actually hold every key a preference link carries?
#
# "The prefs file changed" is NOT a usable success test: re-applying a link that
# is already in effect legitimately changes nothing, which failed a link that had
# in fact applied perfectly (2026-12-07). Check the values themselves instead.
# Values are compared but never printed - these links carry API keys.
tak_prefs_link_verify() {
  python3 - "$1" "$2" <<'PY'
import sys, urllib.parse as up, xml.etree.ElementTree as ET
url, path = sys.argv[1], sys.argv[2]
q = up.parse_qs(up.urlparse(url).query)
want, i = {}, 1
while "key%d" % i in q:
    want[q["key%d" % i][0]] = q.get("value%d" % i, [""])[0]
    i += 1
if not want:
    print("the link carries no key/value pairs"); sys.exit(2)
have = {}
for e in ET.parse(path).getroot():
    have[e.get("name")] = e.text if e.tag == "string" else e.get("value")
missing = [k for k, v in want.items() if have.get(k) != v]
print("%d/%d keys from the link are set on the device" % (len(want) - len(missing), len(want)))
for k in missing:
    print("  not applied: %s" % k)
sys.exit(1 if missing else 0)
PY
}
# ATAK's clean-install device-setup wizard.
#
# It sits in front of everything, so a tak:// link fired while it is up never
# produces its dialog: on 2026-12-07 the enrolment link was accepted and logged
# as "uri processing", and then went nowhere, because this wizard owned the
# screen. Getting past the EULA is NOT the same as being past first run.
# ATAK's first run is not one dialog, it is a chain of them, and every one blocks
# the next step. The EULA in particular gates plugin loading entirely: on
# 2026-12-07 shouldLoad- was written correctly and atak_plugin_load_verify still
# timed out at 60s, because ATAK loads nothing until the licence is accepted.
#
# Each row is   <marker the dump must contain> | <node to tap> | <checkbox to tick first>
# Buttons are resolved by TEXT, never by position - the wizard's layout moves
# between ATAK versions and screen sizes, a hard-coded coordinate does not.
# Ticking "Do not show this hint again" first makes the pass idempotent: the
# hint sets its own pref (atak.hint.*=false) and never returns.
#
# "Let app always run in background?" is Android's, not ATAK's, but it lands in
# the middle of the same chain, so it belongs in the same table.
ATAK_FIRST_RUN_DIALOGS='EULA Acceptance|text="I agree."|
TAK Device Setup|text="Done"|
Disabling Battery Optimization|text="OK"|Do not show this hint again
Let app always run in background?|text="Allow"|
Load Plugins?|text="Load Plugins"|'

# Walk the chain until the screen stops changing. Returns 0 even when nothing is
# showing - a device that has run before goes straight to the map.
atak_dismiss_first_run() {
  local waited=${WIZARD_WAIT_S:-30} i dump f row marker button check xy handled total=0

  # Nothing may be up yet; ATAK takes a while to draw its first dialog.
  for i in $(seq 1 "$waited"); do
    dump=$(ui_dump || true)
    case $dump in
      *"EULA Acceptance"*|*"TAK Device Setup"*|*"Disabling Battery Optimization"*|\
      *"always run in background"*|*"Load Plugins?"*) break ;;
    esac
    [ "$i" -lt "$waited" ] || { ok "no first-run dialogs on screen"; return 0; }
    sleep 1
  done

  # 12 passes is well clear of the 5 dialogs above and still terminates if ATAK
  # ever loops a dialog back onto itself.
  for i in $(seq 1 12); do
    dump=$(ui_dump || true)
    [ -n "$dump" ] || break
    f=$(mktemp) || die "mktemp failed"
    printf '%s' "$dump" > "$f"
    handled=''
    while IFS='|' read -r marker button check; do
      [ -n "$marker" ] || continue
      case $dump in *"$marker"*) ;; *) continue ;; esac
      if [ -n "$check" ] && case $dump in *"$check"*) true ;; *) false ;; esac; then
        if xy=$(ui_node_center "$check" "$f" 2>/dev/null); then
          adb_sh "input tap $xy" >/dev/null 2>&1
          sleep 1
        fi
      fi
      if xy=$(ui_node_center "$button" "$f" 2>/dev/null); then
        adb_sh "input tap $xy" >/dev/null 2>&1
        ok "answered \"$marker\""
        handled=1
        total=$((total + 1))
        break
      fi
      warn "\"$marker\" is on screen but its button ($button) could not be located"
    done <<EOF
$ATAK_FIRST_RUN_DIALOGS
EOF
    rm -f "$f"
    [ -n "$handled" ] || break
    sleep 3
  done

  dump=$(ui_dump || true)
  case $dump in
    *"EULA Acceptance"*|*"TAK Device Setup"*)
      warn "ATAK is still sitting on a first-run dialog after $total answered" ;;
    *)
      ok "ATAK's first-run dialogs are cleared ($total answered)" ;;
  esac
}

# Kept as the old name so existing callers and muscle memory still work.
atak_dismiss_setup_wizard() { atak_dismiss_first_run "$@"; }

# ATAK registers a sideloaded plugin the moment its APK is installed, but it does not load
# it. AtakPluginRegistry logs "!should load, skipping <pkg>" and SideloadedPluginProvider
# reports "Loaded 0 plugins" until the user accepts ATAK's load prompt, so a plugin that
# \`pm list packages\` shows as installed can still be completely inert inside ATAK - and a
# Market that never loaded has no UI and can install nothing.
#
# That acceptance persists as one boolean in ATAK's own prefs, so provisioning can make the
# decision without driving any dialog (emulator-5574, 2026-12-07: shouldLoad false ->
# "Loaded 0 plugins"; set true and restart -> "Loaded 1 plugins").
atak_plugin_enable() {
  local pkg=$1 prefs
  prefs="/data/data/$ATAK_PACKAGE/shared_prefs/${ATAK_PACKAGE}_preferences.xml"
  adb_sh "pm list packages" 2>/dev/null | tr -d '\r' | grep -qx "package:$pkg" \
    || { warn "$pkg is not installed on the device, so ATAK has nothing to load"; return 1; }
  # The prefs file is rewritten wholesale, so ATAK must not be holding it open.
  adb_sh "am force-stop $ATAK_PACKAGE" >/dev/null 2>&1
  sleep 2
  atak_pref_put bool "shouldLoad-$pkg" true
  adb_sh "cat $prefs" 2>/dev/null | tr -d '\r' \
    | grep -q "name=\"shouldLoad-$pkg\" value=\"true\"" \
    || { warn "shouldLoad-$pkg did not stick in ATAK's prefs"; return 1; }
}

# Restart ATAK and prove the plugin actually loaded. "installed" is not "loaded": the only
# honest evidence is that the registry stopped skipping this package and the provider counted
# at least one plugin. Returns 1 rather than reporting a load it did not see.
atak_plugin_load_verify() {
  local pkg=$1 i lc skipped loaded
  adb_sh "logcat -c" >/dev/null 2>&1
  adb_sh "monkey -p $ATAK_PACKAGE -c android.intent.category.LAUNCHER 1" >/dev/null 2>&1
  # Keep the dump small: a bare "logcat -d" (or a huge -t) pulls the whole ring buffer on
  # every iteration and the loop crawls.
  for i in $(seq 1 30); do
    lc=$(adb_sh "logcat -d -t 600" 2>/dev/null | tr -d '\r')
    skipped=$(printf '%s\n' "$lc" | grep -c "!should load, skipping.*$pkg" || true)
    loaded=$(printf '%s\n' "$lc" | grep -oE "SideloadedPluginProvider: Loaded [0-9]+ plugins" | tail -1 | grep -oE '[0-9]+' || true)
    if [ "${skipped:-0}" -gt 0 ]; then
      warn "ATAK is still skipping $pkg (shouldLoad did not take effect)"
      return 1
    fi
    if [ -n "${loaded:-}" ] && [ "$loaded" -ge 1 ]; then
      ok "$pkg is loaded into ATAK ($loaded plugin(s) active)"
      return 0
    fi
    sleep 2
  done
  warn "ATAK did not report loading $pkg within 60s"
  return 1
}

# ATAK treats "am force-stop" as an unclean exit, so the NEXT launch puts up
#   "Load Plugins?" / "ATAK exited uncleanly. This could be because one of the plugins
#    malfunctioned. Do you want to load the plugins anyway?"
# and loads nothing at all until it is answered. Provisioning has to stop ATAK to rewrite
# its prefs, so this dialog is self-inflicted and shows up on every restart we cause.
#
# button1 "Load Plugins" is the only safe answer. button2 is "Disable Automatic Plugin
# Loading", which would stop the device loading plugins permanently, and button3 only skips
# once - so never tap by position, always resolve the node by its text.
atak_confirm_load_plugins() {
  local f xy
  f=$(mktemp)
  ui_dump > "$f" 2>/dev/null || { rm -f "$f"; return 1; }
  grep -q 'text="Load Plugins?"' "$f" || { rm -f "$f"; return 1; }
  if ! xy=$(ui_node_center 'text="Load Plugins"' "$f"); then
    rm -f "$f"
    warn "ATAK is asking \"Load Plugins?\" but the Load Plugins button could not be located"
    return 1
  fi
  rm -f "$f"
  adb_sh "input tap $xy" >/dev/null 2>&1
  ok "answered ATAK's \"Load Plugins?\" prompt after the forced restart"
}
