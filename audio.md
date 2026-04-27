# RVC / Applio Real-Time Voice Conversion — Source of Truth

> Single source of truth for the consent-based real-time voice conversion
> experiment for Microsoft Teams / Google Meet. Update this file in place as
> work progresses. The companion file `/root/audio-context.md` is a historical
> runbook from a prior ChatGPT session and is being merged into this doc.

Last meaningful update: 2026-04-27 — **Chain simplified onto new USB
hardware, end-to-end validated to 5440 Sound Recorder.** New mic
(Medeli USB, 0a67:0001) and new USB-to-3.5mm adapter (Walmart AB13X,
001f:0b21) are USB-passthrough'd into VM 9100 (`usb1` and `usb2`),
replacing the Plantronics + QEMU virtual-HDA hop. New chain:
Medeli USB mic on 7780 → VM 9100 / Applio Realtime → Walmart USB-jack
adapter on 7780 → aux cable → 5440 USB audio adapter mic-in → Windows
Sound Recorder (clean, good level). The QEMU `-audiodev alsa
-device ich9-intel-hda -device hda-output` chain is no longer in the
audio path but is left in `/etc/pve/qemu-server/9100.conf` as a
fallback. New production rollback snapshot: `new_usb_chain_validated`.

Two persistent fixes baked in for the new chain:
- **Applio channel clamp** (`rvc/realtime/audio.py`, commit `c8a0ce82`,
  mirrored in `patches/applio/2026-04-27-clamp-output-channels.patch`):
  clamp realtime input/output channels to ≤2. Without it, ALSA's
  `pulse` plugin advertises 32 channels, Applio repeats its mono
  output across all of them, and Pulse's downmix to analog-stereo
  drops/attenuates the 24 aux channels — a ~16× volume loss.
- **Pulse defaults pinning** (`~/.config/pulse/default.pa.d/01-rvc.pa`
  + `~/.config/systemd/user/rvc-pulse-defaults.service`): the
  `default.pa.d` script alone isn't enough because USB sources
  haven't enumerated when it runs at Pulse startup; the systemd
  oneshot re-pins via `pactl set-default-{sink,source}` after pulse
  is fully up. Walmart sink + Medeli source are now persistent
  across VM reboots.

**Known annoyance** (not fixed in this pass): Applio's Input/Output
Gain sliders default to 100 % every launch — `save_realtime_settings`
in `tabs/realtime/realtime.py` (~line 290) doesn't include the gain
fields. ~6-line patch to add them is queued for a follow-up.

Earlier 2026-04-26 update — **VM-to-Teams-machine audio bridge
validated end-to-end via 3.5 mm aux cable** on the legacy chain:
Plantronics mic on 7780 → Applio Realtime in VM 9100 → QEMU
intel-hda audio device backed by host ALSA `hw:2,0` → 7780 3.5 mm
jack → aux cable → 5440 USB audio adapter mic-in → Windows Sound
Recorder. Recording was clean (no echo, good level after gain
tuning). **Note on the latency number:**
Applio UI displays 22–25 ms, but that's **per-block model
forward-pass time only** — NOT end-to-end. The Microsoft Teams
"Make a test call" feature is a record-then-replay loop, not a
latency measurement.

**Measured 2026-04-26 with parallel parec recording (mic source +
HDA-sink monitor on the VM, "ONE / TWO / THREE" voice envelope
correlation): VM-side end-to-end latency was ~1.1 SECONDS** with
default Applio settings (Chunk Size 250 ms, Extra Conversion
Size 2.5 s). The real lever is Applio's `Extra Conversion Size`
parameter — at the 2.5 s default it dominates the latency
budget. Dropping it to 0.1 s and Chunk Size to 100 ms is the
recommended starting point; see `docs/optimization/05-runtime.md`
and `docs/optimization/11-runtime-engines.md` for the
measurement methodology and tuning steps.
Earlier 2026-04-26 — Applio Realtime local-loopback validated at
22–25 ms on the Plantronics. Previous update 2026-04-25 — host cleanup,
audio-stack unblocked, PCIe AER root cause identified and persistently
mitigated.

---

## 0. Executive Summary

A stronger single-speaker RVC model (`ljs_66m_v1`) was trained on a 66-minute
LJ Speech subset and validated for offline inference. Applio on Linux loads
and infers with the exported model. **As of 2026-04-25, the previous blockers
(VM-side audio devices, VM stability after reboot) are resolved**:

- Guest now has `linux-modules-extra` installed and `snd-usb-audio` pinned.
- ALSA inside the VM sees the Plantronics Voyager 4320 USB headset on
  `card 1` for both capture and playback.
- The "VM internal-error after reboot" symptom was misattributed to the
  kernel-modules install. The actual cause is **PCIe AER `UnsupReq` on the
  GPU passthrough during guest nvidia driver init**, which made QEMU's
  `vfio_err_notifier_handler` kill the guest. **Final fix is one line in
  GRUB** (`pci=noaer pcie_aspm=off`). See §13 for the minimal
  reproduce-from-scratch procedure.

**Update 2026-04-26 (early):** Applio Realtime local-loopback validated
inside VM 9100. Mic-in and playback both bound to the Plantronics Voyager
4320, model `ljs_66m_v1.pth`, no index (SFR=0), RMVPE F0, pitch 0.
UI-reported conversion latency steady at **22–25 ms**, no crackle /
dropouts.

**Update 2026-04-26 (later):** Cross-machine bridge to the Teams machine
validated, sound-recorder side. Approach: extend VM 9100 with a virtual
Intel HDA audio device whose ALSA backend writes to host `hw:2,0` (ALC289
analog → 7780 3.5 mm jack). Aux cable from the 7780 jack to a USB-to-3.5
mm adapter on the 5440 (Teams machine). Windows Sound Recorder on the
5440 captures the converted voice cleanly with no echo, good level, and
the same 22–25 ms VM-side latency. PCI HDA passthrough was avoided in
favour of a QEMU `-audiodev alsa` backend, see §7.10 for the full debug
journey including QEMU comma-parsing, PortAudio vs Pulse contention,
Gradio dropdown wedges, and gain-stage tuning.

Outstanding work: tame Microsoft Teams' DSP (noise suppression, echo
cancellation, AGC) so the converted voice survives the Teams capture
path. Sound Recorder on the same 5440 USB adapter is clean — the
remaining instability is purely Teams' microphone preprocessing. See
§3.2 for the updated next-step list and §8.8 for the issue.

---

## 1. Goal & Architecture

### 1.1 Goal

Convert only the user's **outgoing** microphone voice in real time during
Teams / Meet. The meeting itself, screen sharing, and work apps run on a
separate weak Teams machine. The Dell acts solely as an external AI voice
processor.

### 1.2 Audio path rules

**Outgoing (only audio that flows between machines):**

```
user voice
  → microphone connected to Dell
  → real-time RVC / Applio voice conversion on Dell GPU
  → converted voice output from Dell
  → audio cable / USB audio capture into Teams machine
  → Teams / Google Meet "microphone" input
  → other participants hear the converted voice
```

**Incoming (does NOT touch Dell):**

```
other participants
  → Teams / Google Meet on weak machine
  → headphones / speakers connected to Teams machine
  → user hears their real voices normally
```

**Hard rule:** Do NOT process or convert incoming meeting audio. Do NOT
route incoming audio into the Dell.

### 1.3 Why this architecture

- The Dell is a powerful workstation; the Teams machine is purposefully
  weak so it stays responsive for screen share + work apps.
- The physical-cable / USB-capture handoff is preferred over network audio
  (RJ45/VBAN) because:
  - Teams sees a normal microphone — no virtual cable / Voicemeeter / VBAN
    install needed on the Teams machine.
  - Lower buffering / routing complexity at first.
  - Native to the Teams machine.
- Echo isolation is automatic because the Dell never plays incoming audio,
  so there is no loop back into the Dell mic. The user's headset on the
  Dell is for **input quality**, not echo cancellation.

### 1.4 Headset vs built-in mic — decision

For the experiment itself, either works. Headset is preferred because RVC
output quality is input-sensitive: a noisy mic produces a noisier converted
voice. The Plantronics Voyager 4320 (USB) is the chosen capture device.

---

## 2. Hardware & Topology

### 2.1 Proxmox host `pve` (Dell Precision 7780)

- CPU: Intel Core i7 13th-gen HX series
- GPU: NVIDIA RTX 2000 Ada Generation Laptop, 8 GiB VRAM
  - PCI addresses: `0000:01:00.0` (GPU), `0000:01:00.1` (HDMI audio function)
  - Upstream root port: `0000:00:01.0`
