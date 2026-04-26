# Runtime — Configs, Tuning, Code Changes for Our Case

This is the live-conversion path: mic → Applio Realtime → audio out.
The current validated baseline is in `audio.md §7.10.6`. This file
covers how to tune from there.

> **Scope note.** This file is Applio-specific. For comparison with
> alternative realtime engines (w-okada/voice-changer, DDSP-SVC,
> Beatrice, custom ONNX/TRT) and a true end-to-end latency
> measurement methodology, see `11-runtime-engines.md`.

> **What "22–25 ms" means and doesn't.** The Applio UI displays
> *algorithmic* latency — model + Applio's internal block buffering.
> It excludes Pulse, QEMU virtual ALSA, the analog hop, the 5440
> USB ADC, Windows audio, and Teams' encode/network/decode. Real
> mouth-to-listener latency in a Teams call is 150–250 ms, dominated
> by the Teams network buffer. Tune the Applio number for drift
> detection; tune the **measured** end-to-end number (per
> `11-runtime-engines.md`) for conversational impact.

## Where latency comes from at runtime

Per `audio.md §7.10` the chain is:

```
Plantronics mic
  → USB passthrough → ALSA capture in VM
  → PulseAudio source → PortAudio input
  → Applio (F0 + RVC + vocoder, on GPU)
  → PortAudio output → PulseAudio sink
  → QEMU virtual ALSA card → host hw:2,0
  → 7780 3.5 mm jack → aux cable
  → 5440 USB adapter → Windows → Teams
```

Major tunable hops, ranked by latency-saving potential:

1. **QEMU `-audiodev alsa` period/buffer** — currently 5333 µs / 21333 µs
   (~5 ms / ~21 ms). Tightening saves up to ~10 ms.
2. **Applio realtime block size** — sets the "how often does the model
   run" cadence. Smaller = lower latency but more GPU calls.
3. **PulseAudio fragment size** — `default-fragment-size-msec` in
   `daemon.conf`. We're at 10 ms; smaller possible but risky.
4. **Vocoder choice** — NSF-HiFi-GAN slightly slower than HiFi-GAN
   (~1–2 ms), but quality bump usually worth it.
5. **F0 algo** — RMVPE on GPU is ~3–8 ms. CREPE doubles that. FCPE
   shaves ~2 ms but is less stable.

## Current runtime config (validated 2026-04-26)

| Stage | Setting | Value |
|---|---|---|
| QEMU args | period-length | 5333 µs |
| QEMU args | buffer-length | 21333 µs |
| Pulse | default-sample-rate | 48000 |
| Pulse | default-fragment-size-msec | 10 |
| Pulse | default-fragments | 2 |
| Pulse | module-suspend-on-idle | unloaded |
| Applio | Input Device | `pulse (ALSA)` |
| Applio | Output Device | `pulse (ALSA)` |
| Applio | Voice Model | `logs/ljs_66m_v1/ljs_66m_v1.pth` |
| Applio | Index | empty (SFR=0) |
| Applio | F0 method | RMVPE |
| Applio | Pitch | 0 |
| Applio | Protect Voiceless Consonants | 0.5 |
| Applio | Block size | default |
| Applio | Vocoder | HiFi-GAN (recommend swap to NSF-HiFi-GAN) |
| Applio | Clean / Autotune / Post-process / VAD / Monitor | OFF |
| Applio | Input Gain / Output Gain | 100 % each |
| Host card 2 | Master Playback | 87/87 |

