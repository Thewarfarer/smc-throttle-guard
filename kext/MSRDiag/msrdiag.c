// MSRDiag: CPU throttle diagnostics plus two opt-in overrides.
//   sysctl debug.msrdiag                 read-only register dump (always safe)
//   sysctl debug.msrdiag_bdprochot_off=1 clear BD PROCHOT (MSR 0x1FC bit 0), re-applied every tick (250 ms)
//   sysctl debug.msrdiag_hwp_max=1       on every CPU set HWP max perf (MSR 0x774) to its highest and desired to 0
//                                        (hardware picks within min..max), every tick; min and EPP untouched
//   sysctl debug.msrdiag_fi_block=1      keep macOS's XCPM forced-idle ratio at 100% (pmCPUControl get/set FI), every tick
//   sysctl debug.msrdiag_guard           1 = heat guard tripped (>= GUARD_C), overrides forced off; write 0 to reset
// Both overrides default to off. Unloading restores 0x1FC to its value at load time.
#include <mach/mach_types.h>
#include <libkern/libkern.h>
#include <kern/thread_call.h>
#include <kern/clock.h>
#include <sys/systm.h>
#include <sys/types.h>
#include <sys/sysctl.h>

extern int cpu_number(void);
extern void mp_rendezvous_no_intrs(void (*action_func)(void *), void *arg);
extern void IOSleep(unsigned milliseconds);
extern int pmCPUControl(uint32_t cmd, void *datap);
extern const char osrelease[];
#define FI_DARWIN "23.6.0"

// xcpm_cpu_control commands decoded from the 23J643 kernel (re/decode_xcpm_fi.py): {ratio %, period us};
// ratio 100 = no forced idle. Only used on Darwin 23.6.0; the guard further limits it to verified builds.
#define PM_GET_FORCED_IDLE 0xc008580a
#define PM_SET_FORCED_IDLE 0xc008580b
struct forced_idle { uint32_t ratio, period_us; };

#define GUARD_C 95

static const uint32_t msrs[] = {
    0x198, // IA32_PERF_STATUS: current ratio
    0x199, // IA32_PERF_CTL: requested ratio (ignored under HWP)
    0x19C, // IA32_THERM_STATUS (core): PROCHOT/thermal status + logs, digital readout
    0x1A2, // MSR_TEMPERATURE_TARGET: TjMax
    0x1B1, // IA32_PACKAGE_THERM_STATUS
    0x1FC, // MSR_POWER_CTL: bit0 = BD PROCHOT enabled
    0x606, // MSR_RAPL_POWER_UNIT
    0x610, // MSR_PKG_POWER_LIMIT: PL1/PL2
    0x64F, // MSR_CORE_PERF_LIMIT_REASONS
    0x6B0, // MSR_GRAPHICS_PERF_LIMIT_REASONS
    0x6B1, // MSR_RING_PERF_LIMIT_REASONS
};
#define NMSR (sizeof(msrs) / sizeof(msrs[0]))

static int hwp_supported;
static uint64_t powerctl_at_load;
static volatile int bdprochot_off, hwp_max, fi_block, guard_tripped;
static volatile uint32_t fi_restores;
static thread_call_t tick_call;
static volatile int stopping, in_tick;

static inline uint64_t rd(uint32_t msr)
{
    uint32_t lo, hi;
    __asm__ volatile("rdmsr" : "=a"(lo), "=d"(hi) : "c"(msr));
    return ((uint64_t)hi << 32) | lo;
}

static inline void wr(uint32_t msr, uint64_t v)
{
    __asm__ volatile("wrmsr" : : "c"(msr), "a"((uint32_t)v), "d"((uint32_t)(v >> 32)));
}

// macOS enables HWP after boot-time kexts start, so check it live rather than at load.
static int hwp_on(void)
{
    return hwp_supported && (rd(0x770) & 1);
}

static int pkg_temp(void)
{
    return (int)((rd(0x1A2) >> 16) & 0xFF) - (int)((rd(0x1B1) >> 16) & 0x7F);
}

