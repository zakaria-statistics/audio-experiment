# Model Selection — RVC Variants, Encoders, Vocoders, Sample Rates

The model — its architecture, encoder, vocoder, and target sample rate
— sets the **upper bound** on quality. Plumbing tweaks can only get you
closer to that bound, never past it.

## RVC variants — the lay of the land

RVC ("Retrieval-based Voice Conversion") has shipped under multiple
names and forks. The relevant axis for our case:

| Variant | Encoder default | Vocoder | Notes |
|---|---|---|---|
| **RVC v1** | HuBERT-base | HiFi-GAN | Original. Lower quality vs v2. Not recommended. |
| **RVC v2** | ContentVec-base (768-dim) | HiFi-GAN | The mainstream. Our `ljs_66m_v1` is v2. |
| **RVC v2 + RMVPE-trained** | ContentVec, model trained with RMVPE F0 | HiFi-GAN | F0 supervision more accurate. Better at pitch-precise targets (singing, expressive speech). |
| **Mangio-Crepe / RVC-Mangio fork** | ContentVec | HiFi-GAN | Adds CREPE F0 inference option, some training tweaks. Quality ≈ v2 + RMVPE. |
| **Applio** | ContentVec | HiFi-GAN or NSF-HiFi-GAN | UI/ergonomics on top of RVC v2. What we use. |
| **RVC small / "small_xx" weights** | ContentVec | HiFi-GAN | Pre-trained on a smaller model. Lower VRAM, slightly lower quality. |

## What we run today

- Project: Applio (RVC v2 derivative).
- Model: `ljs_66m_v1.pth` (small variant), trained 50 epochs on 66 min
  of LJ Speech at 40 kHz.
