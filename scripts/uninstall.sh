#!/bin/zsh
# Removes everything install.sh (or the app) put on the system and restores GPU switching. Run with sudo.
#   sudo scripts/uninstall.sh
set -u
[[ $EUID -eq 0 ]] || { echo "run with sudo"; exit 1; }
P=/Library/Preferences/com.thewarfarer.throttleguard
# stopping the guard turns its bypasses off and restores the saved GPU-switching mode
launchctl bootout system /Library/LaunchDaemons/com.thewarfarer.throttleguard.plist 2>/dev/null
launchctl bootout system /Library/LaunchDaemons/com.thewarfarer.sficlear.plist 2>/dev/null
[[ -f $P.gpuswitch ]] && pmset -a gpuswitch "$(cat $P.gpuswitch)"
sysctl debug.msrdiag_bdprochot_off=0 debug.msrdiag_hwp_max=0 debug.msrdiag_fi_block=0 2>/dev/null
kmutil unload -b com.thewarfarer.MSRDiag 2>/dev/null
rm -rf /Library/Extensions/MSRDiag.kext \
  /Library/LaunchDaemons/com.thewarfarer.msrdiag.plist /Library/LaunchDaemons/com.thewarfarer.throttleguard.plist \
  /Library/LaunchDaemons/com.thewarfarer.sficlear.plist /usr/local/libexec/throttleguard /usr/local/libexec/sficlear \
  /var/run/throttleguard.status $P.igpu $P.gpuswitch $P.fi_verified "/Applications/KernelTask Smasher.app" "/Applications/Unthrottle.app" "/Applications/Throttle Helper.app"
kmutil clear-staging 2>/dev/null
echo "Removed. Restart, then re-enable SIP in Recovery: csrutil enable && csrutil authenticated-root enable"
