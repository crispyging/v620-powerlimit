# Radeon Pro V620 (gfx1030) power limiting: two layers people keep conflating

The public [gfx1030 wiki power page](https://blivioniag.github.io/gfx1030-wiki/tuning/power.html)
says the power floor can be unlocked to **120 W** with a **180 W** boot cap.
Other hosts report a **140 W** minimum with a **150 W** cap instead. Both are real, and they are
**different layers of the stack**. This note explains how to tell which one you have before
starting to patch kernels.

Everything here is public wiki content or generic sysfs reading. No hostnames, network addresses,
credentials or device serials appear in this document; the PCI IDs below are the public V620
reference-board identifiers.

## What's in this repo

```
scripts/v620-tune.sh                 runtime power cap + VDDGFX offset, auto-discovery
scripts/v620-uclk.sh                 VRAM clock ceiling (the only lever: no offset exists)
scripts/v620-apply-startup.sh        boot-time applier, every control opt-in via env
scripts/v620-dump-inventory.sh       dump bdf->uuid JSON for the optional exact-card pin
scripts/v620-verify-state.sh     read-only drift check; non-zero exit on drift
systemd/v620-tuning.service          oneshot unit, ordered Before=docker.service
systemd/v620-tuning.service.d/10-settings.conf   the operating point lives here
```

Install:

```bash
sudo mkdir -p /usr/local/lib/v620-tools /etc/v620-tools
sudo install -m755 scripts/v620-*.sh /usr/local/lib/v620-tools/
sudo cp systemd/v620-tuning.service /etc/systemd/system/
sudo mkdir -p /etc/systemd/system/v620-tuning.service.d
sudo cp systemd/v620-tuning.service.d/10-settings.conf \
        /etc/systemd/system/v620-tuning.service.d/
sudo systemctl daemon-reload && sudo systemctl enable --now v620-tuning.service
V620_EXPECT_POWER_W=150 V620_EXPECT_OFFSET_MV=-30 V620_EXPECT_UCLK_MHZ=1075 \
  scripts/v620-verify-state.sh          # exit 0 means the settings actually took
```

> **Validation status, honestly:** these scripts are a generic rewrite of a
> working four-card setup — auto-discovery by PCI identity replacing hardcoded
> slots, host-specific values and file hashes moved out to the environment,
> `sudo -n` calls removed since the applier already runs as root. They pass
> `bash -n`, the usage paths execute, and the inventory-pin comparison and
> ECC-parsing logic are exercised against synthetic data. **They have not been
> run against real V620 hardware.** Run `status` and `dry-run` (both read-only,
> no sudo needed) on your own machine before any `apply`.

---

## 1. Two different numbers get called "the power limit"

| Number | What it is | Where it lives |
|---|---|---|
| **Power limit floor** (`power1_cap_min`) | The *lowest* cap the **kernel driver** will accept. On stock V620 the power table declares **250 W as a minimum**. | `/sys/class/hwmon/hwmonX/power1_cap_min` |
| **Runtime cap** (`power1_cap`) | The cap actually in effect, written at runtime or at boot. | `/sys/class/hwmon/hwmonX/power1_cap` |

The stock situation, per the wiki:

- The V620 power table declares **250 W as its minimum** power limit.
- `amdgpu` trusts that number, so a lower write is rejected:

  ```bash
  echo 180000000 | sudo tee /sys/class/hwmon/hwmonX/power1_cap   # -> Invalid argument
  ```

- The **SMU firmware itself accepts down to 120 W** — only the kernel is in the way.
- The wiki's fix is therefore a **kernel patch**: clamp the *reported* minimum to 120 W when the
  GPU matches the V620 reference board by PCI identity
  (`vendor 0x1002`, `device 0x73a1`, `subsystem vendor 0x1002`,
  `subsystem device 0x0e34`), then write a **180 W** cap from a oneshot
  systemd unit at boot. It touches **neither the VBIOS, nor `pp_table`, nor `pp_features`**.

**The wiki never recommends 150 W.** Its numbers are a **120 W floor** and a **180 W boot cap**,
with 160 W / 140 W offered only as PSU-headroom options.

## 2. Why some hosts report 140 W minimum / 150 W cap

On those hosts `power1_cap_min` reads a **third value** — 140 W — which is neither the stock 250 W
nor the wiki-patched 120 W:

```bash
$ for h in /sys/class/hwmon/hwmon*; do
    [ "$(cat $h/name)" = amdgpu ] && printf '%s cap=%s min=%s max=%s\n' \
      "$h" "$(cat $h/power1_cap)" "$(cat $h/power1_cap_min)" "$(cat $h/power1_cap_max)"
  done
/sys/class/hwmon/hwmon1 name=amdgpu cap=150000000 min=140000000 max=250000000
...
```

That pattern means the host boots a **custom kernel build whose power controller publishes its
own floor** (140 W above), plus a `v620-tuning`-style oneshot unit that writes 150 W at boot —
sometimes alongside a VDDGFX offset and a memory-clock (UCLK) setting. Typical service
environment for that arrangement:

```ini
Environment="V620_STARTUP_POWER_W=150"
Environment="V620_STARTUP_OFFSET_MV=-30"
Environment="V620_STARTUP_UCLK_MHZ=1075"
```

Consequences:

- **The wiki kernel patch does not apply.** Verify before building anything:

  ```bash
  uname -r
  modinfo -F filename amdgpu             # in-tree path = no out-of-tree override
  ls /lib/modules/$(uname -r)/updates/   # absent = no patched .ko installed
  sudo dmesg | grep -i 'V620 powerfix'   # the wiki patch's log marker
  ```

  If `amdgpu.ko` resolves to `.../kernel/drivers/gpu/drm/amd/amdgpu/amdgpu.ko` with no
  `updates/` override, yet `power1_cap_min` is below 250 W, the low floor is **built into the
  kernel image you booted**, not into an installable override.
- **That floor cannot be lowered from userspace.** Going below it needs a kernel change, and on a
  custom kernel build that means rebuilding *that* kernel — often with no upstream source to diff
  against.
- **Auditability is the real cost.** A custom kernel build is a binary you cannot inspect. It is
  frequently fine, and it is often what makes 4–8 card inference boxes practical, but it is an
  unaudited module sitting between you and the SMU.

## 3. Telling the three states apart

| `power1_cap_min` | State | Action |
|---|---|---|
| `250000000`, or `0` on old kernels | Stock driver, floor at the power-table minimum | Writes below 250 W fail → wiki patch path |
| `120000000` + `V620 powerfix` in dmesg | Wiki / `v620_toolbox` patch applied | Working as documented; check the boot cap |
| `140000000` (or another value), no dmesg marker | Custom kernel build publishing its own floor | **Do not** apply the wiki patch; work within its floor |

A write that succeeds on an **old kernel** (pre-6.7) is not an unlocked floor:
`power1_cap_min = 0` means the driver never advertised one, and the wiki notes that sysfs power
limiting effectively broke on Linux 6.7+. Treat that as a soft cap only.

## 4. What the cap actually buys

From the wiki's `#vllm-rdna` community data on a 4× V620 MoE **TP4** host (labelled
*Needs verify* upstream, but directionally consistent across reports):

