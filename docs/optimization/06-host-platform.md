# Host Platform — Bare Metal vs Virtualization on the 7780

We've been running RVC inside a VM on a Proxmox host. This file is the
honest comparison of the alternatives.

## Three viable layouts

### Layout A — Current (Virtualized: Proxmox host + Linux guest VM 9100)

```
7780 hardware
└── Proxmox VE 9.x (Debian-based, KVM/QEMU)
    └── VM 9100: Ubuntu 22.04 + RVC + Applio
        ├── GPU passthrough (RTX 2000 Ada)
        ├── USB passthrough (Plantronics)
        └── QEMU virtual HDA → host hw:2,0
```

What you get: clean isolation, snapshots, easy reproducibility,
multi-VM workloads. What it costs: ~5–15 ms latency in the audio path
(QEMU virtual HDA buffer + Pulse + USB-passthrough), GPU AER quirks
that needed a kernel workaround (`audio.md §8.1`), and complexity in
the audio plumbing.

### Layout B — Bare-metal Linux (Ubuntu / Debian on the 7780 directly)

```
7780 hardware
└── Ubuntu 24.04 LTS or Debian 12
    └── RVC + Applio
        ├── GPU direct (NVIDIA driver native)
        ├── Plantronics native USB
        └── ALSA hw:0,0 → 3.5 mm jack
```

What you get: lowest latency (no QEMU layer, no virtual HDA), no AER
nonsense, simpler audio config (one Pulse / PipeWire stack, not two).
What it costs: no snapshots, no isolation, no easy multi-workload
reuse, the laptop is dedicated to this purpose.

### Layout C — Bare-metal Windows (Windows 11 on the 7780 directly)

```
7780 hardware
└── Windows 11
    └── RVC + Applio (via WSL2 or native)
```

What you get: Teams runs natively where the audio is generated
(eliminates the cross-machine analog hop entirely; Teams takes the
synthesized voice as a virtual mic via VB-Cable/VoiceMeeter). What it
costs: RVC stack on Windows is rougher (CUDA setup more brittle, fewer
people running it). WSL2 GPU passthrough works but adds latency similar
to Layout A.

## Latency comparison (estimated VM-side budget)

| Layout | VM-side latency | Audio plumbing | Notes |
|---|---|---|---|
| A. Virtualized (current) | 22–25 ms | Pulse + QEMU HDA + Pulse + ALSA | What we have |
| B. Bare-metal Linux | ~15–18 ms | Pulse → ALSA hw:0,0 directly | Saves QEMU layer |
| C. Bare-metal Windows | ~18–22 ms (native), ~25–30 ms (WSL2) | Windows audio + virtual cable to Teams | Eliminates 3.5 mm hop |

## Quality / reliability comparison

| Aspect | A. Virtualized | B. Bare-metal Linux | C. Bare-metal Windows |
|---|---|---|---|
| Audio quality ceiling | Same | Same | Same |
| Snapshot / rollback | **Native** (`qm snapshot`) | Manual (LVM, ZFS, or backup tool) | Manual (image backups) |
| GPU stability | Needed AER workaround | Native, no AER issue | Native |
| Crash isolation | Guest crash ≠ host crash | OS crash = full reboot | Same |
| Update risk | Update Applio in guest, host untouched | Update Applio = update OS = reboot risk | Same |
| Teams native | No (separate machine) | No (separate machine) | **Yes** (eliminate analog hop) |
| Multi-purpose host | **Yes** (Proxmox can host other VMs) | No (dedicated) | No (dedicated) |
| Maintenance burden | Medium | Low | Medium-high (Windows + RVC) |
| Cost to migrate from current | (already there) | 1–2 days, destructive | 2–3 days, destructive |

## Recommendation

### Stay on Layout A (virtualized) for now.

Reasons:

1. **It works.** End-to-end validated, snapshot taken, latency budget
   acceptable.
2. **Snapshots are cheap insurance.** We've already used them three
   times this session.
3. **The 5–7 ms saved by going bare-metal Linux is real but not
   transformational.** Teams' jitter buffer dominates conversational
   latency.
