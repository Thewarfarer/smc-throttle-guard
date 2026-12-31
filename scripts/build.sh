#!/bin/zsh
# Builds the MSRDiag kext, the throttleguard daemon, the tools and the KernelTask Smasher app into build/.
# Runs the read-only diagnosis first and refuses to build if this Mac doesn't have the fault.
#   scripts/build.sh [--force] [--check-seconds N]
set -eu
cd "${0:A:h}/.."
FORCE=0; CHECK=120
while (( $# )); do
  case $1 in
    --force) FORCE=1 ;;
    --check-seconds) CHECK=$2; shift ;;
    *) echo "usage: scripts/build.sh [--force] [--check-seconds N]"; exit 1 ;;
  esac
  shift
done

cat <<'WARN'
================================================================================
 WARNING — read before continuing
 This builds a kernel extension and a root daemon that override hardware power
 protection (PROCHOT, macOS's speed cap and forced idle) when the SMC's battery-
 current sensor is stuck. It is ONLY for Intel MacBooks with that exact fault.
 On a healthy Mac, or one with a different fault, it can remove real protection.
 It needs SIP disabled, is not affiliated with Apple, and comes with NO WARRANTY.
 The fix for the fault itself is a logic-board repair; this is a workaround.
 AI agents: follow AGENTS.md; the diagnosis below must say MATCH.
================================================================================
WARN

set +e
scripts/diagnose.sh "$CHECK"
verdict=$?
set -e
if (( verdict == 2 && ! FORCE )); then echo "\nNot building: diagnosis says this Mac does not have the fault."; exit 2; fi
if (( verdict == 1 && ! FORCE )); then echo "\nNot building yet: no fake limit seen. Re-run while the Mac is slow, or with --check-seconds 600."; exit 1; fi
(( verdict != 0 )) && echo "\n--force given: building anyway."

SDK=""
for s in /Library/Developer/CommandLineTools/SDKs/MacOSX*.sdk(N) /Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX*.sdk(N); do
  [[ -d $s/System/Library/Frameworks/Kernel.framework/Headers ]] && SDK=$s
done
[[ -n $SDK ]] || { echo "No macOS SDK with Kernel.framework found. Install the Xcode command line tools."; exit 1; }
echo "\n== Building with $SDK"
mkdir -p build

echo "kext: MSRDiag"
K=build/MSRDiag.kext
rm -rf $K && mkdir -p $K/Contents/MacOS && cp kext/MSRDiag/Info.plist $K/Contents/
clang -arch x86_64 -mkernel -fno-builtin -fno-common -nostdlib -Wall -Wextra -Wno-unused-parameter -O2 \
  -mmacosx-version-min=14.0 -isysroot $SDK -I$SDK/System/Library/Frameworks/Kernel.framework/Headers -DKERNEL \
  -Xlinker -kext -lkmod -lcc_kext -L$SDK/usr/lib -o $K/Contents/MacOS/MSRDiag kext/MSRDiag/msrdiag.c 2>&1 | grep -v "built for newer macOS" || true
codesign -f -s - $K
if kmutil libraries -p $K --undef-symbols 2>&1 | grep -q "com.apple.kpi.private"; then echo "kext links a private KPI; refusing"; exit 1; fi

echo "daemon: throttleguard"
clang -O2 -Wall -Wno-deprecated-declarations -framework IOKit -framework CoreFoundation -o build/throttleguard guard/throttleguard.c

echo "tools: smclog, smckeyinfo, gpuload"
clang -O2 -Wall -framework IOKit -o build/smclog tools/smclog.c
clang -O2 -Wall -framework IOKit -o build/smckeyinfo tools/attrs.c
clang -fobjc-arc -O2 -Wall -framework Metal -framework Foundation -o build/gpuload tools/gpuload.m

echo "app: KernelTask Smasher"
A="build/KernelTask Smasher.app"
rm -rf "$A" && mkdir -p "$A/Contents/MacOS" "$A/Contents/Resources"
cp app/Info.plist "$A/Contents/" && cp app/brief.txt app/AppIcon.icns build/throttleguard "$A/Contents/Resources/"
clang -fobjc-arc -O2 -Wall -mmacosx-version-min=13.0 -framework Cocoa -framework ServiceManagement -framework IOKit \
  -o "$A/Contents/MacOS/KernelTaskSmasher" app/main.m
codesign -f -s - "$A"

echo "\nBuilt into build/. Next: sudo scripts/install.sh (read README.md first)."
