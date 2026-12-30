#!/bin/zsh
# Read-only check for the "stuck SMC battery-current sensor" fault this project works around.
# It changes nothing. Run it for a while (ideally until a slowdown happens) before building anything.
#   scripts/diagnose.sh [seconds]      default 120
# Exit codes: 0 = MATCH, 1 = sensor fault but no latch seen yet, 2 = NO MATCH / not applicable
set -u
cd "${0:A:h}/.."
SECS=${1:-120}
mkdir -p build
if [[ ! -x build/smclog || tools/smclog.c -nt build/smclog ]]; then
  clang -O2 -Wall -framework IOKit -o build/smclog tools/smclog.c || { echo "can't build tools/smclog.c (install Xcode command line tools)"; exit 2; }
fi

echo "== Machine"
model=$(sysctl -n hw.model); build=$(sysctl -n kern.osversion); arch=$(uname -m)
echo "model $model · macOS $(sw_vers -productVersion) ($build) · $arch · $(sysctl -n machdep.cpu.brand_string 2>/dev/null)"
if [[ $arch != x86_64 ]]; then echo "NO MATCH: Apple Silicon Macs are not supported (no SMC/MSR path like this)."; exit 2; fi
[[ $model == MacBookPro15,1 ]] || echo "note: only tested on MacBookPro15,1 (15-inch 2018). Other Intel MacBooks may expose different SMC keys."
echo "SIP: $(csrutil status 2>/dev/null | sed 's/.*status: //')"
echo

echo "== Required SMC keys"
probe=$(build/smclog watch 1 "IBPV" 2>/dev/null | tr ' ' '\n')
missing=0
for k in IPBR B0AC B0AV PZ3E PZ4E PZ3T PZ4T; do
  v=$(print -r -- "$probe" | grep -E "^$k=" | cut -d= -f2)
  printf "  %-5s %s\n" $k "${v:-MISSING}"; [[ -z $v ]] && missing=1
done
if (( missing )); then echo "NO MATCH: this Mac's SMC doesn't expose the keys the guard relies on."; exit 2; fi
echo

echo "== Sampling for ${SECS}s (sensor = SMC battery-current sensor IPBR, real = battery fuel gauge B0AC)"
build/smclog watch "$SECS" "IBPV" 2>/dev/null | awk '
  function v(k,   i, a) { for (i = 2; i <= NF; i++) { split($i, a, "="); if (a[1] == k) return a[2] } return "" }
  {
    split(v("PLIM"), pl, "/"); sensor = v("IPBR") + 0; real = v("B0AC") / 1000; if (real < 0) real = -real
    volts = v("B0AV") / 1000; lim_a = v("PZ3E") + 0; lim_w = v("PZ4E") + 0
    n++; if (sensor - real >= 5) stuck++
    if ((pl[1] + 0 > 0 || pl[2] + 0 > 0) && real <= 0.8 * lim_a && real * volts <= 0.8 * lim_w && sensor - real >= 5) fake++
    if (pl[1] + 0 > 0 || pl[2] + 0 > 0) limited++
    if (n % 10 == 1) printf "  %s SMC limit cpu/gpu %s/%s · sensor %.2f A · real %.2f A · limits %.1f A / %.1f W\n", $1, pl[1], pl[2], sensor, real, lim_a, lim_w
  }
  END {
    printf "\n  samples %d · sensor >= real+5A in %d · SMC limiting in %d · limiting with light real load in %d\n", n, stuck, limited, fake
    if (n == 0) { print "NO MATCH: no samples"; exit 2 }
    if (stuck < n * 0.8) { print "NO MATCH: the SMC sensor agrees with the battery gauge. This project will not help; get the Mac checked."; exit 2 }
    if (fake == 0) { print "SENSOR FAULT, NO LATCH SEEN YET: the sensor reads high but the SMC did not limit during sampling. Run again for longer, ideally while the Mac is slow."; exit 1 }
    print "MATCH: the SMC is limiting the Mac because of a stuck battery-current sensor while the real load is light."
    exit 0
  }'
rc=$?
echo
pmset -g therm | grep -E "Limit" | sed 's/^/  macOS: /'
exit $rc