4. **Bare-metal Windows is appealing for the "Teams native" angle**
   but RVC stack stability on Windows is the unknown — high risk for
   uncertain payoff.

### Migrate to Layout B if and only if:

- You've exhausted Tier-1 optimizations in `00-overview.md`.
- Latency under 30 ms is a hard requirement for the use case.
- The 7780 will be exclusively dedicated to this — no other
  Proxmox VMs needed.
- You have a tested backup of all artifacts (datasets, models,
  Applio commit, configs).

### Consider Layout C if:

- You can eliminate the 5440 entirely by running Teams on the 7780.
- You're comfortable with Windows + WSL2 + CUDA debugging.
- You want to remove the analog 3.5 mm hop (genuine quality + latency
  win).

## Migration paths (sketches, not full plans)

### A → B (Virtualized → Bare-metal Linux)

1. Backup full `~/rvc-mvp/`, `~/Applio/`, datasets, models, configs
   from the VM to external storage.
2. Document everything reproducibly (`audio.md` is your friend).
3. Boot Ubuntu 24.04 installer on the 7780, replace Proxmox with
   bare-metal Ubuntu.
4. Install NVIDIA driver, CUDA, Applio dependencies natively.
5. Restore RVC tree, datasets, models.
6. Re-run `audio.md §5.3` realtime test on bare metal.
7. Compare measured latency vs VM. Confirm gain is real before
   declaring success.

### A → C (Virtualized → Bare-metal Windows)

1. Same backup step.
2. Install Windows 11 on the 7780.
3. Install WSL2 + Ubuntu, NVIDIA WSL2 driver, CUDA-on-WSL.
4. Inside WSL2: install Applio.
5. Install **VB-Cable** (or VoiceMeeter Banana) on Windows host.
6. Route Applio output → VB-Cable virtual sink → Teams microphone.
7. Eliminates 3.5 mm cable, 5440 USB adapter, and 5440 entirely.

## Why the 5440 exists today

In Layout A, the 5440 is a *workaround*: Teams is heavy and noisy as a
neighbor to RVC; running them on the same VM (or even the same host)
risks contention. The 5440 isolates Teams networking and CPU from the
audio-conversion VM.

In Layout C, you remove the 5440 — Teams runs on the 7780, RVC runs in
WSL2 or native, audio routes through a virtual cable. The cost: any
Teams stutter / update cycle / network misbehavior is now adjacent to
RVC. Whether that's net better depends on your machine's headroom.

## BIOS / firmware considerations (apply to all layouts)

Things to check on the 7780 (`F12` → BIOS at boot):

| Setting | Value | Why |
|---|---|---|
| VT-d / Intel VT-x | Enabled | Required for VM (Layout A) and accelerates WSL2 (Layout C) |
| Resizable BAR | Enabled | Better GPU-host memory transfers |
| Above 4G Decoding | Enabled | Pairs with ReBAR |
| C-States | Configurable | Aggressive C-states add wake-up jitter (audio glitches) — tune in `07-machine-config.md` |
| ASPM | Disabled | Source of the AER issues (`audio.md §8.1`) |
| Intel SpeedStep | Enabled | Power saving when idle; not a latency issue at moderate load |
| Secure Boot | Off | Simplifies kernel modules, GRUB cmdline edits |
| Battery Charge Threshold | Vendor's "AC priority" | Avoids battery wear from constant charge cycles in always-on mode |

These survive OS reinstall, so set them once.

## Decision summary

```
Are you happy with current latency / reliability for daily use?
├── Yes → STAY (Layout A). Focus on Tier-1 optimizations elsewhere.
└── No → Is hardware locked or replaceable?
    ├── Locked, want lowest latency
    │   → Layout B (bare-metal Linux)
    └── Open to redesign, want Teams on same machine
        → Layout C (bare-metal Windows)
```

## Pointers

- BIOS/kernel/IRQ tuning that applies to whichever layout you pick:
  `07-machine-config.md`.
- The current Layout A audio plumbing details: `05-runtime.md`,
  `audio.md §7.10`.
- Hardware and cabling that still matters in any layout: `09-hardware.md`.
