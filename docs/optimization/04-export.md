# Export Phase — Format Selection, Validation, Deployment

A trained model is only useful when it's in the right format, in the
right place, validated end-to-end, and tagged for rollback.

## Two file types Applio cares about

| File | Purpose | Source |
|---|---|---|
| **Small `.pth`** | Runtime model. Loaded at inference. ~50–100 MB. | Auto-saved at each `save_every_epoch` to `~/Applio/assets/weights/<model>.pth`. |
| **`.index` (Faiss)** | Speaker-feature retrieval. Improves similarity *if* the realtime path can use it stably. | Generated separately via Applio's "Index" step. |

The full training checkpoints (`G_<step>.pth`, `D_<step>.pth`) are
**not** runtime artifacts — they're for resuming training.

## What to export

After training:

1. **Best small `.pth` chosen by listening to per-epoch saves**, not by
   lowest loss. Copy to a stable name:
   ```bash
   cp ~/Applio/assets/weights/alex_v1_e80_s<step>.pth \
      ~/Applio/assets/weights/alex_v1.pth
   ```
2. **Matching `.index`** if you plan offline-only inference. For
   realtime use, the index is currently a liability (`audio.md §8.2`)
   — generate it but don't load it.
3. **Config file** from `~/Applio/logs/<model>/config.json` — needed
   to reproduce.

## Where files must live for Applio to find them

Applio is picky about paths. The runtime layout that works:

```
~/Applio/
├── logs/
│   └── alex_v1/
│       ├── alex_v1.pth                 # Small exported model
│       ├── trained_*.index             # Index (optional)
│       └── config.json                 # Training config
└── assets/
    └── weights/
        └── alex_v1.pth                 # Same model copied here
```

Yes, the model needs to be in **both** `~/Applio/logs/<model>/` (so
Applio's UI shows it as available) and `~/Applio/assets/weights/`
(legacy path some Applio code paths still read).

## Frozen / production copies

Keep frozen copies outside the Applio tree so an Applio update or
disk-full event can't lose them:

```
~/rvc-mvp/final_models/
├── alex_v1_e80.pth
├── alex_v1_e80.index
└── alex_v1_e80.manifest.txt   # sha256, training args, dataset version
```

Frozen-copy procedure:

```bash
SRC=~/Applio/assets/weights/alex_v1.pth
DST=~/rvc-mvp/final_models/alex_v1_e80.pth
cp -p "$SRC" "$DST"
sha256sum "$DST" > "$DST.sha256"

# Manifest
cat > "$DST.manifest.txt" <<EOF
model: alex_v1
epoch: 80
trained: $(date -u +%Y-%m-%dT%H:%M:%SZ)
dataset: dataset_alex_85m_40k_v1
applio_commit: $(cd ~/Applio && git rev-parse HEAD)
sha256: $(sha256sum "$DST" | awk '{print $1}')
EOF
```

## Validation before deployment

Before swapping a new model into production, run this checklist:

### 1. Offline inference smoke test

```bash
cd ~/Applio && source .venv/bin/activate

python core.py infer \
  --input_path ~/voice-prep/heldout/sample01.wav \
  --output_path /tmp/infer_test.wav \
  --pth_path ~/Applio/logs/alex_v1/alex_v1.pth \
  --index_path "" \
  --f0_method rmvpe \
  --pitch 0 \
  --filter_radius 3 \
  --rms_mix_rate 0.25 \
  --protect 0.33

aplay /tmp/infer_test.wav   # listen
```

Expectations:

- No tracebacks, no `KeyError: 'config'`.
- Output WAV exists and is non-zero length.
- Voice clearly resembles target identity.
- No clipping, no DC offset.

### 2. Realtime smoke test

Inside Applio Realtime tab:

- Pick the new model.
- Plantronics in, `pulse (ALSA)` out (per `audio.md §7.10.6`).
- Speak the brown-fox sentence.
- Verify `/tmp/applio.log` shows no `Error opening` lines.
- Latency display still 22–25 ms.
- 5440 Sound Recorder captures clean output.

### 3. A/B comparison vs current production model

Record the same sentence through both models back-to-back. Listen
side-by-side in headphones. Decide on **identity**, **naturalness**,
and **artifacts** independently. Don't deploy a model that wins on
loss but loses on perceived quality.

### 4. Soak test (mini)

Run the new model for 15 min continuous in Applio Realtime. Watch:

- `nvidia-smi -l 5` — VRAM stable, no creep.
- `free -h` — swap not growing.
- Applio latency display — stays in band.
- Background `dmesg --follow` — no kernel messages.

If clean, it's eligible to deploy.

## Deployment

When validation passes:

1. **Snapshot the VM first** — `qm snapshot 9100 pre_<model>_deploy`.
2. **Update the symlink / canonical name** if you keep one:
   ```bash
   ln -sf alex_v1_e80.pth ~/Applio/logs/production/current.pth
   ```
   (Optional — Applio can also read the model name directly. Symlink
   pattern lets you swap models without changing UI selections.)
3. **Update `audio.md §4.3`** with the new model name, dataset, epoch,
   and frozen path.
4. **Test on Teams** before declaring deployed.
5. **Snapshot post-deploy** — `qm snapshot 9100 <model>_deployed`.

## Rollback

If a deployed model misbehaves:

1. Stop Applio in the VM.
2. Repoint to the previous model:
   ```bash
   ln -sf alex_v1_e80.pth ~/Applio/logs/production/current.pth
   ```
   (Or update Applio's UI selection.)
3. Restart Applio.
4. If the previous model also fails (deeper plumbing issue):
   `qm rollback 9100 realtime_teams_validated` — reverts to the
   last known good full state.

## Index files — what to do with them

Even though we don't load the index live, generate and keep it:

- Useful for offline batch inference.
- Lets future Applio versions (with fixed realtime index path) drop
  it in without re-training.
- Generated via Applio's training tab "Generate Index" button or:
  ```bash
  python core.py index \
    --model_name alex_v1 \
    --rvc_version v2 \
    --index_algorithm "Auto"
  ```

Frozen-copy the index alongside the model.

## Versioning tags

When a model is good enough to be the new production:

```bash
git -C /root/audio-experiment tag -a model-alex_v1_e80 \
  -m "Production model alex_v1 epoch 80 deployed 2026-XX-XX"
```

Commit any updates to `audio.md` first. Tag points to the commit that
documents the model — gives you a navigable history of "what was in
production when".

## Pointers

- Generating the dataset that feeds export: `01-dataset.md`.
- Choosing the architecture that this exports from: `02-model-selection.md`.
- How the exported file is consumed at runtime: `05-runtime.md`.
