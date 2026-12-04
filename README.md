# dgx-spark-debloater — lean, resilient inference-node baseline for the DGX Spark

Baseline system configuration applied to NVIDIA DGX Spark (GB10) boxes running large-model
LLM inference.

The goal is simple: on a 121 GiB **unified** memory pool, every resident daemon and
every page of swap is memory and latency taken away from the model.
This repo records exactly what was disabled, tuned and installed — so the setup is
reproducible on a fresh box instead of being re-derived by trial and error.

The result is a Spark that stays lean **and stays reachable**: crash recovery and a
hardware watchdog bring a wedged node back without a human on site, while optional
earlyoom prevents the engine from taking the whole node down with it.
That combination is what makes it safe to run unattended, hours away.

This is a **headless inference node**, not a workstation. Nothing here is a
recommendation for a desktop.

**Node count is irrelevant.** Every setting here is per-node and applies identically to a
single Spark or a rack of them. Nothing depends on how many nodes you have or how they are
wired together — interface naming, IP addressing and fabric configuration are deliberately
out of scope, since they belong to your network rather than to this baseline.

## Contents

| File | What it covers |
|---|---|
| [`daemons.md`](daemons.md) | Every unit disabled or masked, with why |
| [`sysctl.md`](sysctl.md) | VM / network sysctls, crash recovery, and the reasoning per value |
| [`limits-and-swap.md`](limits-and-swap.md) | memlock, nofile, optional swap, THP |
| [`setup.sh`](setup.sh) | Idempotent script applying all of the above |
| [`teardown.sh`](teardown.sh) | Reverses everything in `setup.sh` |

Out of scope on purpose: monitoring and alerting, model serving, and anything
engine-specific. OOM policy is available but **opt-in and off by default** — see below.

## Why each category matters

**Daemons.** ~85 units are disabled and 16 masked. Most are vendor cruft that costs
RAM and boot time and has no role in inference: cloud-init (four units), the DGX
out-of-box-experience wizards, NVSM telemetry, dashboard, CUPS, Bluetooth, ModemManager,
Samba, OpenVPN, iSCSI/multipath, VM tools, snap helpers. Masking (rather than merely
disabling) is used for units that a package or an update would otherwise re-enable.

**vm.\* sysctls.** The engine wants large, contiguous, *pinned* allocations. Background
compaction and fragmentation are the failure mode: an allocation that succeeds slowly is
worse than one that fails fast. Hence `compaction_proactiveness=0`, a large
`min_free_kbytes` watermark kept primed, and `swappiness=10`.

**Swap off by default, but togglable.** Swapping a pinned GPU buffer is not slow, it is fatal — the driver holds
the page, the kernel thrashes around it, and the node becomes unreachable enough that
only a power cycle recovers it. So the baseline disables swap at the source rather than
managed.
If your workload is CPU-heavy and doesn't pin GPU memory, you can turn it on
with `WITH_SWAP=1`: the script will create a swap file and add it to fstab.

**memlock unlimited.** RDMA queue pairs must be pinned; without `memlock unlimited` plus
`IPC_LOCK`, registration fails deep into startup with a confusing error. Set via
`limits.d`, and `--ulimit memlock=-1` in the container.