- Host RAM: 15 GiB
- NVMe: 476.9 GiB (single disk)
- LVM: VG `pve` with thin pool `pve/data` (347.9 GiB), `pve/root` (96 GiB)
  on `pve-root`, `pve/swap` (8 GiB), `pve/storage` (40 GiB ext4 mounted at
  `/mnt/storage` for templates/ISOs/datasets — see §6.1).
- Proxmox version: 9.1.4 (kernel 6.17.4-1-pve as of this session).

### 2.2 VM 9100 `rvc-gpu-vm`

- OS: Ubuntu 22.04, kernel 5.15.0-176-generic.
- Memory: 8 GiB (no ballooning, `balloon: 0`).
- vCPUs: 4 cores, `cpu: host`.
- Disk: virtio0, 100 GiB on thin pool (extended this session from 40 → 100).
  Inside guest: `/dev/vda1` ext4 mounted at `/`, ~58 GiB free.
- Swap: 4 GiB swapfile at `/swapfile` (added this session).
- Machine type: q35 (PCIe), OVMF UEFI.
- PCI passthrough: `01:00.0` (GPU) and `01:00.1` (GPU's audio function).
- USB passthrough: `047f:0167` Plantronics Voyager 4320 USB headset.
- Network: virtio-net `tap9100i0` on `vmbr0`, DHCP. Current IP after most
  recent reboot: `192.168.11.102`. Note: IP can change across reboots
  (was `.108` in the prior session, now `.102`). Pin a static lease at the
  router if reproducibility matters.
- nvidia driver inside guest: 580.126.09.
- Snapshot: `verified_audio_aer_fixed` (disk-only) — captures verified state
  with snd-usb-audio pinned, +60G disk, 4G swap, ALSA visible, AER fix in
  place on host.

### 2.3 Teams machine (separate, not yet integrated)

Weak machine running Teams / Meet. Configuration target:
- Microphone = USB Audio Device / capture device receiving Dell converted
  voice.
- Speaker = normal headphones connected to Teams machine.
- Screen sharing + work apps stay here.
- Teams / Meet incoming audio is NOT routed into Dell.

### 2.4 Audio interconnect (planned)

Dell audio output → 3.5 mm cable OR USB audio capture → Teams machine
microphone input. Network audio (RJ45 / VBAN) is a fallback option, not
the first choice.

---

## 3. Current State

### 3.1 Confirmed working (verified 2026-04-25, extended 2026-04-26)

- GPU passthrough into VM 9100 (RTX 2000 Ada, 8188 MiB VRAM visible inside
  guest, 49 °C idle).
- USB headset passthrough (`047f:0167`) and ALSA visibility:
  - `arecord -l` shows `card 1: Series [Poly Voyager 4320 Series]`.
  - `aplay -l` shows the same on playback.
- `snd-usb-audio` kernel module loads automatically at boot (pinned in
  `/etc/modules-load.d/snd-usb-audio.conf`).
- Host PCIe AER is silenced. **Canonical fix:** `pci=noaer pcie_aspm=off`
  in GRUB (staged in `/etc/default/grub`, `update-grub` already run,
  takes effect on the next host reboot). Until that reboot,
  `aer-mask-rvc-gpu.service` (`setpci`-based) keeps the VM alive. After
  the first successful host reboot with the new cmdline, the systemd
  unit is a redundant safety net — see §13 for the post-verification
  cleanup step.
- Offline inference flow in original RVC stack (per prior session).
- Applio launches at `http://0.0.0.0:6969` and performs offline inference
  with the exported model **without index** (Search Feature Ratio = 0).
- VM disk and RAM headroom: 58 GiB free on `/`, 4 GiB swap, 7+ GiB RAM
  available at idle.
- **Applio Realtime local loopback (2026-04-26):** Plantronics Voyager 4320
  selected as both input and output device, model `ljs_66m_v1.pth`, no
  index (SFR=0), RMVPE F0, pitch 0, all post-processing OFF. UI-reported
  conversion latency **22–25 ms**, audible round-trip clean (mic →
  conversion → same headset playback). No crackle, no dropouts, GPU stable.
- **VM-to-Teams-machine bridge via 3.5 mm aux cable (2026-04-26 later):**
  Plantronics mic on 7780 → Applio in VM 9100 → QEMU `-audiodev alsa`
  routed to host `hw:2,0` (ALC289) → 7780 3.5 mm jack → aux cable →
  5440 USB audio adapter mic-in → Windows Sound Recorder. Recording on
  the 5440 is clean (no echo, no redundant words after sample-rate fix),
  level acceptable after host Master Playback bumped to 87/87, latency
  unchanged at 22–25 ms. **Stable working configuration:** PulseAudio
  enabled in the VM, Applio Input Device = `pulse (ALSA)`, Output
  Device = `pulse (ALSA)`, Pulse default source pinned to Plantronics
  mono-fallback, Pulse default sink pinned to
  `alsa_output.pci-0000_00_01.0.analog-stereo`,
  `module-suspend-on-idle` unloaded, Pulse `default-sample-rate=48000`.
  VM snapshots: `pre_hda_passthrough` (rollback) and
  `realtime_teams_validated` (2026-04-26 — Teams test call clean,
  end-to-end validated, persistence applied). See §7.10.

  **Persistence applied 2026-04-26:**

  - Pulse defaults / suspend-on-idle pinned in
    `~/.config/pulse/default.pa.d/01-rvc.pa` (replays on Pulse start).
  - Pulse 48 kHz pinning in `~/.config/pulse/daemon.conf`.
  - Host ALSA mixer state for card 2 stored via `alsactl store 2` →
    `/var/lib/alsa/asound.state` (restored on boot by
    `alsa-restore.service`, status `static / active`).
  - VM `args:` line stored in `/etc/pve/qemu-server/9100.conf`
    (survives stop/start by definition).

### 3.2 Pending (next steps)

VM realtime conversion AND the cross-machine 3.5 mm bridge are validated
on Sound Recorder. Remaining work concentrates on the Teams audio path
itself.

**DONE — completed 2026-04-26 (no longer pending):**

- ~~Pick the physical handoff~~ → 3.5 mm analog chosen (7780 jack → aux
  cable → 5440 USB adapter mic-in). Validated end-to-end on Sound
  Recorder.
- ~~Route Applio output to the chosen interface~~ → done via QEMU
  `-audiodev alsa` device backed by host `hw:2,0`. Inside VM, Applio
  Output Device = `pulse (ALSA)`; Pulse default sink pinned to the new
  HDA card. See §7.10.

**Still pending, in priority order:**

1. **Tame Teams' microphone DSP.** Sound Recorder receives the
   converted voice cleanly on the same 5440 USB adapter, so the
   remaining instability is purely Teams' capture-side processing
   (noise suppression / echo cancellation / AGC / "Music mode"). Steps
   on the 5440 Windows side:
   - Teams → Settings → Devices → Microphone = USB Audio Device.
   - Teams → Settings → Devices → **Noise suppression: Off** (default
     "Auto"/"High" mangles the converted timbre as artifact).
   - Teams → Settings → Devices → **Music mode: Off**.
   - Windows Sound settings → Microphone properties → Enhancements
     tab → **Disable all sound effects**.
   - Windows Sound settings → Microphone properties → Advanced →
     uncheck **Allow applications to take exclusive control**.
   - Levels: USB adapter mic-in 80–100 %, Microphone Boost +10 to
     +20 dB if needed.
   - Validate via Teams' own **Make a test call** before placing a real
     call.
2. **End-to-end Teams call validation.** After step 1, place a real
   test call; confirm the other side hears the converted voice, measure
   perceived latency in conversation, check for new crackle from the
   cable / Teams codec. Target total mouth-to-listener latency
   under 250 ms.
3. **Capture the working settings as a VM snapshot.** Once the Teams
   call passes, snapshot VM 9100 as `realtime_teams_validated` and
   append the exact Applio Realtime settings (block size, F0, SFR,
   gain) plus the Pulse / ALSA gain values to §5.3 so the run is
   reproducible.
4. **Soak test (deferred).** Run the full chain (Plantronics → Applio
   → 3.5 mm → 5440 Sound Recorder) for 15+ minutes continuous reading.
   Watch `nvidia-smi -l 1`, `free -h`, and Applio latency for drift.
   Failure modes: VRAM creep → pipeline leak; swap growth → memory
   pressure; latency upward drift → thermal / buffer issue.
5. **Re-test with index enabled (optional quality pass).** Try
   `trained_IVF5053_Flat_nprobe_1_ljs_66m_v1_v2.index` at low Search
   Feature Ratio (0.25 → 0.5). Per §8.2, Applio's realtime index path
   has been unstable; if it errors (`IndexError ... size 0`), revert
   to no-index and keep that as the production setting.

### 3.3 Known limits / open issues

- Applio realtime index integration is **unstable** (errors observed
  previously: `IndexError: index -1 is out of bounds for axis 0 with size
  0`). First realtime tests must run with **no index, Search Feature
  Ratio = 0**.
- DHCP-assigned VM IP changes across reboots — pin a lease if needed.
- Proxmox UI shows VM memory as `~100%` because `balloon: 0` allocates
  memory upfront on the host. This is **cosmetic**; actual guest usage is
  far lower (`free -h` inside the guest is the truth).
- Thin pool `pve/data` is overcommitted at the volume-sum level
  (~408 GiB of thin volumes vs 347.9 GiB pool). Real usage was ~31% after
  cleanup, but still: enable `activation/thin_pool_autoextend_threshold`
  monitoring or watch `pvs` / `lvs` periodically.
- vfio AER messages are now *masked* on the host. They are not eliminated
  at the source (the GPU still emits the TLP); we are just preventing
  the host from forwarding the error to QEMU's vfio handler. If the
  underlying behavior worsens (real fatal AER), masking won't help and
  the only fix is replacing the GPU or moving to bare metal.

---

## 4. Software Stack & Artifacts

### 4.1 RVC training stack (inside VM 9100)

- Project root: `~/rvc-mvp/repo`
- Python venv: `~/rvc-mvp/.venv`
- Inputs: `~/rvc-mvp/input`
- Raw datasets: `~/rvc-mvp/dataset/raw` (small voice recordings) and
  `~/rvc-mvp/dataset/public_raw` (66-minute LJ Speech subset).
- Training logs / artifacts: `~/rvc-mvp/repo/logs/<experiment>`
- Exported runtime weights: `~/rvc-mvp/repo/assets/weights`
- Final frozen copies: `~/rvc-mvp/final_models`
- Upstream: <https://github.com/RVC-Project/Retrieval-based-Voice-Conversion-WebUI>

### 4.2 Applio (inside VM 9100)

- Project root: `~/Applio`
- Python venv: `~/Applio/.venv`
- App entry: `~/Applio/app.py`
- Runtime model dir for the strong model: `~/Applio/logs/ljs_66m_v1/`
- Audio output (must stay inside Applio tree for Gradio):
  `~/Applio/assets/audios/`
- Bind: launches on `0.0.0.0:6969` (after the patch in §7.6 to override
  Applio's default `127.0.0.1:6969`).

### 4.3 Models and indexes

Strong model from this experiment (`ljs_66m_v1`):

- Exported runtime model (Applio-compatible):
  `~/rvc-mvp/repo/assets/weights/ljs_66m_v1.pth`
- Per-epoch exports:
  - `ljs_66m_v1_e10_s6620.pth`
  - `ljs_66m_v1_e20_s13240.pth`
  - `ljs_66m_v1_e30_s19860.pth`
  - `ljs_66m_v1_e40_s26480.pth`
  - `ljs_66m_v1_e50_s33100.pth`
- Feature index:
  `~/rvc-mvp/repo/logs/ljs_66m_v1/trained_IVF5053_Flat_nprobe_1_ljs_66m_v1_v2.index`
- Frozen copies:
  - `~/rvc-mvp/final_models/ljs_66m_v1_e50.pth`
  - `~/rvc-mvp/final_models/ljs_66m_v1_e50.index`
- Applio-side runtime model: `~/Applio/logs/ljs_66m_v1/ljs_66m_v1.pth`
  (the exported small model, NOT the raw `G_*.pth` checkpoint).

### 4.4 Important file-format gotchas

- The runtime-compatible model is the **exported** small `.pth` from
  `assets/weights/`, not the raw training checkpoint
  (`G_<step>.pth`/`D_<step>.pth`). Loading a raw checkpoint in Applio
  causes `KeyError: 'config'`.
- Applio's `load_model()` originally used `torch.load(weights_only=True)`,
  which strips checkpoint structure and hides `config`. Patched to
  `weights_only=False`. See §7.6.
- Output paths must stay inside the Applio app tree
  (`~/Applio/assets/audios/...`) when Gradio is involved; otherwise
  Gradio refuses to serve the file.

---

## 5. Operational Runbook

### 5.1 Cold-start the host and VM

After a host reboot, the AER systemd service runs automatically before
qemu starts, so VM 9100 should boot cleanly.

```bash
# On Proxmox host (pve):
systemctl status aer-mask-rvc-gpu.service     # should be active
qm start 9100
qm status 9100                                 # should be "running"
ssh ubuntu@<vm-ip>                             # last seen .102
```

If `qm status` shows `internal-error` after a host reboot:

```bash
# Re-apply AER mask manually and retry:
/usr/local/sbin/aer-mask-rvc-gpu.sh
qm stop 9100
qm start 9100
```

If it still fails, escalate to the persistent-fix path: add
`pci=noaer pcie_aspm=off` to `/etc/default/grub` (`GRUB_CMDLINE_LINUX_DEFAULT`),
run `update-grub`, reboot host.

### 5.2 Start Applio inside the VM

```bash
ssh ubuntu@<vm-ip>
cd ~/Applio
source .venv/bin/activate
python app.py
# Open browser → http://<vm-ip>:6969
# (browser-side mic Record widget needs a localhost-style trusted origin;
#  for raw IP access, use the Realtime tab path instead)
```

### 5.3 Realtime test (local loopback inside VM)

In Applio Realtime tab:

- Click "Refresh Audio Devices".
- Input Device: `Poly Voyager 4320 Series` (capture).
- Output Device: `Poly Voyager 4320 Series` (playback) for local loopback.
- Monitor Device: disabled.
- Use Monitor Device: off.
- VAD: disabled.
- Voice Model: `logs/ljs_66m_v1/ljs_66m_v1.pth`.
- Index: leave **empty** (Search Feature Ratio = 0).
- Protect Voiceless Consonants: 0.3–0.5.
- F0 algorithm: RMVPE.
- Pitch: 0.
- Clean Audio / denoise / autotune / post-process: all OFF for the first
  test.
- Input/Output Gain: 100% each.
- Block / chunk size: Applio default first; only reduce if latency too
  high after baseline is stable.

Validation criteria for the first run:
- No crackle / dropouts in a 2-minute reading.
- Latency under 250 ms (Mic → headphones).
- GPU utilization steady; VRAM not climbing unbounded.
- No OOM, swap not actively growing.

### 5.4 Realtime to Teams machine (later)

After 5.3 is clean:

```
Dell mic
  → Applio/RVC realtime conversion on Dell (VM 9100 GPU)
  → Dell audio output (USB audio device or 3.5mm out)
  → 3.5mm cable / USB audio capture
  → Teams machine "microphone" input
  → Teams / Meet
```

Teams machine config:
- Microphone = USB Audio Device / capture device receiving Dell output.
- Speaker = normal headphones connected to Teams machine.
- Screen sharing + work apps stay on Teams machine.
- Disable Teams "noise suppression" if it strips the converted voice
  unnaturally.

Expected end-to-end latency: 150–250 ms when tuned. >250–400 ms means
chunk size, F0 algorithm, denoise, VAD, or USB capture buffer needs work.

### 5.5 Stop / shut down

```bash
# Inside VM:
sudo shutdown -h now
# Or from host:
qm shutdown 9100 --timeout 60
```

After shutdown, the GPU is left in a state that may emit AER again on the
next start. The AER mask service will re-apply on host boot; for a hot
restart of just the VM, the mask values persist in the device registers,
so subsequent starts should be clean too. If a start ever flips to
`internal-error`, repeat 5.1's manual recovery.

---

## 6. Configuration Reference

### 6.1 Host (`pve`) state that matters

- `/etc/fstab` includes `pve/storage` mounted at `/mnt/storage`
  (ext4, `nofail`).
- `/mnt/storage` layout:
  - `iso/` — ISOs (linked back from `/var/lib/vz/template/iso`).
  - `templates/` — qcow2 OS images (e.g. Kali base).
  - `datasets/` — bulky datasets / tarballs (e.g. `LJSpeech-1.1.tar.bz2`).
- `/var/lib/vz/template/iso` is a **symlink** to `/mnt/storage/iso` so
  Proxmox's `local` storage still finds ISOs after the move.
- Active VMs (after the cleanup): only `300 kali-linux`,
  `9000 ubuntu-cloud-template`, `9010/9011/9012 k8s-*-practice` (cluster
  B preserved as the rich operator/LB cluster), `9100 rvc-gpu-vm`.
  Clusters A (201/202/203) and C (9020/9021/9022) were destroyed.

### 6.2 VM 9100 config (key fields, `qm config 9100`)

```
balloon: 0
boot: order=virtio0
cores: 4
cpu: host
hostpci0: 0000:01:00.0,pcie=1
hostpci1: 0000:01:00.1,pcie=1
machine: q35
memory: 8192
net0: virtio=...,bridge=vmbr0
usb0: host=047f:0167             # Plantronics Voyager 4320
virtio0: local-lvm:vm-9100-disk-0,size=100G
vga: type=serial0,memory=16
```

Snapshots:

```
verified_audio_aer_fixed   2026-04-25   VERIFIED: snd-usb-audio pinned,
                                        ALSA Plantronics OK, +60G disk,
                                        4G swap, GPU healthy, reboot
                                        path validated with host AER
                                        mitigation in place. Disk-only.
```

### 6.3 AER mitigation — canonical (GRUB) and transitional (systemd)

**Canonical (final) fix — `/etc/default/grub`:**

```
GRUB_CMDLINE_LINUX_DEFAULT="quiet pci=noaer pcie_aspm=off"
```

Then `update-grub`, then **reboot the host once** for it to take effect.
After this is verified working, the AER subsystem is silenced at the
kernel level on `pve` and the QEMU vfio_err_notifier never fires.

**Transitional (live, no reboot) fix:**

A systemd-managed `setpci` script keeps the VM alive in the window before
the host has rebooted with the new GRUB cmdline. After the first verified
host reboot, this is redundant and can be removed (see §13.4).

- Script: `/usr/local/sbin/aer-mask-rvc-gpu.sh` — runs `setpci` to clear
  AER status (+0x04) and mask all AER UC errors (+0x08) on `00:01.0`,
  `01:00.0`, `01:00.1`.
- Service: `/etc/systemd/system/aer-mask-rvc-gpu.service` — Type=oneshot,
  RemainAfterExit=yes, ordered before `qemu.service` and
  `pve-guests.service`, WantedBy=multi-user.target.

Manual one-off invocation:

```bash
/usr/local/sbin/aer-mask-rvc-gpu.sh
```

### 6.4 Inside-guest persistence

- `/etc/modules-load.d/snd-usb-audio.conf` contains the line
  `snd-usb-audio` so the module loads at boot regardless of udev timing.
- `/etc/fstab` contains `/swapfile none swap sw 0 0` so swap survives
  reboots.
- Package `linux-modules-extra-5.15.0-176-generic` is installed (provides
  `snd-usb-audio.ko` and many other in-tree kernel modules).

---

## 7. Phase History (executed)

### 7.1 Phase 1 — RVC environment validation

- Cloned RVC, set up venv at `~/rvc-mvp/.venv`, ran
  `python tools/download_models.py` to pull HuBERT, RMVPE, RVC v1/v2
  pretrained, UVR5 weights.
- Verified assets: `find . -type f \( -name "*.pth" -o -name "*.index" \)`.

### 7.2 Phase 2 — First small training (`myvoice_test`)

- Recorded 4 ~4-min parts (~16 minutes total) in `~/rvc-mvp/dataset/raw`,
  converted to WAV.
- Trained at 40k SR, v2, RMVPE, conservative batch — pipeline worked
  end-to-end (preprocess → feature extraction → train → index → infer)
  but voice quality was weak (data-limited).

### 7.3 Phase 3 — Environment fixes

- **Gradio import**: `ImportError: cannot import name 'media_data' from
  'gradio_client'`. Fixed by environment correction; WebUI then served
  on port 7865.
- **PyTorch 2.6+ `weights_only=True` default** broke Fairseq Dictionary
  load during HuBERT feature extraction. Patched
  `infer/modules/train/extract_feature_print.py` to import `Dictionary`
  and call `torch.serialization.add_safe_globals([Dictionary])`.
- **Matplotlib canvas API**: `'FigureCanvasAgg' object has no attribute
  'tostring_rgb'`. Patched the spectrogram-plotting code in training
  utilities to use a working canvas path.

### 7.4 Phase 4 — Dataset strategy

- LibriTTS `dev-clean` had too-short per-speaker clips for this target.
- Switched to **LJ Speech** (single speaker, ~24h total).
- Built a 66-minute subset (`66.0712 minutes`) as the first 600 WAVs in
  `~/rvc-mvp/dataset/public_raw`.

### 7.5 Phase 5 — Strong model training (`ljs_66m_v1`)

Settings:

- Sample rate: 40 kHz, pitch guidance on, version v2.
- CPU processes: 3, pitch extraction `rmvpe_gpu`, batch size 2.
- Total epochs: 50, save frequency 10, save-only-latest enabled,
  save-small-final enabled.
- Pretrained G/D: `assets/pretrained_v2/f0G40k.pth`,
  `assets/pretrained_v2/f0D40k.pth`.

Runtime observations: GPU 90–95%, temp low-to-mid 70s °C, VRAM
~4.1 / 8.2 GiB, epoch ~2m51s–2m56s. Trained through epoch 50, exported
runtime model + index. Watchdog logic was sketched (stop on temp ≥85 °C,
disk full, OOM, NaN) but not formalized into a script.

### 7.6 Phase 6 — Applio install, launch, and offline inference

- Cloned `~/Applio`, ran `run-install.sh`, fixed `uv` PATH, installed
  PortAudio system libs.
- Patched `app.py` to force `server_name="0.0.0.0", server_port=6969`
  (was binding to 127.0.0.1 only).
- Patched Applio's `load_model()` from `weights_only=True` to
  `weights_only=False` to expose `config` key.
- Removed extra `.pth` files from `~/Applio/logs/ljs_66m_v1/` to remove
  ambiguity about which file Applio loads.
- Inference success: input `~/rvc-mvp/input/more_tests/part1_20s.wav`,
  output inside `~/Applio/assets/audios/`, model
  `logs/ljs_66m_v1/ljs_66m_v1.pth`, no index, Search Feature Ratio 0 —
  Applio reported successful inference.
- Index integration tried: produced
  `IndexError: index -1 is out of bounds for axis 0 with size 0`.
  Decision: skip index for now.

### 7.7 Phase 7 — Browser mic vs Realtime tab clarification

- Browser-side Record widget could see the mic only when Applio was
  opened via a localhost-style trusted origin.
- Realtime tab requires audio devices visible **to the machine running
  Applio** — which is the VM. So the VM itself needed real audio
  devices.

### 7.8 Phase 8 — VM audio device blocker (and a misdiagnosis)

- Applio Realtime tab said `Please select valid input/output devices!
  No microphone found`.
- Host audio: `HDA Intel PCH / ALC289` and a USB headset
  (Plantronics Voyager 4320, `047f:0167`). USB passthrough via
  `qm set 9100 -usb0 host=047f:0167` made the device visible inside the
  guest at the USB level (`lsusb` showed it).
- Inside the guest: `arecord -l` / `aplay -l` empty,
  `lsmod | grep snd_usb_audio` empty,
  `modprobe snd-usb-audio` returned
  `Module snd-usb-audio not found in directory /lib/modules/5.15.0-176-generic`.
- Attempted fix: install `linux-modules-extra-$(uname -r)` and reboot.
  The reboot pushed VM 9100 into `running (internal-error)` with memory
  `>100%`. The runbook captured this as "VM bad state after kernel
  modules install". The kernel modules install was **misattributed** as
  the cause; the real cause was hidden underneath (see §7.9).

### 7.9 Phase 9 — Infra cleanup, AER root cause, full unblock (this session, 2026-04-25)

#### 7.9.1 Host cleanup

Host was nearly OOM and disk was 97% full when this session started:

- Destroyed obsolete VMs in clusters A (201/202/203) and C
  (9020/9021/9022). Cluster B (9010/9011/9012, the rich
  operators/load-balancer practice cluster) was preserved.
- Created `pve/storage` (40 GiB ext4) at `/mnt/storage`, persisted via
  fstab UUID. Moved `/var/lib/vz/template/iso/*`,
  `/var/lib/vz/template/kali-linux-2026.1-qemu-amd64.qcow2`, and
  `/root/LJSpeech-1.1.tar.bz2` into it. Symlinked
  `/var/lib/vz/template/iso` → `/mnt/storage/iso` so Proxmox `local`
  storage still finds ISOs.
- Reduced VM 9100 RAM 10 GiB → 8 GiB (matches the runbook's original
  spec; doubles host headroom).
- Result: host `/` 97% → 74%; host RAM available 925 Mi → 3.3 Gi; thin
  pool real usage dropped to ~31%.

#### 7.9.2 Audio stack unblock — what actually fixed it

```
sudo apt-get update
sudo apt-get install -y linux-modules-extra-5.15.0-176-generic
sudo modprobe snd-usb-audio
# arecord -l / aplay -l now show card 1: Poly Voyager 4320 Series
```

Critically: **no reboot was needed**. The previous attempt's reboot
turned out to be the trigger for the *separate* AER bug (see §7.9.3),
not the consequence of the kernel-modules install. Loading a kernel
module in-place does not require a reboot.

For boot persistence: pinned via `/etc/modules-load.d/snd-usb-audio.conf`
and verified the module auto-loads after a full VM reboot.

VM disk was at 91 % at this point. Resized online via
`qm resize 9100 virtio0 +60G`, then inside guest
`growpart /dev/vda 1 && resize2fs /dev/vda1`. Now 97 GiB total, 41 %
used. Added 4 GiB swap at `/swapfile`, persisted in fstab.

Snapshot `audio_working_pre_reboot` taken at this point as a rollback
anchor.

#### 7.9.3 PCIe AER root cause

Reboot test still produced `internal-error`. Host dmesg showed:

```
pcieport 0000:00:01.0: AER: Multiple Uncorrectable (Non-Fatal) error
                       message received from 0000:01:00.0
vfio-pci 0000:01:00.0:    [20] UnsupReq               (First)
vfio-pci 0000:01:00.0: AER:   TLP Header: 0x40000001 0x0000000c ...
pcieport 0000:00:01.0: AER: device recovery successful
QEMU[...]: kvm: vfio_err_notifier_handler(0000:01:00.0) Unrecoverable
           error detected. Please collect any data possible and then
           kill the guest
```

QEMU's vfio AER notifier treats the AER message as unrecoverable and
kills the guest, even though the kernel reports `device recovery
successful`. AER fires ~15 s into VM start, during guest nvidia driver
init. This is the well-documented behavior of consumer / workstation
NVIDIA cards (RTX Ada included) under PCIe passthrough on q35 + OVMF.

#### 7.9.4 AER mitigation

**Final solution (committed):** `pci=noaer pcie_aspm=off` in
`/etc/default/grub`, `update-grub`, host reboot. This silences the AER
subsystem at the kernel level on the host so QEMU's vfio_err_notifier
never fires on the GPU's AER messages. It is the well-documented fix
for this class of NVIDIA-passthrough issue on q35 + OVMF.

**Transitional fix during this session:** runtime AER mask applied via
`setpci` and made persistent across host reboots through
`aer-mask-rvc-gpu.service`. This kept VM 9100 alive while the GRUB
change was prepared and remains as a redundant safety net until the
host is rebooted (after which it is no longer needed; see §13.4).

Outcome at end of session: VM 9100 starts cleanly. No new AER messages
after the mask was applied. nvidia driver loads, VRAM visible, ALSA
visible, all green. GRUB cmdline is staged; awaiting host reboot to
activate the canonical fix.

### 7.10 Phase 10 — VM-to-Teams-machine bridge via 3.5 mm aux (2026-04-26)

#### 7.10.1 Goal and chosen approach

Move converted audio out of VM 9100 across to a separate Teams machine
(Dell Latitude 5440 running Windows). Hardware on hand: Plantronics
Voyager 4320 USB headset on the 7780, built-in 3.5 mm jack on the 7780,
3.5 mm-to-3.5 mm aux cable, USB-to-3.5 mm audio adapter on the 5440,
Sound Recorder for verification.

User constraint: deliver Applio output through the **7780's built-in
3.5 mm jack** (no second USB dongle on the 7780, no PCI HDA passthrough).
Approach chosen: extend QEMU 9100 with a virtual Intel HDA audio device
whose ALSA backend writes directly to the host's `hw:2,0` (ALC289
analog → 3.5 mm jack). PulseAudio inside the VM then routes Applio's
output to that virtual card, and Applio's input stays on the Plantronics
(USB-passthrough as before).

Snapshot before changes: `qm snapshot 9100 pre_hda_passthrough`.

#### 7.10.2 Host pre-flight

```bash
aplay -l                                  # card 2: PCH ALC289 Analog
cat /proc/asound/cards                    # card 2 only HDA card on host
fuser -v /dev/snd/pcmC2D0p                # nothing holds the jack
speaker-test -c 2 -t sine -D hw:2,0 -l 1  # 440 Hz tone heard in jack
```

No PipeWire / PulseAudio running on `pve` — ALSA-direct from QEMU is
the simplest backend.

#### 7.10.3 The QEMU `args:` line and the comma trap

First attempt:

```
args: -audiodev alsa,id=hostaudio,out.dev=hw:2,0,out.period-length=5333,out.buffer-length=21333 -device ich9-intel-hda,id=sound0 -device hda-output,audiodev=hostaudio,bus=sound0.0,cad=0
```

QEMU rejected it with `Invalid parameter '0'`. Cause: QEMU's `audiodev`
parser uses commas as parameter separators **inside the option value**;
`out.dev=hw:2,0` is read as `out.dev=hw:2` plus a stray `0` parameter.

Fix: `out.dev=hw:2` (default device 0 is implied) — works without any
escaping. Alternative would have been `,,` to escape the literal comma
in QEMU's option syntax, but `hw:2` is cleaner.

Final args (set via `qm set 9100 -args ...`):

```
args: -audiodev alsa,id=hostaudio,out.dev=hw:2,out.period-length=5333,out.buffer-length=21333 -device ich9-intel-hda,id=sound0 -device hda-output,audiodev=hostaudio,bus=sound0.0,cad=0
```

QEMU on start logged the obtained ALSA parameters:

```
alsa: requested: buffer len 21333 period len 5333
alsa: obtained: samples 1024
```

#### 7.10.4 Validation cascade

Each step proven before adding the next:

1. Host: `speaker-test -D hw:2,0` → tone in headphones plugged into 7780
   jack. ✅
2. VM after the args change: `aplay -l` shows new
   `card 0: Intel_1 [HDA Intel], device 0: Generic Analog`. Plantronics
   stays at `card 3` for capture. ✅
3. VM Pulse playback to the new card:
   `paplay -d alsa_output.pci-0000_00_01.0.analog-stereo
    /usr/share/sounds/alsa/Front_Center.wav` → tone reaches 7780 jack
   and (via aux cable) 5440 USB adapter mic-in / Sound Recorder. ✅
4. Applio Realtime end-to-end:
   - Plantronics mic on 7780 (USB-passthrough → VM card 3).
   - Applio Input Device = `pulse (ALSA)`.
   - Applio Output Device = `pulse (ALSA)`.
   - Pulse default source = Plantronics mono-fallback,
     Pulse default sink = `alsa_output.pci-0000_00_01.0.analog-stereo`.
   - Brown-fox sentence test → 5440 Sound Recorder captures clean
     converted voice, no echo, latency display still 22–25 ms after
     gain tuning. ✅

#### 7.10.5 Issues encountered (and resolutions)

These are the things that ate time during this session. Recording them
so the next person doesn't re-discover them.

**a) QEMU `Invalid parameter '0'` from `out.dev=hw:2,0`.**
QEMU parses commas in `-audiodev` option values as parameter
separators. Use `out.dev=hw:N` (default device 0) or escape the inner
comma as `,,`. See §7.10.3.

