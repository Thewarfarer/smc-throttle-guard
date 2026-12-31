// KernelTask Smasher: menu-bar front end for the MSRDiag kext and the throttleguard daemon.
// Reads state without a password; anything that changes the system asks for the admin password.
#import <Cocoa/Cocoa.h>
#import <ServiceManagement/ServiceManagement.h>
#include <sys/sysctl.h>
#include <unistd.h>

static NSString *const kKext = @"/Library/Extensions/MSRDiag.kext";
static NSString *const kKextDaemon = @"/Library/LaunchDaemons/com.thewarfarer.msrdiag.plist";
static NSString *const kGuardDaemon = @"/Library/LaunchDaemons/com.thewarfarer.throttleguard.plist";
static NSString *const kGuardTool = @"/usr/local/libexec/throttleguard";
static NSString *const kGuardStatus = @"/var/run/throttleguard.status";
static NSString *const kIGPUFlag = @"/Library/Preferences/com.thewarfarer.throttleguard.igpu";
// left over from earlier versions; removed when the guard is turned on or for service
static NSString *const kOldSFIDaemon = @"/Library/LaunchDaemons/com.thewarfarer.sficlear.plist";
static NSString *const kOldSFITool = @"/usr/local/libexec/sficlear";

#pragma mark - Reading state

typedef struct {
    BOOL ok, prochotNow, bdOff, hwpMax, fiBlock, heatTripped;
    int mhz, pkgC, fiRatio;
    uint64_t reasons;
} Kext;

static Kext readKext(void)
{
    Kext x = {0};
    size_t size = 0;
    if (sysctlbyname("debug.msrdiag", NULL, &size, NULL, 0) != 0 || size == 0)
        return x;
    char *buf = malloc(size);
    if (sysctlbyname("debug.msrdiag", buf, &size, NULL, 0) != 0) {
        free(buf);
        return x;
    }
    NSString *raw = [NSString stringWithUTF8String:buf];
    free(buf);
    NSMutableDictionary<NSNumber *, NSNumber *> *r = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *flags = [NSMutableDictionary dictionary];
    for (NSString *kv in [raw componentsSeparatedByString:@" "]) {
        NSArray *p = [kv componentsSeparatedByString:@"="];
        if (p.count != 2)
            continue;
        NSScanner *sc = [NSScanner scannerWithString:p[0]];
        unsigned long long k, v;
        if ([p[0] length] <= 3 && [sc scanHexLongLong:&k] && sc.atEnd &&
            [[NSScanner scannerWithString:p[1]] scanHexLongLong:&v])
            r[@(k)] = @(v);
        else
            flags[p[0]] = p[1];
    }
#define R(m) ([r[@(m)] unsignedLongLongValue])
#define BIT(v, b) ((((v) >> (b)) & 1) == 1)
    int tj = (int)((R(0x1A2) >> 16) & 0xFF);
    x.ok = YES;
    x.mhz = (int)((R(0x198) >> 8) & 0xFF) * 100;
    x.pkgC = tj - (int)((R(0x1B1) >> 16) & 0x7F);
    x.prochotNow = BIT(R(0x19C), 2) || BIT(R(0x1B1), 2);
    x.reasons = R(0x64F);
    x.bdOff = [flags[@"bdoff"] isEqualToString:@"1"];
    x.hwpMax = [flags[@"hwpmax"] isEqualToString:@"1"];
    x.fiBlock = [flags[@"fiblock"] isEqualToString:@"1"];
    x.heatTripped = [flags[@"guard"] isEqualToString:@"1"];
    x.fiRatio = [[flags[@"fi"] componentsSeparatedByString:@"/"].firstObject intValue];
    return x;
}

static NSString *reasonText(uint64_t v)
{
    NSDictionary *names = @{ @0 : @"PROCHOT", @1 : @"Thermal", @5 : @"Avg thermal", @6 : @"VR thermal",
                             @7 : @"VR current", @8 : @"Electrical", @10 : @"PL1 power", @11 : @"PL2 power" };
    NSMutableArray *out = [NSMutableArray array];
    for (NSNumber *b in [names.allKeys sortedArrayUsingSelector:@selector(compare:)])
        if (BIT(v, b.intValue))
            [out addObject:names[b]];
    return out.count ? [out componentsJoinedByString:@", "] : @"none";
}

