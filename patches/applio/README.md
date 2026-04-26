# Applio local fixes

Upstream: https://github.com/IAHispano/Applio
Base commit: see `base_commit.txt` (`aef32329eba36ae860441744240806588b0ba9fd`).

Two **real** local fixes. Other entries in `local_changes.patch` are
noise from the install process (Windows `.bat` file deletions and shell
script `chmod +x` mode flips); they don't need to be re-applied
deliberately, just left as-is on a fresh clone.

## Fix 1 — Bind Gradio on `0.0.0.0:6969`

**File:** `app.py`, function `launch_gradio`.

**Symptom:** Applio is unreachable from outside the VM. It binds to
`127.0.0.1:6969` only, so `http://<vm-ip>:6969` does not respond.

**Cause:** Applio's CLI / entrypoint passes the configured server
address; for a fresh clone with no config that's loopback.

**Fix:** override the function arguments at the top of `launch_gradio`:

```python
def launch_gradio(server_name: str, server_port: int) -> None:
    server_name = "0.0.0.0"
    server_port = 6969
    # ... existing code ...
```

**Cleaner long-term replacement:** use Applio's `--listen` /
`--port` CLI flags, or set environment variables. The hard-coded
override is a debugging shortcut, not a permanent fix.

## Fix 2 — `weights_only=False` in VoiceConverter load

**File:** `rvc/infer/infer.py`, class `VoiceConverter`, method that
calls `torch.load(weight_root, map_location="cpu", weights_only=...)`.

**Symptom:** loading the exported runtime model fails with
```
KeyError: 'config'
```

**Cause:** PyTorch 2.6+ defaults `torch.load(..., weights_only=True)`,
which strips non-tensor checkpoint structure (`config`, `info`, `sr`,
`f0`, `version`). Applio's loader then cannot find `config` and dies.

**Fix:** explicitly set `weights_only=False`:

```python
self.cpt = (
    torch.load(weight_root, map_location="cpu", weights_only=False)
    if os.path.isfile(weight_root)
    else None
)
```

**Security note:** `weights_only=False` allows arbitrary code execution
during unpickling. Only safe for trusted model files (your own training
output). Do not load arbitrary `.pth` files from the internet with this
patch in place.

**When can you drop it:** when Applio upstream switches to a checkpoint
format that round-trips through `weights_only=True` cleanly, or when
they explicitly set `weights_only=False` themselves with a trust note.

## Other entries in the diff (not real fixes)

- `assets/config.json` — runtime state (last-selected model). Not a
  patch; will regenerate from your usage.
- Windows `.bat` deletions (`assets/zluda/*.bat`, `run-applio.bat`,
  `run-install.bat`, etc.) — irrelevant on Linux. The deletions
  happened during install on the VM; you can ignore them.
- `run-applio.sh` / `run-install.sh` mode change `100644 → 100755`
  — install made them executable. Re-applying this is automatic on
  a fresh clone after `chmod +x`.
