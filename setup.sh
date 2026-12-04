#!/usr/bin/env bash
# Apply the DGX Spark inference-node baseline. Idempotent. Needs root.
#
#   ./setup.sh --dry-run    print what would change, change nothing
#   sudo ./setup.sh         apply
#   sudo WITH_EARLYOOM=1 EARLYOOM_PREFER='sglang' ./setup.sh
#                         also configure earlyoom (opt-in, see README)
#
# Reversible with ./teardown.sh
set -uo pipefail

DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

# Optional, OFF BY DEFAULT. OOM policy kills processes and the right victim
# depends entirely on what you run, so it is not part of the baseline.
#
# EARLYOOM_PREFER is a full ERE passed straight to --prefer.
#
# The default covers the engines this baseline was written against -- vLLM,
# llama.cpp and Ollama -- as their process names ACTUALLY appear in `ps`. comm is
# truncated at 15 chars, so 'VLLM::EngineCore' shows up as 'VLLM::EngineCor'; a
# pattern anchored on the long form silently matches nothing.
#
# There is no universally correct value: it depends on what actually serves on
# the node. Pick by OBSERVING the process name, never by naming the project or
# image you launched -- those routinely differ from argv0 inside the container:
#     docker exec <container> ps -eo comm,rss --sort=-rss | head
# Examples seen in practice: '^tensorfold', '^VLLM|^vllm', '^llama-server',
# '^ollama'. An unmatched pattern silently degrades earlyoom to kill-the-largest,
# which is why this script verifies the pattern against live processes below.
WITH_EARLYOOM="${WITH_EARLYOOM:-0}"
EARLYOOM_PREFER="${EARLYOOM_PREFER:-}"
# The baseline disables swap by default (pinned GPU memory + swap = fatal thrash
# on a 121 GiB unified pool). Set WITH_SWAP=1 to re-enable swap as a swap file.
# Useful for CPU-heavy workloads that don't pin large GPU buffers.
WITH_SWAP="${WITH_SWAP:-0}"
SWAP_FILE="${SWAP_FILE:-/swapfile}"
SWAP_SIZE="${SWAP_SIZE:-16G}"
# earlyoom's -M is "<SIGTERM KiB>,<SIGKILL KiB>" of MemAvailable. The shipped
# default (1 GiB / 512 MiB) assumes the engine leaves ~2 GiB of headroom. When it
# does not, a single long prompt can drop the node under 1 GiB and take the
# engine down mid-request. Measured on a 2x DGX Spark pair serving a 1M-context
# MoE: the engine idled at ~3 GiB MemAvailable, a 197k-token prompt arriving
# alongside a live stream reached 1.01 GiB, and earlyoom fired. 1.5 GiB / 1 GiB
# leaves room for one more concurrent prefill transient. Raise it further if the
# engine's own floor (a TF_DS_MEM_FLOOR_GIB-style knob) sits above the trigger.
EARLYOOM_TERM_KIB="${EARLYOOM_TERM_KIB:-1572864}"    # 1.5 GiB
EARLYOOM_KILL_KIB="${EARLYOOM_KILL_KIB:-1048576}"    # 1.0 GiB

log()  { printf '%s\n' "$*"; }
run()  { if [ "$DRY" = 1 ]; then printf '  [dry] %s\n' "$*"; else "$@"; fi; }

if [ "$(id -u)" != 0 ] && [ "$DRY" = 0 ]; then
  echo "must run as root (or use --dry-run)" >&2; exit 1
fi

