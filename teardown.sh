#!/usr/bin/env bash
# Reverses the DGX Spark inference-node baseline. Removes swap files and
# returns to swap-off baseline. earlyoom, if installed, is disabled but not removed.
#
#   ./teardown.sh --dry-run
#   sudo ./teardown.sh
#
# Note: units that were MASKED come back to `static`/`disabled`, not `enabled`.
# Re-enabling them is usually wrong on an inference node; do it per unit if you
# genuinely need one (e.g. `systemctl unmask nfs-common && systemctl enable nfs-client.target`).
set -uo pipefail

DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1
if [ "$(id -u)" != 0 ] && [ "$DRY" = 0 ]; then
  echo "must run as root (or use --dry-run)" >&2; exit 1
fi
log() { printf '%s\n' "$*"; }
run() { if [ "$DRY" = 1 ]; then printf '  [dry] %s\n' "$*"; else "$@"; fi; }

source <(sed -n '/^DISABLED=(/,/^)/p;/^MASKED=(/,/^)/p' "$(dirname "$0")/setup.sh")

log "== unmasking =="
for u in "${MASKED[@]}"; do
  [ "$(systemctl is-enabled "$u" 2>&1)" = "masked" ] || continue
  log "  unmask $u"
  run systemctl unmask "$u"
done

log "== restoring desktop boot target =="
cur=$(systemctl get-default)
if [ "$cur" = "multi-user.target" ]; then
  log "  get-default -> graphical.target"
  run systemctl set-default graphical.target
fi

log "== restoring THP =="
if [ -f /etc/systemd/system/disable-thp.service ]; then
  run systemctl disable --now disable-thp.service
  run rm -f /etc/systemd/system/disable-thp.service
  run systemctl daemon-reload
fi
[ -w /sys/kernel/mm/transparent_hugepage/enabled ] && \
  run sh -c 'echo always > /sys/kernel/mm/transparent_hugepage/enabled'

log "== removing tuning drop-ins =="
for f in /etc/systemd/system/docker.service.d/zz-inference-node-limits.conf \
         /etc/systemd/system/containerd.service.d/zz-inference-node-limits.conf \
         /etc/systemd/system/docker.service.d/99-inference-node-limits.conf \
         /etc/systemd/system/containerd.service.d/99-inference-node-limits.conf; do
  if [ -f "$f" ]; then
    log "  rm $f"
    run rm -f "$f"
    # leave vendor overrides (docker-override.conf etc.) strictly alone
    d=$(dirname "$f"); rmdir "$d" 2>/dev/null || true
  fi
done
if [ "$DRY" = 0 ]; then systemctl daemon-reload; fi
log "  NOTE: restoring the previous LimitMEMLOCK needs 'systemctl restart docker'"
log "        (read at process start). Vendor override files were not modified."
for f in /etc/sysctl.d/99-inference-node.conf /etc/security/limits.d/99-inference-node.conf \
         /etc/sysctl.d/60-panic.conf /etc/systemd/system.conf.d/zz-inference-node-watchdog.conf; do
  if [ -f "$f" ]; then
    log "  rm $f"
    run rm -f "$f"
  fi
done
run sysctl --system

log "== crash recovery =="
# Removing the drop-in is not enough: RuntimeWatchdogSec is already live in PID1.
# Re-exec restores the stock 'off' without stopping any service.
if [ ! -f /etc/systemd/system.conf.d/zz-inference-node-watchdog.conf ]; then
  log "  watchdog drop-in gone; re-executing systemd to stop petting /dev/watchdog0"
  run systemctl daemon-reexec
fi
log "  NOTE: kernel.panic/panic_on_oops return to the distro default on 'sysctl --system'."
log "        That default is 0 on some images -- an oops will wedge the box again."

log "== swap =="
# Revert to baseline: remove any swap files created by setup.sh and disable.
for f in /swap.img /swapfile; do
  [ -f "$f" ] || continue
  run swapoff "$f"
  run rm -f "$f"
  log "  removed $f"
done
run swapoff -a 2>/dev/null || true
# Uncomment fstab swap entries if they were commented by setup.sh
if grep -qE '^#[[:space:]]*/swap' /etc/fstab 2>/dev/null; then
  log "  NOTE: commented swap entries in /etc/fstab — baseline disables swap."
  log "        Uncomment or use WITH_SWAP=1 ./setup.sh to re-enable."
fi

log "== optional feature: earlyoom =="
# Only touched if it was opted into. Never assume: check, then act.
if [ -f /etc/default/earlyoom ] && grep -q 'EARLYOOM_ARGS=' /etc/default/earlyoom 2>/dev/null; then
  log "  disabling earlyoom + removing /etc/default/earlyoom"
  run systemctl disable --now earlyoom 2>/dev/null
  run rm -f /etc/default/earlyoom
fi
# The package itself is left installed; remove it with `apt-get purge earlyoom`
# if you want it gone. Uninstalling is not teardown's job.

log ""
log "Disabled units are left disabled — review daemons.md and re-enable individually with"
log "'systemctl enable <unit>' only for what you actually need."