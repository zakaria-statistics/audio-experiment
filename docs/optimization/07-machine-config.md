# Machine Preparation & Low-Latency Tuning

Settings that survive OS reinstall (BIOS) and OS-level tuning that
shaves jitter from the audio path. Most of these apply regardless of
which platform layout (`06-host-platform.md`) you choose.

## BIOS / firmware (7780)

Already covered in `06-host-platform.md`; repeated here for
operational completeness.

| Setting | Value | Reason |
|---|---|---|
| VT-d / VT-x | Enabled | Virtualization (Layout A) and WSL2 GPU acceleration |
| Resizable BAR | Enabled | Faster GPU-host memory transfer |
| Above 4G Decoding | Enabled | Pairs with ReBAR |
| C-States | Limit to C1E or disable C6+ | Deeper C-states cause audio jitter from CPU wake-up |
| ASPM | Disabled | Source of AER errors on the GPU |
| Intel SpeedStep | Enabled | Frequency scaling fine; doesn't affect audio |
| Secure Boot | Disabled | Eases kernel module signing |

## Kernel cmdline (Proxmox host or any Linux host)

Current `pve` settings live in `/etc/default/grub`:

```
GRUB_CMDLINE_LINUX_DEFAULT="quiet pci=noaer pcie_aspm=off iommu=pt intel_iommu=on"
```

Breakdown:

- `pci=noaer pcie_aspm=off` — fixes the GPU passthrough AER crash
  (`audio.md §8.1`). Mandatory.
- `iommu=pt` and `intel_iommu=on` — required for GPU passthrough.

Optional additions for lower audio jitter (apply only if measurably
needed):

- `processor.max_cstate=1 intel_idle.max_cstate=1` — CPU stays in
  shallow sleep states. Saves wake-up latency at the cost of more idle
  power.
- `mitigations=off` — disables CPU side-channel mitigations. Quick win
  on latency / throughput but a security trade-off; keep off this
  machine if it's anywhere internet-facing.
- `nohz_full=2,3` (with `isolcpus=2,3`) — isolate CPU cores 2 & 3 for
  the VM. Massive overkill for current workload.

Apply with:

```bash
sudo nano /etc/default/grub          # edit GRUB_CMDLINE_LINUX_DEFAULT
sudo update-grub
sudo reboot
```

## CPU governor

Set to `performance` on `pve` to avoid frequency-scaling jitter when
the VM grabs the GPU:

```bash
# Check current
cpupower frequency-info | grep "current policy" -A1

# Set performance
echo "GOVERNOR=performance" | sudo tee /etc/default/cpufrequtils
sudo systemctl restart cpufrequtils

# Or systemd unit
cat <<'EOF' | sudo tee /etc/systemd/system/cpufreq-performance.service
[Unit]
Description=Set CPU governor to performance
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/bin/cpupower frequency-set -g performance

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl enable --now cpufreq-performance.service
```

Verify on next boot:

```bash
cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor
# All should say "performance"
```

## VM tuning (Proxmox `pve`, applies to Layout A only)

### Pin vCPUs (optional, for jitter-sensitive workloads)

Edit `/etc/pve/qemu-server/9100.conf` and add:

```
cpu: host,flags=+pcid;+ssbd
numa: 1
affinity: 4-7
```

`affinity: 4-7` pins QEMU's vCPU threads to host cores 4–7 (assuming
the host has 8+ cores; check `lscpu`). This avoids contention with
host-side processes on cores 0–3.

### Hugepages for VM memory (optional)

Reserves 8 GiB in 2 MiB hugepages for the VM:

```bash
echo 4096 | sudo tee /sys/kernel/mm/hugepages/hugepages-2048kB/nr_hugepages
```

Add to `/etc/sysctl.conf`:

```
vm.nr_hugepages = 4096
```

In `9100.conf`:

```
hugepages: 2
```

Speeds up memory allocation, reduces TLB pressure. Marginal at our
working set; set it once and forget.

### IRQ pinning

Move IRQs of the GPU and USB controllers to host cores not used by
the VM:

```bash
# Identify GPU and USB IRQs
grep -E 'nvidia|xhci' /proc/interrupts

# Pin (example: pin IRQ 142 to core 0)
echo 1 | sudo tee /proc/irq/142/smp_affinity_list
```