# ---------------------------------------------------------------------------
# Units disabled: not needed on a headless inference node.
# `disable` only — these can come back via an apt postinst, so the ones that
# demonstrably do are also in MASKED below.
# ---------------------------------------------------------------------------
DISABLED=(
  # --- vendor out-of-box / dashboards / telemetry -------------------------
  dgx-oobe.service
  dgx-oobe-admin.service
  dgx-oobe-hostname.service
  dgx-oobe-hotspot.service
  dgx-oobe-hotspot-watchdog.service
  dgx-oobe-ubuntu-pro-activate.service
  setup-oem-config-override.service
  dgx-dashboard.service
  dgx-dashboard-admin.service
  nvidia-dgx-telemetry.service
  nvidia-dgx-sol.service
  nvidia-remove-gnome-software-once.service
  nvidia-spark-remove-once.service
  nvidia-spark-run-apt-upgrade-once.service
  nvidia-desktop-default-snaps.service
  ubuntu-advantage.service
  pollinate.service

  # --- cloud provisioning (this is not a cloud instance) ------------------
  cloud-init.service
  cloud-init-local.service
  cloud-config.service
  cloud-final.service

  # --- VM / hypervisor guest tooling --------------------------------------
  open-vm-tools.service
  vgauth.service

  # --- printing ------------------------------------------------------------
  cups.service
  cups-browsed.service

  # --- radio / cellular / serial console ----------------------------------
  bluetooth.service
  ModemManager.service
  brltty.service
  speech-dispatcherd.service

  # --- file sharing --------------------------------------------------------
  smbd.service
  nmbd.service
  samba-ad-dc.service
  rpcbind.service
  quotarpc.service
  quota.service

  # --- VPN / tunnel daemons (started on demand instead) --------------------
  openvpn.service
  'openvpn-client@.service'
  'openvpn-server@.service'
  'openvpn@.service'

  # --- storage we do not use ----------------------------------------------
  open-iscsi.service
  iscsid.service
  multipathd.service
  lvm2-monitor.service
  nvmf-autoconnect.service
  nvmefc-boot-connections.service
  srp_daemon.service
  'srp_daemon_port@.service'

  # --- IPMI / watchdog sidecars (keep ipmitool usable, drop the daemons) --
  ipmievd.service

  # --- crash reporting / debug --------------------------------------------
  apport.service
  kdump-tools.service
  debug-shell.service

  # --- desktop / session plumbing -----------------------------------------
  upower.service
  rtkit-daemon.service
  udisks2.service
  switcheroo-control.service
  accounts-daemon.service
  gnome-remote-desktop.service

  # --- mDNS / discovery (not needed; also a boot-time stall source) -------
  avahi-daemon.service
  avahi-daemon.socket

  # --- networkd + wait-online (NetworkManager owns the config here) -------
  systemd-networkd.service
  systemd-network-generator.service
  systemd-networkd-wait-online.service
  'systemd-networkd-wait-online@.service'
  NetworkManager-wait-online.service

  # --- misc one-shot or unused --------------------------------------------
  nftables.service          # no host firewall policy in use; iptables/nft rules stay loaded
  rsync.service             # socket-activated on demand
  dnsmasq.service
  'dnsmasq@.service'
  wpa_supplicant.service
  'wpa_supplicant-nl80211@.service'
  'wpa_supplicant-wired@.service'
  'wpa_supplicant@.service'
  systemd-boot-check-no-failures.service
  systemd-confext.service
  systemd-sysext.service
  systemd-time-wait-sync.service
  'systemd-pcrlock-file-system.service'
  'systemd-pcrlock-firmware-code.service'
  'systemd-pcrlock-firmware-config.service'
  'systemd-pcrlock-machine-id.service'
  'systemd-pcrlock-make-policy.service'
  'systemd-pcrlock-secureboot-authority.service'
  'systemd-pcrlock-secureboot-policy.service'
  console-getty.service     # headless: no local console login
)

# ---------------------------------------------------------------------------
# Units masked: disabling alone did not stick (an apt postinst or another unit
# re-enabled them), so they are masked to `/dev/null`.
# ---------------------------------------------------------------------------
MASKED=(
  # NVIDIA System Management stack — pulls many resident processes, unused here
  nvsm.service
  nvsm-api-gateway.service
  nvsm-core.service
  nvsm-exporter.service
  nvsm-mqtt.service
  nvsm-notifier.service

  # NFS client (no NFS mounts)
  nfs-common.service

  # multipath boot path (multipathd is disabled above; this is the boot hook)
  multipath-tools-boot.service

  # desktop leftovers that survive a gdm removal
  x11-common.service
  alsa-utils.service
  saned.service
  screen-cleanup.service

  # disk encryption / RTC paths irrelevant to this platform image
  cryptdisks.service
  cryptdisks-early.service
  hwclock.service
)