**b) PortAudio `Error opening OutputStream: Device unavailable
[PaErrorCode -9985]`.**
PulseAudio inside the VM auto-claims the new HDA card as soon as it
appears (Pulse holds `/dev/snd/pcmC0D0p`). PortAudio's *direct ALSA*
backend (used when picking `HDA Intel: Generic Analog (hw:0,0)` in
Applio's dropdown) then fails to open the device. Two fixes:

- **Workaround A (used in the validated config):** route through Pulse.
  Pick `pulse (ALSA)` in Applio's Output Device dropdown so PortAudio
  goes through its Pulse host backend. Pulse in turn writes to its
  default sink, which we pin to the new HDA via `pactl set-default-sink
  alsa_output.pci-0000_00_01.0.analog-stereo`.
- **Workaround B (rejected):** kill PulseAudio (`pulseaudio --kill`,
  systemd `--user mask pulseaudio.socket pulseaudio.service`,
  `~/.config/pulse/client.conf` → `autospawn = no`). PortAudio then
  opens the raw ALSA card. Trade-off: Plantronics direct ALSA
  (`hw:3,0`) reports `in=1ch 48000Hz` only; if Applio asks for any
  other rate it returns `-9997 Invalid sample rate`. Pulse hides this
  by resampling, so we kept Pulse.

**c) "Redundancy" / words seeming to repeat in the recording.**
Cause: PulseAudio's default sample rate was 44100 Hz, but our QEMU
ALSA backend was at 48000 Hz. Pulse was resampling on the hot path,
and `module-suspend-on-idle` kept tearing the sink down between
bursts, forcing re-init each time speech resumed. Fix:

```
# ~/.config/pulse/daemon.conf
default-sample-rate = 48000
alternate-sample-rate = 48000
default-sample-channels = 2
default-fragments = 2
default-fragment-size-msec = 10
```

Plus runtime: `pactl unload-module module-suspend-on-idle`.

**d) Gradio dropdown wedged: `gradio.exceptions.Error: "Value: 1: HDA
Intel: Generic Analog (hw:0,0) (ALSA) is not in the list of choices"`.**
When the PortAudio device list changes (e.g. after Pulse claims a
card), the Gradio dropdown's *cached value* falls out of the new
choice list. Subsequent Start clicks or even re-picks raise this
error before the new selection commits. Hard-refresh the browser
(Ctrl+Shift+R) on the Applio page, then re-pick everything from
scratch **before** the first Start.

**e) `KeyError: '2: pulse (ALSA)'` in
`tabs/realtime/realtime.py:529`.**
Applio's `start_realtime` looks up the chosen device label in an
`input_devices` dict that was populated when the dropdown was last
rendered. If the user clicks **Refresh Audio Devices** between Start
clicks, the dict gets re-populated with new numbering and the cached
dropdown value desyncs. Workaround: do not click Refresh Audio
Devices after a successful Start. If you must refresh, hard-refresh
the browser and re-pick from scratch.