- F0 method (training): RMVPE.
- F0 method (inference, realtime): RMVPE.
- Vocoder: HiFi-GAN (Applio's default).
- Index: trained but **disabled at runtime** (unstable, see
  `audio.md §8.2`).

> **Note on Applio bias.** Most of the runtime guidance in this manual
> assumes Applio because that's what we validated. Applio is one of
> several viable RVC-compatible runtimes — see `11-runtime-engines.md`
> for the comparison and the case for benchmarking alternatives
> (w-okada/voice-changer, DDSP-SVC, Beatrice, custom ONNX/TRT). Any
> trained `.pth` from this project is portable to those runtimes
> without retraining.

## Recommended for our case

| Choice | Recommendation | Why |
|---|---|---|
| Architecture | **RVC v2** | Mature, well-supported, fits our latency budget. |
| Encoder | **ContentVec-base (768-dim)** | v2 default; HuBERT-large adds quality but blows the latency budget on RTX 2000 Ada. |
| Sample rate | **40 kHz** | Sweet spot. 48 kHz adds VRAM/training time for ~2 % quality gain. 32 kHz drops audible HF detail. |
| Vocoder | **NSF-HiFi-GAN** (upgrade) | Better F0 tracking, less robotic plateau on sustained vowels. Drop-in. |
| F0 (training) | **RMVPE** | Stable, accurate on speech. CREPE more accurate but slower; not needed at our pitch range. |
| F0 (inference) | **RMVPE on GPU** | Lowest stable latency for live. |
| Index | **None** at runtime | Realtime path unstable. Keep the index file around for offline tests; don't load it live. |

## Vocoder: HiFi-GAN vs NSF-HiFi-GAN — what changes

**HiFi-GAN** generates waveform from mel-spectrogram. It does not see
F0 directly, so on sustained vowels with stable pitch it occasionally
"locks" on a phase pattern that sounds slightly synthetic.

**NSF-HiFi-GAN** ("Neural Source-Filter") takes F0 as an explicit input
and synthesizes a periodic excitation aligned to it, then filters with
the mel. Result: more natural pitched segments, smoother glides, less
of the "robotic plateau" artifact.

How to switch in Applio (UI):

1. Realtime tab → Vocoder dropdown → `NSF-HiFi-GAN`.
2. If the option is greyed out or weights are missing, Applio will
   prompt to download. Confirm.
3. Re-pick the voice model (sometimes switching vocoder resets the
   model selection).
4. Test on the brown-fox sentence; expect a slight tonal shift but
   cleaner sustained vowels.

There is no retraining required — vocoders in Applio are
model-independent.

## F0 algorithm choice (inference)

| F0 algo | Speed | Accuracy | Notes |
|---|---|---|---|
| **PM (Praat)** | Fast (CPU) | Low | Octave errors common. Skip. |
| **Harvest** | Slow (CPU) | Medium | Was a default in old RVC. Don't use for realtime. |
| **CREPE** | Slow (GPU) | Highest | Best accuracy. May break the latency budget. |
| **RMVPE** | Fast (GPU) | High | **Our pick.** Stable, fast, accurate enough. |
| **FCPE** | Fastest (GPU) | Medium | Newer; spams "min/max value" lines to stderr (cosmetic but log-noisy, see §7.10.5). Slightly less stable than RMVPE on whispered speech. |

For our case: **stay on RMVPE**. Tune the F0 min/max to your voice's
range to eliminate octave errors:

- F0 min = pitch floor of your voice − 20 Hz.
- F0 max = pitch ceiling of your voice + 20 Hz.

Measure your range with a pitch tool (Praat, or Python `librosa.yin`)
on a 30-second sample of natural speech. Typical adult ranges:

- Adult female: 165–255 Hz, set min=80, max=400.
- Adult male: 85–180 Hz, set min=50, max=300.

## Architecture deeper dive — when to deviate from defaults

### Encoder: ContentVec vs HuBERT-base

ContentVec was specifically trained to remove speaker identity from the
encoded features (so the model can "purely" inject the target identity).
HuBERT-base preserves more of the source speaker's identity in
features, which means more "blending" of source and target voices.

For our case (full identity replacement), **ContentVec is correct**.
Switching encoders requires training from scratch — not a small
operation.

### Sample rate decision

| Rate | Pros | Cons |
|---|---|---|
| 32 kHz | Lower VRAM, fastest training | Audible HF roll-off above ~14 kHz; "muffled" feel |
| **40 kHz** | Sweet spot; HF up to ~18 kHz; fits 8 GB VRAM with batch 8 | None significant for our hardware |
| 48 kHz | Full audio bandwidth | Larger model; ~30 % more VRAM; marginal perceptual gain over 40 k for speech |

Don't mix sample rates between training and inference. If you train
40 k, run 40 k.

## Code changes for our case

Three small patches we may want depending on scope:

### A. Suppress `torchfcpe.MelModule` print spam

`/home/ubuntu/Applio/.venv/lib/python3.12/site-packages/torchfcpe/mel_extractor.py`
contains debug prints labelled `[error with ...]min/max value is`. They
are not real errors. They flood `/tmp/applio.log` and *can* slow the
realtime loop under stdout pressure.

Patch: open the file, find lines that print these, prefix with `# `
(or wrap in `if False:`). Keep a copy in `patches/applio/` so we can
re-apply after Applio updates.

### B. Make the Realtime dropdown KeyError recoverable

`tabs/realtime/realtime.py:529` has:

```python
input_device_id = input_devices[input_audio_device]
```

When the device list changes between dropdown render and Start, this
raises `KeyError`. Suggested patch (defensive — falls back to the first
matching `pulse` entry):

```python
try:
    input_device_id = input_devices[input_audio_device]
except KeyError:
    fallback = next((k for k in input_devices if 'pulse' in k.lower()), None)
    if fallback is None:
        raise gr.Error(f"Selected input device '{input_audio_device}' is no longer available; refresh and re-pick.")
    input_device_id = input_devices[fallback]
```

Mirror change for `output_devices` lookup.

Save in `patches/applio/realtime_dropdown_keyerror.patch`.

### C. Pin Applio to a known-good commit

Applio updates aggressively. Pin to the commit you've validated:

```bash
cd ~/Applio
git rev-parse HEAD > ~/Applio/.validated_commit
# Update procedure: re-validate before bumping
```

## Pre-trained vs from-scratch

Always start from a pre-trained base when doing target-speaker
training. Applio's default base (`pretrained_v2/f0G40k.pth` and
`f0D40k.pth`) is the right choice at 40 kHz with F0 supervision.

Training from scratch on < 5 h of data is wasted time — you'll get a
worse model than the pre-trained base.

## When to revisit model selection

- If the next dataset is target-speaker quality but the model still
  sounds generic → swap vocoder to NSF-HiFi-GAN first, then consider
  more epochs.
- If audible phase artifacts on consonants persist → vocoder issue,
  not model architecture issue.
- If pitch jitters / octave errors → F0 method or pitch range, not
  architecture.
- If timbre is wrong / "not the right person" → dataset is the
  bottleneck (`01-dataset.md`), not model.

## Pointers

- Training run config: `03-training.md`.
- Export to runtime format: `04-export.md`.
- Runtime tuning: `05-runtime.md`.