# ---------------------------------------------------------------------------
log "== 1/7  disabling units =="
for u in "${DISABLED[@]}"; do
  state=$(systemctl is-enabled "$u" 2>&1 || true)
  # 'not-found' / 'bad' / 'error' mean the unit does not exist on this box
  # (image or package-version drift). Skip rather than act on nothing.
  case "$state" in not-found|bad|error|unknown) continue ;; esac
  case "$state" in
    enabled|static|generated|indirect)
      log "  disable $u ($state)"
      run systemctl disable "$u"
      ;;
  esac
done

log "== 2/7  masking units =="
for u in "${MASKED[@]}"; do
  state=$(systemctl is-enabled "$u" 2>&1 || true)
  case "$state" in not-found|bad|error|unknown) continue ;; esac
  [ "$state" = "masked" ] && continue
  log "  mask $u ($state)"
  run systemctl mask "$u"
done

log "== 3/7  headless boot target =="
cur=$(systemctl get-default)
if [ "$cur" != "multi-user.target" ]; then
  log "  get-default: $cur -> multi-user.target"
  run systemctl set-default multi-user.target
  run systemctl stop gdm sddm lightdm 2>/dev/null || true
else
  log "  already multi-user.target"
fi

log "== 4/7  swap =="
if [ "$WITH_SWAP" = "1" ]; then
  # --- WITH_SWAP=1: opt in ---
  log "  swap ON requested (WITH_SWAP=1)"
  if [ ! -f "$SWAP_FILE" ]; then
    log "  creating swap file $SWAP_FILE ($SWAP_SIZE)"
    run fallocate -l "$SWAP_SIZE" "$SWAP_FILE"
    run chmod 600 "$SWAP_FILE"
    run mkswap "$SWAP_FILE"
  fi
  # Ensure swap entry is uncommented in fstab
  if grep -qE "^#.*${SWAP_FILE}[[:space:]]swap" /etc/fstab 2>/dev/null; then
    log "  uncommenting swap entry in fstab"
    if [ "$DRY" = 0 ]; then
      sed -i "s|^#\([^#]*${SWAP_FILE}[[:space:]]swap.*\)|\1|" /etc/fstab
    fi
  elif ! grep -qE "^[^#].*${SWAP_FILE}[[:space:]]swap" /etc/fstab 2>/dev/null; then
    log "  adding swap entry to fstab"
    if [ "$DRY" = 0 ]; then
      echo "${SWAP_FILE} none swap sw 0 0" >> /etc/fstab
    fi
  fi
  run swapon -a
else
  # --- baseline: swap OFF ---
  if [ -e /swap.img ]; then
    log "  swapoff + remove /swap.img (default)"
    run swapoff -a
    run rm -f /swap.img
  elif [ -e "$SWAP_FILE" ]; then
    log "  swapoff + remove $SWAP_FILE (default)"
    run swapoff -a
    run rm -f "$SWAP_FILE"
  else
    log "  no swap file found"
  fi
  if grep -qE '^[^#].*[[:space:]]swap[[:space:]]' /etc/fstab; then
    log "  commenting out active swap entries in /etc/fstab"
    if [ "$DRY" = 0 ]; then
      cp -a /etc/fstab "/etc/fstab.bak.$(date +%s)"
      sed -i -E 's|^([^#].*[[:space:]]swap[[:space:]].*)|# \1|' /etc/fstab
    else
      echo "  [dry] sed -i -E 's|^([^#].* swap .*)|# \\1|' /etc/fstab"
    fi
  fi
fi

log "== 5/7  transparent huge pages: never =="
if [ -w /sys/kernel/mm/transparent_hugepage/enabled ]; then
  echo never > /sys/kernel/mm/transparent_hugepage/enabled
fi
if [ ! -f /etc/systemd/system/disable-thp.service ] && [ "$DRY" = 0 ]; then
  cat > /etc/systemd/system/disable-thp.service <<'EOF'