**f) Plantronics hardware mute.**
Symptom: ALSA mixer reports unmuted, `pactl list sources` shows the
source unmuted at 100 %, but `parec` capture is digital silence
(peak = -90 dBFS). The headset itself reports mute via HID when the
boom is rotated up or the mute button is pressed; ALSA gain is
unaffected, no audio is delivered. Fix: press the dedicated mute
toggle on the earcup until the headset announces "mute off".

**g) Output level on the 5440 too low.**
Host `hw:2` (ALC289) had `Master Playback Volume = 60/87` (~ −20 dB
attenuation), even though Headphone and Speaker channels were both
already at 87/87. Fix:
`amixer -c 2 cset numid=12 87`. Other gain stages were already at
unity: Plantronics ALSA capture vol 12/12, Applio In/Out gain 100 %,
Pulse sink and source 100 %. Remaining tunable lives in Windows on
the 5440 (mic level / mic boost on the USB adapter).

**h) Teams capture path is unstable; Sound Recorder is clean.**
Same physical USB adapter on the 5440, same converted audio. Sound
Recorder receives clean audio; Teams' captured signal is glitchy.
Cause: Teams' built-in DSP (noise suppression treating the synthetic
timbre as artifact, echo cancellation cutting segments, AGC pumping).
Resolution path: §3.2 step 1 (Teams + Windows DSP disable list).

