# Patch archive — RVC + Applio local fixes

This directory captures the local modifications applied inside VM 9100
to two upstream repos to make the experiment work. Without these
patches, a fresh clone of either repo reproduces the broken state.

Captured on: 2026-04-25.

## Layout

```
patches/
├── rvc/
│   ├── base_commit.txt        upstream commit cloned from
│   ├── status.txt             git status --short snapshot
│   ├── local_changes.patch    full git diff vs base_commit
│   └── README.md              what each fix does
├── applio/
│   ├── base_commit.txt
│   ├── status.txt
│   ├── local_changes.patch
│   └── README.md
└── env/
    ├── python3.txt            python --version inside VM
    ├── nvidia-smi.txt         GPU + driver snapshot
    ├── ffmpeg.txt             ffmpeg version
    ├── rvc-pip-freeze.txt     RVC venv pip freeze
    └── applio-pip-freeze.txt  Applio venv pip freeze
```

## Apply on a fresh clone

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

If `git apply` fails because upstream has moved on, see the per-repo
README.md for what each fix does so you can re-create it on the new
code.

## Refresh after each repo edit

Whenever you change code in either repo inside the VM, refresh the
patch archive on the host:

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
