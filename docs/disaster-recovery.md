# Disaster Recovery — RVC Voice-Conversion Lab

Scope: Proxmox host `pve` (Dell Precision 7780) + VM 9100 `rvc-gpu-vm` +
external interconnect to the Teams machine (Dell 5440). Authoritative
state lives in [`audio.md`](../audio.md) — this document only covers
how to **back up** and **restore** that state.

Audience: future-you, six months from now, after something breaks.

---

## 1. What can fail, and what each recovery path costs

| # | Failure | Blast radius | Recovery path | RTO* | Data loss |
|---|---|---|---|---|---|
| 1 | VM config drift / bad config edit | VM 9100 only | Roll back Proxmox snapshot | 2 min | back to snapshot time |
| 2 | Guest OS corruption / accidental `rm -rf` inside VM | VM 9100 only | Roll back Proxmox snapshot | 2 min | back to snapshot time |
| 3 | VM disk LV lost (thin pool corruption, wrong `lvremove`) | VM 9100 only | Restore from `vzdump` backup | 20–40 min | back to last vzdump |
| 4 | Host SSD dies | Whole host | Reinstall Proxmox + restore vzdump | 2–4 h | back to last off-host vzdump |
| 5 | Whole machine lost / stolen | Everything | Reinstall on new HW + restore vzdump + apply audio.md §13 | 4–8 h | back to last off-host vzdump |
| 6 | Audio bridge to 5440 broken (cable, jack, ALSA card index) | Outgoing audio only | Re-pin ALSA card, re-seat aux | 5 min | none |
| 7 | GPU passthrough wedged (AER, vfio) | VM 9100 GPU | GRUB `pci=noaer pcie_aspm=off` re-applied | 5 min + reboot | none |

*RTO assumes the backup exists and is reachable.

The three layers map onto these failures:

- **Snapshots** cover #1–#2 (in-place, fast, same disk).
- **vzdump** covers #3–#5 (separate file, can live off-host).
- **audio.md §13 + this repo** cover #5 from bare metal.

Snapshots do **not** protect against #3 onwards — they live inside the
same thin pool. A vzdump on the same SSD does not protect against #4.
An off-host vzdump does not protect against #5 unless a copy is also
off-site.

---

## 2. Current backup state (as of 2026-04-27)

- **Proxmox snapshots on VM 9100** (`qm listsnapshot 9100`):
  - `verified_audio_aer_fixed` (2026-04-25) — pre-Phase-10
  - `pre_hda_passthrough` (2026-04-26) — before QEMU intel-hda
  - `realtime_teams_validated` (2026-04-26) — Teams call clean
  - `phase10_vm_to_teams_bridge` (2026-04-27) — current baseline
- **vzdump:** none yet — see §4 to create the first one.
- **Off-host copy:** none yet — see §5.
- **Repo (`audio-experiment`):** mirrored to GitHub
  `zakaria-statistics/audio-experiment` — covers manifests, patches,
  scripts, audio.md.

What this means right now: failures #1–#2 are covered, #3 onwards are
**not**. First priority is to take a vzdump and copy it off-host.

---

## 3. The three layers in detail

### 3.1 Proxmox snapshot (in-place rollback)

- Lives in the **same thin pool** (`pve/data`) as the VM disk.
- Covers config-edit mistakes, bad upgrades inside the guest,
  accidental file deletion.
- Does **not** cover thin-pool corruption, host SSD failure, or
  ransomware that touches `/dev/pve/*`.

Take one before any risky change (kernel upgrade, GPU driver swap,
ALSA reconfiguration, Applio/RVC patch reroll):

```bash
qm snapshot 9100 <name> --description "<what state this captures>"
qm listsnapshot 9100
```

Roll back:

```bash
qm shutdown 9100
qm rollback  9100 <name>
qm start    9100
```

### 3.2 vzdump (full restorable backup)

- One file per backup (`vzdump-qemu-9100-<ts>.vma.zst`).
- Restorable to **any** Proxmox host with the same storage names.
- Right answer for failures #3–#5.

### 3.3 Repo + audio.md (rebuild from bare metal)

