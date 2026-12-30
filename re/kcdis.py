# Disassembles [addr, end) from a kernel collection whose entry has vmaddr == fileoff (true for this KC),
# by wrapping the bytes in an assembler file and running objdump. usage: kcdis.py <kc> <hexaddr> <hexend>
import subprocess, sys, tempfile, os
kc, a, e = sys.argv[1], int(sys.argv[2], 16), int(sys.argv[3], 16)
with open(kc, "rb") as f:
    f.seek(a); b = f.read(e - a)
tmp = tempfile.mkdtemp()
s = os.path.join(tmp, "x.s"); o = os.path.join(tmp, "x.o")
with open(s, "w") as f:
    f.write(".text\n.globl _f\n_f:\n" + "".join(f".byte {x}\n" for x in b))
subprocess.run(["clang", "-c", "-arch", "x86_64", s, "-o", o], check=True)
out = subprocess.run(["objdump", "-d", "--no-show-raw-insn", o], capture_output=True, text=True).stdout
for line in out.splitlines():
    p = line.strip().split(":", 1)
    try:
        off = int(p[0], 16); print(f"{a + off:x}:{p[1]}")
    except ValueError:
        pass