- **Decode barely scales with the cap.** Concurrency-1 decode sat around **30–42 W** and was flat
  from **125 W upward** (~131 tok/s median).
- **Prefill does scale.** ~**1724 → ~2495 tok/s** from the floor up to 250 W (independent pass
  ~1681 → ~2510). Tokens per watt peaked **at the floor**.
- Community follow-up: 250 → 300 W adds ~10% prefill, and only with a well-optimized kernel.

So choosing between ~140 W and ~180 W is **mostly a prefill and wall-power decision, not a decode
one**. The wiki's stated practical sweet spot is **120–170 W**.

Idle power is the cheapest end-to-end check that the cap path is live: reports of **~7 W per card**
idle with the floor unlocked and capped, versus **~50 W per card** when it is not taking effect.

## 5. Undervolt: the sharp edge

- Community: about **−25 mV** stable on one host; more aggressive began emitting **random tokens**.
- `#vllm-rdna` (27 Oct): looping `!!!!` tokens reproduced with **undervolt beyond ~−20 mV**, or
  **core above ~2479 MHz**.
- Clocks that did **not** loop: 2350 MHz core / 1050 MHz memory at stock 250 W;
  2400 / 1075 MHz at 160 W.

A VDDGFX offset **past that band** — e.g. −30 mV — that runs stable under a given workload is
evidence for *that kernel and workload only*, not validation of the number. The failure mode is
**silent token corruption**, so it deserves an explicit long-generation, high-concurrency A/B
against the stock offset before trusting it for production output.

