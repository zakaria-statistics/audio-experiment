# Runtime Engines — Comparison and Benchmark Plan

**This file corrects an Applio-centric bias in the rest of the
optimization manual.** Applio is one of several realtime voice-conversion
runtimes; it is not necessarily the best for our case. Treat this file
as the reference when re-evaluating runtime choice — not as a
recommendation to switch immediately.

## What "runtime" means here

The runtime is the software that takes a trained model + live mic input
and produces converted audio output, in real time. It includes:

- Audio I/O (PortAudio / ALSA / WASAPI / JACK).
- Block scheduler (how often the model runs).
- Feature extraction (F0, mel).
- Model inference (PyTorch / ONNX / TensorRT).
- Post-processing (gain, EQ).

Different runtimes can use the same trained model (RVC v2 small `.pth`)
but produce different latency / quality / stability characteristics.

## Current runtime: Applio

Pros:

- Clean Web UI (Gradio) for non-CLI users.
- Built-in training + inference + realtime in one tool.
- Active community, frequent updates.
- Supports the model we trained (`ljs_66m_v1.pth`) without conversion.

Cons:

- Realtime path occasionally fragile (dropdown KeyError, PortAudio
  device contention, `audio.md §7.10.5`, §8.7, §8.8).
- The latency display reports **algorithmic latency only**, not
  end-to-end. Misleading without a real measurement methodology.
- Index integration unstable in realtime mode (`audio.md §8.2`).
- Heavy: a Gradio frontend you don't strictly need at runtime.
- torchfcpe debug print spam (`audio.md §7.10.5.b`, our patch in
  `05-runtime.md`).

## Alternative runtime engines

### A. w-okada/voice-changer (VC Client)

**Repository:** github.com/w-okada/voice-changer

**Architecture:** Python server (PyTorch backend) + Electron client.
Supports RVC v1/v2, MMVC, So-VITS-SVC, DDSP-SVC, Beatrice, and others
under a unified UI.

**Latency claim:** ~50–150 ms typical, ~25 ms achievable with low
chunk sizes on a strong GPU.

**Strengths:**

- Multi-architecture: lets you A/B different model types without
  changing tooling.
- Cleanly separates model from UI — server runs headless, client is
  Electron (or web).
- Active community on Discord; frequent updates.
- Has a "performance mode" optimized for low latency.

**Weaknesses:**

- More complex setup (server + client, sometimes a websocket).
- Model loading and switching is slower than Applio.
- Documentation is a mix of Japanese and English.

**Worth benchmarking?** **Yes — top candidate** for replacing Applio
for the realtime path while keeping training in Applio.

### B. RVC-Project original WebUI

**Repository:** github.com/RVC-Project/Retrieval-based-Voice-Conversion-WebUI

**Architecture:** the upstream project Applio forked from. Gradio UI.

**Latency:** offline inference is its primary mode; realtime branch
exists but is less polished than Applio.

**Strengths:**

- Reference implementation; closest to what RVC papers describe.
- Compatible with our exported `.pth` natively.
- Useful for sanity-checking Applio's behavior.

**Weaknesses:**

- Realtime UX poor relative to Applio.
- Less active than Applio in the realtime path.

**Worth benchmarking?** **Only as a baseline reference**, not as a
replacement.

### C. Mangio-RVC-Fork

**Repository:** github.com/Mangio621/Mangio-RVC-Fork

**Architecture:** RVC fork with CREPE F0 support, training tweaks,
and a realtime variant.

**Latency:** similar to RVC original; CREPE F0 adds 5–10 ms vs RMVPE.

**Strengths:**

- CREPE F0 is more accurate than RMVPE on some voice ranges.
- Training improvements that propagated to other forks.

**Weaknesses:**

- Less actively maintained recently (check commit dates).
- Realtime path not as polished as Applio or w-okada.

**Worth benchmarking?** **Only if RMVPE F0 is showing octave errors**
that tighter F0 range tuning (`05-runtime.md`) can't fix.

### D. So-VITS-SVC (Soft-VC + VITS)

**Repository:** github.com/svc-develop-team/so-vits-svc (4.x branch)

**Architecture:** VITS-based, different from RVC. Uses ContentVec or
HuBERT-soft features into a VITS decoder.

**Latency:** comparable to RVC at similar quality settings; VITS
forward pass is heavier but vocoder is lighter.

