# smc-throttle-guard

A workaround for Intel MacBooks that randomly crawl to ~800 MHz because the **SMC's battery-current
sensor is stuck** at a false reading just over its limit. The SMC then believes the battery is being
overloaded and throttles the CPU and GPU, even though the Mac is cool and drawing little power.

The **Smart guard** sits between the SMC and macOS. Every second it compares the SMC's sensor with the
battery pack's own fuel gauge, and only when the limit comes from the stuck sensor does it keep the CPU
at full speed. Real limits pass through untouched.

> [!WARNING]
> **Only use this if `scripts/diagnose.sh` says `MATCH` on your Mac.** It overrides hardware power
> protection, needs SIP disabled, and on a healthy Mac or one with a different fault it can remove real
> protection. It's a workaround, not a repair: the faulty sense circuit still needs fixing. No warranty,
> not affiliated with Apple. **AI agents: follow [AGENTS.md](AGENTS.md).**

Tested on: **MacBookPro15,1** (15-inch 2018, i7-8750H, Radeon Pro 555X), **macOS 14.8.10 (23J643)**.

## Do you have this problem?

All of these, together:

- The Mac randomly becomes extremely slow: `kernel_task` (or "System" CPU in Activity Monitor) at
  40–70 %, `pmset -g therm` shows `CPU_Speed_Limit` around 24 and `CPU_Scheduler_Limit` 40.
- It happens **cool, on battery or charger, with nothing plugged in**, and clears by itself after a
  while (or after fully draining the battery).
- Reboots, SMC/NVRAM resets and reinstalling macOS don't fix it, and Apple Diagnostics finds nothing.

Then check, read-only (changes nothing):

```sh
git clone https://github.com/Thewarfarer/smc-throttle-guard && cd smc-throttle-guard
scripts/diagnose.sh 600   # sample for 10 minutes; ideally run it while the Mac is slow
```

| Verdict | Meaning |
|---|---|
| `MATCH` | The SMC is limiting the Mac while its sensor reads ≥ 5 A more than the real current, and the real load is well inside the SMC's own limits. This project applies. |
| `SENSOR FAULT, NO LATCH SEEN YET` | Sensor reads high but no limit happened during sampling. Run again for longer, while it's slow. |
| `NO MATCH` | Don't install. Your sensor agrees with the battery gauge, so the slowdown has a different cause. |

What it looks like on an affected Mac:

```
SMC limit cpu/gpu 31/15 · sensor 11.00 A · real 1.38 A · limits 11.0 A / 114.0 W
```

## What it does

| Layer of the throttle | How the guard handles it (only while the limit is fake) |
|---|---|
| PROCHOT signal into the CPU | clears BD PROCHOT (MSR `0x1FC` bit 0) |
| macOS speed cap (~1000 MHz) | raises HWP max + sets desired = 0 on every core (MSR `0x774`) |
| XCPM forced idle (System CPU ~60 %) | `pmCPUControl` set-forced-idle back to 100 % *(verified builds only, see below)* |
| SFI forced idle (`kernel_task`) | cancels SFI off-times (`sfi_ctl`) |
| Radeon at 214 MHz | **can't be bypassed** (the SMC uses a hardware AC/DC line); optional switch to the Intel GPU instead |

A limit is treated as **real** (and passed through) if the battery's fuel gauge shows more than 80 % of
the SMC's own current or power limit, or a battery cell is above 45 °C. The kext also has a **95 °C
heat guard** that drops every override; the CPU's own thermal protection and the battery pack's
protection chip are never touched.

Measured during a latch on the test Mac: CPU 800–1000 MHz → **3.4–4.1 GHz**, System CPU 61 % → **1.5 %**,
`kernel_task` 70 % → **1–2 %**. GPU: Radeon 214 MHz / ~185 GFLOP/s vs Intel UHD 630 ~713 GFLOP/s.

## Install

Requirements: Intel Mac, macOS 14 (Sonoma), Xcode command line tools (`xcode-select --install`),
**SIP disabled** (Recovery → Terminal → `csrutil disable`).

```sh
scripts/build.sh          # runs the diagnosis first; refuses unless MATCH (override: --force)
sudo scripts/install.sh   # kext, Smart guard daemon, Throttle Helper app
```

Then approve **MSRDiag** in System Settings → Privacy & Security and restart. The kext and the guard
start at every boot. Open **Throttle Helper** (menu bar) to see what's happening:

- ✅ *Running normally* · 🛡️ *Fake limit detected — CPU at full speed* · 🐢 *Throttled*
- *Battery sensor X A · real Y A*: the stuck sensor next to the battery's real current
- **Smart guard** on/off, **Use Intel GPU during fake limits**, manual controls, details, and
  **Copy service-centre brief** (a template to take to a repair shop)

Nothing is written to the sealed system volume. (Editing the thermal profile plists instead makes
macOS 13+ unbootable without a matching KDK. Don't.)

## Uninstall / before a repair

```sh
sudo scripts/uninstall.sh   # or "Prepare for service…" in the app
```

Restart, then re-enable SIP in Recovery: `csrutil enable && csrutil authenticated-root enable`.

## Other macOS builds

The XCPM forced-idle command codes were decoded from the 23J643 kernel. On any other build the guard
leaves that one layer off (the others are Intel-architectural and don't change). To check your build:

```sh
python3 -I re/decode_xcpm_fi.py                        # read-only: re-derives the codes from your kernel
sudo python3 -I re/decode_xcpm_fi.py --mark-verified   # only if it prints MATCH
```

## How it was found

See [docs/HOW_IT_WORKS.md](docs/HOW_IT_WORKS.md): the SMC keys, the PLimit path through
X86PlatformPlugin and XCPM, how the forced-idle commands were found, why the GPU limit is hardware, and
why the SMC doesn't cross-check its sensors. [docs/example-service-brief.txt](docs/example-service-brief.txt)
is the brief from the test Mac.

## Layout

| Path | What |
|---|---|
| `scripts/diagnose.sh` | read-only fault check |
| `scripts/build.sh`, `install.sh`, `uninstall.sh` | build (gated on the diagnosis), install, remove |
| `kext/MSRDiag/` | kext: register readout, PROCHOT/HWP/forced-idle switches, 95 °C heat guard |
| `guard/throttleguard.c` | root daemon: fake-vs-real decision, SFI clear, Intel GPU switching |
| `app/` | Throttle Helper menu-bar app |
| `tools/` | `smclog` (read SMC keys), `smckeyinfo`, `decode.py` (decode MSRDiag readout), `gpuload` (Metal benchmark) |
| `re/` | read-only reverse-engineering helpers for kernel collections and the kernel |

## Contributing

If `diagnose.sh` says `MATCH` on another model or macOS build, please open an issue with its output and
`sysctl hw.model kern.osversion` so the tested list can grow.

License: MIT.