[Unit]
Description=Disable transparent huge pages for pinned inference allocations
Before=multi-user.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'echo never > /sys/kernel/mm/transparent_hugepage/enabled'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now disable-thp.service
fi
log "  THP: $(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null)"

log "== 6/7  kernel tuning: sysctls + resource limits =="
if [ ! -f /etc/sysctl.d/99-inference-node.conf ] || [ "$DRY" = 0 ]; then
  run tee /etc/sysctl.d/99-inference-node.conf >/dev/null <<'EOF'
# Inference node: large pinned allocations, no background compaction churn.
# See sysctl.md for the reasoning per value.
vm.swappiness = 10
vm.compaction_proactiveness = 0
vm.extfrag_threshold = 500
vm.min_free_kbytes = 1048576
vm.watermark_scale_factor = 25
EOF
fi
if [ "$DRY" = 0 ]; then
  sysctl --system >/dev/null 2>&1 || sysctl -p /etc/sysctl.d/99-inference-node.conf
fi
log "  compaction_proactiveness=$(cat /proc/sys/vm/compaction_proactiveness 2>/dev/null)"
log "  min_free_kbytes=$(cat /proc/sys/vm/min_free_kbytes 2>/dev/null)"

# Two DIFFERENT mechanisms, because they cover different things -- writing only
# the first is a classic silent failure.
#
#   limits.d  -> read by pam_limits, so it applies to LOGIN sessions only.
#                It does nothing for anything systemd starts.
#   drop-in   -> read by systemd, required for services (dockerd, containerd)
#                and therefore for containers doing RDMA / pinned allocations.
if [ ! -f /etc/security/limits.d/99-inference-node.conf ] || [ "$DRY" = 0 ]; then
  run tee /etc/security/limits.d/99-inference-node.conf >/dev/null <<'EOF'
# Applies to login (PAM) sessions only -- see the systemd drop-in below for
# services. RDMA queue pairs and pinned GPU buffers must be lockable.
*    soft   memlock   unlimited
*    hard   memlock   unlimited
*    soft   nofile    500000
*    hard   nofile    500000
EOF
fi

# Service-side memlock. CAREFUL WITH THE FILENAME.
#
# systemd merges drop-ins in lexicographic order and the LAST writer of a key
# wins. So a high-sorting name such as 99-*.conf LOSES to a vendor file like
# docker-override.conf ('d' > '9'), silently leaving the vendor value in place
# while your file sits there looking applied. Verified empirically on this
# platform: with docker-override.conf=111111 and 99-*.conf=222222, the
# effective value was 111111.
#
# Hence zz- : sorts after the usual vendor names (docker-override.conf, 10-*,
# 50-*, 99-*). This is verified against the live unit below -- do not trust the
# filename, trust `systemctl show`.
log "  service limits (systemd drop-in)"
for svc in docker containerd; do
  if ! systemctl list-unit-files "${svc}.service" --no-legend 2>/dev/null | grep -q .; then
    continue
  fi
  dir="/etc/systemd/system/${svc}.service.d"
  target="$dir/zz-inference-node-limits.conf"
  # migrate away from the old, ineffective name if present
  [ -f "$dir/99-inference-node-limits.conf" ] && run rm -f "$dir/99-inference-node-limits.conf"
  if [ ! -f "$target" ] || [ "$DRY" = 0 ]; then
    log "    write $target"
    if [ "$DRY" = 0 ]; then
      mkdir -p "$dir"
      cat > "$target" <<'EOF'
# zz- so this is merged LAST and wins over vendor drop-ins (last writer wins).
[Service]
LimitMEMLOCK=infinity
LimitNOFILE=524288
EOF
    else
      echo "  [dry] write $target (LimitMEMLOCK=infinity)"
    fi
  fi
done

