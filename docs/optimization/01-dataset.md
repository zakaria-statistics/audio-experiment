# Dataset — Format, Type, Duration, Prep Pipeline

Dataset quality is the single biggest lever on identity and naturalness.
Everything downstream is bounded by what the model can learn from this.

## Format

| Property | Required | Why |
|---|---|---|
| Container | WAV (RIFF) | RVC's prep loaders expect WAV. MP3/OGG must be re-encoded losslessly first. |
| Bit depth | 16-bit (PCM int16) | Standard. 24-bit ingestible but truncates. |
| Sample rate | **40000 Hz** (recommended) | RVC v2 supports 32 k / 40 k / 48 k. 40 k is the quality/VRAM sweet spot. Our `ljs_66m_v1` ran at 40 k via Applio's preset. |
| Channels | **Mono** | RVC trains on a single voice channel. Stereo is downmixed during prep. |
| Loudness | -23 LUFS integrated, -1 dBTP true peak | Industry-standard speech loudness; prevents clipping during augmentation. |
| Silence | Trimmed to ≤200 ms head/tail per clip | Long silences waste training cycles and confuse the F0 extractor. |

## Type — what to record / collect

### Best: target-speaker studio-grade recordings

If the goal is to sound like a specific person:

- One-person, no background noise, no music.
- Plosive-controlled (mic with pop filter, or boom 2 finger-widths
  off-axis).
- Single environment (consistent room reverb).
- Read prompts in **the speaker's natural register** — not "performed",
  not whispered, not declamatory. Natural prosody is what you want.

### Acceptable: clean podcast / audiobook of the target speaker

If you can't record fresh material, podcast/audiobook clips work *if*:

- Music intros / outros / interstitials are removed.
- Multi-speaker passages are excluded — single-speaker only.
- Compression / EQ artifacts are minimal (avoid heavy "broadcast"
  processing).
- Source is at least 44.1 kHz / 16-bit before any processing.

### Fallback: proxy speaker (LJ Speech, etc.)

What our `ljs_66m_v1` baseline used. Produces a generic clean voice in
that speaker's identity. **Will not give you "your target person" —
only "a clean female reader voice"**. Useful for plumbing validation
(which it served well) but not the right end-state model.

## Duration

| Total clean speech | Identity strength | Naturalness | Notes |
|---|---|---|---|
| < 20 min | Weak; clearly off-target | OK | Prototype only. Not for production. |
| 30–60 min | Solid identity match | Good | **Practical minimum** for production. |
| 60–120 min | Strong identity, prosody learned | Very good | Sweet spot. |
| 2–5 h | Marginal additional gain | Marginal | Diminishing returns; consider better data, not more. |
| > 5 h | Risk of overfitting to specific phrases | Variable | Only useful if dataset is genuinely diverse. |

Our `ljs_66m_v1` is at 66 min — solid. Pushing to 120 min or, more
importantly, **swapping to actual target-speaker material**, is the
next step.

## Per-clip duration

| Length | Use |
|---|---|
| < 2 s | Skip — F0 extractor and feature aligner produce noise on tiny clips. |
| 3–8 s | **Ideal**. Long enough for context, short enough for batch packing. |
| 8–15 s | OK. Prep tools usually segment automatically. |
| > 15 s | Slice into smaller pieces during prep. |

## Recording setup recommendations (target-speaker)

If you're recording the target person fresh:

1. **Mic:** condenser if quiet room available (e.g., AT2020, Rode NT-1A);
   broadcast dynamic if room is noisy (Shure SM7B, RE320). Avoid
   headset mics — they have non-flat response curves that the model
   will learn and re-emit during conversion.
2. **Interface:** Focusrite Scarlett Solo / 2i2 or MOTU M2. Avoid
   integrated laptop interfaces.
3. **Levels:** peaks at -6 dBFS, average -18 to -20 dBFS. No
   normalization or compression at recording time — leave that for
   prep.
4. **Room:** carpet, soft furnishings, away from walls. Closet with
   clothes works in a pinch.
5. **Position:** mic 8–12 in. from mouth, slightly off-axis to avoid
   plosives. Consistent across sessions.