## 6. Slot power, PSUs and transients that never show up in averages

- A V620 **can reach TDP from the PCIe slot** once enumerated, which makes the +12 V rail and slot
  delivery more sensitive than a 3080-class swap-in.
- Cards with only **one aux cable** attached can light their LEDs and still **never appear in the
  OS** — the classic "8 cards but `lspci` sees 5" miss. Use dual 8-pin plus slot power.
- Size for **speculative bursts, not averages.** Reported cases include hosts tripping at
  ~950–970 W wall while the average looked fine, and `MTP=2` causing an instant reset while
  `MTP=0` held higher sustained wattage.
- Mixed PSUs, server-PSU breakout boards and `add2PSU` arrangements are **not** wiki defaults and
  remain *Needs verify*; some of those failures turned out to be ACS / Relaxed Ordering and IOMMU
  problems rather than PSU trips.
- If a card hard-reboots the host under load, try a gentler ramp before blaming the kernel:
  `sudo rocm-smi --setperflevel standard`, and cap at 160 W or 140 W.

## 7. What not to touch

- **Never write `pp_features` or `pp_table`** on this card — can wedge the SMU, and the V620 has
  **no FLR**, so recovery means a **host reboot**.
- The **W6800 VBIOS cross-flash** is an outright avoid: it drops CUs **72 → 54**.
- April "500" and June "600" stock images share perf tables; do not flash between them chasing
  clocks or power. Identify the image with `rocm-smi --showvbios`.
- Different tool, different problem: the `amd-v620-soft-unlock` `romfile=` trick is for
  **PCIe-passthrough VMs** needing OverDrive clocks and a ~232–275 W range. It writes nothing
  to physical flash and reverts by removing `romfile=`. It is **not** a power-floor unlock.

## 8. Minimal verification checklist

```bash
# 1. Which driver am I actually booting?
modinfo -F filename amdgpu && ls /lib/modules/$(uname -r)/updates/ 2>&1
sudo dmesg | grep -i 'V620 powerfix'

# 2. What floor does the driver advertise, and what cap is live?
grep -H . /sys/class/hwmon/hwmon*/power1_cap{,_min,_max}

# 3. Who writes the cap at boot, and with what values?
systemctl status '*v620*' ; systemctl cat '*v620*'

# 4. Is the cap path effective? (idle should be single-digit W per card)
watch -n2 'grep -H . /sys/class/hwmon/hwmon*/power1_average'
```

`power1_cap` is normally **root-write-only** for unprivileged users, so an unprivileged probe
cannot establish the floor: a rejected write with `EACCES`/`Permission denied` is a **permissions**
failure, while only `EINVAL`/`Invalid argument` from the driver means *below the floor*. Never
conclude "the floor is 140 W" from a permission error.

---

## Sources

- gfx1030 wiki, *Power Tuning (120 W floor + soft unlock)* —
  https://blivioniag.github.io/gfx1030-wiki/tuning/power.html
- `v620_toolbox` — `powertuning/`, `ubuntu_powertuning/`, `docs/POWERCAP.md` (upstream repo)
- `Tamalero/amd-v620-soft-unlock` (passthrough VM soft unlock)
- Generic sysfs reading from a 4× V620 host running a custom kernel that publishes a 140 W floor;
  the values quoted are examples of that configuration, not a recommendation

Community figures carry the wiki's own *Needs verify* labels. Treat every watt and tok/s here as a
datapoint to re-measure on your own kernel.
