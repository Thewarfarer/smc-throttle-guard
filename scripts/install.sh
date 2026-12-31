#!/bin/zsh
# Installs what scripts/build.sh built. Run with sudo. Touches only /Library/Extensions,
# /Library/LaunchDaemons, /usr/local/libexec and /Applications — never the sealed system volume.
#   sudo scripts/install.sh
set -eu
cd "${0:A:h}/.."
[[ $EUID -eq 0 ]] || { echo "run with sudo"; exit 1; }
[[ -d build/MSRDiag.kext && -x build/throttleguard && -d "build/KernelTask Smasher.app" ]] || { echo "run scripts/build.sh first"; exit 1; }
csrutil status | grep -q disabled || { echo "SIP is enabled. The unsigned kext can't load: disable SIP in Recovery (csrutil disable) first."; exit 1; }

KEXT=/Library/Extensions/MSRDiag.kext
KEXT_DAEMON=/Library/LaunchDaemons/com.thewarfarer.msrdiag.plist
GUARD=/usr/local/libexec/throttleguard
GUARD_DAEMON=/Library/LaunchDaemons/com.thewarfarer.throttleguard.plist

echo "kext -> $KEXT"
kmutil unload -b com.thewarfarer.MSRDiag 2>/dev/null || true
rm -rf $KEXT && cp -R build/MSRDiag.kext $KEXT && chown -R root:wheel $KEXT && chmod -R 755 $KEXT

echo "startup items"
cat > $KEXT_DAEMON <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>Label</key><string>com.thewarfarer.msrdiag</string>
	<key>ProgramArguments</key><array><string>/usr/bin/kmutil</string><string>load</string><string>-p</string><string>$KEXT</string></array>
	<key>RunAtLoad</key><true/>
	<key>StandardErrorPath</key><string>/var/log/msrdiag-load.log</string>
</dict></plist>
EOF
mkdir -p /usr/local/libexec && cp build/throttleguard $GUARD && chown root:wheel $GUARD && chmod 755 $GUARD
cat > $GUARD_DAEMON <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>Label</key><string>com.thewarfarer.throttleguard</string>
	<key>ProgramArguments</key><array><string>$GUARD</string></array>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
</dict></plist>
EOF
chown root:wheel $KEXT_DAEMON $GUARD_DAEMON && chmod 644 $KEXT_DAEMON $GUARD_DAEMON
launchctl bootout system $GUARD_DAEMON 2>/dev/null || true
launchctl bootstrap system $GUARD_DAEMON

echo "app -> /Applications/KernelTask Smasher.app"
rm -rf "/Applications/Throttle Helper.app" "/Applications/Unthrottle.app" "/Applications/KernelTask Smasher.app" && cp -R "build/KernelTask Smasher.app" /Applications/  # also drops pre-rename apps

echo "loading the kext (macOS will ask for approval the first time)"
if kmutil load -p $KEXT 2>&1 | grep -q "not approved"; then
  cat <<'NEXT'

NEXT STEPS
 1. System Settings > Privacy & Security: click "Allow" for the blocked system software (MSRDiag).
 2. Restart. The kext then loads at every boot and the Smart guard runs on its own.
 3. Open "KernelTask Smasher" from Applications (tick "Open at login" in its menu if you like).
NEXT
else
  echo "kext loaded. Open \"KernelTask Smasher\" from Applications."
fi