# A drop-in is inert until systemd reloads AND the daemon restarts -- LimitMEMLOCK
# is read at process start. Warn rather than silently restart a running engine.
if [ "$DRY" = 0 ]; then
  if systemctl daemon-reload; then :; fi
  for svc in docker containerd; do
    tgt="/etc/systemd/system/${svc}.service.d/zz-inference-node-limits.conf"
    [ -f "$tgt" ] || continue
    cur=$(systemctl show "$svc.service" -p LimitMEMLOCK --value 2>/dev/null)
    if [ "$cur" != "infinity" ]; then
      log "    NOTE: $svc still reports LimitMEMLOCK=$cur."
      log "          The drop-in is written but takes effect only after"
      log "            systemctl restart $svc"
      log "          which stops running containers -- do it deliberately."
    else
      log "    $svc: LimitMEMLOCK=infinity (live)"
    fi
  done
fi

# ---------------------------------------------------------------------------
log "== 7/7  crash recovery: reset instead of wedging =="
# Two INDEPENDENT mechanisms. Writing only one of them leaves a real hole,
# because they cover different failures -- the same class of mistake as
# limits.d vs the systemd drop-in above.
#
#   panic_on_oops=1  A kernel fault (data abort, BUG, a bad dereference in an
#                    out-of-tree module) becomes a panic, then reboots after
#                    kernel.panic seconds. The stock value on several images is
#                    0, which merely kills the offending task and leaves the box
#                    to die slowly: RCU stalls, no sshd, no console, and only a
#                    power cycle brings it back. Observed on a GB10 where a
#                    vendor module took a bad pointer: the node was unreachable
#                    for 11 minutes and lost everything that was resident.
#
#   RuntimeWatchdogSec  systemd pets the SoC watchdog (/dev/watchdog0, sbsa_gwdt
#                    here) every half interval. If PID1 itself stops being
#                    scheduled -- a genuine hard lockup, where no oops is ever
#                    printed -- the hardware resets the box. panic_on_oops cannot
#                    cover that case because the panic path never runs.
#
# Neither one saves your work. Both turn "unreachable until someone drives over
# and holds the power button" into "back in ~3 minutes", which is the only thing
# that matters on a headless node.
if [ ! -f /etc/sysctl.d/60-panic.conf ] || [ "$DRY" = 0 ]; then
  run tee /etc/sysctl.d/60-panic.conf >/dev/null <<'EOF'
# Headless node: an oops must reboot the box, not leave it wedged.
# See sysctl.md, "Crash recovery", for the reasoning per value.
kernel.panic = 10
kernel.panic_on_oops = 1
# Do NOT panic on a hung task: a D-state task is normal while tens of GiB of
# weights stream in, so this only decides when to WARN. Panicking here would
# reboot a healthy node mid-load.
kernel.hung_task_panic = 0
kernel.hung_task_timeout_secs = 600
EOF
fi

# /etc/systemd/system.conf.d uses the same last-writer-wins merge as any other
# drop-in directory, so a zz- name is used deliberately: a vendor 50-*.conf must
# not be able to override the watchdog back to off.
if [ -e /dev/watchdog0 ]; then
  # Capture this BEFORE writing the new drop-in, or the migration check below
  # sees the file it just wrote and always skips.
  wd_dropin=/etc/systemd/system.conf.d/zz-inference-node-watchdog.conf
  wd_had_dropin=0; [ -f "$wd_dropin" ] && wd_had_dropin=1
  if [ "$wd_had_dropin" = 0 ] || [ "$DRY" = 0 ]; then
    log "    write $wd_dropin"
    if [ "$DRY" = 0 ]; then
      mkdir -p /etc/systemd/system.conf.d
      cat > "$wd_dropin" <<'EOF'
# Managed by dgx-spark-debloater. Pet the SoC watchdog; a locked-up box resets
# itself instead of waiting for a human. See sysctl.md, "Crash recovery".
[Manager]
RuntimeWatchdogSec=180s
EOF
    else
      echo "  [dry] write zz-inference-node-watchdog.conf (RuntimeWatchdogSec=180s)"
    fi
  fi
  # Migrate an earlier name this repo used, so two drop-ins cannot disagree.
  # Only remove it when it holds nothing but the [Manager] header and our key --
  # anything else in there belongs to someone else.
  legacy=/etc/systemd/system.conf.d/50-watchdog.conf
  if [ -f "$legacy" ] && [ "$wd_had_dropin" = 0 ]; then
    if [ "$(grep -cE '^[^#[:space:]]' "$legacy")" = "2" ] && grep -q '^RuntimeWatchdogSec' "$legacy"; then
      log "    migrate $legacy -> zz-inference-node-watchdog.conf"
      run rm -f "$legacy"
    else
      log "    NOTE: $legacy holds more than a lone RuntimeWatchdogSec; leaving it."
    fi
  fi
