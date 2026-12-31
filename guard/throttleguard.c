// throttleguard: sits between the SMC and macOS. Every second it checks whether an SMC performance
// limit is backed by real hardware readings; if the only trigger is the stuck battery-current sensor
// it engages the bypasses (PROCHOT override, HWP full speed, forced-idle block, SFI clear via MSRDiag,
// and optionally a switch to the integrated GPU),
// otherwise it leaves macOS's throttling alone. Runs as root (LaunchDaemon).
//   status: /var/run/throttleguard.status   log: /var/log/throttleguard.log
//   throttleguard dry N   print the verdict for N seconds without changing anything
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <sys/syscall.h>
#include <time.h>
#include <signal.h>
#include <unistd.h>

// A limit is "fake" when the SMC's battery-current sensor is high but the independent battery gauge is
// well inside the SMC's own limits (PZ3E current, PZ4E power) and the battery is cool.
#define FAKE_SENSOR_MIN_A 8.0      // stuck sensor reads ~10-12 A
#define GAUGE_SHARE_OF_LIMIT 0.8   // real current/power must stay under 80% of the SMC's limit
#define BATTERY_MAX_C 45.0         // any battery cell
#define ENGAGE_AFTER_S 2
#define RELEASE_AFTER_S 5
#define REARM_BELOW_C 80.0       // re-arm the kext's 95 C heat guard once the CPU has cooled

enum { CMD_READ_BYTES = 5, CMD_READ_KEYINFO = 9, CMD_READ_PLIMIT = 11 };
typedef struct { char major, minor, build, reserved; UInt16 release; } Vers;
typedef struct { UInt16 version, length; UInt32 cpuPLimit, gpuPLimit, memPLimit; } PLimit;
typedef struct { UInt32 dataSize, dataType; char dataAttributes; } KeyInfo;
typedef struct { UInt32 key; Vers vers; PLimit pLimitData; KeyInfo keyInfo; char result, status, data8; UInt32 data32; unsigned char bytes[32]; } SMCData;

static io_connect_t conn;

static int call(SMCData *in, SMCData *out)
{
    size_t size = sizeof(SMCData);
    memset(out, 0, sizeof(*out));
    return IOConnectCallStructMethod(conn, 2, in, sizeof(SMCData), out, &size) == kIOReturnSuccess && out->result == 0;
}

static UInt32 fourcc(const char *s) { return (UInt32)s[0] << 24 | (UInt32)s[1] << 16 | (UInt32)s[2] << 8 | (UInt32)s[3]; }

// Reads a key as a number (flt little-endian, sp78 big-endian); NAN if missing.
static double key(const char *k)
{
    SMCData in = {0}, out;
    in.key = fourcc(k);
    in.data8 = CMD_READ_KEYINFO;
    if (!call(&in, &out))
        return NAN;
    in.keyInfo = out.keyInfo;
    in.data8 = CMD_READ_BYTES;
    if (!call(&in, &out))
        return NAN;
    if (in.keyInfo.dataType == fourcc("flt ")) {
        float f;
        memcpy(&f, out.bytes, 4);
        return f;
    }
    if (in.keyInfo.dataType == fourcc("sp78"))
        return (int16_t)(out.bytes[0] << 8 | out.bytes[1]) / 256.0;
    if (in.keyInfo.dataType == fourcc("si16"))
        return (int16_t)(out.bytes[0] << 8 | out.bytes[1]);
    if (in.keyInfo.dataType == fourcc("ui16"))
        return (uint16_t)(out.bytes[0] << 8 | out.bytes[1]);
    return NAN;
}

static PLimit plimits(void)
{
    SMCData in = {0}, out;
    PLimit none = {0};
    in.data8 = CMD_READ_PLIMIT;
    return call(&in, &out) ? out.pLimitData : none;
}

static void set_switch(const char *name, int v) { sysctlbyname(name, NULL, NULL, &v, sizeof(v)); }

// The SMC throttles the Radeon in hardware (its AC/DC GPIO line), which macOS can't override. If this
// flag file exists, the guard moves macOS to the integrated GPU while a fake limit is active instead,
// and restores the previous GPU-switching mode afterwards.
#define IGPU_FLAG "/Library/Preferences/com.thewarfarer.throttleguard.igpu"
#define IGPU_SAVED "/Library/Preferences/com.thewarfarer.throttleguard.gpuswitch"  // survives a crash or power loss
#define IGPU_AFTER_S 3       // GPU limit must last this long before switching to Intel
#define IGPU_BACK_AFTER_S 60 // and be gone this long before switching back (the latch flickers)
static int saved_gpuswitch = -1;

static int run(const char *cmd, char *out, size_t n)
{
    FILE *p = popen(cmd, "r");
    if (!p)
        return -1;
    size_t got = out ? fread(out, 1, n - 1, p) : 0;
    if (out)
        out[got] = 0;
    return pclose(p);
}