Latency observed: **22–25 ms** UI-reported (this is the model + Applio
buffering only; doesn't include Pulse + QEMU + analog hop).

## Tuning recipes

### A. Lower QEMU ALSA buffer (save ~10 ms)

On `pve`:

```bash
qm snapshot 9100 pre_buffer_tighten
qm stop 9100
qm set 9100 -args '-audiodev alsa,id=hostaudio,out.dev=hw:2,out.period-length=2666,out.buffer-length=10666 -device ich9-intel-hda,id=sound0 -device hda-output,audiodev=hostaudio,bus=sound0.0,cad=0'
qm start 9100
```

Soak-test 5 min reading aloud. If you hear crackle / pop, double back:

```bash
qm set 9100 -args '...out.period-length=5333,out.buffer-length=21333...'
```

If clean, snapshot the new state. Don't go below period 1333 µs / buffer
5333 µs unless you've also tightened Pulse fragments.

### B. Swap HiFi-GAN → NSF-HiFi-GAN

In Applio Realtime tab:

- Click **Stop** if running.
- Vocoder dropdown → `NSF-HiFi-GAN`.
- If weights aren't found, Applio will offer to download — accept.
- Click **Start**.

Confirm via `/tmp/applio.log`: should see
`Using NSF-HiFi-GAN vocoder` instead of `Using HiFi-GAN vocoder`.

A/B by recording the same sentence; listen for less robotic plateau on
sustained vowels (e.g., "fox", "lazy").

### C. Tighten F0 range to your voice

In Applio Realtime tab (if exposed; some Applio versions only expose
F0 method, not min/max):

- F0 min = your voice's pitch floor − 20 Hz.
- F0 max = your voice's pitch ceiling + 20 Hz.

Measure your range first with `librosa.yin` on a 30-s sample of natural
speech. Tightening the range eliminates octave-jump artifacts on
breathy / low-energy frames.

### D. Halve Applio block size (save ~3–6 ms)

Applio Realtime → Block / chunk size → halve the current value.
If GPU latency in Applio's log goes >block size on any frame, you'll
hear glitches; back off. Don't combine with §A on the same session —
isolate variables.

### E. Persistent Pulse config (already applied 2026-04-26)

For reference, our persistence:

`~/.config/pulse/daemon.conf`:
```
default-sample-rate = 48000
alternate-sample-rate = 48000
default-sample-channels = 2
default-fragments = 2
default-fragment-size-msec = 10
```

`~/.config/pulse/default.pa.d/01-rvc.pa`:
```
.fail
.nofail
unload-module module-suspend-on-idle
set-default-sink alsa_output.pci-0000_00_01.0.analog-stereo
set-default-source alsa_input.usb-Plantronics_Poly_Voyager_4320_Series_<id>-00.mono-fallback
```

## Code changes for our case

### Patch 1 — Suppress `torchfcpe` debug print spam

File: `~/Applio/.venv/lib/python3.12/site-packages/torchfcpe/mel_extractor.py`

Find lines that print `[error with torchfcpe.mel_extractor.MelModule]min/max value is`.
Comment them out or guard with `if False:`. They're not real errors;
they're debug prints flooding `/tmp/applio.log`.

Save the patch in `patches/applio/torchfcpe_suppress_debug.patch`.

Re-apply procedure on Applio update:

```bash
cd ~/Applio
patch -p0 < ~/audio-experiment/patches/applio/torchfcpe_suppress_debug.patch
```

### Patch 2 — Robust dropdown KeyError handling

File: `~/Applio/tabs/realtime/realtime.py`

Around line 529, replace:

```python
input_device_id = input_devices[input_audio_device]
```

With:

```python
try:
    input_device_id = input_devices[input_audio_device]
except KeyError:
    fallback = next((k for k in input_devices if 'pulse' in k.lower()), None)
    if fallback is None:
        raise gr.Error(
            f"Input device '{input_audio_device}' is no longer available. "
            f"Click Refresh Audio Devices, re-pick, then Start. "
            f"Available: {list(input_devices.keys())}"
        )
    print(f"[realtime] input device '{input_audio_device}' missing; falling back to '{fallback}'")
    input_device_id = input_devices[fallback]
```

Mirror the same pattern for `output_devices` lookup.

This converts the silent dropdown wedge (audio.md §8.8) into either a
clear error or a graceful fallback.

### Patch 3 — Log file rotation

`/tmp/applio.log` grows unbounded across sessions. Wrap the Applio
launch in `logrotate` or use a small wrapper:

```bash
# ~/Applio/run.sh
LOGDIR=~/Applio/runtime-logs
mkdir -p $LOGDIR
exec > >(rotatelogs -n 10 $LOGDIR/applio.log 100M) 2>&1
cd ~/Applio
source .venv/bin/activate
exec python app.py
```

(`rotatelogs` ships with apache2-utils.)

## Latency benchmarks per knob

Approximate, single-knob changes from baseline. Combine carefully —
gains are not strictly additive due to stage interactions.

| Knob | Δ latency | Quality change | Risk |
|---|---|---|---|
| QEMU buffer 21 → 11 ms | −10 ms | None | Crackle if CPU spikes |
| Applio block size halved | −3 to −6 ms | None | Glitches if GPU spikes |
| Pulse fragment 10 → 5 ms | −2 to −4 ms | None | Underruns |
| HiFi-GAN → NSF-HiFi-GAN | +1 to +2 ms | Quality up | Tiny |
| RMVPE → FCPE | −1 to −2 ms | Quality slightly down | Log spam, less stable on whispers |
| RMVPE → CREPE | +5 to +8 ms | Quality up | Latency budget |

## What not to tune (yet)

- **Index re-test.** `audio.md §8.2` — known unstable. Park.
- **Direct ALSA bypassing Pulse.** This session proved fragile. The
  `pulse (ALSA)` PortAudio path is what works.
- **CUDA streams / TensorRT export.** Speedups are marginal at our
  block size; engineering cost is high.
- **Larger model architectures.** Forward pass exceeds budget on
  RTX 2000 Ada.

## Pulse vs ALSA-direct — the trade-off in one paragraph

ALSA-direct is theoretically lower-latency. In practice on this VM:

- Plantronics direct ALSA (`hw:3,0`) reports 1-channel 48 kHz only;
  Applio sometimes asks for other rates → `PaErrorCode -9997`.
- Killing PulseAudio caused other unrelated processes' audio to break.
- The ms saved (3–5 ms) didn't materialize because Applio's PortAudio
  ALSA host backend has its own buffering.

Conclusion: route through Pulse, pin its defaults. Already done.

## Common runtime errors and fixes

| Symptom | Cause | Fix |
|---|---|---|
| `PaErrorCode -9985 Device unavailable` | Pulse holds the ALSA card; PortAudio direct-ALSA backend can't open | Pick `pulse (ALSA)` in Applio dropdowns instead of `(hw:N,M)` entries |
| `PaErrorCode -9997 Invalid sample rate` | Direct-ALSA device doesn't support requested rate | Same — go through Pulse |
| `gradio.exceptions.Error: "Value: ... is not in the list of choices"` | Dropdown cached value fell out of new choice list | Hard-refresh browser, re-pick |
| `KeyError: '2: pulse (ALSA)'` in `realtime.py:529` | Refresh Audio Devices clicked after Start | Hard-refresh, restart Applio, re-pick before first Start (or apply Patch 2 above) |
| Recorded audio has "redundancy" / words echo | Pulse rate mismatch + suspend-on-idle | Pinned via `daemon.conf` 48 k + unload `module-suspend-on-idle` |
| 5440 records silence but Applio shows latency | Plantronics hardware mute (boom rotated up or mute toggle) | Press mute toggle |
| 5440 records very quiet | Host hw:2 Master Playback < 87 | `amixer -c 2 cset numid=12 87`, `alsactl store 2` |
| Teams call distorted, Sound Recorder fine | Teams DSP active | See `audio.md §3.2 step 1` |

## Pointers

- VM-host audio plumbing details: `audio.md §7.10`.
- Hardware that produces the audio entering this pipeline: `09-hardware.md`.
- Long-term monitoring of these settings: `08-monitoring.md`.
- Bare-metal alternative that removes some of these knobs: `06-host-platform.md`.
