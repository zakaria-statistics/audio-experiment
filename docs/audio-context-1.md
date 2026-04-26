# RVC / Applio Real-Time Voice Conversion Experiment Runbook

## 1. Objective

Build a local voice conversion workflow end-to-end:

1. prepare and validate an RVC-compatible environment on an Ubuntu VM with NVIDIA GPU
2. train a stronger voice conversion model
3. validate offline inference
4. attempt Linux runtime / real-time integration
5. document blockers, fixes, and next steps

This document captures the full context of the experiment so it can be restarted from scratch or delegated.

---

## 2. Environment and topology

### Infrastructure

* **Hypervisor**: Proxmox host `pve`
* **Training / runtime guest VM**: Ubuntu VM `rvc-gpu-vm`
* **VM ID**: `9100`
* **GPU passthrough enabled**:

  * `hostpci0: 01:00.0`
  * `hostpci1: 01:00.1`
* **VM memory**: initially 8 GB RAM
* **VM disk**: initially 20 GB, later extended to 40 GB

### Access pattern

* User accessed infrastructure remotely over VPN.
* Proxmox host reachable remotely.
* VM reachable at `192.168.11.108`.

### VM baseline config observed on Proxmox

```text
acpi: 1
agent: enabled=1,fstrim_cloned_disks=0,type=virtio
balloon: 0
bios: ovmf
boot: order=virtio0;net0
ciuser: ubuntu
cores: 4
cpu: host
efitype: q35 / OVMF
memory: 8192
net0: virtio on vmbr0
virtio0: local-lvm disk
```

### Key directories

#### RVC project

* Project root: `~/rvc-mvp/repo`
* Python venv: `~/rvc-mvp/.venv`
* Input files: `~/rvc-mvp/input`
* Dataset raw files: `~/rvc-mvp/dataset/raw`
* Final model copies: `~/rvc-mvp/final_models`
* Training logs / artifacts: `~/rvc-mvp/repo/logs/<experiment>`
* Exported inference weights: `~/rvc-mvp/repo/assets/weights`

#### Applio project

* Project root: `~/Applio`
* Python venv: `~/Applio/.venv`
* App entrypoint: `~/Applio/app.py`
* Runtime inference model location used by Applio: `~/Applio/logs/<experiment>`
* Applio audio output folder: `~/Applio/assets/audios`

---

## 2.1 VM preparation and base system setup

### Ubuntu guest assumptions

* Ubuntu 22.04 based guest
* cloud-init style VM
* NVIDIA driver already functional enough for `nvidia-smi`
* Python 3.10 available for RVC stack

### Base packages installed or needed during the experiment

#### General system tools

```bash
sudo apt update
sudo apt install -y git ffmpeg curl wget unzip alsa-utils python3 python3.10-venv
```

#### For RVC-related work

```bash
sudo apt install -y ffmpeg python3.10-venv
```

#### For Applio-related work

```bash
sudo apt install -y git ffmpeg python3.10-venv portaudio19-dev libportaudio2 libasound2-dev
```

### Python environments

#### RVC environment

```bash
cd ~/rvc-mvp
python3 -m venv .venv
source ~/rvc-mvp/.venv/bin/activate
```

#### Applio environment

Created by Applio install process under:

```text
~/Applio/.venv
```

### GPU sanity checks used during the experiment

```bash
nvidia-smi
watch -n 5 nvidia-smi
```

### Disk and memory checks frequently used

```bash
df -h
free -h
du -sh ~/rvc-mvp/* 2>/dev/null
```

### Networking / service exposure used

#### RVC WebUI

```bash
cd ~/rvc-mvp/repo
source ~/rvc-mvp/.venv/bin/activate
export GRADIO_SERVER_NAME=0.0.0.0
python infer-web.py
```

Expected service:

```text
http://192.168.11.108:7865
```

#### Applio

```bash
cd ~/Applio
source .venv/bin/activate
./run-applio.sh
```

Later patched to bind on all interfaces using `0.0.0.0:6969`.

### VM storage preparation and extension

#### Problem

The VM originally had only 20 GB and filled up completely during RVC work.

#### Proxmox-side disk extension

```bash
qm resize 9100 virtio0 +20G
```

#### Guest-side filesystem extension

