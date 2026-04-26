# Training Phase — Hyperparameters, Monitoring, Gotchas

How to take a prepared dataset (per `01-dataset.md`) and a chosen model
config (per `02-model-selection.md`) into a deployable model.

## Hardware — what RTX 2000 Ada (8 GiB) actually allows

| Sample rate | Batch size | VRAM peak | Time per epoch (66 min data) |
|---|---|---|---|
| 32 kHz | 16 | ~5 GiB | ~2.5 min |
| **40 kHz** | **12** | **~6.5 GiB** | **~3.5 min** (our baseline) |
| 48 kHz | 8 | ~7 GiB | ~5 min |

Stay under ~7 GiB peak to leave headroom for OS / Pulse / monitoring.
Our `ljs_66m_v1` ran at 40 k batch 12 cleanly.

## Recommended hyperparameters

| Param | Recommended | Notes |
|---|---|---|
| Pre-trained base | `pretrained_v2/f0G40k.pth`, `f0D40k.pth` | Always start from base. |
| Sample rate | 40000 | Matches dataset. |
| Batch size | 12 | Adjust down if OOM. |
| Total epochs | **100–150** | Our `ljs_66m_v1` stopped at 50 — leaving quality on the table. |
| Save every | 10 epochs | Lets you compare across training. |
| Cache GPU | Yes | Significant speed-up on small datasets. |
| Save latest only | No (keep epoch checkpoints) | You'll want to compare. |
| Pitch guidance | Yes (RMVPE F0) | Required for natural-sounding speech. |
| Augmentation | Pitch ±2 semitones, noise σ=0.005 | Generalizes; reduces overfitting on small data. |

## Training command (Applio CLI inside VM 9100)

```bash
cd ~/Applio && source .venv/bin/activate

python core.py train \
  --model_name "alex_v1" \
  --rvc_version "v2" \
  --save_every_epoch 10 \
  --save_only_latest False \
  --save_every_weights True \
  --total_epoch 120 \
  --sampling_rate 40000 \
  --batch_size 12 \
  --gpu 0 \
  --pitch_guidance True \
  --pretrained True \
  --custom_pretrained False \
  --g_pretrained_path "rvc/models/pretraineds/pretrained_v2/f0G40k.pth" \
  --d_pretrained_path "rvc/models/pretraineds/pretrained_v2/f0D40k.pth" \
  --overtraining_detector True \
  --overtraining_threshold 50 \
  --cleanup False \
  --cache_data_in_gpu True
```

Training writes to `~/Applio/logs/alex_v1/`. Per-epoch checkpoints land
in `assets/weights/alex_v1_e<N>_s<step>.pth` and the small exported
`alex_v1.pth` updates at each save.

## Live monitoring

In a second terminal:

```bash
# GPU usage and thermal
nvidia-smi -l 5

# Loss curves via TensorBoard (Applio writes one)
tensorboard --logdir ~/Applio/logs/alex_v1/eval --bind_all --port 6007
# View at http://<vm-ip>:6007
```

Watch for:

- **G/total_loss** trending down then plateauing.
- **D/total_loss** roughly stable (GAN balance).
- **Mel-spec sample audio** at each save — listen to a few; you should
  hear identity emerge between epoch 30 and 60 (depends on data).
- **VRAM steady-state** — if it climbs across epochs, suspect a leak;
  restart training from the latest checkpoint.

## Stop criteria

Stop when *any* of these is true:

1. Validation loss plateaus for 30+ epochs (Applio's
   `--overtraining_detector` handles this).
2. Audio samples at successive checkpoints are indistinguishable.
3. You hear the model start to "memorize" — the phonetic content of
   training prompts leaking into output. This means overfitting.

Past 150 epochs is rarely useful at our data scale (60–120 min). More
data > more epochs.

## Schedule recommendation

Don't use a fixed schedule. Save every 10 epochs and **listen to
checkpoints**. Pick the best by ear, not by lowest loss. The
relationship between loss and perceptual quality is not monotonic past
~epoch 40.

## Augmentation — when to enable

Enable augmentation when:

- Dataset is < 90 min total.
- Recordings come from a single session / single mic position.
- You hear the model "lock" on training-set acoustic environment (room
  reverb leaks into output).

Disable augmentation when:

- Dataset is > 3 h and already diverse.
- You're chasing maximum naturalness on a single, controlled
  recording environment.

Applio's augmentation knobs live in the training tab; not all forks
expose them. If yours doesn't, the python-side prep can pre-augment
the dataset before training (dupe + pitch-shift + noise).

## Gotchas (lessons from prior runs)

1. **Don't use raw `G_<step>.pth` as the runtime model.** Applio loads
   the *exported small* `.pth` from `assets/weights/`, not the full
   training checkpoint. Loading raw checkpoint produces
   `KeyError: 'config'`. See `audio.md §4.4`.

2. **Index file generation is independent of model training.** It runs
   at the end of training in some Applio versions, separately in
   others. Currently the **realtime path with index is unstable** —
   keep the index file, but don't load it live. See `audio.md §8.2`.

3. **`weights_only=True` in torch.load strips `config` key.** Applio
   ships a patch (`weights_only=False`) — make sure it's applied if
   you upgrade Applio. Patch lives in `patches/applio/` for our
   project.

4. **Don't train two runs simultaneously on the same GPU.** Even with
   memory available, the cuDNN workspace allocator collides and
   produces sporadic NaN losses.

5. **Cache GPU + small dataset = OOM at epoch 1.** If you OOM on the
   first epoch with `cache_data_in_gpu=True`, drop batch size by 4
   or disable caching.

6. **Don't checkpoint to a network drive.** Per-epoch saves at 40 k
   batch 12 are ~50 MB each, written every few minutes — local SSD
   only.

## Validation set — should you split?

Applio's training is GAN-style and doesn't make rigorous use of
held-out validation. It samples a small eval batch each save period
and writes audio + loss. That's enough for our use case **if you
listen to the eval audio**. A separate held-out validation set adds
complexity for marginal benefit at this scale.

If you want a proper held-out: hold back 5–10 % of the dataset, run
`core.py infer` on those held-out files at each saved checkpoint,
listen, and pick the best.

## Reproducibility

For each training run, stash:

- `config.json` from `~/Applio/logs/<model>/config.json`.
- The exact training command line.
- Pre-trained base hashes:
  ```bash
  sha256sum ~/Applio/rvc/models/pretraineds/pretrained_v2/f0*40k.pth
  ```
- Dataset version + sha256 of its tarball.
- Git commit of Applio (`git rev-parse HEAD`).

Drop these into `~/rvc-mvp/runs/<model_name>/manifest.txt`. Lets you
reproduce or audit later.

## When to start a new training vs continue an old one

Continue (load latest checkpoint) when:

- You added more data of the same speaker.
- You want more epochs on the same dataset.

Start fresh when:

- Sample rate changed.
- Encoder or vocoder changed (vocoder is independent — see below).
- Speaker changed (different person).
- Architecture (v1 vs v2) changed.

Vocoder swap (HiFi-GAN ↔ NSF-HiFi-GAN) **does not require retraining**
— vocoders in RVC v2 / Applio are model-independent. See
`02-model-selection.md`.

## Pointers

- What the trained artifacts are and where they go: `04-export.md`.
- Tuning the *runtime* settings of the resulting model: `05-runtime.md`.
- Long-running training stability: `08-monitoring.md` (similar
  techniques apply to long inference sessions).