// key=value lines written by throttleguard every second; empty if it isn't running
static NSDictionary<NSString *, NSString *> *guardStatus(void)
{
    NSString *s = [NSString stringWithContentsOfFile:kGuardStatus encoding:NSUTF8StringEncoding error:nil];
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    for (NSString *line in [s componentsSeparatedByString:@"\n"]) {
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location != NSNotFound)
            d[[line substringToIndex:eq.location]] = [line substringFromIndex:eq.location + 1];
    }
    return d;
}

static int radeonMHz(void)
{
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AMDRadeonX4000_AMDBaffinGraphicsAccelerator"));
    if (!svc)
        return -1;
    NSDictionary *stats = CFBridgingRelease(IORegistryEntryCreateCFProperty(svc, CFSTR("PerformanceStatistics"), NULL, 0));
    IOObjectRelease(svc);
    NSNumber *mhz = stats[@"Core Clock(MHz)"];
    return mhz ? mhz.intValue : -1;
}

static NSString *macLimits(void)
{
    NSTask *t = [NSTask new];
    NSPipe *pipe = [NSPipe pipe];
    t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/pmset"];
    t.arguments = @[ @"-g", @"therm" ];
    t.standardOutput = pipe;
    if (![t launchAndReturnError:nil])
        return @"?";
    [t waitUntilExit];
    NSString *out = [[NSString alloc] initWithData:[pipe.fileHandleForReading readDataToEndOfFile] encoding:NSUTF8StringEncoding];
    NSString *speed = @"?", *sched = @"?";
    for (NSString *line in [out componentsSeparatedByString:@"\n"]) {
        NSString *v = [[line componentsSeparatedByString:@"="].lastObject
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if ([line containsString:@"CPU_Speed_Limit"])
            speed = v;
        if ([line containsString:@"CPU_Scheduler_Limit"])
            sched = v;
    }
    return [NSString stringWithFormat:@"%@%% speed, %@%% scheduler", speed, sched];
}

static BOOL exists(NSString *path) { return [NSFileManager.defaultManager fileExistsAtPath:path]; }
static BOOL guardInstalled(void) { return exists(kGuardDaemon); }

#pragma mark - Dialogs and privileged commands

static void alert(NSString *title, NSString *text)
{
    NSAlert *a = [NSAlert new];
    a.messageText = title;
    a.informativeText = text;
    [NSApp activateIgnoringOtherApps:YES];
    [a runModal];
}

static BOOL confirm(NSString *title, NSString *text, NSString *ok)
{
    NSAlert *a = [NSAlert new];
    a.messageText = title;
    a.informativeText = text;
    [a addButtonWithTitle:ok];
    [a addButtonWithTitle:@"Cancel"];
    [NSApp activateIgnoringOtherApps:YES];
    return [a runModal] == NSAlertFirstButtonReturn;
}

static BOOL admin(NSString *cmd)
{
    NSString *esc = [[cmd stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
        stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
    NSAppleScript *s = [[NSAppleScript alloc]
        initWithSource:[NSString stringWithFormat:@"do shell script \"%@\" with administrator privileges", esc]];
    NSDictionary *err = nil;
    [s executeAndReturnError:&err];
    if (err && [err[NSAppleScriptErrorNumber] intValue] != -128)  // -128 = user cancelled
        alert(@"That didn't work", err[NSAppleScriptErrorMessage] ?: @"Unknown error");
    return err == nil;
}

static NSString *writeTempPlist(NSString *name, NSDictionary *plist)
{
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
    return [plist writeToURL:[NSURL fileURLWithPath:tmp] error:nil] ? tmp : nil;
}

static NSString *installPlist(NSString *tmp, NSString *dest)
{
    return [NSString stringWithFormat:@"cp '%@' %@ && chown root:wheel %@ && chmod 644 %@", tmp, dest, dest, dest];
}

#pragma mark - App

@interface App : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property(strong) NSStatusItem *item;
@property(strong) NSMenu *menu;
@end

@implementation App

- (void)applicationDidFinishLaunching:(NSNotification *)n
{
    self.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    self.menu = [NSMenu new];
    self.menu.delegate = self;
    self.item.menu = self.menu;
    [self refreshIcon];
    [NSTimer scheduledTimerWithTimeInterval:3 target:self selector:@selector(refreshIcon) userInfo:nil repeats:YES];
}

// Icon: speedometer = normal, shield = bypassing a fake limit, tortoise = held back, ? = kext missing
- (void)refreshIcon
{
    Kext k = readKext();
    NSDictionary *g = guardStatus();
    BOOL bypassing = [g[@"engaged"] isEqualToString:@"1"];
    BOOL slow = k.ok && !bypassing && (k.prochotNow || k.mhz <= 1000);
    NSString *symbol = !k.ok ? @"questionmark.circle" : bypassing ? @"checkmark.shield" : slow ? @"tortoise.fill" : @"speedometer";
    NSStatusBarButton *b = self.item.button;
    b.image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:@"KernelTask Smasher"];
    b.title = k.ok ? [NSString stringWithFormat:@" %.1fG", k.mhz / 1000.0] : @"";
}

- (NSMenuItem *)add:(NSString *)title to:(NSMenu *)m action:(SEL)action on:(BOOL)on
{
    NSMenuItem *i = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
    i.target = self;
    i.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    if (!action)
        i.enabled = NO;
    [m addItem:i];
    return i;
}

- (NSMenuItem *)info:(NSString *)title to:(NSMenu *)m { return [self add:title to:m action:nil on:NO]; }

- (NSMenu *)submenu:(NSString *)title in:(NSMenu *)m
{
    NSMenuItem *i = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
    NSMenu *sub = [NSMenu new];
    i.submenu = sub;
    [m addItem:i];
    return sub;
}

- (void)menuNeedsUpdate:(NSMenu *)m
{
    [self.menu removeAllItems];
    Kext k = readKext();
    NSDictionary *g = guardStatus();
    BOOL guardOn = guardInstalled() && g.count;
    BOOL bypassing = [g[@"engaged"] isEqualToString:@"1"];
    BOOL smcLimiting = [g[@"plimit"] intValue] > 0 || [g[@"gpu_plimit"] intValue] > 0;
    int gpu = radeonMHz();

    // headline
    NSString *headline;
    if (!k.ok)
        headline = @"⚠️ Kext not loaded";
    else if (bypassing)
        headline = @"🛡️ Fake limit detected — CPU at full speed";
    else if (smcLimiting && guardOn)
        headline = @"🐢 Limited — the guard thinks this limit is real";
    else if (k.prochotNow || k.mhz <= 1000)
        headline = @"🐢 Throttled";
    else
        headline = @"✅ Running normally";
    NSMenuItem *h = [self info:headline to:self.menu];
    h.attributedTitle = [[NSAttributedString alloc] initWithString:headline
                                                        attributes:@{NSFontAttributeName : [NSFont menuBarFontOfSize:0]}];
    if (k.ok)
        [self info:[NSString stringWithFormat:@"CPU %.1f GHz · %d °C%@", k.mhz / 1000.0, k.pkgC,
                                              gpu >= 0 ? [NSString stringWithFormat:@"   ·   Radeon %d MHz", gpu] : @""]
                to:self.menu];
    if (guardOn)
        [self info:[NSString stringWithFormat:@"Battery sensor %@ A · real %@ A", g[@"sensor_a"],
                                              [g[@"gauge_a"] stringByReplacingOccurrencesOfString:@"-" withString:@""]]
                to:self.menu];
    [self.menu addItem:NSMenuItem.separatorItem];

    // main switch
    [self add:@"Smart guard" to:self.menu action:@selector(toggleGuard) on:guardInstalled()];
    NSMenuItem *ig = [self add:@"Use Intel GPU during fake limits" to:self.menu action:guardInstalled() ? @selector(toggleIGPU) : nil on:exists(kIGPUFlag)];
    ig.toolTip = @"The SMC slows the Radeon in hardware, which can't be bypassed. The Intel GPU keeps running at full speed, so the guard switches to it while a fake limit is active.";
    if (!k.ok)
        [self add:@"Load kext" to:self.menu action:@selector(loadKext) on:NO];
    if (k.heatTripped)
        [self add:@"Heat guard tripped — reset" to:self.menu action:@selector(resetHeat) on:NO];
    [self.menu addItem:NSMenuItem.separatorItem];

    // manual controls (only when the guard isn't deciding)
    NSMenu *manual = [self submenu:@"Manual controls" in:self.menu];
    if (guardInstalled()) {
        [self info:@"Turn off Smart guard to use these" to:manual];
    } else if (k.ok) {
        [self info:@"Until restart" to:manual];
        [self add:@"Ignore PROCHOT" to:manual action:@selector(toggleBD) on:k.bdOff];
        [self add:@"Force full CPU speed" to:manual action:@selector(toggleHWP) on:k.hwpMax];
        [self add:@"Block forced idle" to:manual action:@selector(toggleFI) on:k.fiBlock];
    } else {
        [self info:@"Kext not loaded" to:manual];
    }

    // details
    NSMenu *details = [self submenu:@"Details" in:self.menu];
    if (guardOn) {
        [self info:[@"Guard: " stringByAppendingString:g[@"verdict"] ?: @"?"] to:details];
        [self info:[NSString stringWithFormat:@"SMC limit: CPU %@ · GPU %@", g[@"plimit"], g[@"gpu_plimit"]] to:details];
        [self info:[NSString stringWithFormat:@"System power %@ W · battery %@ °C", g[@"system_w"], g[@"battery_c"]] to:details];
        [self info:[NSString stringWithFormat:@"GPU: %@", [g[@"igpu_switched"] isEqualToString:@"1"] ? @"switched to Intel for this limit" : @"normal switching"] to:details];
    }
    if (k.ok) {
        [self info:[@"PROCHOT: " stringByAppendingString:k.prochotNow ? @"active" : @"not active"] to:details];
        [self info:[@"CPU limit reasons: " stringByAppendingString:reasonText(k.reasons)] to:details];
        [self info:[NSString stringWithFormat:@"Forced idle ratio: %d%%", k.fiRatio] to:details];
        [self info:[NSString stringWithFormat:@"Bypasses: PROCHOT %@ · speed %@ · idle %@", k.bdOff ? @"on" : @"off",
                                              k.hwpMax ? @"on" : @"off", k.fiBlock ? @"on" : @"off"]
                to:details];
        [self info:[NSString stringWithFormat:@"Heat guard (95 °C): %@", k.heatTripped ? @"TRIPPED" : @"armed"] to:details];
    }
    [self info:[@"macOS reports: " stringByAppendingString:macLimits()] to:details];
    [details addItem:NSMenuItem.separatorItem];
    [self add:@"Open guard log" to:details action:@selector(openFolder) on:NO];
    [self.menu addItem:NSMenuItem.separatorItem];

    // service
    [self add:@"Copy service-centre brief" to:self.menu action:@selector(copyBrief) on:NO];
    [self add:@"Prepare for service…" to:self.menu action:@selector(removeAll) on:NO];
    [self.menu addItem:NSMenuItem.separatorItem];
    [self add:@"Open at login" to:self.menu action:@selector(toggleLogin) on:SMAppService.mainAppService.status == SMAppServiceStatusEnabled];
    [self add:@"Quit" to:self.menu action:@selector(quit) on:NO];
}

#pragma mark Actions

- (void)toggleGuard
{
    if (guardInstalled()) {
        admin([NSString stringWithFormat:@"launchctl bootout system %@; rm -f %@ %@; /usr/sbin/sysctl debug.msrdiag_bdprochot_off=0 debug.msrdiag_hwp_max=0 debug.msrdiag_fi_block=0",
                                         kGuardDaemon, kGuardDaemon, kGuardStatus]);
        return;
    }
    if (!confirm(@"Turn on Smart guard?",
                 @"Every second it compares the SMC's limit with the real battery current and battery temperature. When the limit only comes from the faulty sensor, it keeps the CPU at full speed; real limits pass through. Runs now and at every startup.",
                 @"Turn on"))
        return;
    NSString *guardPlist = writeTempPlist(@"com.thewarfarer.throttleguard.plist", @{
        @"Label" : @"com.thewarfarer.throttleguard", @"ProgramArguments" : @[ kGuardTool ], @"RunAtLoad" : @YES, @"KeepAlive" : @YES });
    NSString *kextPlist = writeTempPlist(@"com.thewarfarer.msrdiag.plist", @{
        @"Label" : @"com.thewarfarer.msrdiag",
        @"ProgramArguments" : @[ @"/usr/bin/kmutil", @"load", @"-p", kKext ],
        @"RunAtLoad" : @YES,
        @"StandardErrorPath" : @"/var/log/msrdiag-load.log" });
    NSString *src = [NSBundle.mainBundle pathForResource:@"throttleguard" ofType:nil];
    admin([NSString stringWithFormat:@"launchctl bootout system %@ 2>/dev/null; rm -f %@ %@; %@ && %@ && mkdir -p /usr/local/libexec && cp '%@' %@ && chown root:wheel %@ && chmod 755 %@ && launchctl bootstrap system %@",
                                     kOldSFIDaemon, kOldSFIDaemon, kOldSFITool, installPlist(kextPlist, kKextDaemon),
                                     installPlist(guardPlist, kGuardDaemon), src, kGuardTool, kGuardTool, kGuardTool, kGuardDaemon]);
}

- (void)toggleIGPU
{
    if (exists(kIGPUFlag)) {
        admin([NSString stringWithFormat:@"rm -f %@", kIGPUFlag]);
        return;
    }
    if (confirm(@"Use Intel GPU during fake limits?",
                @"The SMC slows the Radeon in hardware while a fake limit is active, which can't be bypassed. With this on, macOS switches to the Intel GPU until the limit clears, then goes back to your previous GPU setting. Apps already using the Radeon move over when they're reopened.",
                @"Turn on"))
        admin([NSString stringWithFormat:@"touch %@", kIGPUFlag]);
}

- (void)setSwitch:(NSString *)name on:(BOOL)on
{
    admin([NSString stringWithFormat:@"/usr/sbin/sysctl debug.msrdiag_%@=%d", name, on]);
    [self refreshIcon];
}

- (void)toggleBD
{
    Kext k = readKext();
    if (k.bdOff || confirm(@"Ignore PROCHOT?", @"The CPU ignores the external slow-down signal until restart. Its own heat protection and the 95 °C guard stay on.", @"Turn on"))
        [self setSwitch:@"bdprochot_off" on:!k.bdOff];
}

- (void)toggleHWP
{
    Kext k = readKext();
    if (k.hwpMax || confirm(@"Force full CPU speed?", @"Overrides macOS's speed cap until restart. Heat protection and the 95 °C guard stay on.", @"Turn on"))
        [self setSwitch:@"hwp_max" on:!k.hwpMax];
}

- (void)toggleFI
{
    Kext k = readKext();
    if (k.fiBlock || confirm(@"Block forced idle?", @"Keeps macOS from forcing the CPU idle (the kernel_task load) until restart.", @"Turn on"))
        [self setSwitch:@"fi_block" on:!k.fiBlock];
}

- (void)resetHeat { [self setSwitch:@"guard" on:NO]; }

- (void)loadKext
{
    admin([@"/usr/bin/kmutil load -p " stringByAppendingString:kKext]);
    [self refreshIcon];
}

- (void)copyBrief
{
    NSString *text = [NSString stringWithContentsOfFile:[NSBundle.mainBundle pathForResource:@"brief" ofType:@"txt"]
                                               encoding:NSUTF8StringEncoding
                                                  error:nil];
    if (!text)
        return;
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:text forType:NSPasteboardTypeString];
}

- (void)removeAll
{
    if (!confirm(@"Prepare for service?",
                 @"Turns everything off and removes the kext, the Smart guard and their startup items, so the Mac is standard for the technicians. This app will then show “Kext not loaded”. Restart afterwards, and turn SIP back on in Recovery.",
                 @"Remove"))
        return;
    admin([NSString stringWithFormat:@"/usr/sbin/sysctl debug.msrdiag_bdprochot_off=0 debug.msrdiag_hwp_max=0 debug.msrdiag_fi_block=0; launchctl bootout system %@; launchctl bootout system %@; /usr/bin/kmutil unload -b com.thewarfarer.MSRDiag; rm -rf %@ %@ %@ %@ %@ %@ %@ %@",
                                     kGuardDaemon, kOldSFIDaemon, kKext, kKextDaemon, kGuardDaemon, kGuardTool, kGuardStatus, kOldSFIDaemon, kOldSFITool, kIGPUFlag]);
    [self refreshIcon];
}

- (void)openFolder
{
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:@"/var/log/throttleguard.log"]];
}

- (void)toggleLogin
{
    SMAppService *s = SMAppService.mainAppService;
    NSError *e = nil;
    BOOL ok = s.status == SMAppServiceStatusEnabled ? [s unregisterAndReturnError:&e] : [s registerAndReturnError:&e];
    if (!ok)
        alert(@"Couldn't change login item", e.localizedDescription ?: @"Unknown error");
}

- (void)quit { [NSApp terminate:nil]; }

@end

int main(void)
{
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        App *delegate = [App new];
        app.delegate = delegate;
        app.activationPolicy = NSApplicationActivationPolicyAccessory;
        [app run];
    }
    return 0;
}