```bash
sudo apt update
sudo apt install -y cloud-guest-utils
sudo growpart /dev/vda 1
sudo resize2fs /dev/vda1
```

### Optional audio tooling checks inside guest

Used later for realtime investigation:

```bash
arecord -l
aplay -l
```

### USB audio passthrough used later

Proxmox host command that attached the headset to VM `9100`:

```bash
qm set 9100 -usb0 host=047f:0167
```

Where `047f:0167` was the Poly Voyager 4320 Series.

---

## 3. High-level experiment phases

1. **RVC setup validation**
2. **First small dataset / first model attempt**
3. **Fix environment issues**
4. **Create stronger single-speaker dataset**
5. **Train stronger RVC model**
6. **Validate inference in original RVC stack**
7. **Freeze artifacts for runtime testing**
8. **Attempt Linux runtime with Applio**
9. **Debug model/runtime incompatibilities**
10. **Debug VM-side audio / real-time device access**
11. **Current blocker: VM audio driver / device availability and VM stability after kernel-module work**

---

## 4. Phase 1 - RVC setup validation

### Goal

Bring up the RVC stack on the Ubuntu GPU VM and verify that the basic UI and model assets exist.

### Important command sequence

```bash
cd ~/rvc-mvp/repo
source ~/rvc-mvp/.venv/bin/activate
python tools/download_models.py
```

### Result

The following classes of assets were downloaded successfully:

* HuBERT assets
* RMVPE assets
* pretrained RVC base models
* pretrained RVC v2 base models
* UVR5 separation weights

### Verification performed

```bash
find . -type f \( -name "*.pth" -o -name "*.index" \) | sort
```

This confirmed that the pretrained assets and support weights were present under `assets/`.

---

## 5. Phase 2 - First model attempt and early dead ends

### Initial misunderstanding

At first, the experiment mixed several goals:

* running inference without a proper trained target model
* expecting strong voice shift from a tiny dataset
* experimenting with incorrect model paths
* using a setup that had not yet been fully normalized

### Realization

The workflow needed a proper target-speaker dataset and training run.

### First small dataset

User created 4 recordings (`part1` to `part4`) of about 4 minutes each.
Approximate total: ~16 minutes.

### Raw dataset location

```text
~/rvc-mvp/dataset/raw
```

### File validation

The recordings were converted to WAV and validated.

---

## 6. Phase 3 - First major environment fixes

### Issue A - Gradio import mismatch

When starting RVC WebUI:

```text
ImportError: cannot import name 'media_data' from 'gradio_client'
```

### Resolution

The environment was corrected so the WebUI could start.
Later, the WebUI was successfully launched and served on port `7865`.

### Issue B - PyTorch / Fairseq checkpoint loading change

During feature extraction:

```text
_pickle.UnpicklingError: Weights only load failed...
```

This came from the PyTorch 2.6+ default change of `torch.load(..., weights_only=True)`.

### Resolution

Patched `infer/modules/train/extract_feature_print.py` to allow Fairseq `Dictionary` during load:

* imported `Dictionary`
* used `torch.serialization.add_safe_globals([Dictionary])`

This restored HuBERT feature extraction.

### Issue C - Matplotlib canvas API mismatch during training

During training:

```text
AttributeError: 'FigureCanvasAgg' object has no attribute 'tostring_rgb'
```

### Resolution

Patched plotting code in training utilities (the section around spectrogram plotting) to use a working canvas path. This removed the crash that was occurring during visualization/logging.

---

## 7. Phase 4 - First successful small-model training

### Experiment name

```text
myvoice_test
```

### Training properties

* sample rate: `40k`
* pitch guidance: enabled
* version: `v2`
* pitch extraction: `rmvpe`
* batch size: conservative

### Outcome

The small model trained successfully enough to generate:

* training checkpoint files
* an index file
* an exported runtime model

### Key result

The pipeline worked end-to-end:

* preprocess
* feature extraction
* train
* build index
* infer

### Limitation

The resulting voice conversion quality was weak.
Interpretation:

* the pipeline worked
* the model quality was limited by short data and conservative training

---

## 8. Phase 5 - Disk pressure and infrastructure corrections

### Problem

The VM disk filled completely during experimentation.
Example state observed:

* `/dev/vda1` at or near 100%
* `scp` failures while copying files
* instability in experimentation due to no working space

### Root causes

* accumulated RVC assets
* training logs and checkpoints
* temporary audio files
* downloaded datasets

### Fixes applied

1. cleaned old `.wav` / `.m4a` test files
2. inspected large directories using `du -sh`
3. discovered heavy usage in:

   * `~/rvc-mvp/repo/assets`
   * `~/rvc-mvp/repo/logs/myvoice_test`
4. freed space by deleting old unneeded dataset artifacts
5. deleted unused VMs on Proxmox to free storage pool capacity
6. extended VM `9100` disk from 20 GB to 40 GB
7. resized filesystem inside Ubuntu using `growpart` and `resize2fs`

### Result

VM recovered to a healthy disk state with ~18 GB free.

---

## 9. Phase 6 - Better dataset strategy

### Initial dataset problem

The user wanted more than 30 minutes of target voice without recording everything manually.

### LibriTTS trial

Downloaded `dev-clean.tar.gz` and extracted speakers.
Tried multiple speakers (`1993`, `6313`, etc.) but per-speaker duration was too short.

### Key insight

Multi-speaker datasets with many short clips were not ideal for this exact target.

### Better dataset selected

**LJ Speech**

* single speaker
* about 24 hours total
* much better fit for building a stronger single-speaker target model

### Subset built

Copied first 600 WAV files from LJ Speech.
Measured subset duration from inside the VM:

```text
66.0712 minutes
```

### Final dataset used for strong model

```text
~/rvc-mvp/dataset/public_raw
```

containing the 66-minute single-speaker LJ Speech subset.

---

## 10. Phase 7 - Stronger model training

### Experiment name

```text
ljs_66m_v1
```

### Training settings used

* sample rate: `40k`
* pitch guidance: `true`
* version: `v2`
* CPU processes: `3`
* pitch extraction: `rmvpe_gpu`
* batch size: `2`
* total epochs: `50`
* save frequency: `10`
* save only latest checkpoint: enabled
* save small final model to weights: enabled
* pretrained G: `assets/pretrained_v2/f0G40k.pth`
* pretrained D: `assets/pretrained_v2/f0D40k.pth`

### Runtime observations during training

* GPU utilization about 90-95%
* GPU temp around low-to-mid 70s C during training
* VRAM around 4.1 / 8.2 GB
* epoch time stable around 2m51s - 2m56s

### Watchdog / monitoring logic designed

A custom bash watchdog script was created conceptually to monitor:

* GPU temp
* GPU memory
* root disk usage
* training PID

Recommended stop conditions:

* GPU temp sustained >= 85 C
* disk critically full
* GPU memory near full with instability
* training crash or NaN

### Training outcome

Training completed successfully through epoch 50.
Saved artifacts included:

* raw checkpoints in `logs/ljs_66m_v1`
* exported small model in `assets/weights`
* feature index after running `Train feature index`

### Exported inference models discovered

```text
/home/ubuntu/rvc-mvp/repo/assets/weights/ljs_66m_v1.pth
/home/ubuntu/rvc-mvp/repo/assets/weights/ljs_66m_v1_e10_s6620.pth
/home/ubuntu/rvc-mvp/repo/assets/weights/ljs_66m_v1_e20_s13240.pth
/home/ubuntu/rvc-mvp/repo/assets/weights/ljs_66m_v1_e30_s19860.pth
/home/ubuntu/rvc-mvp/repo/assets/weights/ljs_66m_v1_e40_s26480.pth
/home/ubuntu/rvc-mvp/repo/assets/weights/ljs_66m_v1_e50_s33100.pth
```

### Final index built

```text
/home/ubuntu/rvc-mvp/repo/logs/ljs_66m_v1/trained_IVF5053_Flat_nprobe_1_ljs_66m_v1_v2.index
```

---

## 11. Phase 8 - Freeze artifacts for runtime testing

### Final frozen copies created

```text
~/rvc-mvp/final_models/ljs_66m_v1_e50.pth
~/rvc-mvp/final_models/ljs_66m_v1_e50.index
```

### Important note

These frozen copies were useful for tracking the training outcome, but the file best suited for runtime inference was later identified as:

```text
~/rvc-mvp/repo/assets/weights/ljs_66m_v1.pth
```

not the raw `G_2333333.pth` checkpoint.

---

## 12. Phase 9 - Linux runtime strategy research

### Research conclusion

Several runtime directions were considered:

* Vonovox
* w-okada voice-changer
* Seed-VC
* Applio

### Constraint discovered

Vonovox is Windows + NVIDIA focused and not the first fit for the current Linux-only runtime situation.

### Runtime chosen for Linux testing

**Applio** was selected as the Linux-first runtime candidate because:

* it has Linux install steps
* it offers a Realtime tab
* it is RVC-oriented

---

## 13. Phase 10 - Applio installation and launch

### Install steps performed

* cloned `~/Applio`
* ran `run-install.sh`
* fixed missing `uv` path issue by sourcing `$HOME/.local/bin/env`
* installed missing `PortAudio` system libraries when `sounddevice` complained

### Launch issue

Applio initially bound only to `127.0.0.1:6969`.

### Fix

Patched `app.py` so `launch_gradio()` forces:

* `server_name = "0.0.0.0"`
* `server_port = 6969`

### Result

Applio then launched on:

```text
http://0.0.0.0:6969
```

---

## 14. Phase 11 - Applio model loading issues

### Initial mistake

Tried to use raw training checkpoints such as `G_2333333.pth` or copied frozen files directly.
This produced errors like:

```text
KeyError: 'config'
```

### Discovery

The correct runtime-compatible model file for Applio was the exported small model:

```text
~/rvc-mvp/repo/assets/weights/ljs_66m_v1.pth
```

### Applio model folder used

```text
~/Applio/logs/ljs_66m_v1/
```

### Files placed there

Eventually the model folder contained:

* `ljs_66m_v1.pth`
* temporarily also `ljs_66m_v1_e50.pth`
* index backups / index files

### Debugging

A major issue was that Applio folder contained multiple `.pth` files, which risked loading the wrong file.
Removing the extra `ljs_66m_v1_e50.pth` reduced ambiguity.

### Another subtle bug

Applio `load_model()` used:

```python
torch.load(..., weights_only=True)
```

which strips checkpoint structure in a way that can hide `config`.
This was patched to:

```python
torch.load(..., weights_only=False)
```

### Direct proof

Standalone Python load of the exported model showed keys:

* `weight`
* `config`
* `info`
* `sr`
* `f0`
* `version`

This confirmed the model file itself was structurally valid.

---

## 15. Phase 12 - Applio inference success

### Another issue encountered

Gradio refused to show output when output path was outside Applio’s own allowed paths.
Example invalid path:

```text
/home/ubuntu/rvc-mvp/input/more_tests/part1_20s_output.wav
```

### Fix

Use output path inside Applio app tree, for example:

```text
/home/ubuntu/Applio/assets/audios/part1_20s_output.wav
```

### Working inference test

* Model: `logs/ljs_66m_v1/ljs_66m_v1.pth`
* Index: left empty
* Search Feature Ratio: `0`
* Audio input: short 20 second clip
* Output path: inside `~/Applio/assets/audios`

### Successful result

Applio reported:

```text
File /home/ubuntu/rvc-mvp/input/more_tests/part1_20s.wav inferred successfully.
```

This proved:

* Applio can load the exported model
* Applio can perform offline conversion
* model/runtime path works at least for offline inference without index

### Index status in Applio

Applio index integration was unstable and produced retrieval errors such as:

```text
IndexError: index -1 is out of bounds for axis 0 with size 0
```

Therefore, the working Applio test path used **no index**.

---

## 16. Phase 13 - Browser mic access vs true realtime

### Browser-side recording issue

When opening Applio over plain LAN HTTP, browser mic access initially failed.

### Solution

Open Applio through a localhost-style path so the browser treats it as a trusted local origin.
This allowed the browser Record widget to see the user microphone.

### Important distinction discovered

There are two separate audio paths:

#### A. Browser Record path

* microphone is the **user’s local browser mic**
* useful for Record + Convert style testing
* does **not** prove VM-side true realtime

#### B. Realtime tab path

* microphone and output devices must exist on the **machine running Applio**
* since Applio runs on the VM, the VM itself must have actual audio devices

This was the main conceptual distinction that prevented confusion later.