static void igpu_mode(int on)
{
    char buf[4096];
    if (on && saved_gpuswitch < 0 && access(IGPU_FLAG, F_OK) == 0) {
        if (run("/usr/bin/pmset -g", buf, sizeof(buf)) == 0) {
            char *g = strstr(buf, "gpuswitch");
            saved_gpuswitch = g ? atoi(g + strlen("gpuswitch")) : 2;
            FILE *f = fopen(IGPU_SAVED, "w");
            if (f) {
                fprintf(f, "%d\n", saved_gpuswitch);
                fclose(f);
            }
            run("/usr/bin/pmset -a gpuswitch 0", NULL, 0);
        }
    } else if (!on && saved_gpuswitch >= 0) {
        snprintf(buf, sizeof(buf), "/usr/bin/pmset -a gpuswitch %d", saved_gpuswitch);
        run(buf, NULL, 0);
        saved_gpuswitch = -1;
        unlink(IGPU_SAVED);
    }
}

// After a crash or power loss while on the Intel GPU, put the user's GPU-switching mode back.
static void igpu_recover(void)
{
    FILE *f = fopen(IGPU_SAVED, "r");
    if (!f)
        return;
    if (fscanf(f, "%d", &saved_gpuswitch) != 1)
        saved_gpuswitch = 2;
    fclose(f);
    igpu_mode(0);
}

// The forced-idle commands were decoded from specific kernels; only use them where they're verified.
// re/decode_xcpm_fi.py writes the current build to FI_VERIFIED_FILE after re-deriving the same codes.
#define FI_VERIFIED_FILE "/Library/Preferences/com.thewarfarer.throttleguard.fi_verified"
static const char *fi_verified_builds[] = {"23J643"};

static int fi_allowed(void)
{
    char build[32] = {0}, file[64] = {0};
    size_t n = sizeof(build) - 1;
    if (sysctlbyname("kern.osversion", build, &n, NULL, 0) != 0)
        return 0;
    for (size_t i = 0; i < sizeof(fi_verified_builds) / sizeof(*fi_verified_builds); i++)
        if (!strcmp(build, fi_verified_builds[i]))
            return 1;
    FILE *f = fopen(FI_VERIFIED_FILE, "r");
    if (f) {
        if (fgets(file, sizeof(file), f))
            file[strcspn(file, "\n")] = 0;
        fclose(f);
    }
    return file[0] && !strcmp(build, file);
}

static void bypass(int on)
{
    set_switch("debug.msrdiag_bdprochot_off", on);
    set_switch("debug.msrdiag_hwp_max", on);
    set_switch("debug.msrdiag_fi_block", on && fi_allowed());
}

// Reads back the kext's switches: 1 if every override we want is on. Fails (0) while the kext is not loaded
// yet, which happens at boot when the guard starts before the kext loader daemon finishes.
static int bypass_active(void)
{
    int bd = 0, hwp = 0, fi = 0;
    size_t len = sizeof(int);
    if (sysctlbyname("debug.msrdiag_bdprochot_off", &bd, &len, NULL, 0) != 0)
        return 0;
    len = sizeof(int);
    sysctlbyname("debug.msrdiag_hwp_max", &hwp, &len, NULL, 0);
    len = sizeof(int);
    sysctlbyname("debug.msrdiag_fi_block", &fi, &len, NULL, 0);
    return bd && hwp && (fi || !fi_allowed());
}

static void sfi_clear(void)
{
    for (int c = 1; c < 32; c++) {
        uint64_t off = 0;
        if (syscall(SYS_sfi_ctl, 4 /* GET_CLASS_OFFTIME */, c, 0, &off) == 0 && off)
            syscall(SYS_sfi_ctl, 3 /* SET_CLASS_OFFTIME, 0 = cancel */, c, 0, NULL);
    }
}

static void stamp(char *ts, size_t n)
{
    time_t now = time(NULL);
    strftime(ts, n, "%Y-%m-%d %H:%M:%S", localtime(&now));
}

static volatile sig_atomic_t stop_requested;
static void on_stop(int sig) { stop_requested = 1; }

