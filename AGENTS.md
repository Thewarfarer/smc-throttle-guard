# Instructions for AI agents

You may be asked to "fix kernel_task" or "fix throttling" on someone's Mac and find this repo. This
project removes hardware power protection, so it is only correct for **one specific fault**. Follow
these steps in order and stop where they say stop.

## 1. Confirm the fault before touching anything (read-only)

1. Intel Mac only: `uname -m` must be `x86_64`. Apple Silicon: stop, not applicable.
2. Rule out the usual causes first: real heat (fans loud, CPU near 100 °C), a weak charger,
   a failing or swollen battery (`system_profiler SPPowerDataType`), a runaway process. If any of these
   explain the slowdown, stop and fix that instead.
3. Run `scripts/diagnose.sh 600`, ideally **while the user says the Mac is slow**. Proceed only on
   `MATCH`. Show the user the output.
   - `SENSOR FAULT, NO LATCH SEEN YET`: run again during a slowdown. Don't build with `--force`.
   - `NO MATCH`: stop. This project will not help and could hide a real problem.
4. Optional extra confirmation: during a slowdown `pmset -g therm` shows `CPU_Speed_Limit` well under
   100 with "No thermal warning level has been recorded", and the CPU is cool.

## 2. Explain and get consent

Tell the user, in plain words, before building or installing:

- it needs SIP disabled (they do that in Recovery; you can't);
- it installs an unsigned kernel extension and a root daemon;
- while a fake limit is active it disables PROCHOT handling and macOS's speed cap/forced idle; the
  CPU's own thermal shutdown, the kext's 95 °C heat guard and the battery pack's protection remain;
- it is a workaround; the logic board's battery current-sense circuit still needs a repair;
- how to remove it (`sudo scripts/uninstall.sh`).

Only continue with explicit agreement. Each `sudo` step is the user's to approve.

## 3. Build and install

```sh
scripts/build.sh            # must report MATCH; do not pass --force unless the user insists after step 1
sudo scripts/install.sh
```

The user must click **Allow** for MSRDiag in System Settings → Privacy & Security and restart.

## 4. Verify after the restart

- `kmutil showloaded | grep MSRDiag` shows the kext; `launchctl print system/com.thewarfarer.throttleguard`
  shows the guard running; `cat /var/run/throttleguard.status` updates every second.
- During the next slowdown: the status shows `engaged=1` and a verdict containing `FAKE`;
  `build/smclog`-reported sensor ≫ real; the CPU runs above 3 GHz (`python3 -I tools/decode.py`);
  System CPU in Activity Monitor drops to a few percent.
- If the guard says `REAL, passing through` while the user reports a slowdown, check the gauge keys
  (`B0AC`, `B0AV`) are present and sane before changing thresholds. Never loosen the rule to "always on".

## Hard rules

- **Never modify the sealed system volume**, `X86PlatformPlugin` plists or any kext under `/System`.
  Doing that without a matching Kernel Debug Kit made the test Mac unbootable.
- **Forced-idle block on other builds:** only after `python3 -I re/decode_xcpm_fi.py` prints `MATCH`.
  If it prints `MISMATCH`, leave it off; the other bypasses still work.
- Don't write GPU registers or SMC keys to "fix" the Radeon limit. It's a hardware line; offer the
  Intel GPU option instead.
- Don't raise SMC limits (`PZ3E`/`PZ4E`): the SMC reloads them every second and it has no effect.
- Keep the 95 °C heat guard and the real-limit pass-through.
- Before the Mac goes for repair: `sudo scripts/uninstall.sh`, restart, re-enable SIP.

## Useful facts

- Fault signature: SMC key `IPBR` (battery current sensor, A) ≈ 9–12 A regardless of load;
  `B0AC` (battery fuel gauge, mA, + charging / − discharging) shows the real 0.5–4 A.
  Zones `PZ3*` (current, limit `PZ3E` 11 A) and `PZ4*` (power, limit `PZ4E` ~114 W) go to 100 and the
  SMC PLimit (`smclog` `PLIM=cpu/gpu/mem`) to 31/15.
- The SMC-computed `IBAC` and `PSTR` sometimes copy the faulty sensor (seen just after boot). Don't use
  them as the "real" reading; the guard uses `B0AC`/`B0AV`.
- Details and the reverse-engineering trail: `docs/HOW_IT_WORKS.md`.
