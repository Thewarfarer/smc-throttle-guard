#!/usr/bin/env python3
"""Re-derives the XCPM forced-idle pmCPUControl commands from the installed kernel (read-only).

MSRDiag's forced-idle block calls pmCPUControl(GET/SET_FORCED_IDLE) with command codes that were
decoded from the 23J643 kernel. This script disassembles _xcpm_cpu_control, decodes its jump tables,
and finds the case that calls _xcpm_fi_update (SET) and the one that converts the forced-idle period
from ns to us (GET). If both match the codes MSRDiag uses, the current build is safe for the block.

usage: python3 -I decode_xcpm_fi.py [kernel]               report only
       sudo python3 -I decode_xcpm_fi.py --mark-verified   also let the guard use the block on this build
"""
import re
import struct
import subprocess
import sys

EXPECTED_GET, EXPECTED_SET = 0xC008580A, 0xC008580B
VERIFIED_FILE = "/Library/Preferences/com.thewarfarer.throttleguard.fi_verified"
NS_TO_US_MAGIC = "0x20c49ba5e353f7cf"  # multiply-high constant compilers emit for /1000

args = [a for a in sys.argv[1:] if not a.startswith("--")]
kernel = args[0] if args else "/System/Library/Kernels/kernel"
mark = "--mark-verified" in sys.argv

data = open(kernel, "rb").read()
ncmds = struct.unpack_from("<I", data, 16)[0]
off, segs = 32, []
for _ in range(ncmds):
    cmd, size = struct.unpack_from("<II", data, off)
    if cmd == 0x19:  # LC_SEGMENT_64
        vm, vms, fo = struct.unpack_from("<QQQ", data, off + 24)
        segs.append((vm, vms, fo))
    off += size


def read_i32(addr):
    for vm, vms, fo in segs:
        if vm <= addr < vm + vms:
            return struct.unpack_from("<i", data, fo + addr - vm)[0]
    raise ValueError(hex(addr))


asm = subprocess.run(["otool", "-tV", "-p", "_xcpm_cpu_control", kernel],
                     capture_output=True, text=True, check=True).stdout.splitlines()
insns = []  # (addr, text) for _xcpm_cpu_control only
started = False
for line in asm:
    if re.match(r"^_\w+:$", line):
        if started:
            break
        started = line.startswith("_xcpm_cpu_control")
        continue
    m = re.match(r"^([0-9a-f]{16})\s+(.*)$", line)
    if started and m:
        insns.append((int(m.group(1), 16), m.group(2)))
if not insns:
    sys.exit("could not disassemble _xcpm_cpu_control")
index = {a: i for i, (a, _) in enumerate(insns)}


def block_from(addr, limit=40):
    """Instructions from a case entry up to the next unconditional jump or return."""
    if addr not in index:
        return []
    out = []
    for _, t in insns[index[addr]:index[addr] + limit]:
        out.append(t)
        if t.startswith(("jmp", "retq")):
            break
    return out


found = {}
for i, (a, t) in enumerate(insns):
    m = re.match(r"leaq\s+(-?0x[0-9a-f]+)\(%rip\), %(\w+)", t)
    if not m or i + 1 >= len(insns) or "movslq" not in insns[i + 1][1]:
        continue
    table = insns[i + 1][0] + int(m.group(1), 16)
    # walk back for the bias (leal IMM(%r15) / addl $IMM, %r15d) and the bounds check (cmpl $N)
    base = count = None
    for _, prev in reversed(insns[max(0, i - 6):i]):
        mb = re.match(r"(?:leal\s+(-?0x[0-9a-f]+)\(%r15\)|addl\s+\$(0x[0-9a-f]+), %r15d)", prev)
        mc = re.match(r"cmpl\s+\$(0x[0-9a-f]+), %(?:eax|r15d)", prev)
        if mc and count is None:
            count = int(mc.group(1), 16) + 1
        if mb and base is None:
            base = (-int(mb.group(1) or mb.group(2), 16)) & 0xFFFFFFFF
    if base is None or count is None:
        continue
    for n in range(count):
        target = (table + read_i32(table + 4 * n)) & 0xFFFFFFFFFFFFFFFF
        body = " | ".join(block_from(target))
        code = (base + n) & 0xFFFFFFFF
        if "_xcpm_fi_update" in body:
            found["SET"] = code
        elif NS_TO_US_MAGIC in body:
            found.setdefault("GET", code)

build = subprocess.run(["sysctl", "-n", "kern.osversion"], capture_output=True, text=True).stdout.strip()
print(f"kernel build {build}")
for k, exp in (("GET", EXPECTED_GET), ("SET", EXPECTED_SET)):
    v = found.get(k)
    print(f"  {k}_FORCED_IDLE: {hex(v) if v is not None else 'not found'} (MSRDiag uses {hex(exp)})")
ok = found.get("GET") == EXPECTED_GET and found.get("SET") == EXPECTED_SET
print("MATCH: the forced-idle block is safe on this build" if ok else
      "MISMATCH: do NOT enable the forced-idle block on this build")
if ok and mark:
    with open(VERIFIED_FILE, "w") as f:
        f.write(build + "\n")
    print(f"wrote {VERIFIED_FILE}")
sys.exit(0 if ok else 2)