**Crash recovery.** A headless box that oopses and wedges needs a human with physical
access unless it can save itself. `panic_on_oops=1` turns a kernel fault into a reboot,
and `RuntimeWatchdogSec` covers the harder case where PID1 itself stops running and no
oops is ever printed.
This self-healing property is what makes a rack of Sparks safe to leave running while
you're away — lean in memory, resilient in failure. See
[`sysctl.md`](sysctl.md#crash-recovery) for why these are two mechanisms and not one.

## Scope and honesty

- Applies to Ubuntu 24.04 LTS on arm64/GB10 with the NVIDIA driver stack. Values were
  chosen for a 121 GiB unified-memory single-GPU node; they are not generic tuning.
- `nvidia-system-station*`, `dgxstation-desktop`, `dgx-dashboard` and
  `nvidia-ai-workbench` are **left installed**. They are desktop bundles, not driver or
  firmware packages, and removing them drags in `apt` resolution risk near things like
  `nvidia-system-extra` (which owns `docker-ce`, `git`, `iperf`, `perftest`). Disabling
  the desktop at boot captures the memory without that risk.
- Deliberately **not** touched: the CX7 hot-plug udev handler
  (`/lib/udev/rules.d/90-mtk-hotplug.rules` → `/opt/nvidia/dgx-spark-mlnx-hotplug/`),
  `nvidia-spark-mlnx-firmware-manager`, `nvidia-container-toolkit`, the NVIDIA driver
  and firmware packages, `dgx-release`/`dgx-repo` (OTA/firmware updates), and every
  `nvidia-spark-*` tuning unit. Those are load-bearing.
- Network interface naming, IP addressing and netplan are intentionally absent — they
  belong to your fabric, not to this baseline.

## Optional: earlyoom (off by default)

OOM policy is **not** part of the baseline. It kills processes, and the correct victim depends
entirely on what you serve — so unlike everything else here, it is a deployment decision rather
than a debloating one. Enable it explicitly:

```bash
# find out what your engine's process is REALLY called before trusting any default
docker exec <container> ps -eo comm,rss --sort=-rss | head

sudo WITH_EARLYOOM=1 ./setup.sh                                   # shipped default
sudo WITH_EARLYOOM=1 EARLYOOM_PREFER='^tensorfold' ./setup.sh
```

### Choosing `EARLYOOM_PREFER` — no default on purpose

There is **no shipped default**, and that is deliberate. The pattern must name the process that
actually serves on *your* node, and the obvious ways to guess it are all unreliable:

- the **project** name (`tensorfold`) is often right but not guaranteed;
- the **image** name (`tensorfold-dsv41`) is almost never the process name;
- the **framework** you expect (`vllm`) may be wrapped by a launcher.

So `setup.sh` requires the variable and refuses to install without it. Determine the real name by
observation:

```bash
docker exec <container> ps -eo comm,rss --sort=-rss | head
```

Patterns seen to work in practice: `'^tensorfold'`, `'^VLLM|^vllm'`, `'^llama-server'`,
`'^ollama'`. Some projects' own preflight checks assert an exact string — if your stack ships one,
match what *it* expects rather than what looks reasonable.

### Match the way earlyoom matches

earlyoom tests `--prefer` against **`comm`**, the 15-character kernel process name — not the full
command line. Verify a pattern with the same rule:

```bash
pgrep '^tensorfold'          # correct: matches comm
pgrep -f '^tensorfold'       # WRONG: anchors on argv0 of the cmdline, reports 0
```

`pgrep -f '<pattern>'` returns nothing for a live `tensorfold` process, which reads as "pattern is
dead" and sends you off changing a configuration that was already correct. This is also why the
name must fit in 15 characters and why a framework's binary name often differs from what you
launched.

### The liveness guard, and why it exists

A `--prefer` pattern that matches nothing is **worse than not installing earlyoom**: it looks like
protection and silently degrades to kill-the-largest-process. This is by far the most common way
the feature gets misconfigured — an engine gets renamed or restructured, the pattern goes stale,
and nobody notices until the OOM killer takes `dockerd` anyway.

So `setup.sh` runs `pgrep -f "$EARLYOOM_PREFER"` and refuses to install if it matches zero running
processes, printing the commands to find the real name. If your engine legitimately isn't started
yet on that node, pass `EARLYOOM_ALLOW_NO_MATCH=1` to proceed.

The trap this catches: `comm` is truncated at **15 characters**, so `VLLM::EngineCore` appears as
`VLLM::EngineCor`. A pattern anchored on the long form matches nothing forever, and every other
aspect of the setup still looks correct. Verify after enabling:

```bash
systemctl is-active earlyoom       # active
ps -o args= -C earlyoom            # shows the live EARLYOOM_ARGS
journalctl -u earlyoom --since -1d # past kills are logged here
```

The shipped policy: act under **1.5 GiB** free, `SIGTERM` not `SIGKILL` (so pinned memory is
released cleanly), rate-limited to one kill per hour, and `--avoid` on `systemd`, `sshd`, `dockerd`,
`containerd`, `dbus-daemon`, `NetworkManager`, `gdm`, `Xorg`, `nvidia`.

### Tuning the threshold (`EARLYOOM_TERM_KIB` / `EARLYOOM_KILL_KIB`)

The 1 GiB trigger that most recipes ship assumes the engine leaves about 2 GiB of headroom. When it
does not, that number is too aggressive and the engine dies mid-request. Measured on a 2x DGX
Spark pair serving a 1M-context MoE (~99 GiB of weights per node, 121 GiB RAM):

| Point | MemAvailable |
|---|---|
| engine idle after warm-up | ~3.0 GiB |
| 197k-token prompt arriving beside a live stream | 1.01 GiB |
| earlyoom 1 GiB trigger | **fired**, engine SIGTERM'd mid-prefill |

The engine's own floor (`TF_DS_MEM_FLOOR_GIB=2.0`) sits *above* a 1 GiB trigger, so the host killed
the engine before the engine's own admission gate ever got a chance to refuse work. That ordering is
the bug: the guard must fire below the thing it is protecting, not above it.

Defaults here are **1.5 GiB / 1.0 GiB** (SIGTERM / SIGKILL). Override when your engine's floor
differs:

```bash
sudo WITH_EARLYOOM=1 EARLYOOM_PREFER='^tensorfold' \
     EARLYOOM_TERM_KIB=1572864 EARLYOOM_KILL_KIB=1048576 ./setup.sh
```

Keep `EARLYOOM_TERM_KIB` comfortably above the engine's own floor, or you get the inverted ordering
above. Do not go far below 1 GiB: `--avoid` keeps `sshd`/`dockerd` alive, and the point of the daemon
is that the node stays reachable when memory runs out.


If the workload spans processes or nodes, match **every** worker rather than one role — killing a
single rank aborts the job everywhere anyway, so a partial teardown buys nothing.

## Usage

```bash
# review first, always
./setup.sh --dry-run

sudo ./setup.sh        # apply (swap off, the inference-safe baseline)
sudo WITH_SWAP=1 ./setup.sh    # re-enable swap (CPU-heavy, no pinned GPU buffers)
sudo WITH_SWAP=1 SWAP_FILE=/swapfile SWAP_SIZE=32G ./setup.sh  # custom size
sudo ./teardown.sh     # revert (removes swap files, re-enables services)
```

Both scripts are idempotent and print what they change. Run `setup.sh` twice: the second
run should report nothing to do.

The baseline disables swap because swapping pinned GPU memory is fatal on a 121 GiB
unified pool. Set `WITH_SWAP=1` if your workload is CPU-heavy and doesn't pin large
GPU buffers — the script creates a swap file and adds it to fstab. `SWAP_FILE` and
`SWAP_SIZE` override the defaults (`/swapfile`, 16 GiB).

## Keeping the engine alive after `setup.sh`

Debloating makes the node lean; it does not restart your engine when a crash or an OOM stop takes
it down. If you want that, a user unit works — but read this trap first:

**A launcher that exits once the API answers defeats `Restart=on-failure`.** Many project
`start.sh` scripts launch containers and then `exit 0` when the health endpoint replies. An
`ExecStart=` pointing at such a script succeeds immediately, the unit goes inactive, and systemd
never sees a failure to restart.

Wrap it instead: start the engine, then stay in the foreground watching for the thing that actually
breaks (container gone, API unhealthy) and exit nonzero so systemd restarts the whole group:

```ini
# ~/.config/systemd/user/<engine>.service
[Service]
Type=simple
ExecStart=/home/<user>/supervise.sh
ExecStop=/path/to/stop.sh
Restart=on-failure
RestartSec=30
```

```bash
#!/usr/bin/env bash
set -uo pipefail
/path/to/start.sh || exit 1            # returns 0 once healthy
while :; do
  sleep 15
  curl -fsS  http://127.0.0.1:<port>/v1/models >/dev/null 2>&1 || exit 1
  docker ps --format '{{.Names}}' | grep -q '^<container>$' || exit 1
done
```

Then `loginctl enable-linger <user>` so it survives logout and starts at boot. For tensor-parallel
serving, restart every rank **together, rank 0 first** — a rank that comes back alone will hang
waiting on the other's rendezvous port.


## Verifying

```bash
systemctl get-default                                  # multi-user.target
cat /sys/kernel/mm/transparent_hugepage/enabled        # always madvise [never]
swapon --show                                          # empty
cat /proc/sys/vm/compaction_proactiveness              # 0
cat /proc/sys/vm/min_free_kbytes                       # 1048576
prlimit -p 1 --memlock 2>/dev/null || ulimit -l        # unlimited
# crash recovery
cat /proc/sys/kernel/panic_on_oops                     # 1
cat /proc/sys/kernel/panic                             # 10
cat /sys/class/watchdog/watchdog0/state                # active
systemctl show -p RuntimeWatchdogUSec                  # 3min
```

## Testing that crash recovery actually works

Do not take the two settings on faith — prove the reboot path once, on a box you can afford to
lose for three minutes:

```bash
# expects a panic, then a reboot ~10 s later, with no manual intervention
sudo sh -c 'echo c > /proc/sysrq-trigger'
```

`sysrq-trigger=c` forces a crash through the same path a real oops takes, so this exercises
`panic_on_oops` → `kernel.panic` → reset. When the box comes back, `last reboot` should show a
boot a few minutes ago and `journalctl -b -1` should hold the panic.

To exercise the watchdog instead (the hard-lockup path, where no oops is printed), you need a
hang the panic path cannot see. Treat a watchdog reset as verified only if the box comes back
**without** a panic in `journalctl -b -1` — no panic plus a fresh boot means the hardware did it.

If the box comes back but `watchdog0/state` reads `inactive`, `RuntimeWatchdogSec` did not take
effect — run `systemctl daemon-reexec` and check again.