#### 7.10.6 Validated working configuration (snapshot in words)

- VM `args:` line as in §7.10.3.
- VM `usb0: host=047f:0167` (Plantronics passthrough, unchanged).
- Inside VM: PulseAudio enabled (not killed),
  `~/.config/pulse/daemon.conf` pinning 48 kHz,
  `module-suspend-on-idle` unloaded for the session,
  default sink = `alsa_output.pci-0000_00_01.0.analog-stereo`,
  default source = Plantronics mono-fallback.
- Host: `amixer -c 2 cset numid=12 87` so Master Playback is unity.
- Applio Realtime: Input Device = `pulse (ALSA)`, Output Device =
  `pulse (ALSA)`, Voice Model `logs/ljs_66m_v1/ljs_66m_v1.pth`, no
  index, F0 RMVPE, Pitch 0, Protect Voiceless 0.5, all post-processing
  / Clean / Autotune / VAD / Monitor OFF, Gains 100 %.
- Browser: must hard-refresh after any device list change before
  clicking Start.
- VM snapshots: `pre_hda_passthrough` (rollback before the QEMU args
  change) and `realtime_teams_validated` (post-validation, Teams test
  call clean on 2026-04-26 20:06).
- Pulse persistence: `~/.config/pulse/default.pa.d/01-rvc.pa` +
  `~/.config/pulse/daemon.conf` (48 kHz pin + suspend-on-idle off,
  defaults pinned to the new HDA sink and Plantronics mono-fallback
  source).
- Host ALSA persistence: `alsactl store 2` writes
  `/var/lib/alsa/asound.state`; `alsa-restore.service` (active,
  static) replays it on boot so Master Playback returns to 87/87
  unattended.

The `realtime_teams_validated` snapshot is the production rollback
point. Keep `pre_hda_passthrough` available for at least a few more
sessions in case persistence interacts unexpectedly with a host
reboot.

---

## 8. Known Issues & Mitigations

### 8.1 PCIe AER on GPU passthrough — MITIGATED (GRUB), STAGED

Symptom: VM 9100 flips to `internal-error` ~15 s into start.
Final fix: `pci=noaer pcie_aspm=off` in GRUB (staged; awaits host
reboot). Transitional safety net: `aer-mask-rvc-gpu.service` (see §6.3
and §13.4). If the underlying hardware behavior worsens (truly fatal
AER), neither approach helps and the only fix is GPU replacement or
bare metal.

### 8.2 Applio Realtime index instability

Symptom: `IndexError: index -1 is out of bounds for axis 0 with size 0`
when using a feature index in Applio.
Mitigation: run with **no index** and Search Feature Ratio = 0 until
realtime baseline is stable. Re-introduce the index later only if voice
quality requires it.

### 8.3 Proxmox UI memory display always near 100% — COSMETIC

With `balloon: 0`, qemu allocates the full configured memory upfront on
the host, so the UI shows ~100% always. Real guest usage (`free -h`
inside the VM) was 328 Mi / 7.7 Gi at idle. Decision: leave ballooning
off — trade a cosmetic UI quirk for stable low-latency audio.

### 8.4 Thin pool overcommit warnings — INFORMATIONAL

`Sum of all thin volume sizes (~408 GiB) exceeds the size of thin pool
pve/data (347.9 GiB)`. Real usage is ~31 %. Watch:

```bash
lvs --units g -o lv_name,lv_size,data_percent | sort -k4 -h
pvs
```

Optional hardening: enable
`activation/thin_pool_autoextend_threshold` in `/etc/lvm/lvm.conf` and
set up monitoring.

### 8.5 DHCP-assigned VM IP changes across reboots

Past: `192.168.11.108`. Current: `192.168.11.102`. Optional fix: pin a
static lease on the LAN DHCP server, or set the VM cloud-init
`ipconfig0` to a static IP.

### 8.6 vfio_container_dma_map -22 warning

Seen during start: `vfio_container_dma_map(...) = -22 (Invalid
argument)` for an 8 GiB region at a high address. Did not block start
once AER was masked. Likely related to PCIe ReBAR / Above-4G decoding;
not currently load-bearing. Revisit if higher-VRAM GPUs are introduced.

### 8.7 PortAudio vs PulseAudio device contention inside the VM

Symptom: `PaErrorCode -9985 Device unavailable` when picking a raw
ALSA device (e.g. `HDA Intel: Generic Analog (hw:0,0)`) in Applio's
Realtime dropdown. Cause: PulseAudio inside the VM auto-claims the
ALSA card on appearance and PortAudio's direct-ALSA backend can't open
a busy device. Mitigation in the validated config: route Applio
through Pulse by selecting `pulse (ALSA)` in both Input and Output
dropdowns, then pin Pulse's default source/sink to the desired raw
ALSA devices via `pactl set-default-{source,sink}`. See §7.10.5.b.

### 8.8 Applio Gradio dropdown wedges after device-list change

Symptom: `gradio.exceptions.Error: "Value: ... is not in the list of
choices"` repeating on every Start click and even on every re-pick.
Cause: the Gradio dropdown caches its prior value; if PortAudio's
device list changes (Pulse claims/releases a card), the cached value
falls out of the choice list and Gradio rejects the form before the
re-pick commits. Workaround: hard-refresh the browser
(Ctrl+Shift+R) on the Applio page, then re-pick all device dropdowns
before the first Start. **Do not click "Refresh Audio Devices" after
a successful Start** — `tabs/realtime/realtime.py:529` desyncs and
raises `KeyError: '2: pulse (ALSA)'` (see §7.10.5.d, e).

### 8.9 Microsoft Teams DSP mangles converted voice

Symptom: same converted audio, same physical 5440 USB adapter mic-in
— Sound Recorder receives a clean signal but Teams' captured stream
is unstable / glitchy / echoey. Cause: Teams' microphone-side DSP
(noise suppression, echo cancellation, AGC, "Music mode") treats the
synthetic timbre as artifact and aggressively post-processes it.
Mitigation lives in §3.2 step 1: turn off all Teams capture DSP plus
Windows microphone Enhancements, then validate with Teams' own "Make
a test call" before placing a real call.

