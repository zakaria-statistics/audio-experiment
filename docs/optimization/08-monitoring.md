# Monitoring, Soak Testing, Pre-Call Checklist

Production reliability comes from catching drift before it bites you
during a real call. This file covers what to watch, how to soak-test,
and what to verify before any high-stakes meeting.

## Latency — what's actually measured vs what isn't

**Important caveat (added 2026-04-26 after user correction):** The
Applio UI's "22–25 ms" display reports **algorithmic latency only** —
the model + Applio's internal block buffering. It does **not** include:

- PulseAudio source/sink buffering (~5–10 ms total).
- QEMU virtual ALSA backend buffer (currently ~21 ms).
- Host ALSA → ALC289 codec → 3.5 mm jack (~1–2 ms).
- 5440 USB ADC + Windows audio stack (~10–15 ms).
- Teams capture / encode / network / decode (50–150 ms typical, the
  dominant term).

A realistic mouth-to-listener number on a real call is 150–250 ms.
The Applio display is a useful invariant to monitor for drift —
**not** a latency budget for the whole pipeline.

The Microsoft Teams "Make a test call" feature is **not** a latency
measurement either: it's a record-then-replay flow. It only proves
that Teams accepts the converted audio cleanly; it tells you nothing
about conversational latency.

True end-to-end latency measurement methodology lives in
`11-runtime-engines.md` ("End-to-end latency measurement"). Use it
when:

- You change a buffering knob (QEMU, Pulse, Applio block size).
- You swap a hardware component (DAC, cable, network path).
- You suspect drift (sudden "feels laggier" complaint from call
  partners).

## What to monitor — the four layers

### Layer 1 — VM-side audio path health

