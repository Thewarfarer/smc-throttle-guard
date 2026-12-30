# How it works

Everything here was measured on a MacBookPro15,1 running macOS 14.8.10 (23J643).

## The fault

The SMC reads battery current through its own sense circuit (key `IPBR`). On the affected Mac that
reading is stuck at ~9.3–12.4 A whatever the real current is: 11.4 A while the battery supplied
1.2 A, 10.7 A while it was *charging* at 3.2 A. The battery pack's fuel gauge (`B0AC`, over SMBus)
always showed the real value.

The SMC runs throttle zones once a second. Two of them watch the battery:

| Zone | Input (`G`) | Limit (`E`) | Output (`T`, 0–100) |
|---|---|---|---|
| `PZ3` | battery current = `IPBR` | 11 A | 100 when over |
| `PZ4` | battery power = `IPBR` × voltage | 113.85 W | 100 when over |

When the stuck reading drifts above 11 A (or above ~114 W while charging raises the voltage), the
zones ramp to 100 and the SMC performance limit (read with SMC command 11) goes to 31 (CPU) / 15 (GPU).
When it drifts back under, everything clears. That's why the slowdown seems random.

Logged onset and recovery:

```
17:23:02 PLIM=14/0   IPBR=11.2  PZ3T=33.9  PZ4T=0
17:23:05 PLIM=31/15  IPBR=11.2  PZ3T=83.7  PZ4T=45.3
17:27:22 PLIM=20/3   IPBR=9.81  PZ3T=0     PZ4T=36.2
17:27:24 PLIM=0/0    IPBR=10.3  PZ3T=0     PZ4T=0
```

The SMC's computed `IBAC` (battery current) and `PSTR` (system power) normally agree with the gauge but
sometimes follow `IPBR`: right after boot they read 10.79 A / ~115 W. Only the fuel gauge is independent.

## How the limit reaches the hardware

```
SMC zones PZ3/PZ4 ─┬─► PROCHOT line ─────────────────────────────► CPU (800 MHz, hardware)
                   ├─► AC/DC GPIO line ──────────────────────────► Radeon SMU (214 MHz, hardware)
                   └─► PLimit notification
                         └─► X86PlatformPlugin (fSMC_PLimitNotification)
                               ├─► XCPM: HWP max/desired = 1000 MHz, forced idle ratio 40 %
                               ├─► SFI: thread classes 1, 2, 16 off 33.5 ms of every 50 ms
                               └─► PLimit callbacks ─► AGPM::gpuPlimitCallback ─► AMD driver
```

What the readings showed during a latch (MSRDiag readout):

- `IA32_THERM_STATUS` / `PACKAGE_THERM_STATUS` PROCHOT bit set at 39–50 °C; `MSR_CORE_PERF_LIMIT_REASONS`
  (`0x64F`) = PROCHOT only; PL1/PL2 unchanged (100/125 W).
- `IA32_HWP_REQUEST` max = desired = 0x0a (1000 MHz).
- `machdep.xcpm.forced_idle_ratio` = 40, `forced_idle_period` = 16.67 ms (read-only sysctl).
- `sfi_ctl` class off-times 33.5 ms / 50 ms window.

## Each bypass

**PROCHOT.** Clearing `MSR_POWER_CTL` (`0x1FC`) bit 0 makes the CPU ignore the external PROCHOT line.
The CPU's internal thermal throttle (TjMax 100 °C) and THERMTRIP are separate and stay active.

**Speed cap.** With HWP enabled (`IA32_PM_ENABLE` `0x770` bit 0; macOS enables it after early-boot kexts
start, so the kext checks every tick), MSRDiag writes `IA32_HWP_REQUEST` (`0x774`) on every CPU via
`mp_rendezvous_no_intrs`: max perf = `IA32_HWP_CAPABILITIES` highest, desired = 0 (hardware chooses),
min and EPP untouched. macOS rewrites it often, so this repeats every 250 ms.

**XCPM forced idle.** `xcpm_fi_update` isn't exported, but its only caller is `xcpm_cpu_control`, which
is reached through the exported `pmCPUControl(cmd, data)` (kpi.unsupported) via `pmDispatch[0x40]`.
Decoding `xcpm_cpu_control`'s jump tables gives:

| Command | Meaning | Data |
|---|---|---|
| `0xC008580A` | get forced idle | `{u32 ratio %, u32 period µs}` |
| `0xC008580B` | set forced idle | same; kernel checks ratio ≤ 100, period ≤ 1 s |

MSRDiag reads it every tick and puts the ratio back to 100 if macOS lowered it.
`re/decode_xcpm_fi.py` re-derives both codes from any kernel; the guard only enables this on builds
where they match.

**SFI.** `sfi_ctl(SFI_CTL_OPERATION_SET_CLASS_OFFTIME, class, 0)` cancels a class's forced idle
(root only). The guard does this every second while engaged.

**GPU.** AGPM's user client (`AGPMClient::externalMethod`, selectors 7301–7341) was decoded: open/close
(7301/7302, exclusive), floor/ceiling overrides (7326/7328), and `kAGPMSetPlimit` (7333, scalar limit +
type string straight into `gpuPlimitCallback`). With the SMC's GPU limit logged throughout, none of them
raised the Radeon's clock during a latch. The AMD driver's `BaffinThrottleAcDcInterrupt` shows why: the
SMC drives a hardware AC/DC throttle line into the GPU and the GPU's own firmware drops to its lowest
state. Overriding that would mean writing GPU power-management registers, which risks a GPU hang, so the
guard can instead switch macOS to the Intel GPU (`pmset -a gpuswitch 0`, previous mode restored after,
including after a crash).

**SMC limits.** `PZ3E`/`PZ4E` are writable, but the SMC reloads them every second and computes the zone
outputs from its own copy. Writing them has no effect.

## Why the SMC doesn't cross-check its sensors

- It fails safe: if the protection sensor says overload, it throttles. Trusting the wrong sensor could
  damage the battery; trusting the cautious one only costs speed.
- The sense resistor reads current almost instantly (to catch short spikes). The fuel gauge reports a
  ~1 s average over a slow bus. During spikes they disagree normally, so "only throttle if the gauge
  agrees" would blind the SMC to the events it exists for.
- The gauge lives inside the battery, which is the thing being protected.
- A stuck-but-plausible reading (10–12 A) passes open/short range checks.

The guard can take a different trade-off because a person chose it for one diagnosed Mac, real limits
still pass through, and the battery pack keeps its own overcurrent protection.

## What did not work (so you don't repeat it)

- Removing the board's thermal plist from `X86PlatformPlugin` and re-blessing without a KDK: unbootable.
- Raising SMC zone limits: reloaded every second.
- Every AGPM override for the Radeon: hardware throttle line.
- A firmware update (T2 24P6010) and a clean reinstall: the sensor fault is on the board.

## Tools

- `tools/smclog dump | watch [secs] [prefixes]`: read-only SMC reader (commands 5, 8, 9, 11 only).
- `tools/attrs.c` → `smckeyinfo KEY…`: type, size, attributes (0x40 = writable).
- `sysctl debug.msrdiag` + `tools/decode.py`: MSR readout (perf status, therm status, POWER_CTL, RAPL,
  limit reasons, HWP, forced idle).
- `tools/gpuload` (`IGPU=1` for the Intel GPU): Metal compute benchmark.
- `re/kcsyms.py`, `re/kcdis.py`: list symbols / disassemble a kext inside a fileset kernel collection.
- `re/decode_xcpm_fi.py`: re-derive the forced-idle commands from the installed kernel.
