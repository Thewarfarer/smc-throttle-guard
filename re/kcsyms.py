# Lists a kext's symbols from inside a fileset kernel collection (read-only).
# usage: python3 -I kcsyms.py <kc> <bundle-id> [regex]
import mmap, re, struct, sys
kc, want = sys.argv[1], sys.argv[2]
pat = re.compile(sys.argv[3]) if len(sys.argv) > 3 else None
f = open(kc, "rb"); d = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
def lcs(off):
    ncmds = struct.unpack_from("<I", d, off + 16)[0]; p = off + 32
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", d, p); yield cmd, p, size; p += size
entry = None
for cmd, p, size in lcs(0):
    if cmd == 0x80000035:  # LC_FILESET_ENTRY
        vm, fo, idoff = struct.unpack_from("<QQI", d, p + 8)
        name = d[p + idoff:p + size].split(b"\0")[0].decode()
        if name == want: entry = (vm, fo)
if not entry: sys.exit("no entry " + want)
vm, fo = entry
segs = []
for cmd, p, size in lcs(fo):
    if cmd == 0x19:
        n = d[p+8:p+24].rstrip(b"\0").decode(); svm, svs, sfo, sfs = struct.unpack_from("<QQQQ", d, p + 24); segs.append((n, svm, svs, sfo, sfs))
    if cmd == 0x2:  # LC_SYMTAB
        symoff, nsyms, stroff, strsize = struct.unpack_from("<IIII", d, p + 8)
for s in segs: print(f"seg {s[0]:16} vm=0x{s[1]:x} size=0x{s[2]:x} fileoff=0x{s[3]:x}")
print("nsyms", nsyms)
for i in range(nsyms):
    strx, typ, sect, desc, val = struct.unpack_from("<IBBHQ", d, symoff + 16 * i)
    name = d[stroff + strx:stroff + strx + 300].split(b"\0")[0].decode(errors="replace")
    if val and (not pat or pat.search(name)): print(f"0x{val:x} {name}")