| Metric | Tool | Healthy range | Alert if |
|---|---|---|---|
| GPU VRAM | `nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits` | 4–7 GiB during conversion | Climbing unbounded over 15 min (leak) |
| GPU temp | `nvidia-smi -q -d TEMPERATURE` | < 75 °C | > 85 °C sustained |
| GPU utilization | `nvidia-smi --query-gpu=utilization.gpu --format=csv` | 30–60 % during speech | 100 % constant (model can't keep up) |
| Pulse sink-input latency | `pactl list sink-inputs` | < 50 ms | > 100 ms |
| Applio UI latency reading | Realtime tab | 22–25 ms (current baseline) | > 40 ms |
| Audio xruns | `dmesg`, `journalctl -k` | None | Any "underrun" / "xrun" lines |
| Swap usage | `free -h` | 0 | Any swap touched |
| Host CPU | `top` on `pve` | < 50 % | Sustained > 80 % |

### Layer 2 — Application stability

| Metric | Tool | Watch for |
|---|---|---|
| Applio process | `pgrep -af python.*app.py` | Process disappears or respawns |
| Log error count | `grep -cE 'error\|Error\|Traceback' /tmp/applio.log` | Sudden growth |
| New PortAudio errors | `grep -E 'PaErrorCode\|PaAlsa' /tmp/applio.log` | Any new occurrences |
| Pulse module list | `pactl list modules short` | `module-suspend-on-idle` reappears (unloaded persistence broken) |
| Active sink-input from Applio | `pactl list sink-inputs` | Empty during speech (output stream died) |

### Layer 3 — Cross-machine integrity (5440)

| Metric | Tool | Watch for |
|---|---|---|
| 5440 Sound Recorder reference test | Manual, weekly | Recording quiet/loud/distorted vs baseline |
| Aux cable continuity | Visual, after relocation | Crimp, fraying |
| Windows mic level | Sound settings | Drift away from 80–100 % |
| Teams DSP toggles | Teams Settings → Devices | Auto-reverted to Auto/On after Teams update |

### Layer 4 — Network / Teams behavior

| Metric | Tool | Watch for |
|---|---|---|
| Teams call reliability | Teams Settings → Make a test call | Robotic / dropouts on test call |
| 5440 link state | Windows Network status, or `ping <gateway>` | Sustained packet loss |
| Round-trip latency | `ping -c 30 8.8.8.8` from 5440 | Mean > 30 ms or jitter > 10 ms |

## A simple monitoring script

The canonical script lives at `scripts/rvc-monitor.sh` in this repo.
Sample line format:

```
HH:MM:SS | gpu=VRAM_used,VRAM_total,util%,temp_C,power_W | mem=used/total swap=N M | load=1m 5m 15m | applio=N | sink_in=N src_out=N | xruns=total(+delta) | log+bytes
```

To deploy and run on the VM:

```bash
scp scripts/rvc-monitor.sh ubuntu@<vm-ip>:/tmp/
ssh ubuntu@<vm-ip> 'chmod +x /tmp/rvc-monitor.sh; (setsid /tmp/rvc-monitor.sh </dev/null >/dev/null 2>&1 &)'
# Tail it:
ssh ubuntu@<vm-ip> 'tail -f /tmp/rvc-monitor.log'
# Stop:
ssh ubuntu@<vm-ip> 'pkill -f rvc-monitor.sh'
```

What healthy output looks like (this run from 2026-04-26):

```
22:01:15 | gpu=3085,8188,19,62,27.19 | mem=6151/7918 swap=96M | load=0.71 0.45 0.39 | applio=2 | sink_in=1 src_out=2 | xruns=1(+0) | log+0B
```

Bad signs (any of these):

- `xruns=N(+M)` where `M > 0` repeatedly → ALSA buffer underruns happening
  live, output stream is starving. Bump Applio chunk size up.
- `gpu` first column climbs unbounded → VRAM leak.
- `gpu` util pinned at 100 % during speech → model can't keep up;
  chunk size too small.
- `gpu` temp > 80 °C sustained → thermal throttle.
- `sink_in=0` or `src_out=0` while talking → stream died.
- `mem` "used" climbs past 7 GiB and `swap` keeps growing → memory
  leak; restart Applio.

For ad-hoc soak testing where you also want to read aloud while
monitoring, here's an alternate that runs on `pve` and pulls metrics
from the VM via SSH (simpler if you can't SSH into the VM from a
laptop):

```bash
cat > /usr/local/bin/rvc-soak.sh <<'EOF'
#!/bin/bash
# Usage: rvc-soak.sh <minutes>
MINUTES=${1:-15}
VM_IP=192.168.11.102
LOG=/tmp/rvc-soak-$(date +%Y%m%d-%H%M%S).log

echo "Soak test started: $(date), duration ${MINUTES} min" | tee -a $LOG
END=$(( $(date +%s) + MINUTES*60 ))

while [ $(date +%s) -lt $END ]; do
  TS=$(date '+%Y-%m-%d %H:%M:%S')
  # GPU
  GPU=$(ssh ubuntu@$VM_IP 'nvidia-smi --query-gpu=memory.used,utilization.gpu,temperature.gpu --format=csv,noheader,nounits' 2>/dev/null)
  # Memory
  MEM=$(ssh ubuntu@$VM_IP 'free -m | awk "NR==2 {print \$3 \" \" \$7}"' 2>/dev/null)
  # Applio process
  APP=$(ssh ubuntu@$VM_IP "pgrep -c -f 'python.*app.py'" 2>/dev/null)
  # Pulse sink-input present
  SINK=$(ssh ubuntu@$VM_IP 'pactl list sink-inputs short | wc -l' 2>/dev/null)

  echo "$TS | gpu=$GPU | mem(used/avail)=$MEM | applio_pid_count=$APP | sink_inputs=$SINK" | tee -a $LOG
  sleep 30
done

echo "Soak complete: $(date)" | tee -a $LOG
echo "Summary at end of $LOG"
EOF
chmod +x /usr/local/bin/rvc-soak.sh
```

Use it:

```bash
# After starting Applio Realtime and reading a long article aloud:
rvc-soak.sh 30
# Tail in another terminal:
tail -f /tmp/rvc-soak-*.log
```

What healthy output looks like:

```
2026-04-26 21:00:01 | gpu=4892, 35, 65 | mem(used/avail)=2840 5102 | applio_pid_count=1 | sink_inputs=2
2026-04-26 21:00:31 | gpu=4912, 41, 66 | mem(used/avail)=2845 5097 | applio_pid_count=1 | sink_inputs=2
```

Bad signs:

- `gpu` first column climbs across rows (VRAM leak).
- `mem` "used" climbs steadily (memory leak).
- `applio_pid_count` flips to 0 (Applio crashed).
- `sink_inputs` drops to 0 during speech (output stream died).

## Soak test protocol

Run before deploying a new model, after any plumbing change, or
periodically (e.g., monthly):

1. Snapshot VM (`qm snapshot 9100 pre_soak_<date>`).
2. Start Applio, configure per validated baseline.
3. Start `rvc-soak.sh 30` on `pve`.
4. **Read aloud continuously** for the full 30 min, with the Plantronics
   active and Sound Recorder on the 5440 capturing.
5. Take 1-min playback samples at minutes 5, 15, 25 from the 5440
   recording. Compare to a baseline recording (record one when
   everything is fresh; keep it as `~/audio-experiment/recordings/baseline_<date>.wav`).
6. Review the soak log. Confirm:
   - Latency stayed in band.
   - VRAM stayed flat ±10 %.
   - No errors in `/tmp/applio.log`.

Pass criteria: all four checks clean, no audible degradation across the
three samples.

## Pre-call checklist

Before any meeting where you actually use this:

```
□ Plantronics worn, mute toggle off (LED dark)
□ 7780 jack has aux cable plugged
□ 5440 USB adapter has aux cable plugged into mic-in (not headphone)
□ 5440 connected via wired Ethernet (not Wi-Fi)
□ Teams: Microphone = USB Audio Device
□ Teams: Noise suppression Off, Music mode Off
□ VM 9100: running, latest snapshot is realtime_teams_validated
□ Applio: Realtime tab, pulse(ALSA) in, pulse(ALSA) out, model set, F0 RMVPE, all toggles OFF
□ Applio: latency display shows 22–25 ms after Start
□ Tested via Sound Recorder on 5440 — heard converted voice clean
□ Tested via Teams "Make a test call" — heard converted voice clean
□ /tmp/applio.log: no Traceback or PortAudio errors in last minute
```

Save the checklist as `~/audio-experiment/PRE-CALL-CHECKLIST.md` and
print/refer-to before high-stakes calls.

## Telemetry — what to log long-term

For multi-month operation, log these at 60 s cadence:

- `nvidia-smi` snapshots (memory, util, temp, power).
- `free -h` from the VM.
- Pulse sink/source presence.
- Applio log size (catch leaks).
- Host CPU load.

A simple cron on `pve`:

```cron
* * * * * /usr/local/bin/rvc-telemetry.sh >> /var/log/rvc-telemetry.log
```

Where `rvc-telemetry.sh` is a one-line variant of the soak script
above. Rotate via logrotate at 100 MB.

Plot via `goaccess` or import to Grafana if you want fancy.

## Failure modes and signatures

Patterns to recognize in logs / metrics:

| Signature | Likely cause |
|---|---|
| Latency creeps up over hours, no errors | Thermal throttling (check GPU temp) |
| VRAM grows by 100 MB / hour, latency stable | Tensor cache leak; restart Applio nightly as a workaround |
| Applio dies, restarts, but sink-input doesn't come back | Pulse default-sink got reset by another app — re-apply `set-default-sink` |
| Pulse sink shows SUSPENDED but Applio thinks it's playing | `module-suspend-on-idle` was reloaded somehow — re-unload |
| 5440 records silence intermittently | Plantronics mute toggle (boom rotation), USB suspend, or aux cable intermittent |
| Teams "robotic" but Sound Recorder fine | Teams DSP got re-enabled by a Teams update |

For each, write the one-line recovery command in `10-production.md`.

## Reset baseline

When you change something on purpose (new model, new buffer size),
also update the baseline:

- Re-record the 30-s reference clip via Sound Recorder.
- Save as `~/audio-experiment/recordings/baseline_<date>_<change>.wav`.
- Note in `audio.md §3.1` that baseline shifted.
- Update telemetry expectations.

## Pointers

- What runtime config produces the metrics you're watching:
  `05-runtime.md`.
- Recovery procedures triggered by these alerts: `10-production.md`.
- Hardware-side issues that show up in the metrics: `09-hardware.md`.