- `audio.md §13` is the canonical reproduce-from-scratch procedure.
- Patches in `patches/applio` and `patches/rvc` reproduce the local
  repo state inside the VM.
- This DR doc lives next to it so you don't have to remember which is
  which.

If both the snapshot and vzdump are gone, this is the final fallback —
expect 4–8 h to a working VM, plus retraining time for any models that
weren't separately archived.

---

## 4. Backup procedure

### 4.1 Take a Proxmox snapshot (before risky changes)

```bash
qm snapshot 9100 <name> --description "<reason>"
```

Naming convention: `<phase>_<state>` (e.g. `phase11_pre_teams_dsp_fix`).
Avoid spaces. Description should reference the audio.md section it
captures, not git hashes.

### 4.2 Take a vzdump (after milestone, before reinstall, weekly)

The VM can stay running — the default `snapshot` mode is live.

```bash
mkdir -p /var/lib/vz/dump
vzdump 9100 \
  --mode   snapshot \
  --compress zstd \
  --storage local \
  --notes-template 'Phase 10 baseline, audio.md §7.10'
```

Expected size with current 100 GB virtio0: 15–30 GB compressed.
Output: `/var/lib/vz/dump/vzdump-qemu-9100-<YYYY_MM_DD-HH_MM_SS>.vma.zst`.

Verify:

```bash
ls -lh /var/lib/vz/dump/vzdump-qemu-9100-*.vma.zst
zstd -t /var/lib/vz/dump/vzdump-qemu-9100-*.vma.zst   # integrity check
```

### 4.3 Copy off-host (mandatory for #4 and #5)

Pick one. None of these are set up yet — pick before the first vzdump
is needed elsewhere.

**Option A — external SSD plugged into the host:**

```bash
mount /dev/disk/by-label/<label> /mnt/backup
rsync -ah --progress /var/lib/vz/dump/vzdump-qemu-9100-*.vma.zst /mnt/backup/
umount /mnt/backup
```

**Option B — NAS over NFS / SMB:**

```bash
rsync -ah --progress /var/lib/vz/dump/vzdump-qemu-9100-*.vma.zst nas:/volume1/backup/pve/
```

**Option C — S3-compatible object storage (Backblaze B2, Wasabi, Hetzner):**

```bash
rclone copy /var/lib/vz/dump/vzdump-qemu-9100-*.vma.zst remote:audio-lab-backup/
```

Cost reference: a 25 GB `vzdump` on Backblaze B2 is ≈ $0.13/month.

### 4.4 Repo push (every commit)

```bash
cd /root/audio-experiment
git add -A
git commit -m "<change>"
git push origin main
```

This is what protects audio.md, patches, and this DR doc itself
against host loss.

---

## 5. Restore procedures

### 5.1 Roll back to a Proxmox snapshot (#1, #2)

```bash
qm listsnapshot 9100
qm shutdown    9100
qm rollback    9100 phase10_vm_to_teams_bridge
qm start       9100
```

Validate per §6.

### 5.2 Restore a vzdump on the same host (#3)

```bash
ls /var/lib/vz/dump/vzdump-qemu-9100-*.vma.zst

# If the original VM still exists and you want to overwrite it:
qm stop    9100 || true
qm destroy 9100 --skiplock --purge

qmrestore /var/lib/vz/dump/vzdump-qemu-9100-<ts>.vma.zst 9100 \
  --storage local-lvm \
  --unique 0
```

`--unique 0` keeps MAC/UUID stable so DHCP keeps the same lease and
host SSH known_hosts still match. Use `--unique 1` only if cloning to
a second VMID.

### 5.3 Bare-metal Proxmox rebuild (#4, #5)

1. Install Proxmox VE on the new SSD (USB installer, default ZFS or
   LVM-thin layout).
2. Recreate the storage names exactly: `local` (dir) and `local-lvm`
   (lvmthin). Names must match what `vzdump` recorded.
3. Apply host setup from `audio.md §13.1` — specifically the GRUB line
   `pci=noaer pcie_aspm=off` and the `aer-mask-rvc-gpu.service` until
   GRUB is verified active.