---

## 8b. Optimization Manual

A separate doc set covers end-to-end optimization across every hop of
the pipeline (dataset → training → export → runtime → host platform →
hardware → production). Lives under `docs/optimization/`.

| File | Topic |
|---|---|
| `docs/optimization/00-overview.md` | Goal, priority order, index |
| `docs/optimization/01-dataset.md` | Dataset format, type, duration, prep pipeline |
| `docs/optimization/02-model-selection.md` | RVC variants, encoder, vocoder, sample rate |
| `docs/optimization/03-training.md` | Training config, monitoring, gotchas |
| `docs/optimization/04-export.md` | Export pipeline and validation |
| `docs/optimization/05-runtime.md` | Realtime configs, code patches, latency tuning |
| `docs/optimization/06-host-platform.md` | Bare-metal Win/Linux vs virtualized |
| `docs/optimization/07-machine-config.md` | BIOS, kernel, IRQ, low-latency tuning |
| `docs/optimization/08-monitoring.md` | Soak tests, telemetry, pre-call checklist |
| `docs/optimization/09-hardware.md` | Mic, cable, USB DAC, network choices |
| `docs/optimization/10-production.md` | Recovery, beneficial ideas, roadmap |
| `docs/optimization/11-runtime-engines.md` | Alternative realtime engines (w-okada, DDSP-SVC, Beatrice, custom ONNX/TRT); end-to-end latency measurement methodology |

Operational scripts live under `scripts/`:

| Script | Purpose |
|---|---|
| `scripts/rvc-monitor.sh` | 5-second-cadence resource monitor (GPU, mem, swap, load, Applio process, Pulse streams, ALSA xruns). Deploy to VM, run with `setsid`, tail `/tmp/rvc-monitor.log`. See `docs/optimization/08-monitoring.md` for usage and signal interpretation. |

This file (`audio.md`) remains the source of truth for **what the
system is right now**. The optimization docs are the source of truth
for **how to improve it** and **what to consider before changing it**.

---

## 9. Insights & Lessons

### 9.1 Audio device unblock did not need a reboot

Loading a kernel module is a hot operation. The previous experiment
attached "install kernel modules" and "reboot" as a single step, which
hid the fact that the **reboot** (not the install) was the trigger for
the failure. Lesson: avoid bundling unrelated steps when one of them is
risky.

### 9.2 Snapshot timing semantics

A disk snapshot captures the current disk state. Rollback returns the
disk to that state byte-for-byte. **A snapshot does not make the next
reboot safer**; booting the rolled-back snapshot runs the same boot
path as rebooting the live VM right now. Snapshots protect against
*future* bad changes (e.g., a bad apt install corrupting the system),
not against bugs in the current boot path. Take the snapshot *after*
verified-good state and *before* any future risky change.

### 9.3 Misdiagnosis cost: kernel modules vs PCIe AER

The runbook's "VM bad state after `apt install linux-modules-extra` +
reboot" was a textbook misattribution. Two things happened in close
succession (install + reboot) and the visible symptom (VM dies) was
attached to the wrong action. The actual cause (PCIe AER on GPU init)
fires on every reboot, regardless of what software changed inside the
guest. Lesson: when correlating "X then Y, then crash", separate X and
Y in time and re-test, especially when the failure mode is at a layer
below the suspected change.

### 9.4 Headset role in the architecture

The Dell-side headset is for **mic input quality**, not echo
cancellation. Echo cancellation in this architecture is solved by
construction: the Dell never plays incoming Teams audio, so there is no
loop back into the Dell mic.

### 9.5 Token economy + working style

Operational conventions for future sessions on this experiment:

- Run short, focused commands (one investigation per call). No
  kitchen-sink "snapshot all the things" scripts when 2 commands would
  do.
- Brief explanations before unfamiliar actions when there is any
  ambiguity ("add swap", "pin module", "mask AER", etc.).
- Use direct SSH from `pve` to the VM (`ubuntu@192.168.11.102`) over
  `qm guest exec` for any non-trivial work — native streams, in-place
  editing, much less wrapping.

---

## 10. Restart Roadmaps

### 10.1 Track A — Offline inference / model validation only

1. Recover VM stability if not already (now stable post-§7.9).
2. Verify `ljs_66m_v1.pth` and the index in `~/rvc-mvp/repo/...` /
   `~/Applio/logs/ljs_66m_v1/`.
3. Run Applio offline inference without index, output inside
   `~/Applio/assets/audios/`.
4. Compare quality across short clips, finalize the best checkpoint /
   model.

### 10.2 Track B — True realtime on this VM (current focus)

1. Confirm `arecord -l` / `aplay -l` show the Plantronics headset
   inside the VM. (Verified 2026-04-25.)
2. In Applio Realtime tab, refresh devices, select Plantronics for
   input + output, run a 30-second test with **no index**, RMVPE F0,
   pitch 0, denoise/post-process off.
3. Observe latency and crackling. Adjust block / chunk size and
   F0 algorithm.
4. Once stable for ~2 minutes locally, switch the output device to a
   physical / USB-capture device routing to the Teams machine.
5. Verify the Teams machine sees the converted voice as a normal
   microphone.
6. Tune for end-to-end latency < 250 ms.

### 10.3 Track C — Delegation order for someone else

1. Recover infrastructure (host + VM healthy).
2. Verify artifacts (model, index).
3. Verify offline model quality.
4. Solve guest audio device visibility.
5. Apply / verify AER mitigation on host.
6. Only then continue realtime tuning.

---

## 11. Latency targets and tuning factors

Local (Mic → Applio Realtime → headphones): **70–200 ms** depending on
settings.

Final Teams path (Mic → Dell Applio/RVC → Dell output → USB capture →
Teams): **150–250 ms** if tuned well; >250–400 ms means tuning is off.

Main latency factors:

- chunk / block size,
- sample rate,
- F0 algorithm,
- denoise / clean audio / post-processing,
- VAD,
- output buffer,
- USB capture buffer,
- Teams / Meet noise suppression on the receiving side,
- virtualization overhead (Proxmox VM scheduling, GPU passthrough).

Implementation note: the runbook's earlier suggestion that **Windows
bare metal** on the Dell would be simpler for live audio routing
remains true in principle, but is no longer required — the Linux VM
+ GPU passthrough path is now functional with the AER mitigation.

---

## 12. Open Questions / Future Work

- Validate Applio Realtime end-to-end inside the VM (next
  immediate step).
- Decide audio output device on Dell that streams to Teams machine
  (USB-capture vs 3.5 mm vs network audio).
- Consider pinning a static DHCP lease for VM 9100 to stop IP drift.
- Reboot host once to activate the GRUB cmdline (`pci=noaer
  pcie_aspm=off`); after verification, remove the transitional
  `aer-mask-rvc-gpu.service` per §13.4.
- Eventually formalize the watchdog script sketched in §7.5 (GPU temp,
  VRAM, disk, PID monitor) for unattended training / long realtime
  sessions.

---

## 13. Reproduce from Scratch — Minimal Procedure

This section is the answer to "how do I rebuild this if I lose the host?".
Follow these steps in order. Everything else in this doc is context; this
is the build script.

### 13.1 Host (`pve`) base setup

Assumptions: Proxmox VE 9.x installed on the Dell, NVIDIA GPU at
`0000:01:00.0` (+ audio fn `0000:01:00.1`), upstream root port at
`0000:00:01.0`, IOMMU + vfio-pci already configured for those PCI IDs.

```bash
# 1. Final AER fix in GRUB — this is THE fix.
sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"$/GRUB_CMDLINE_LINUX_DEFAULT="\1 pci=noaer pcie_aspm=off"/' /etc/default/grub
update-grub
# Reboot the host once to activate.
reboot
```

After reboot, verify on host:

```bash
cat /proc/cmdline | grep -o 'pci=noaer\|pcie_aspm=off'
# Both flags should print.
```

That's the entire host-side fix for the AER kill. No setpci, no systemd
unit, no scripts.

### 13.2 Storage layout (host)

```bash
# Carve a thin LV for templates / ISOs / datasets, mount, persist.
lvcreate -V 40G -T pve/data -n storage
mkfs.ext4 -F /dev/pve/storage
mkdir -p /mnt/storage/{iso,templates,datasets}
UUID=$(blkid -s UUID -o value /dev/pve/storage)
echo "UUID=$UUID  /mnt/storage  ext4  defaults,nofail  0  2" >> /etc/fstab
mount /mnt/storage
# Move Proxmox local storage's iso dir off pve-root to keep / lean.
mv /var/lib/vz/template/iso/* /mnt/storage/iso/ 2>/dev/null || true
rmdir /var/lib/vz/template/iso 2>/dev/null
ln -s /mnt/storage/iso /var/lib/vz/template/iso
```