---

## 17. Phase 14 - True realtime attempt on the VM

### Problem in Realtime tab

Applio displayed:

```text
Please select valid input/output devices!
No microphone found
```

### Root cause

The VM initially had no real audio devices visible.

### Host-side discovery

Proxmox host did have onboard audio and, later, a USB headset:

* Host analog audio: `HDA Intel PCH / ALC289`
* USB headset plugged in later: `Plantronics / Poly Voyager 4320 Series`

  * USB ID: `047f:0167`

### USB passthrough attempt

Attached headset to VM:

```bash
qm set 9100 -usb0 host=047f:0167
```

### Result

Inside the VM, `lsusb` showed the headset:

```text
047f:0167 Plantronics, Inc. Poly Voyager 4320 Series
```

So **USB passthrough worked**.

### Remaining issue

Inside the VM:

* `arecord -l` showed no soundcards
* `aplay -l` showed no soundcards

This meant the headset was visible on USB, but **not bound as an ALSA audio device**.

---

## 18. Phase 15 - Guest audio driver issue

### Diagnosis

Checked for USB audio kernel module:

```bash
lsmod | grep snd_usb_audio
```

No result.

Then:

```bash
sudo modprobe snd-usb-audio
```

returned:

```text
FATAL: Module snd-usb-audio not found in directory /lib/modules/5.15.0-176-generic
```

### Meaning

The guest kernel lacks the `snd-usb-audio` module package.

### Planned fix

Install kernel extra modules:

```bash
sudo apt update
sudo apt install -y linux-modules-extra-$(uname -r)
sudo reboot
```

### What happened next

After this operation, the VM entered a bad state:

* Proxmox showed `running (internal-error)`
* memory usage exceeded 100%
* guest agent stopped
* VM likely unstable / boot or recovery state required

### Interpretation

At this point, the blocker shifted from runtime/model issues to **VM stability / memory / guest recovery**.

---

## 19. Current state at time of writing

### Confirmed working

* GPU passthrough into VM
* RVC environment setup
* pretrained asset download
* first small model training and inference
* stronger 66-minute single-speaker LJ Speech dataset
* 50-epoch strong model training (`ljs_66m_v1`)
* exported runtime model generation
* feature index generation
* offline inference in original RVC flow
* Applio installation on Linux VM
* Applio launch on `0.0.0.0:6969`
* Applio offline inference with exported model **without index**
* browser microphone access for Record widget
* USB headset passthrough into VM at USB level

### Confirmed broken or unstable

* Applio runtime index integration with this experiment
* true Realtime tab operation in Applio
* ALSA audio device visibility inside the VM after USB passthrough
* guest kernel missing `snd-usb-audio`
* VM stability after attempting `linux-modules-extra-$(uname -r)` install and reboot

---

## 20. Artifact inventory

### Training dataset

```text
~/rvc-mvp/dataset/public_raw
```

66-minute LJ Speech subset

### Strong experiment logs

```text
~/rvc-mvp/repo/logs/ljs_66m_v1
```

Contains raw training artifacts, logs, config, index.

### Exported inference model

```text
~/rvc-mvp/repo/assets/weights/ljs_66m_v1.pth
```

### Additional checkpoint exports

```text
~/rvc-mvp/repo/assets/weights/ljs_66m_v1_e10_s6620.pth
~/rvc-mvp/repo/assets/weights/ljs_66m_v1_e20_s13240.pth
~/rvc-mvp/repo/assets/weights/ljs_66m_v1_e30_s19860.pth
~/rvc-mvp/repo/assets/weights/ljs_66m_v1_e40_s26480.pth
~/rvc-mvp/repo/assets/weights/ljs_66m_v1_e50_s33100.pth
```

### Final copied artifacts

```text
~/rvc-mvp/final_models/ljs_66m_v1_e50.pth
~/rvc-mvp/final_models/ljs_66m_v1_e50.index
```

### Applio-side model folder

```text
~/Applio/logs/ljs_66m_v1
```

Current expected runtime-valid model there:

```text
~/Applio/logs/ljs_66m_v1/ljs_66m_v1.pth
```

### Applio working output path

```text
~/Applio/assets/audios/
```

---

## 21. Recommended restart roadmap from scratch

