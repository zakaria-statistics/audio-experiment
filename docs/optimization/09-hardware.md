# Hardware — Mic, Cable, Adapters, Network

The pipeline's quality and reliability ceiling is set by the worst
piece of hardware in it. Every hop adds noise, latency, or failure
surface.

## Microphone

### Current: Plantronics Voyager 4320 USB

- **Pros:** USB-passthrough works cleanly into VM (`047f:0167`),
  hardware mute, comfortable for long sessions, reasonable noise
  rejection.
- **Cons:** Mono 16 kHz fallback profile in Pulse limits the high-
  frequency detail RVC can read; non-flat response shaped for "voice
  call clarity" (presence boost, low-cut) — model learns the headset
  EQ curve.
- **Sufficient for:** Production use on this pipeline.
- **Replacement worth it if:** the conversion sounds "headsetty" — a
  characteristic mid-range emphasis the source mic imparts.

### Upgrades worth considering

| Mic | Type | Latency add | Quality gain | Cost (~USD) |
|---|---|---|---|---|
| **Audio-Technica AT2020USB+** | USB condenser | 0 | Big jump on dataset capture quality; less for live (still close-mic) | $150 |
| **Shure MV7** | USB / XLR dynamic | 0 | Broadcast-quality. Good rejection of room noise. | $250 |
| **Rode NT-USB Mini** | USB condenser | 0 | Cheaper AT2020 alternative; needs quiet room. | $100 |
| **Shure SM7B + interface** | XLR dynamic | 0 | Ceiling-tier. Requires audio interface (Scarlett Solo, etc.). | $400+ |
| **DPA 4080 lavalier** | XLR | 0 | Studio-grade. Wired. Requires interface and phantom-power. | $700+ |

Recommendation order if upgrading:

1. **AT2020USB+** for cost-to-quality on dataset capture.
2. **Shure MV7** if room noise is a concern.
3. **SM7B + interface** if you're going pro and willing to manage
   gain staging properly.

For live use, USB headsets win on convenience. The Plantronics is
fine here. The mic upgrade pays off most in **dataset capture** —
which is upstream of the model, where quality wins compound.

## Microphone position

Mostly free quality / latency. Often overlooked:

| Position | Effect |
|---|---|
| 2 finger-widths from mouth corner | Optimal for headset boom; minimizes plosives + breath, preserves presence |
| Directly in front of lips | Plosive-heavy ("p"/"t"/"b" pop the diaphragm), AGC pumping in Teams |
| > 6 in. away | Room noise increases relative to voice; higher AGC activation |
| Below chin | Captures more chest resonance — sometimes better, sometimes muffled |

## Aux cable (3.5 mm — 7780 → 5440)

### Current: standard 3.5 mm TRS aux

- **Pros:** Cheap, ubiquitous, works.
- **Cons:** Unshielded cables pick up hum from chargers / USB / radio.
  Long cables (> 2 m) are antenna-prone.

### Upgrade options

| Cable | Cost | Why |
|---|---|---|
| **AmazonBasics 3.5 mm shielded TRS, 1 m** | $5–8 | Minimum quality bar |
| **Belkin Mixit / Hosa CMM-103** | $10–15 | Better shielding, oxygen-free copper |
| **Mogami 3.5 mm TRS** | $25–35 | Studio-grade; eliminates hum noise floor |
| **Iberls 3.5 mm balanced TRRS** | $15 | Worth it only if you go to balanced inputs |

Practical advice:

- **Keep the cable < 1 m** if possible.
- **Don't run it parallel to power cables** for more than 30 cm.
- **Add a ferrite choke** (snap-on, $2 each) at one end if you hear
  RF / hum that ground-loop fixes don't address.
- **Both laptops on the same outlet** kills most ground-loop issues.

## USB audio adapter (5440 side)

### Current: generic USB-to-3.5 mm

- **Pros:** Works, $5–10, treats Windows as a clean external mic.
- **Cons:** Cheap dongles have noise floor of ~−70 dBFS (vs ~−95 dBFS
  for proper interfaces). Quantization noise on quiet passages.

### Upgrades

| Device | Latency | Quality | Cost |
|---|---|---|---|
| Generic 5W USB dongle (current) | ~3 ms | OK | $5 |
| **Sabrent USB External Sound Card** | ~3 ms | Slightly cleaner | $15 |
| **Behringer UCA222** | ~5 ms | Cleaner, balanced output option | $30 |
| **Focusrite Scarlett Solo (3rd gen)** | ~3 ms | Studio-grade preamps + mic-in | $130 |
| **MOTU M2** | ~2 ms | Lowest-noise USB interface in this price range | $200 |