else
  log "  NOTE: no /dev/watchdog0 on this box -- no SoC watchdog to arm."
  log "        panic_on_oops=1 still covers oopses; a hard lockup stays manual."
fi

if [ "$DRY" = 0 ]; then
  sysctl --system >/dev/null 2>&1 || sysctl -p /etc/sysctl.d/60-panic.conf
  # RuntimeWatchdogSec is a PID1 property: daemon-reload does not re-apply it,
  # daemon-reexec does, and re-exec keeps every running service alive.
  wd_state=$(cat /sys/class/watchdog/watchdog0/state 2>/dev/null)
  if [ -e /dev/watchdog0 ] && [ "$wd_state" != "active" ]; then
    log "    watchdog not armed yet, re-executing systemd"
    systemctl daemon-reexec
    sleep 1
    wd_state=$(cat /sys/class/watchdog/watchdog0/state 2>/dev/null)
  fi
  log "  panic_on_oops=$(cat /proc/sys/kernel/panic_on_oops)  panic=$(cat /proc/sys/kernel/panic)"
  if [ -e /dev/watchdog0 ]; then
    if [ "$wd_state" = "active" ]; then
      log "  watchdog: active, timeout $(cat /sys/class/watchdog/watchdog0/timeout 2>/dev/null)s"
    else
      log "  WARNING: watchdog is '${wd_state:-missing}', expected 'active'."
      log "           Apply with: systemctl daemon-reexec   (or reboot)"
    fi
  fi
fi

# ---------------------------------------------------------------------------
# Optional, OFF BY DEFAULT.
#
# OOM policy is deliberately excluded from the baseline: it kills processes, and
# the correct victim depends on what you actually serve. Enabling it without a
# --prefer pattern makes earlyoom fall back to killing the LARGEST process, which
# is strictly worse than leaving it alone -- you lose the kernel's predictability
# and keep the surprise. So this refuses to install until you name your engine.
# ---------------------------------------------------------------------------
if [ "$WITH_EARLYOOM" = "1" ]; then
  log "== optional: earlyoom (WITH_EARLYOOM=1) =="
  if [ -z "$EARLYOOM_PREFER" ]; then
    log "  ERROR: EARLYOOM_PREFER is required. There is no safe default:"
    log "         it must name the process that actually serves on THIS node."
    log ""
    log "         Find the real name (comm truncates at 15 chars; image and"
    log "         project names are NOT reliable indicators of argv0):"
    log "           docker exec <container> ps -eo comm,rss --sort=-rss | head"
    log ""
    log "         Then re-run, e.g.:"
    log "           sudo WITH_EARLYOOM=1 EARLYOOM_PREFER='^tensorfold' ./setup.sh"
    log "           sudo WITH_EARLYOOM=1 EARLYOOM_PREFER='^VLLM|^vllm'  ./setup.sh"
    exit 1
  fi

  # A pattern that matches nothing is worse than no earlyoom at all: it looks
  # like protection and silently degrades to kill-the-largest. This is the most
  # common way the feature is misconfigured, so verify against live processes.
  # Match the way earlyoom does: against comm (comm), NOT the full cmdline.
  # `pgrep -f` anchors on argv0 of the cmdline, so a pattern like ^tensorfold
  # reports zero while the process is alive -- a false FAIL that pushed users
  # into "fixing" a correct config.
  matched=$(pgrep "$EARLYOOM_PREFER" 2>/dev/null | wc -l)
  if [ "$matched" -eq 0 ]; then
    log "  WARNING: pattern '$EARLYOOM_PREFER' matches NO running process."
    log "           earlyoom would fall back to killing the largest process."
    log ""
    log "           Check what your engine is really called (comm truncates at"
    log "           15 chars -- anchor on what ps shows, not on the cmdline):"
    log "             ps -eo comm,rss --sort=-rss | head"
    log "             ps -eo comm= | pgrep '$EARLYOOM_PREFER'"
    log ""
    log "           Override once confirmed:"
    log "             sudo WITH_EARLYOOM=1 EARLYOOM_PREFER='<regex>' ./setup.sh"
    log ""
    log "           Pass EARLYOOM_ALLOW_NO_MATCH=1 to install anyway (e.g. the"
    log "           engine is not started yet on this node)."
    [ "${EARLYOOM_ALLOW_NO_MATCH:-0}" = "1" ] || exit 1
    log "  proceeding despite no match (EARLYOOM_ALLOW_NO_MATCH=1)"
  else
    log "  pattern matches $matched running process(es) -- ok"
  fi
  if ! command -v earlyoom >/dev/null 2>&1; then
    log "  installing earlyoom"
    run apt-get install -y earlyoom
  fi
  log "  writing /etc/default/earlyoom (prefer=$EARLYOOM_PREFER)"
  if [ "$DRY" = 0 ]; then
    tee /etc/default/earlyoom >/dev/null <<EOF