static void hwp_raise_max(void *arg)
{
    uint64_t top = rd(0x771) & 0xFF;
    uint64_t req = rd(0x774);
    uint64_t want = (req & ~0xFFFF00ULL) | (top << 8);
    if (req != want)
        wr(0x774, want);
}

static void restore_powerctl(void)
{
    uint64_t v = rd(0x1FC);
    if ((v & 1) != (powerctl_at_load & 1))
        wr(0x1FC, (v & ~1ULL) | (powerctl_at_load & 1));
}

static void schedule_tick(void)
{
    uint64_t deadline;
    clock_interval_to_deadline(250, NSEC_PER_MSEC, &deadline);
    thread_call_enter_delayed(tick_call, deadline);
}

static void tick(thread_call_param_t p0, thread_call_param_t p1)
{
    __sync_fetch_and_add(&in_tick, 1);
    if (stopping) {
        __sync_fetch_and_sub(&in_tick, 1);
        return;
    }
    if ((bdprochot_off || hwp_max || fi_block) && pkg_temp() >= GUARD_C) {
        bdprochot_off = hwp_max = fi_block = 0;
        guard_tripped = 1;
        restore_powerctl();
        printf("MSRDiag: package >= %d C, overrides off\n", GUARD_C);
    }
    if (bdprochot_off) {
        uint64_t v = rd(0x1FC);
        if (v & 1)
            wr(0x1FC, v & ~1ULL);
    }
    if (hwp_max && hwp_on())
        mp_rendezvous_no_intrs(hwp_raise_max, NULL);
    if (fi_block) {
        struct forced_idle fi = {0};
        if (pmCPUControl(PM_GET_FORCED_IDLE, &fi) == 0 && fi.ratio && fi.ratio < 100) {
            fi.ratio = 100;
            pmCPUControl(PM_SET_FORCED_IDLE, &fi);
            fi_restores++;
        }
    }
    if (!stopping)
        schedule_tick();
    __sync_fetch_and_sub(&in_tick, 1);
}

// Cancel the timer and wait until no tick is running; ticks that start after `stopping` exit at once.
static void drain_ticks(void)
{
    for (int pass = 0; pass < 2; pass++) {
        thread_call_cancel(tick_call);
        while (in_tick)
            IOSleep(10);
    }
}

static int msrdiag_handler(struct sysctl_oid *oidp, void *arg1, int arg2, struct sysctl_req *req)
{
    char buf[640];
    uint64_t v[NMSR];
    int n, cpu = cpu_number();

    for (unsigned i = 0; i < NMSR; i++)
        v[i] = rd(msrs[i]);
    n = snprintf(buf, sizeof(buf), "cpu=%d", cpu);
    for (unsigned i = 0; i < NMSR && n < (int)sizeof(buf); i++)
        n += snprintf(buf + n, sizeof(buf) - (size_t)n, " %x=%llx", msrs[i], v[i]);
    int hwp_now = hwp_on();
    if (hwp_now && n < (int)sizeof(buf))
        n += snprintf(buf + n, sizeof(buf) - (size_t)n, " 771=%llx 774=%llx", rd(0x771), rd(0x774));
    struct forced_idle fi = {0};
    pmCPUControl(PM_GET_FORCED_IDLE, &fi);
    if (n < (int)sizeof(buf))
        snprintf(buf + n, sizeof(buf) - (size_t)n, " hwp=%d%d bdoff=%d hwpmax=%d fiblock=%d fi=%u/%u fifix=%u guard=%d",
                 hwp_supported, hwp_now, bdprochot_off, hwp_max, fi_block, fi.ratio, fi.period_us, fi_restores, guard_tripped);
    return SYSCTL_OUT(req, buf, strlen(buf) + 1);
}