### 13.3 VM 9100 (rvc-gpu-vm) creation / restoration

If the snapshot `verified_audio_aer_fixed` is intact, rolling back to it is
the fastest path:

```bash
qm rollback 9100 verified_audio_aer_fixed
qm start 9100
```

If rebuilding from scratch (no snapshot, no VM):

```bash
# Create VM with q35 + OVMF + virtio0 100G.
qm create 9100 --name rvc-gpu-vm --machine q35 --cpu host --cores 4 \
    --memory 8192 --balloon 0 \
    --bios ovmf --efidisk0 local-lvm:1 \
    --net0 virtio,bridge=vmbr0 \
    --serial0 socket --vga serial0 \
    --hostpci0 0000:01:00.0,pcie=1 \
    --hostpci1 0000:01:00.1,pcie=1 \
    --usb0 host=047f:0167
# Attach an Ubuntu 22.04 cloud-init image as virtio0, sized 100G.
# Configure cloud-init user/password/SSH key/IP per your environment.
qm start 9100
```

### 13.4 Inside-guest setup (Ubuntu 22.04, kernel 5.15.x)

```bash
# A. Kernel modules + audio
sudo apt-get update
sudo apt-get install -y linux-modules-extra-$(uname -r)
echo snd-usb-audio | sudo tee /etc/modules-load.d/snd-usb-audio.conf
sudo modprobe snd-usb-audio
# Verify ALSA sees the headset:
arecord -l    # expect: card 1: Poly Voyager 4320 Series
aplay -l      # expect: card 1: Poly Voyager 4320 Series

# B. Swap (4G)
sudo fallocate -l 4G /swapfile
sudo chmod 600 /swapfile
sudo mkswap /swapfile
sudo swapon /swapfile
echo "/swapfile none swap sw 0 0" | sudo tee -a /etc/fstab

# C. RVC + Applio installs (skip if cloning from snapshot)
git clone https://github.com/RVC-Project/Retrieval-based-Voice-Conversion-WebUI ~/rvc-mvp/repo
python3 -m venv ~/rvc-mvp/.venv && source ~/rvc-mvp/.venv/bin/activate
cd ~/rvc-mvp/repo
pip install -r requirements.txt
python tools/download_models.py
# Apply patches from §7.6 (PyTorch weights_only, Fairseq Dictionary, matplotlib).

git clone https://github.com/IAHispano/Applio ~/Applio
cd ~/Applio
./run-install.sh
# Patch app.py: server_name="0.0.0.0", server_port=6969.
# Patch load_model(): torch.load(..., weights_only=False).
```

### 13.5 Post-host-reboot cleanup of the transitional AER fix

Once the host has rebooted with `pci=noaer pcie_aspm=off` and VM 9100
has been verified to start cleanly with no `internal-error`, the
`setpci`-based safety net is redundant. Remove it for cleanliness:

```bash
systemctl disable --now aer-mask-rvc-gpu.service
rm -f /etc/systemd/system/aer-mask-rvc-gpu.service
rm -f /usr/local/sbin/aer-mask-rvc-gpu.sh
systemctl daemon-reload
```

If you ever need to re-apply the runtime mask (e.g., before a host
reboot from a state where GRUB was changed back), the script's content
is short enough to recreate from §6.3.

### 13.6 First realtime test

Per §5.3 — Plantronics in/out, no index, RMVPE, pitch 0,
denoise/post-process off, default chunk size. 30-second read test,
target latency < 250 ms, no crackle.

---

## 14. Patch Management — RVC + Applio

The experiment runs against two upstream repos with **mandatory local
patches** that must be re-applied after any fresh clone. Without them
the workflow breaks at training (matplotlib + Fairseq) and at runtime
(Applio bind + checkpoint load).

### 14.1 Where the patches live

On the **Proxmox host** (so they survive VM rebuilds):

```
/root/audio-experiment/patches/
├── README.md                    apply procedure + refresh procedure
├── rvc/
│   ├── base_commit.txt          7ef19867780cf703841ebafb565a4e47d1ea86ff
│   ├── status.txt
│   ├── local_changes.patch      full diff vs base_commit
│   └── README.md                what each fix does, when to drop it
├── applio/
│   ├── base_commit.txt          aef32329eba36ae860441744240806588b0ba9fd
│   ├── status.txt
│   ├── local_changes.patch
│   └── README.md
└── env/
    ├── python3.txt              Python 3.10.x
    ├── nvidia-smi.txt           driver 580.126.09
    ├── ffmpeg.txt
    ├── rvc-pip-freeze.txt
    └── applio-pip-freeze.txt
```

### 14.2 What each patch fixes (one-line summaries)

| Repo | File | Fix | Symptom without it |
|------|------|-----|--------------------|
| RVC | `infer/lib/train/utils.py` | matplotlib `tostring_rgb` → `buffer_rgba` | Training crashes at spectrogram plotting |
| RVC | `infer/modules/train/extract_feature_print.py` | Fairseq `Dictionary` to safe-globals | HuBERT extraction fails on PyTorch 2.6+ |
| RVC | `infer/modules/vc/utils.py` | Same Fairseq fix in `load_hubert` | HuBERT load fails on PyTorch 2.6+ |
| Applio | `app.py` (`launch_gradio`) | Force bind `0.0.0.0:6969` | UI not reachable from outside VM |
| Applio | `rvc/infer/infer.py` (`VoiceConverter`) | `weights_only=False` | `KeyError: 'config'` loading model |

Detailed write-ups (with code, symptom, drop conditions) are in
`patches/rvc/README.md` and `patches/applio/README.md`.

### 14.3 Apply on a fresh clone

```bash
# RVC
git clone https://github.com/RVC-Project/Retrieval-based-Voice-Conversion-WebUI ~/rvc-mvp/repo
cd ~/rvc-mvp/repo
git checkout "$(cat /root/audio-experiment/patches/rvc/base_commit.txt)"
git apply /root/audio-experiment/patches/rvc/local_changes.patch

# Applio
git clone https://github.com/IAHispano/Applio ~/Applio
cd ~/Applio
git checkout "$(cat /root/audio-experiment/patches/applio/base_commit.txt)"
git apply /root/audio-experiment/patches/applio/local_changes.patch
```

### 14.4 Refresh after every repo edit

Whenever you change code in either repo inside the VM, re-capture the
patch on the host so it stays the source of truth:

```bash
ssh ubuntu@<vm-ip> 'cd ~/rvc-mvp/repo && git diff' \
    > /root/audio-experiment/patches/rvc/local_changes.patch
ssh ubuntu@<vm-ip> 'cd ~/rvc-mvp/repo && git rev-parse HEAD' \
    > /root/audio-experiment/patches/rvc/base_commit.txt
ssh ubuntu@<vm-ip> 'cd ~/Applio && git diff' \
    > /root/audio-experiment/patches/applio/local_changes.patch
ssh ubuntu@<vm-ip> 'cd ~/Applio && git rev-parse HEAD' \
    > /root/audio-experiment/patches/applio/base_commit.txt
```

### 14.5 Tier 2 — Personal forks (recommended next step)

Fork both repos to your GitHub. Push `local_changes.patch` as commits
with clear messages. From then on:

- The setup steps clone from your fork instead of upstream.
- Periodically `git merge upstream/main` into your fork.
- Conflicts and "patch no longer needed" signals become git-native
  rather than ad-hoc.

This removes the "apply patches" step from the rebuild path entirely.

### 14.6 Tier 3 — Scheduled maintenance helper

After Tier 2, schedule a recurring agent (e.g. weekly) that:

1. Pulls upstream into the fork.
2. Re-applies (or rebases) your patches on the new tip.
3. Runs a smoke test: offline inference on a fixed short WAV.
4. Reports: "all patches still apply, smoke test passed" or "patch X
   conflicts" / "patch Y obsolete".

This is the closest equivalent to "someone follows and debugs these
tools for me on a recurring basis", without committing to always-on
maintenance.

### 14.7 Layout of the experiment files

```
/root/audio-experiment/
├── audio.md                this source-of-truth doc
├── docs/
│   ├── audio-context.md          prior runbook (historical)
│   ├── audio-context-1.md        extended runbook from ChatGPT
│   └── audio-best-practicces.md  best-practice notes from ChatGPT
├── patches/                see §14.1
└── recordings/             raw .m4a recordings
    ├── part1.m4a … part4.m4a
    ├── imad.m4a, rvc.m4a, test.m4a, zakaria.m4a
```

`/root/audio.md` is a symlink to `/root/audio-experiment/audio.md` so
existing references to the old path still work.