# Kill the inference engine first; never the infrastructure.
# -M <term KiB>,<kill KiB>: SIGTERM at $EARLYOOM_TERM_KIB KiB, SIGKILL at $EARLYOOM_KILL_KIB KiB of MemAvailable
# -s <free>,<min>:        same for swap (inert with swap off, protective if it returns)
# --prefer:               kill processes matching this regex first
# --avoid:                never touch these, regardless of size
EARLYOOM_ARGS="-r 3600 -p -M $EARLYOOM_TERM_KIB,$EARLYOOM_KILL_KIB -s 100,100 --prefer $EARLYOOM_PREFER --avoid ^(systemd|sshd|dockerd|containerd|dbus-daemon|NetworkManager|gdm|Xorg|nvidia)"
EOF
  else
    echo "  [dry] write /etc/default/earlyoom with --prefer $EARLYOOM_PREFER"
  fi
  # NOT `enable --now`: if the unit is already enabled AND active (the normal
  # case on images that ship earlyoom), systemd sees it as satisfied and does
  # nothing -- leaving the daemon running with the OLD EnvironmentFile. The new
  # EARLYOOM_ARGS would sit on disk, applied-looking but inert. Restart instead.
  run systemctl enable earlyoom
  run systemctl restart earlyoom
  if [ "$DRY" = 0 ]; then
    live=$(ps -o args= -C earlyoom 2>/dev/null | grep -o -- "--prefer [^ ]*")
    live_m=$(ps -o args= -C earlyoom 2>/dev/null | grep -o -- "-M [^ ]*")
    if [ "$live" = "--prefer $EARLYOOM_PREFER" ] && [ "$live_m" = "-M $EARLYOOM_TERM_KIB,$EARLYOOM_KILL_KIB" ]; then
      log "  earlyoom: active, $live $live_m (matches config)"
    else
      log "  WARNING: earlyoom is running '$live $live_m' but config says"
      log "           '--prefer $EARLYOOM_PREFER -M $EARLYOOM_TERM_KIB,$EARLYOOM_KILL_KIB'"
      log "           The daemon did not pick up the new config. Check:"
      log "             systemctl status earlyoom ; cat /etc/default/earlyoom"
    fi
  else
    log "  earlyoom: (dry-run) would enable + restart"
  fi
else
  log ""
  log "skipped (optional): earlyoom OOM protection."
  log "  The kernel OOM killer scores by resident size, so on a unified-memory"
  log "  box it may take dockerd or sshd rather than the engine. Consider"
  log "  WITH_EARLYOOM=1 if you run close to full memory."
fi

log ""
log "done. Verify with:"
log "  systemctl get-default"
log "  swapon --show"
log "  cat /proc/sys/vm/compaction_proactiveness"
