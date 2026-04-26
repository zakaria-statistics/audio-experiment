# Optimization Master — Goal, Priorities, Index

## Goal

A real-time voice conversion pipeline where:

1. **Identity** — the converted voice sounds clearly like the trained
   target speaker.
2. **Quality** — natural prosody, clean consonants, no robotic plateau,
   no audible artifacts at conversational listening volume.
3. **Latency** — unnoticeable inside a Teams / Meet conversation
   (< 200 ms mouth-to-listener including network, < 30 ms VM-side).
4. **Reliability** — survives multi-hour calls, recovers cleanly from
   reboots, has a documented rollback path, and the working configuration
   is reproducible from a snapshot.

## Where we are today

See `/root/audio-experiment/audio.md` for the source of truth. As of
2026-04-26, the pipeline reaches Teams cleanly on a test call at
~22–25 ms VM-side latency. The remaining gap is **quality and identity
of the converted voice**, plus **production-grade reliability tooling**
(monitoring, soak tests, recovery drills).

## How to read this doc set

Each file is a focused topic. Files are **not** strictly sequential —
read them as needed. The numbering is for ordering inside `docs/optimization/`,
not a mandatory reading order.

| File | Topic |
|---|---|
| `00-overview.md` | This file. Goal, priority order, index. |
| `01-dataset.md` | Dataset format, type, duration, prep pipeline. |
| `02-model-selection.md` | RVC variants benchmark; encoder, vocoder, sample-rate choices for our case. |
| `03-training.md` | Training-phase configuration, monitoring, gotchas. |
| `04-export.md` | Export pipeline, format selection, validation before deployment. |
| `05-runtime.md` | Realtime configs, block size, F0 method, audio plumbing tuning, code patches. |
| `06-host-platform.md` | 7780 host install — bare-metal Windows vs Linux vs the current virtualized layout. |
| `07-machine-config.md` | BIOS, kernel cmdline, IRQ pinning, low-latency host tuning. |
| `08-monitoring.md` | Long-time usage monitoring, soak tests, telemetry, pre-call checklist. |
| `09-hardware.md` | Mic, cable, adapters, USB DACs, network choices. |
| `10-production.md` | Reliability, recovery, beneficial ideas, future paths. |
| `11-runtime-engines.md` | Alternative realtime engines (w-okada, DDSP-SVC, Beatrice, ONNX/TRT) + true end-to-end latency measurement. |

## Priority order — what returns the most per hour invested

Tier-1 work is where the dial actually moves. Tier 3 is for after the
first three are done.

### Tier 1 — Highest ROI

1. **Replace HiFi-GAN with NSF-HiFi-GAN** (`05-runtime.md`) — drop-in
   quality bump, no retrain. ~30 min effort.
2. **Re-train at 40 kHz with target-speaker recordings**
   (`01-dataset.md`, `03-training.md`) — biggest single jump in
   identity / similarity. 1–3 days.
3. **Tighten QEMU ALSA buffer** (`05-runtime.md`, `07-machine-config.md`)
   — saves ~10 ms VM-side. ~5 min, low risk if soak-tested.
4. **Wired Ethernet on the 5440 Teams machine** (`09-hardware.md`) —
   shrinks Teams' jitter buffer; biggest perceptible latency drop in
   real conversation.

### Tier 2 — Worthwhile after Tier 1

5. **F0 threshold + pitch-range tuning** (`05-runtime.md`).
6. **Replace QEMU virtual HDA with a USB-to-3.5 mm dongle on the 7780**
   (`05-runtime.md`, `09-hardware.md`).
7. **Train longer with augmentation** (`03-training.md`).
8. **Soak-test framework + monitoring** (`08-monitoring.md`).

### Tier 3 — Diminishing returns

9. **WASAPI exclusive mode on the 5440** (`09-hardware.md`).
10. **Halve Applio block size** (`05-runtime.md`).
11. **Better USB DAC** (`09-hardware.md`).

### Skip — negative ROI for our setup

- ~~Realtime Applio index~~ (unstable; see `audio.md §8.2`).
- ~~Direct ALSA bypass of Pulse~~ (proven fragile in this session).
- ~~RVC v2-large architecture~~ (forward-pass exceeds latency budget).
- ~~Pulse → PipeWire migration~~ (work for no measurable gain inside
  this VM).

## Definition of done — when can we declare "production ready"

- Clean Teams test call, then clean real call (≥ 15 min) at < 30 ms
  VM-side latency, no audible artifacts.
- New `realtime_v2_validated` snapshot.
- Pre-call checklist (`08-monitoring.md`) passes.
- Recovery procedure (`10-production.md`) tested at least once.
- Documentation up to date.

## Trade-offs to keep in mind

- **More quality usually costs latency.** Heavier vocoders, larger
  block sizes, and bigger models all increase mouth-to-listener time.
- **More latency reduction usually costs robustness.** Tighter buffers
  crackle on CPU spikes; exclusive-mode WASAPI fights other apps;
  smaller block sizes increase the chance of GPU-stall glitches.
- **More dataset usually costs training time, not inference cost.**
  Larger / better datasets are the only optimization that's free at
  inference time.

When in doubt, optimize **upstream** (dataset, model) before
**downstream** (plumbing, hardware). Upstream wins compound; downstream
wins are bounded.