6. **Content:** mix of read prompts, semi-scripted monologue, and
   conversational replies. Variety in prosody is more valuable than
   variety in vocabulary.
7. **Sessions:** record over 2–3 sessions on different days (small
   voice variations average out → more robust model).

## Prep pipeline

Goal: take raw recordings → clean, segmented, normalized 40 kHz mono
WAVs ready for RVC training.

### Step-by-step (commands assume `~/voice-prep` workdir)

```bash
mkdir -p ~/voice-prep/{raw,trimmed,normalized,segmented,final}

# Step 1 — convert/copy everything to WAV mono 40 kHz
for f in ~/voice-prep/raw/*; do
  ffmpeg -y -i "$f" -ac 1 -ar 40000 -c:a pcm_s16le \
    "~/voice-prep/trimmed/$(basename ${f%.*}).wav"
done

# Step 2 — loudness-normalize to -23 LUFS
for f in ~/voice-prep/trimmed/*.wav; do
  ffmpeg -y -i "$f" \
    -af "loudnorm=I=-23:TP=-1:LRA=7,asetnsamples=n=40000" \
    "~/voice-prep/normalized/$(basename $f)"
done

# Step 3 — trim leading/trailing silence
for f in ~/voice-prep/normalized/*.wav; do
  ffmpeg -y -i "$f" \
    -af "silenceremove=start_periods=1:start_silence=0.2:start_threshold=-40dB:detection=peak,areverse,silenceremove=start_periods=1:start_silence=0.2:start_threshold=-40dB:detection=peak,areverse" \
    "~/voice-prep/segmented/$(basename $f)"
done

# Step 4 — segment into 6-second chunks (RVC tooling does this too,
# but explicit control is cleaner)
for f in ~/voice-prep/segmented/*.wav; do
  ffmpeg -y -i "$f" -f segment -segment_time 6 -c copy \
    "~/voice-prep/final/$(basename ${f%.wav})_%03d.wav"
done
```

### Cleanup pass (manual)

After scripted prep:

1. **Spot-check 10 random clips** — listen for clipping, plosives, room
   noise. Delete anything that sounds bad.
2. **Spectrogram inspection** (Audacity / Sonic Visualiser) — look for:
   - Notch filters / EQ artifacts (wrong; means source was mastered)
   - Hum at 50/60 Hz or harmonics (ground loop in recording)
   - Clipping (flat tops in waveform)
3. **Listen for foreign words / language switches** — RVC will learn
   them as part of the speaker's "voice" if frequent.

## Validation before training

Before you launch a long training run, verify:

```bash
# Total duration
soxi -D ~/voice-prep/final/*.wav | awk '{s+=$1} END {print s/60, "minutes"}'

# Distribution of clip lengths
for f in ~/voice-prep/final/*.wav; do soxi -D "$f"; done | \
  awk 'BEGIN{print "len"} {print}' | \
  python3 -c "import sys,statistics; xs=[float(l) for l in sys.stdin if l.strip() and l.strip()!='len']; \
    print(f'count={len(xs)} mean={statistics.mean(xs):.2f}s median={statistics.median(xs):.2f}s min={min(xs):.2f}s max={max(xs):.2f}s')"

# Sample-rate consistency
file ~/voice-prep/final/*.wav | grep -v "40000 Hz" || echo "all 40k OK"
```

Expect: 30–120 min total, mean 5–8 s per clip, all 40 kHz mono.

## Consent / legal

- **Document explicit consent** from the target speaker for both
  training and the conversion use case. Save signed consent alongside
  the dataset.
- For Microsoft Teams use: confirm consent of meeting participants
  per `audio.md §1.1` ("consent-based"). Voice conversion in calls
  without disclosure is in murky legal territory in many jurisdictions.
- Treat the dataset as PII. Don't commit it to git.

## Dataset versioning

When the dataset changes, name it:

```
dataset_<speaker>_<duration>_<rate>_v<n>
e.g. dataset_alex_85m_40k_v1
```

Keep a `dataset.json` per version with: source, duration, prep tool
versions, consent file path. Lets you reproduce the model from the
dataset later.

## Pointers to other docs

- Training that consumes this dataset: `03-training.md`.
- How model architecture interacts with sample rate / dataset:
  `02-model-selection.md`.