If you upgrade, the **Scarlett Solo** is the best cost-to-quality —
it gives you a properly balanced mic-level input and clean preamps.

## The 3.5 mm hop is replaceable

Long-term, the analog cable + USB adapter chain is the noise-floor
bottleneck. Two cleaner alternatives:

### Alt A — Second USB audio dongle on the 7780

Pass through to VM, Applio outputs to it, aux cable from its jack to
5440's USB adapter (or directly to 5440 line-in if available). Removes
the QEMU virtual HDA + host ALC289 from the chain. Saves ~5–8 ms.

Trade-off: still has the analog hop (just moved closer to the mic).

### Alt B — USB → USB digital cable (no analog at all)

Tools like **VB-Cable** (Windows virtual audio cable) plus an
audio-over-IP solution (Dante Via, NDI, or even custom UDP audio):

```
Applio output → encode → network → 5440 receives → VB-Cable virtual mic → Teams
```

Pure digital. No analog hop, no aux cable, no USB DAC quantization.
Adds 5–15 ms encoding/decoding latency depending on the protocol.

Engineering effort: significant. Worth it if you're going for
"unnoticeable" quality and willing to invest a weekend.

### Alt C — Single machine (Layout C from `06-host-platform.md`)

Eliminates the cross-machine hop entirely. Teams runs on the 7780.
Best quality, lowest latency, but biggest infrastructure change.

## Network (5440 Teams machine)

### Current: presumably Wi-Fi (assumption — confirm)

### Upgrade: wired Ethernet

This is the **single biggest perceptible-latency improvement** in the
whole chain. Wi-Fi adds 10–80 ms variable latency that Teams compensates
for by inflating its jitter buffer. Wired drops it to 1–3 ms stable,
and Teams shrinks the jitter buffer accordingly.

If wired isn't possible:

- 5 GHz only.
- AP within 2 m line-of-sight.
- Disable Wi-Fi power management on the adapter.
- Don't run video in the same call (forces lower audio bandwidth).

## Power delivery

A surprisingly common source of audio glitches:

- **Both 7780 and 5440 on the same outlet / power strip.** Ground
  loops are the audible fingerprint of two devices on different power
  paths.
- **Avoid USB hubs in the audio chain.** USB-passthrough through a
  hub introduces enumeration jitter; always plug audio devices
  directly into the host.
- **Charger choice:** if you hear high-pitched whine, try unplugging
  one charger as a diagnostic. Cheap chargers can leak noise into the
  ground.

## Headphones (your monitoring side)

Not directly in the conversion chain, but if you monitor your
converted voice on the 5440 (e.g., via Teams test call):

- **Closed-back over-ear** to avoid bleed back into the 7780 mic.
- Don't use the same Plantronics; mute the 7780 mic when monitoring,
  or use a separate pair on the 5440.
- Wireless headphones (Bluetooth) add 80–150 ms latency. Don't use
  them for self-monitoring during a live call.

## Mounting / ergonomics

- Mic boom on the user's left or right consistently. Switching sides
  changes the EQ curve subtly enough to confuse the model.
- Use a desk stand or arm for any non-headset mic. Hand-held
  introduces position variance.
- Pop filter for any condenser mic. Even a cheap foam windscreen
  helps.

## Hardware shopping list (if budget exists)

Tier-1 (high impact, moderate cost):

1. **Wired Ethernet** for 5440 — usually cable + adapter, $20.
2. **Better aux cable** (Mogami 3.5 mm, 1 m) — $25.
3. **Better USB DAC on 5440** (Focusrite Scarlett Solo) — $130.

Tier-2 (improves dataset capture):

4. **Audio-Technica AT2020USB+** for target-speaker recording — $150.
5. **Pop filter / windscreen** — $10.
6. **Audio interface for SM7B class mic (later)** — $130–200.

Total Tier-1: ~$175. Tier-2: ~$170 + Tier-1.

## What to skip — diminishing returns

- ~~Audiophile cables (gold connectors, oxygen-free, etc.) beyond
  Mogami-class~~ — placebo at line level.
- ~~Premium USB cables~~ — same.
- ~~Active monitor speakers~~ — irrelevant; the converted audio is
  delivered to Teams, not your room.

## Pointers

- Where the network choice impacts the latency budget: `00-overview.md`,
  `05-runtime.md`.
- Why the 5440 exists at all (and how to remove it): `06-host-platform.md`.
- Where to monitor for hardware-derived issues: `08-monitoring.md`.