### Track A - If the goal is only offline inference and model validation

1. recover VM stability first
2. verify GPU, disk, and RAM health
3. verify RVC model artifacts still exist
4. use original RVC WebUI or working Applio inference path without index
5. compare output across short clips
6. finalize the best checkpoint/model

### Track B - If the goal is true realtime on this VM

1. recover VM from internal-error state
2. increase VM memory to 12-16 GB
3. verify USB headset still passed through
4. install correct guest kernel extra modules
5. verify `snd-usb-audio` exists and loads
6. confirm `arecord -l` / `aplay -l` show the Poly headset inside the VM
7. refresh Applio Realtime audio devices
8. run first live test without index
9. tune latency conservatively

### Track C - If delegation is given to someone else

They should execute in this exact order:

1. recover infrastructure
2. verify artifacts
3. verify offline model quality
4. solve guest audio device visibility
5. only then continue realtime tuning

---

## 22. Recommended next immediate tasks

### Task 1 - Recover VM health

From Proxmox:

* inspect boot / console
* recover guest login
* increase memory if needed

### Task 2 - Verify kernel and module situation in guest

Inside guest after recovery:

```bash
uname -r
lsmod | grep snd_usb_audio
sudo apt install -y linux-modules-extra-$(uname -r)
```

if package exists and VM is stable.

### Task 3 - Confirm headset appears as sound card in guest

Inside guest:

```bash
arecord -l
aplay -l
```

### Task 4 - Re-open Applio realtime only after guest audio works

If guest audio still does not exist, realtime tab work is blocked.

---

## 23. Core lessons learned

1. **Training success and realtime success are separate problems.**
2. **Raw checkpoints are not the same as exported inference models.**
3. **Index integration is more fragile than basic model inference.**
4. **Browser-side microphone access is not the same as VM-side realtime audio.**
5. **USB passthrough only solves visibility at one layer; ALSA/kernel driver support in guest is still required.**
6. **8 GB RAM is tight for this stack; more memory is strongly recommended.**
7. **Output paths must stay inside the runtime app’s allowed directory tree when Gradio is involved.**

---

## 24. One-line executive summary

A stronger single-speaker RVC model (`ljs_66m_v1`) was successfully trained on a 66-minute LJ Speech subset and validated for offline inference; Applio on Linux was made to load and infer with the exported model, but true realtime remains blocked by VM-side audio device availability and missing guest USB-audio kernel support, followed by VM instability after attempting kernel extra-module installation.

---

## 25. Reliability, maintenance, and patch-management strategy

### Problem statement

During the experiment, several fixes were applied directly inside upstream repositories in order to keep the workflow moving. These fixes were useful, but they are fragile if left unmanaged.

Without patch hygiene, the experiment becomes unreliable because:

* a fresh clone loses all local fixes
* an upstream update can silently re-break a previously fixed path
* a delegate will not know which behavior came from upstream and which came from local modifications
* debugging turns into archaeology

### Main reliability risk discovered

The experiment currently depends on a mixture of:

* upstream repository code
* local code edits made during debugging
* system package state
* Python virtual environment state
* infrastructure state on Proxmox and the Ubuntu VM

This means reproducibility requires treating local fixes as first-class artifacts, not as accidental edits living only inside the working tree.

### Local fixes identified as especially important

The following categories of repo-local edits were identified as likely to recur and therefore must be tracked:

#### RVC local fixes

* Fairseq / PyTorch checkpoint loading compatibility during feature extraction
* Training plotting compatibility fix for the Matplotlib canvas API
* Any local inference or loading tweaks made during compatibility debugging

#### Applio local fixes

* `app.py` binding override so the UI serves on `0.0.0.0:6969`
* `load_model()` change from `weights_only=True` to `weights_only=False`
* Any runtime or path-handling patches applied during debugging

### Recommended maintenance model

A 3-tier reliability approach was identified as the most practical.

#### Tier 1 - Patch hygiene (do now)

This is mandatory.

Capture for each repo:

* the exact upstream commit hash
* the full local git diff
* split patches by purpose
* a README describing each patch and what symptom it fixes

Suggested durable location outside the experiment repos:

```text
~/audio-patches/
```

Recommended structure:

```text
~/audio-patches/
  rvc/
    base_commit.txt
    status.txt
    001-fairseq-pytorch-load.patch
    002-matplotlib-train-plot.patch
    README.md
  applio/
    base_commit.txt
    status.txt
    001-bind-0.0.0.0.patch
    002-load-model-weights-only-false.patch
    README.md
  env/
    nvidia-smi.txt
    ffmpeg.txt
    rvc-pip-freeze.txt
    applio-pip-freeze.txt
```

#### Tier 2 - Personal fork (strongly recommended)

Create and maintain personal forks of:

* RVC repo
* Applio repo

Then:

* push local fixes as explicit commits
* clone from personal forks instead of upstream when reproducing
* periodically merge upstream into the fork
* treat conflicts as drift signals

This makes the experiment delegable and reviewable.

#### Tier 3 - Ongoing maintenance helper / scheduled checks

Useful only after Tier 1 and Tier 2 exist.

Possible role of the helper:

* periodically pull upstream
* test patch re-application
* run a smoke test with a fixed short WAV
* report whether the patches still apply and whether the inference path still works

This is the closest equivalent to having “someone follow and debug the tools issues” on a recurring basis.

### Exact Tier 1 commands recommended for this experiment

#### Capture RVC repo state

```bash
mkdir -p ~/audio-patches/rvc
cd ~/rvc-mvp/repo
git rev-parse HEAD > ~/audio-patches/rvc/base_commit.txt
git status --short > ~/audio-patches/rvc/status.txt
git diff > ~/audio-patches/rvc/local_changes.patch
```

#### Capture Applio repo state

```bash
mkdir -p ~/audio-patches/applio
cd ~/Applio
git rev-parse HEAD > ~/audio-patches/applio/base_commit.txt
git status --short > ~/audio-patches/applio/status.txt
git diff > ~/audio-patches/applio/local_changes.patch
```

#### Inspect the diffs

```bash
sed -n '1,220p' ~/audio-patches/rvc/local_changes.patch
sed -n '1,220p' ~/audio-patches/applio/local_changes.patch
```

#### Capture environment snapshots

```bash
mkdir -p ~/audio-patches/env
python3 --version > ~/audio-patches/env/python3.txt
nvidia-smi > ~/audio-patches/env/nvidia-smi.txt
ffmpeg -version > ~/audio-patches/env/ffmpeg.txt
```

For each venv:

```bash
cd ~/rvc-mvp
source .venv/bin/activate
pip freeze > ~/audio-patches/env/rvc-pip-freeze.txt

cd ~/Applio
source .venv/bin/activate
pip freeze > ~/audio-patches/env/applio-pip-freeze.txt
```

### Fresh-clone reapply procedure

#### RVC

```bash
git clone <upstream-or-fork> ~/rvc-mvp/repo
cd ~/rvc-mvp/repo
git checkout "$(cat ~/audio-patches/rvc/base_commit.txt)"
git apply ~/audio-patches/rvc/*.patch
```

#### Applio

```bash
git clone <upstream-or-fork> ~/Applio
cd ~/Applio
git checkout "$(cat ~/audio-patches/applio/base_commit.txt)"
git apply ~/audio-patches/applio/*.patch
```

### Important refinement discovered

Code patches alone are not enough. Environment drift must also be captured.

This experiment depends on:

* Ubuntu guest version
* Python version
* NVIDIA driver version
* CUDA visibility via `nvidia-smi`
* FFmpeg presence and version
* specific pip package sets per venv
* Proxmox VM config
* GPU passthrough state
* USB audio passthrough state

Therefore a proper handoff package must include:

1. runbook
2. pinned commits
3. patch set
4. environment snapshot

### Maintenance verdict

The experiment is now advanced enough that continuing without patch hygiene would make it fragile and difficult to delegate.

The recommended order is:

```text
Tier 1 + environment snapshot immediately
Tier 2 personal forks soon after
Tier 3 scheduled maintenance only after that
```

### Final reliability conclusion

The experiment is no longer just a one-off trial. It has become a maintained integration between:

* Proxmox infrastructure
* Ubuntu GPU VM
* RVC training stack
* Applio runtime stack
* browser / SSH access patterns
* USB / audio device handling

That means the experiment should now be managed like a small engineering project rather than an ad hoc terminal session.