Worth doing if you isolate VM cores via `affinity:`.

## Audio kernel parameters

For Layout A guest (Ubuntu in VM 9100) and Layout B (bare-metal Linux):

`/etc/security/limits.conf` — let the audio user own real-time
priority:

```
@audio   -  rtprio     95
@audio   -  memlock    unlimited
@audio   -  nice       -10
```

```bash
sudo usermod -aG audio ubuntu   # or your user
```

Log out / log back in to apply. Then in PulseAudio `daemon.conf`:

```
high-priority = yes
realtime-scheduling = yes
realtime-priority = 9
nice-level = -11
```

Restart Pulse:

```bash
systemctl --user restart pulseaudio.service
```

## NVIDIA driver settings

```bash
# Persistence mode — keeps driver loaded, faster CUDA init
sudo nvidia-smi -pm 1

# Power state cap — make GPU stay in P0 (max perf) when not idle
sudo nvidia-smi --query-gpu=clocks.gr,clocks.mem --format=csv
```

For long-running workloads, set the persistence mode systemd unit:

```bash
sudo systemctl enable --now nvidia-persistenced.service
```

## Disk / I/O — keep training and runtime off network storage

- VM disk: `local-lvm` with `cache=none, aio=io_uring, iothread=0` —
  current config in `9100.conf`. Don't change.
- Don't put `~/Applio/`, `~/rvc-mvp/`, or `/tmp` on network storage
  even temporarily. Per-epoch saves and realtime logging hate latency.

## USB tuning

If the Plantronics ever drops audio under load:

```bash
# Increase USB priority
echo 1024 | sudo tee /sys/module/usbcore/parameters/usbfs_memory_mb
```

Persist via `/etc/modprobe.d/usbcore.conf`:

```
options usbcore usbfs_memory_mb=1024
```

Currently not needed — Plantronics passthrough has been stable.

## Network tuning (for the 5440 Teams machine)

Wired Ethernet > Wi-Fi for Teams. If you must use Wi-Fi:

- 5 GHz only, not 2.4 GHz.
- Keep the 5440 within 2 m of the AP for a Teams call.
- Disable Wi-Fi power management on the adapter:
  - Windows: Device Manager → adapter → Power Management → uncheck
    "Allow the computer to turn off this device".

This is the single biggest perceptible-latency lever in the whole
chain. See `00-overview.md` Tier 1.

## Firmware updates

| Component | Update cadence | Risk |
|---|---|---|
| 7780 BIOS | Annually if security advisories | Low; Dell BIOS updates are usually clean |
| GPU firmware | Only if NVIDIA explicitly advises | Medium; can change PCIe behavior and reintroduce AER issues |
| Plantronics firmware | Only if mute / connection issues | Low |
| 5440 USB adapter firmware | N/A typically | — |

After any firmware update, **re-validate** the realtime test
(`audio.md §5.3`) before declaring "still working".

## Reproducibility — capture the host state

After significant tuning, capture host state for rollback / comparison:

```bash
sudo tee /root/audio-experiment/host-state-$(date +%Y%m%d).txt <<EOF
=== uname ===
$(uname -a)
=== /etc/default/grub ===
$(grep GRUB_CMDLINE_LINUX_DEFAULT /etc/default/grub)
=== cpu governor ===
$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)
=== nvidia ===
$(nvidia-smi --query-gpu=name,driver_version,pstate,persistence_mode --format=csv,noheader)
=== alsa state ===
$(ls -la /var/lib/alsa/asound.state)
=== qm config 9100 ===
$(qm config 9100)
EOF
```

Commit the file. Lets you diff the host state across changes.

## What to never change without snapshotting

- VM `9100.conf` (always `qm snapshot` first).
- Host `/etc/default/grub` (always note the previous line).
- Host `/etc/network/interfaces` (Proxmox uses these for cluster
  comms; misconfig can lock you out).
- AER mitigation script `aer-mask-rvc-gpu.service` (still needed in
  some boot paths even after GRUB cmdline; see `audio.md §8.1`).

## Pointers

- Choose the layout this all lives under: `06-host-platform.md`.
- Per-layout audio runtime knobs: `05-runtime.md`.
- What to monitor to catch tuning regressions: `08-monitoring.md`.