**Strengths:**

- Sometimes higher quality on singing / expressive speech.
- Different architecture means different artifacts — useful as a
  stylistic alternative.

**Weaknesses:**

- Requires retraining the model in VITS architecture (your RVC
  `.pth` is not compatible).
- More VRAM-hungry during training.
- Smaller community than RVC.

**Worth benchmarking?** **No** for our current goal (we have a
trained RVC model). Reconsider if RVC quality plateaus and we're
willing to retrain.

### E. DDSP-SVC

**Repository:** github.com/yxlllc/DDSP-SVC

**Architecture:** Differentiable Digital Signal Processing — lighter
than RVC/VITS, parameterizes voice via filter/source synthesis.

**Latency:** very low (~10–15 ms achievable).

**Strengths:**

- Lowest VRAM and CPU footprint.
- Lowest latency in this comparison.
- Trains fast.

**Weaknesses:**

- Quality ceiling lower than RVC v2 — usually noticeable on natural
  speech.
- Less identity strength.

**Worth benchmarking?** **Maybe** if latency budget tightens (e.g.,
real-time gaming voice chat). For Teams, RVC quality wins.

### F. Beatrice

**Repository:** github.com/PRO-SEAUNICUS/Beatrice (and forks)

**Architecture:** designed from the ground up for realtime; uses
streaming-friendly features.

**Latency claim:** ~10 ms achievable.

**Strengths:**

- Specifically engineered for live use.
- Lightweight model.

**Weaknesses:**

- Not a drop-in replacement for RVC `.pth`; requires retraining.
- Smaller ecosystem.
- Less mature than RVC.

**Worth benchmarking?** **Only if** you've exhausted RVC tuning and
need lower latency than ~30 ms VM-side.

### G. Custom inference (ONNX / TensorRT export)

**What it is:** export the RVC PyTorch model to ONNX or TensorRT and
run it through a minimal inference loop you write yourself, bypassing
Applio's overhead.

**Latency:** can shave 3–8 ms vs Applio's PyTorch-eager path.

**Strengths:**

- Tightest possible inference loop.
- Removes Applio's framework overhead.
- Production-grade if done right.

**Weaknesses:**

- Significant engineering effort (audio I/O, F0, vocoder all need
  reimplementing).
- TensorRT export has caveats (dynamic shapes, custom ops).
- You become responsible for everything Applio currently does.

**Worth benchmarking?** **Not yet.** Tier-3 effort with Tier-2
returns. Reconsider if/when latency is the dominant remaining
constraint.

## Comparison summary

| Engine | Latency (est. VM-side) | Quality | Setup effort | Notes |
|---|---|---|---|---|
| Applio (current) | 22–25 ms algorithmic | Good | Done | Validated |
| w-okada | 25–35 ms claimed | Same model | 2–4 h | Top alternative |
| RVC original | 30–40 ms | Same model | 2 h | Reference only |
| Mangio Fork | 25–35 ms (RMVPE) / 35–50 ms (CREPE) | Same model + better F0 sometimes | 2 h | Niche |
| So-VITS-SVC | 30–50 ms | Different style | 2–3 d (retrain) | Different architecture |
| DDSP-SVC | 10–15 ms | Lower | 1–2 d (retrain) | Lightest |
| Beatrice | ~10 ms claimed | Lower | 2 d (retrain) | Realtime-first |
| Custom ONNX/TRT | 15–22 ms | Same model | 1–2 weeks | Engineering |

**Recommended evaluation order:**

1. **w-okada/voice-changer** — same model, different runtime, low
   investment. Top candidate to replace Applio's realtime tab while
   keeping training in Applio.
2. **DDSP-SVC** — only if you're willing to retrain and you're chasing
   < 15 ms. For Teams use this is overkill; the Teams network buffer
   dwarfs anything we save here.
3. **Custom ONNX/TRT** — last resort.

## Benchmark plan — what to measure

For a fair comparison, run each candidate against the same:

1. Same trained model (your RVC v2 `.pth`).
2. Same input mic (Plantronics, USB-passthrough).
3. Same output sink (current QEMU virtual HDA → host hw:2,0).
4. Same speech sample read aloud (a fixed 60-s passage).

Measure:

| Metric | Method |
|---|---|
| Algorithmic latency | Engine's own UI display |
| End-to-end mouth-to-jack latency | Click test (see below) |
| Audible quality | Blind A/B listening test on the 60-s recording |
| Stability over 15 min | Soak test (`08-monitoring.md`) |
| VRAM peak | `nvidia-smi` |
| CPU on host | `top` on `pve` |
| Failure modes | Document each |

## End-to-end latency measurement (the real number)

The measurement methodology that actually matters — independent of
which runtime you're on.

### Method 1 — Click loopback test

Cheapest, most accurate of the bunch.

Setup:

1. Borrow a second USB-to-3.5 mm dongle on the **5440** that has
   *both* mic-in (already connected to aux from 7780) and headphone-out.
2. Loop the 5440 headphone-out back into the **7780** Plantronics line
   with a mono jack splitter or an audio recorder app.
3. On the 7780, run a Python script that:
   a. Plays a known click into the Plantronics (e.g., via a small
      speaker pointed at the boom).
   b. Captures the converted audio coming back from the 5440 loopback.
   c. Cross-correlates input vs output to find the time offset.

Practical version, simpler:

1. Place a metronome / smartphone playing a click track in front of the
   Plantronics.
2. Start recording on **both** the VM (capturing raw mic) and the 5440
   (capturing converted output reaching Sound Recorder).
3. Stop after 30 s. Open both in Audacity, align by ear or via
   correlation, measure offset of click peaks.

This gives you the **true mouth-to-Sound-Recorder latency** — which is
what determines how laggy a Teams call will feel.

Expected number with current config: ~45–70 ms.

### Method 2 — Round-trip via Teams

Two-machine setup; needs a second person or a second account.

1. Other person joins a Teams call from elsewhere.
2. They play a click on their side; you hear it on your monitoring
   headphones.
3. You repeat the click via your converted voice.
4. They record their side; measure the offset between their click
   and your converted click in their recording.

Subtract one-way network latency (estimated as half the ping RTT to
their location) to get conversational latency contribution from your
side.

Expected: 150–250 ms total mouth-to-listener depending on network.

### Method 3 — Embedded timestamps (rigorous)

For ongoing telemetry: have the VM script inject an inaudible
high-frequency burst (e.g., 18 kHz sine for 50 ms) at known timestamps
into the model output, recorded at the 5440 with reference clock,
post-process to compute delay.

Engineering: 1–2 days. Worth it for a production system; overkill for
ad-hoc validation.

## How to install w-okada for a quick benchmark

Inside VM 9100, in a fresh venv to avoid colliding with Applio:

```bash
cd ~
python3 -m venv .venv-vc
source .venv-vc/bin/activate
git clone https://github.com/w-okada/voice-changer.git
cd voice-changer/server
pip install -r requirements.txt
# Or use the pre-built docker image; see project docs
```

Run the server, point its UI at our existing `.pth` file:

```bash
python MMVCServerSIO.py -p 18888
```

Open `http://192.168.11.102:18888/` in a browser, configure RVC
backend, point at `/home/ubuntu/Applio/logs/ljs_66m_v1/ljs_66m_v1.pth`,
pick the same audio devices we use in Applio.

Run the same brown-fox sentence test, measure latency via Method 1
above, A/B against Applio.

**Don't run both Applio and w-okada simultaneously** — they'll fight
over PortAudio devices and CUDA contexts.

## When to switch runtimes

Stay on Applio if:

- Latency budget (mouth-to-listener < 200 ms in a real call) is met
  consistently.
- The remaining gap is quality, not latency — that's a model /
  dataset / vocoder issue, not a runtime issue.

Switch to w-okada if:

- Method 1 gives you > 80 ms VM-to-jack latency.
- You're willing to maintain two tools (Applio for training, w-okada
  for inference).
- You want different model architectures (So-VITS-SVC, etc.) for
  experimentation.

Switch to DDSP-SVC / Beatrice if:

- Latency budget tightens to < 50 ms total VM-side.
- You're willing to retrain.
- You accept lower quality ceiling.

## Pointers

- Latency budget breakdown per hop: `00-overview.md`,
  `audio.md §3.1`.
- Why Applio's latency display alone is insufficient: this file's
  "End-to-end latency measurement" section.
- Soak-test framework for any new runtime: `08-monitoring.md`.
- Code patches we'd lose if we leave Applio: `05-runtime.md` patches
  1–3.
