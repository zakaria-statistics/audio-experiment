# RVC local fixes

Upstream: https://github.com/RVC-Project/Retrieval-based-Voice-Conversion-WebUI
Base commit: see `base_commit.txt` (`7ef19867780cf703841ebafb565a4e47d1ea86ff`).

Three local fixes in three files. All present in `local_changes.patch`.

## Fix 1 — matplotlib `tostring_rgb` removed

**File:** `infer/lib/train/utils.py`, function `plot_spectrogram_to_numpy`.

**Symptom:** training crashes with
```
AttributeError: 'FigureCanvasAgg' object has no attribute 'tostring_rgb'
```

**Cause:** `FigureCanvasAgg.tostring_rgb()` was removed in
matplotlib 3.8+.

**Fix:** use `np.asarray(fig.canvas.buffer_rgba())[:, :, :3]` instead.

**When can you drop it:** when upstream RVC fixes spectrogram plotting
for matplotlib ≥3.8. As of base commit, not fixed upstream.

## Fix 2 — Fairseq Dictionary safe-globals (PyTorch 2.6+)

**Files:**
- `infer/modules/train/extract_feature_print.py`
- `infer/modules/vc/utils.py` (function `load_hubert`)

**Symptom:** HuBERT feature extraction or load crashes with
```
_pickle.UnpicklingError: Weights only load failed
```

**Cause:** PyTorch 2.6 changed `torch.load` default to
`weights_only=True`, which refuses to unpickle arbitrary classes.
Fairseq stores a `Dictionary` instance inside the HuBERT checkpoint.

**Fix:** before calling `checkpoint_utils.load_model_ensemble_and_task`,
add Fairseq's `Dictionary` to the safe-globals list:

```python
from fairseq.data.dictionary import Dictionary
import torch.serialization
torch.serialization.add_safe_globals([Dictionary])
```

**When can you drop it:** when upstream RVC pins to PyTorch <2.6 or
calls `torch.load(weights_only=False)` itself, or when Fairseq publishes
a release whose `Dictionary` is registered as safe by PyTorch's
allowlist. Neither is the case as of base commit.
