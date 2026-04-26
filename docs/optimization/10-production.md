# Production Reliability — Recovery, Long-Term, Beneficial Ideas

Things that don't fit the hop-by-hop optimization frame but matter for
making this a system that actually works in production over months,
not a clever demo.

## Reliability principles

1. **Snapshot before every meaningful change.** `qm snapshot` is free
   insurance.
2. **Persistence > one-shot tuning.** Every working config must
   survive a reboot unattended (see `audio.md §3.1` persistence list).
3. **Document the state, not the journey.** Future-you cares about
   "what's the working config" more than "how we got here". Both
   matter, but the state must be readable in 30 s.
4. **Keep two snapshots back at all times.** One for instant rollback,
   one for "the previous instant rollback" in case the first is
   compromised.
5. **Validate every change end-to-end before declaring success.**
   Realtime test → Sound Recorder test → Teams test call.
6. **Listen, don't just measure.** Loss numbers and latency displays
   miss perceptual problems.

## Recovery procedures

### Plantronics reports muted but audio is silent

```bash
# On the user's head:
press the mute toggle button until the headset announces "mute off"
```

If still silent after unmute, check ALSA:

```bash
ssh ubuntu@192.168.11.102 'amixer -c 3 cget numid=3 numid=4'
# numid=3 should be "on", numid=4 should be 12
```

### Pulse default sink/source got reset

```bash
ssh ubuntu@192.168.11.102 \
  'pactl set-default-sink alsa_output.pci-0000_00_01.0.analog-stereo &&
   pactl set-default-source alsa_input.usb-Plantronics_Poly_Voyager_4320_Series_*-00.mono-fallback'
```

If it keeps resetting: check `~/.config/pulse/default.pa.d/01-rvc.pa`
exists and Pulse has been restarted at least once since it was written.

### `module-suspend-on-idle` reappeared

```bash
ssh ubuntu@192.168.11.102 'pactl unload-module module-suspend-on-idle'
```

Verify the persistence file `~/.config/pulse/default.pa.d/01-rvc.pa`
has the `unload-module` line.

### Applio dies and won't restart

```bash
ssh ubuntu@192.168.11.102 'pkill -9 -f "Applio/.venv"; pgrep -af Applio'
# Wait until "applio-gone"
ssh ubuntu@192.168.11.102 'cd ~/Applio && nohup bash -c "source .venv/bin/activate && python app.py" > /tmp/applio.log 2>&1 & disown'
# Wait for port 6969 to bind
until ssh ubuntu@192.168.11.102 'ss -tln | grep -q :6969'; do sleep 2; done
```

### Gradio dropdown wedged

Hard-refresh browser (Ctrl+Shift+R) on Applio page. If still wedged,
restart Applio (above).

### VM 9100 won't start

```bash
qm status 9100
qm stop 9100
qm start 9100
```

If `internal-error`:

```bash
/usr/local/sbin/aer-mask-rvc-gpu.sh
qm stop 9100 && qm start 9100
```

If still failing: `qm rollback 9100 realtime_teams_validated`.

### Host CPU pinned at 100 % during a call

Check what's running:

```bash
top -b -n 1 | head -20
```

If a runaway VM other than 9100, stop it (`qm stop <id>`). If 9100
itself is the culprit, restart Applio (above) — usually fixes a
runaway feature-extractor stall.

### Network outage on 5440 mid-call

Out of scope of this pipeline. But make sure the call gracefully
re-establishes by:

- Wired Ethernet (drastically reduces this scenario).
- Teams call survives a 5–10 s outage with audio reconnect.

### Voice quality suddenly degraded

Don't change settings randomly. Triage:

1. Is the Plantronics in correct position? Boom rotated correctly?
2. Did Teams update overnight and re-enable noise suppression?
3. Is `nvidia-smi` showing thermal throttle (GPU temp > 85 °C)?
4. Did Applio's process get OOM-killed and respawn? Check `dmesg`.

If none, roll back: `qm rollback 9100 realtime_teams_validated` and
re-validate.

## Long-term reliability tooling

### Snapshot rotation

Don't accumulate snapshots indefinitely. Pattern:

- Always keep `realtime_teams_validated` (production rollback).
- Always keep `pre_<latest_change>` (most recent rollback).
- Delete older `pre_*` snapshots after 2 weeks of stable operation.

```bash
qm listsnapshot 9100
qm delsnapshot 9100 <name>
```

### Scheduled health checks

Cron job on `pve` runs `rvc-soak.sh` weekly with the user reading aloud
for 5 min. Compares VRAM, latency, and a 30 s audio sample to baseline.
Alerts via mail/Slack/whatever channel exists if it fails.

Skeleton:

```cron
# Sunday 09:00 — weekly health check (manual: requires user reading aloud)
# Use a calendar reminder, not an unattended cron.
```

Realistically: a weekly **manual** soak test is more honest than
unattended automation, because the audio result needs human ears.

### Backups

Per `04-export.md`, frozen model copies live in
`~/rvc-mvp/final_models/`. Rsync these to external storage monthly.

For the VM disk: Proxmox vzdump. Schedule:

```bash
# /etc/pve/jobs.cfg
vzdump:
  schedule mon 03:00
  storage local
  vmid 9100
  mode snapshot
  compress zstd
  prune-backups keep-last=4
```

Four weekly backups gives a month of recovery.

For datasets: separate concern — keep on external NAS or similar. If
the dataset is small (< 5 GiB), commit a sha256 manifest to git so you
can verify restored copies.

### Documentation discipline

After any non-trivial change:

1. Update `audio.md`. State first; debug history second; rationale third.
2. Update memory under `/root/.claude/projects/-root-audio-experiment/memory/`.
3. Tag the commit if it's a milestone:
   ```bash
   git tag -a phaseN-<descriptor> -m "..."
   ```

If three sessions go by without doc updates, it means you've stopped
treating it as production. Re-establish the discipline.

## Beneficial ideas — not in core pipeline

### Idea 1 — Voice-activity-detection layer for power saving

Currently Applio runs the model continuously. Adding a VAD pre-stage
(simple energy-threshold or silero-vad) so the GPU only runs during
actual speech could:

- Reduce GPU power draw (and heat) by 60–80 % across a typical call.
- Shrink VRAM peak (no idle buffers).
- Cost: 1–2 ms VAD latency, occasional VAD misfires on whispered
  consonants.

Worth it when running 8-hour conference days.

### Idea 2 — Local audio recording for review

Always-on local recording of (a) raw mic and (b) converted output to
two parallel WAV files. Lets you A/B after a call to identify what
sounded weird in real-time vs in retrospect.

```bash
parec -d <mic-source> --channels=1 --rate=48000 --format=s16le \
  ~/recordings/$(date +%F-%H%M)-mic.wav &
parec -d <hda-monitor-source> --channels=2 --rate=48000 --format=s16le \
  ~/recordings/$(date +%F-%H%M)-out.wav &
```

Disk usage: ~700 MB / hour for stereo 48 k. Auto-prune to keep last
7 days.

### Idea 3 — Multiple target speakers on one model

If you train multiple speaker IDs in one RVC model, you can switch
identity per call (same plumbing, different speaker selection). Useful
if you have a "work voice" and a "casual voice" target.

Not currently feasible with our `ljs_66m_v1`-style single-speaker
setup. Requires retraining with multi-speaker dataset structure.

### Idea 4 — Pitch / timbre presets per call type

Save Applio settings as presets (pitch, F0 algo, vocoder, gains) so
you can switch personas without re-tuning each time.

Applio has some preset infrastructure; verify it covers all the knobs
you tune, otherwise add a wrapper script that writes presets to
Applio's config files and reloads.

### Idea 5 — Move the cross-machine hop to digital

Per `09-hardware.md` Alt B — replace the 3.5 mm cable with an
audio-over-IP path (Dante, NDI, or a custom UDP receiver on the 5440
+ VB-Cable). Quality and latency win. Engineering cost real.

### Idea 6 — Latency self-measurement

Periodically inject an inaudible click at the input and measure when
it appears at the 5440 (via the loopback recording from Idea 2). Lets
you alert on latency drift without needing the user to say "feels
slow". Requires careful filter design to keep the click inaudible.

### Idea 7 — Failure-mode dashboard

Streamlit / Grafana page that surfaces the metrics from
`08-monitoring.md` in real time, with red/green status. Lets you
glance at it during a meeting if something feels off.

## What "production-ready" looks like for this system

- 95th-percentile uptime over 30 days: > 95 % of attempted call
  starts result in clean audio.
- Median latency in a Teams call: < 200 ms mouth-to-listener.
- VM uptime: > 7 days between unscheduled reboots.
- Voice quality: subjectively > 8/10 on identity match (target
  speaker), > 7/10 on naturalness, > 9/10 on artifact freedom.
- Time to recover from any single-component failure: < 5 min from
  noticing to back-on.
- Documented rollback path exists and has been tested at least once.
- All persistence files exist and survive a host + guest reboot.

## What we have today (2026-04-26)

- ✅ End-to-end audio path validated (Teams test call clean).
- ✅ Persistence applied (snapshot, alsactl, Pulse config files).
- ✅ Documentation source-of-truth current (`audio.md`).
- ✅ Snapshot ladder: `verified_audio_aer_fixed` →
  `pre_hda_passthrough` → `realtime_teams_validated`.
- ⏳ Soak-test framework: not yet automated; `08-monitoring.md`
  has a manual script.
- ⏳ Quality target speaker: still on `ljs_66m_v1` (proxy speaker, not
  target). Per `00-overview.md` Tier 1.
- ⏳ Recovery drill: procedures documented but not tested under
  pressure.
- ⏳ Vocoder upgrade: HiFi-GAN → NSF-HiFi-GAN deferred.

## Roadmap (one possible ordering)

| Phase | Effort | Returns | Dependencies |
|---|---|---|---|
| 1. Vocoder swap NSF-HiFi-GAN | 0.5 d | Quality ↑ | None |
| 2. Tighten QEMU buffer + measure | 0.5 d | Latency −10 ms | None |
| 3. Wire Ethernet on 5440 | 0.1 d | Conversational latency ↓ | Hardware |
| 4. Run formal soak test | 1 d | Confidence ↑ | None |
| 5. Record target-speaker dataset | 2–3 d | Identity ↑↑ | Speaker availability |
| 6. Train at 40 k, 120 epochs | 1 d GPU | Identity ↑↑ | Phase 5 |
| 7. Validate, deploy new model | 0.5 d | (delivers gains) | Phase 6 |
| 8. Snapshot & tag `realtime_v2_validated` | 0.1 d | (locks in win) | Phase 7 |
| 9. (Optional) Bare-metal Linux migration | 2 d | Latency −5 ms | All above stable |

## Pointers

- The complete operational source-of-truth: `/root/audio-experiment/audio.md`.
- This optimization manual: `docs/optimization/`.
- Memory for future Claude sessions:
  `/root/.claude/projects/-root-audio-experiment/memory/`.
- Recordings, raw inputs, frozen models:
  `/root/audio-experiment/recordings/`,
  `~/rvc-mvp/dataset/`,
  `~/rvc-mvp/final_models/` (inside VM).
