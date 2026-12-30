#!/usr/bin/env python3
# Decodes `sysctl -n debug.msrdiag` output from the MSRDiag kext into throttle reasons.
import subprocess, sys

raw = sys.argv[1] if len(sys.argv) > 1 else subprocess.run(
    ["sysctl", "-n", "debug.msrdiag"], capture_output=True, text=True, check=True).stdout
f = dict(kv.split("=") for kv in raw.split())
flags = {k: f.pop(k) for k in ("hwp", "bdoff", "hwpmax", "fiblock", "fi", "fifix", "guard") if k in f}
r = {int(k, 16): int(v, 16) for k, v in f.items() if k != "cpu"}
bit = lambda v, b: (v >> b) & 1

tjmax = (r[0x1A2] >> 16) & 0xFF
unit = 1 / (1 << (r[0x606] & 0xF))
core_t = tjmax - ((r[0x19C] >> 16) & 0x7F)
pkg_t = tjmax - ((r[0x1B1] >> 16) & 0x7F)
pl1 = (r[0x610] & 0x7FFF) * unit
pl2 = ((r[0x610] >> 32) & 0x7FFF) * unit

print(f"cpu {f['cpu']}: running {((r[0x198] >> 8) & 0xFF) * 100} MHz (PERF_CTL {((r[0x199] >> 8) & 0xFF) * 100} MHz, ignored under HWP)")
print(f"temps: core {core_t} C, package {pkg_t} C (TjMax {tjmax} C)")
print(f"BD PROCHOT (external slow-down input) enabled: {'yes' if bit(r[0x1FC], 0) else 'no'}")
print(f"power limits: PL1 {pl1:.1f} W, PL2 {pl2:.1f} W")
print(f"PROCHOT now: core {bit(r[0x19C], 2)} pkg {bit(r[0x1B1], 2)} | seen since boot: core {bit(r[0x19C], 3)} pkg {bit(r[0x1B1], 3)}")
print(f"thermal now: core {bit(r[0x19C], 0)} pkg {bit(r[0x1B1], 0)} | power-limit now: core {bit(r[0x19C], 10)} pkg {bit(r[0x1B1], 10)}")

reasons = {0: "PROCHOT", 1: "Thermal", 4: "Residency state regulation", 5: "Running avg thermal",
           6: "VR thermal alert", 7: "VR current (TDC)", 8: "Other (EDP)", 10: "PL1 power limit",
           11: "PL2 power limit", 12: "Max turbo limit", 13: "Turbo transition attenuation"}
for name, msr in (("core", 0x64F), ("gfx", 0x6B0), ("ring", 0x6B1)):
    v = r[msr]
    now = [n for b, n in reasons.items() if bit(v, b)]
    log = [n for b, n in reasons.items() if bit(v, b + 16)]
    print(f"{name} limit reasons now: {', '.join(now) or 'none'} | logged: {', '.join(log) or 'none'}")
if 0x774 in r:
    print(f"HWP: max perf {((r[0x774] >> 8) & 0xFF) * 100} MHz of {(r[0x771] & 0xFF) * 100} MHz, min {(r[0x774] & 0xFF) * 100} MHz")
if flags:
    print(f"overrides: bd_prochot_off={flags.get('bdoff')} hwp_max={flags.get('hwpmax')} fi_block={flags.get('fiblock')} guard_tripped={flags.get('guard')} (hwp supported/enabled={flags.get('hwp')})")
    print(f"forced idle: ratio/period_us={flags.get('fi')} restores={flags.get('fifix')}")