int main(int argc, char **argv)
{
    signal(SIGTERM, on_stop);
    signal(SIGINT, on_stop);
    int dry = argc > 1 && !strcmp(argv[1], "dry") ? (argc > 2 ? atoi(argv[2]) : 10) : 0;
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!svc || IOServiceOpen(svc, mach_task_self(), 0, &conn) != kIOReturnSuccess) {
        fprintf(stderr, "can't open AppleSMC\n");
        return 1;
    }
    FILE *log = dry ? NULL : fopen("/var/log/throttleguard.log", "a");
    int engaged = 0, fake_s = 0, clear_s = 0, gpu_lim_s = 0, gpu_clear_s = 0;
    if (!dry) {
        bypass(0);
        igpu_recover();
    }

    while (!stop_requested) {
        // The kext refuses overrides after its heat guard trips; re-arm it only once the CPU is cool.
        int tripped = 0;
        size_t len = sizeof(tripped);
        double cpu_c = key("TC0P");
        if (isnan(cpu_c))
            cpu_c = key("TCXC");
        if (!dry && sysctlbyname("debug.msrdiag_guard", &tripped, &len, NULL, 0) == 0 && tripped && cpu_c < REARM_BELOW_C) {
            set_switch("debug.msrdiag_guard", 0);
            if (log) {
                char t[32];
                stamp(t, sizeof(t));
                fprintf(log, "%s heat guard re-armed (CPU %.0f C)\n", t, cpu_c);
                fflush(log);
            }
        }
        PLimit pl = plimits();
        UInt32 plim = pl.cpuPLimit;
        // "Real" current/voltage come from the battery pack's own fuel gauge (B0AC mA, B0AV mV). The SMC's
        // IBAC/PSTR are computed and sometimes copy the faulty sensor (seen right after boot).
        double sensor = key("IPBR"), system = key("PSTR");
        double gauge = key("B0AC") / 1000.0, volts = key("B0AV") / 1000.0;
        if (isnan(gauge) || isnan(volts)) {
            gauge = key("IBAC");
            volts = key("VP0R");
        }
        double limit_a = key("PZ3E"), limit_w = key("PZ4E");
        double batt = fmax(fmax(key("TB0T"), key("TB1T")), key("TB2T"));
        int fake = (plim > 0 || pl.gpuPLimit > 0) && sensor >= FAKE_SENSOR_MIN_A &&
                   fabs(gauge) <= GAUGE_SHARE_OF_LIMIT * limit_a &&
                   fabs(gauge) * volts <= GAUGE_SHARE_OF_LIMIT * limit_w && batt <= BATTERY_MAX_C;
        const char *why;

        fake_s = fake ? fake_s + 1 : 0;
        clear_s = plim == 0 && pl.gpuPLimit == 0 ? clear_s + 1 : 0;
        if (!engaged && fake_s >= ENGAGE_AFTER_S) {
            engaged = 1;
            if (!dry)
                bypass(1);
        } else if (engaged && (clear_s >= RELEASE_AFTER_S || (plim + pl.gpuPLimit > 0 && !fake))) {
            engaged = 0;
            if (!dry)
                bypass(0);
        }
        // The kext may load after we engaged, or drop the overrides when its heat guard trips; keep re-applying.
        int active = !dry && engaged && bypass_active();
        if (!dry && engaged && !active && !tripped) {
            bypass(1);
            active = bypass_active();
            if (log && active) {
                char t[32];
                stamp(t, sizeof(t));
                fprintf(log, "%s overrides re-applied (kext was not taking them)\n", t);
                fflush(log);
            }
        }
        if (engaged && !dry)
            sfi_clear();
        gpu_lim_s = engaged && pl.gpuPLimit > 0 ? gpu_lim_s + 1 : 0;
        gpu_clear_s = engaged && pl.gpuPLimit > 0 ? 0 : gpu_clear_s + 1;
        if (!dry && gpu_lim_s >= IGPU_AFTER_S)
            igpu_mode(1);
        else if (!dry && gpu_clear_s >= IGPU_BACK_AFTER_S)
            igpu_mode(0);

        if (plim == 0 && pl.gpuPLimit == 0)
            why = "no SMC limit";
        else if (fake)
            why = "SMC limit is FAKE (sensor stuck, real load light)";
        else
            why = "SMC limit looks REAL, passing through";

        char ts[32];
        stamp(ts, sizeof(ts));
        if (dry) {
            printf("%s engaged=%d plimit=%u sensor=%.2fA gauge=%.2fA system=%.1fW batt=%.1fC -> %s\n", ts, engaged, plim, sensor, gauge, system, batt, why);
            fflush(stdout);
            if (--dry == 0)
                return 0;
            sleep(1);
            continue;
        }
        FILE *st = fopen("/var/run/throttleguard.status.tmp", "w");
        if (st) {
            fprintf(st, "time=%s\nengaged=%d\noverrides=%d\nigpu_switched=%d\ngpu_plimit=%u\ncpu_c=%.0f\nheat_guard=%d\nplimit=%u\nsensor_a=%.2f\ngauge_a=%.2f\nsystem_w=%.1f\nbattery_c=%.1f\nverdict=%s\n",
                    ts, engaged, active, saved_gpuswitch >= 0, pl.gpuPLimit, cpu_c, tripped, plim, sensor, gauge, system, batt, why);
            fclose(st);
            rename("/var/run/throttleguard.status.tmp", "/var/run/throttleguard.status");
        }
        static int last_engaged = -1;
        if (log && engaged != last_engaged) {
            fprintf(log, "%s %s plimit=%u sensor=%.2fA gauge=%.2fA system=%.1fW batt=%.1fC (%s)\n", ts,
                    engaged ? "ENGAGED" : "released", plim, sensor, gauge, system, batt, why);
            fflush(log);
            last_engaged = engaged;
        }
        sleep(1);
    }
    if (!dry) {
        bypass(0);
        igpu_mode(0);
    }
    return 0;
}