// Shared handler for the switches: arg1 points at the flag. Turning an override on is refused
// while the guard is tripped; turning BD PROCHOT override off restores the load-time value.
static int switch_handler(struct sysctl_oid *oidp, void *arg1, int arg2, struct sysctl_req *req)
{
    volatile int *flag = arg1;
    int val = *flag, err = sysctl_handle_int(oidp, &val, 0, req);

    if (err || !req->newptr)
        return err;
    if (flag == &guard_tripped) {
        guard_tripped = val ? 1 : 0;
        return 0;
    }
    if (val && guard_tripped)
        return EPERM;
    if (flag == &hwp_max && val && !hwp_supported)
        return ENOTSUP;
    if (flag == &fi_block && val && strcmp(osrelease, FI_DARWIN) != 0)
        return ENOTSUP;
    *flag = val ? 1 : 0;
    if (flag == &bdprochot_off && !val)
        restore_powerctl();
    return 0;
}

SYSCTL_PROC(_debug, OID_AUTO, msrdiag, CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED,
            NULL, 0, msrdiag_handler, "A", "throttle MSRs");
SYSCTL_PROC(_debug, OID_AUTO, msrdiag_bdprochot_off, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_LOCKED,
            (void *)&bdprochot_off, 0, switch_handler, "I", "clear BD PROCHOT");
SYSCTL_PROC(_debug, OID_AUTO, msrdiag_hwp_max, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_LOCKED,
            (void *)&hwp_max, 0, switch_handler, "I", "force HWP max perf");
SYSCTL_PROC(_debug, OID_AUTO, msrdiag_fi_block, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_LOCKED,
            (void *)&fi_block, 0, switch_handler, "I", "keep XCPM forced idle off");
SYSCTL_PROC(_debug, OID_AUTO, msrdiag_guard, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_LOCKED,
            (void *)&guard_tripped, 0, switch_handler, "I", "heat guard tripped");

kern_return_t msrdiag_start(kmod_info_t *ki, void *d)
{
    uint32_t a, b, c, dx;
    __asm__ volatile("cpuid" : "=a"(a), "=b"(b), "=c"(c), "=d"(dx) : "a"(6), "c"(0));
    hwp_supported = (a >> 7) & 1;
    powerctl_at_load = rd(0x1FC);

    tick_call = thread_call_allocate(tick, NULL);
    if (!tick_call)
        return KERN_FAILURE;
    sysctl_register_oid(&sysctl__debug_msrdiag);
    sysctl_register_oid(&sysctl__debug_msrdiag_bdprochot_off);
    sysctl_register_oid(&sysctl__debug_msrdiag_hwp_max);
    sysctl_register_oid(&sysctl__debug_msrdiag_fi_block);
    sysctl_register_oid(&sysctl__debug_msrdiag_guard);
    schedule_tick();
    printf("MSRDiag 2.4: loaded, hwp=%d%d powerctl=%llx\n", hwp_supported, hwp_on(), powerctl_at_load);
    return KERN_SUCCESS;
}

kern_return_t msrdiag_stop(kmod_info_t *ki, void *d)
{
    stopping = 1;
    bdprochot_off = hwp_max = fi_block = 0;
    sysctl_unregister_oid(&sysctl__debug_msrdiag_guard);
    sysctl_unregister_oid(&sysctl__debug_msrdiag_fi_block);
    sysctl_unregister_oid(&sysctl__debug_msrdiag_hwp_max);
    sysctl_unregister_oid(&sysctl__debug_msrdiag_bdprochot_off);
    sysctl_unregister_oid(&sysctl__debug_msrdiag);
    drain_ticks();
    thread_call_free(tick_call);
    restore_powerctl();
    printf("MSRDiag 2: unloaded, powerctl restored\n");
    return KERN_SUCCESS;
}

KMOD_EXPLICIT_DECL(com.thewarfarer.MSRDiag, "2.4.0", msrdiag_start, msrdiag_stop)
__private_extern__ kmod_start_func_t *_realmain = msrdiag_start;
__private_extern__ kmod_stop_func_t *_antimain = msrdiag_stop;
__private_extern__ int _kext_apple_cc = 6000;