4. Ensure storage layout per `audio.md §13.2`.
5. Copy the vzdump back to `/var/lib/vz/dump/`.
6. `qmrestore` per §5.2.
7. First boot: expect DHCP to assign a new IP (`audio.md §8.5`).
   Update `~/.ssh/known_hosts` accordingly.
8. Validate per §6.

If the vzdump is also gone: follow `audio.md §13` end-to-end. Models
have to be retrained or re-downloaded — they are not in the repo.

### 5.4 Audio bridge broken (#6)

- Verify host card index hasn't shifted: `aplay -l | grep -i ALC289`.
  The VM `args:` line pins `out.dev=hw:2` — if the card moved to
  `hw:3`, edit `/etc/pve/qemu-server/9100.conf`.
- Re-seat 3.5 mm aux at both ends; confirm the 5440 USB adapter still
  enumerates.
- Replay the `audio.md §5.3` local-loopback test inside the VM before
  blaming the cross-machine path.

### 5.5 GPU passthrough wedged (#7)

- `dmesg | grep -i aer` on the host. If you see `UnsupReq` storms,
  GRUB regressed. Re-apply `pci=noaer pcie_aspm=off`, `update-grub`,
  reboot.
- See `audio.md §8.1` for the full diagnosis history.

---

## 6. Post-restore validation checklist

Run after **every** restore. Don't skip — a quiet failure here is what
turns a 20-minute restore into a four-hour debugging session.

### 6.1 Host

```bash
qm config 9100 | grep -E '^args:|^hostpci|^virtio0'
# Expect: args line with -audiodev alsa ... hw:2,
#         hostpci0 01:00.0, hostpci1 01:00.1,
#         virtio0 local-lvm:vm-9100-disk-0,...,size=100G

dmesg | grep -i aer | tail
# Expect: no UnsupReq spam after boot
```

### 6.2 Guest

```bash
ssh ubuntu@<vm-ip>
nvidia-smi                       # GPU visible, no Xid errors
aplay -l   | grep -i Plantronics # USB headset enumerated
aplay -L   | grep -i pulse       # pulse devices present
cat ~/.config/pulse/default.pa.d/01-rvc.pa   # persistence intact
alsactl --file ~/.config/asound.state restore 2>/dev/null || true
```

### 6.3 Realtime path

1. Start Applio: `cd ~/Applio && ./run-applio.sh` (audio.md §5.2).
2. Open `http://<vm-ip>:6969`, Realtime tab, `ljs_66m_v1.pth`,
   pulse devices, RMVPE, pitch 0.
3. UI latency should settle at 22–25 ms.
4. On the 5440, open Sound Recorder against the USB-3.5 mm adapter
   and confirm clean converted audio (audio.md §5.4).

If any step fails, do **not** start layering fixes — go back to
`audio.md` and find the section that originally validated that step.

---

## 7. Recommended cadence

| Trigger | Action |
|---|---|
| Before any risky change | `qm snapshot` |
| End of a phase (audio.md §7) | `qm snapshot` + commit + push |
| Weekly | `vzdump` + off-host copy |
| Monthly | Test-restore the latest vzdump to a throwaway VMID |
| New model trained | Archive the `.pth` + index separately (out of vzdump scope) |

The monthly test-restore is the single most-skipped, most-valuable
item on this list. A backup that has never been restored is a hope,
not a backup.

---

## 8. What this DR plan does not cover

- **Trained model artifacts** (`logs/<run>/*.pth`, indexes, datasets)
  — these live inside the VM disk so vzdump captures them, but
  losing the vzdump means retraining. Archive important models to
  the same off-host target as §4.3 if they're hard to reproduce.
- **Teams machine (5440)** — out of scope; it's a Windows endpoint
  and stateless from this lab's perspective.
- **Network identity** — DHCP-assigned VM IP is expected to drift
  across reboots (audio.md §8.5). Don't bake it into restore scripts.
- **Secrets** — none are stored in this lab today. If that changes,
  add a section here covering where they live and how to restore them.
