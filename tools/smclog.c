// smclog: read-only SMC reader. Uses only the SMC read commands (key info, read bytes,
// read index, read PLimit); never writes.
//   smclog dump              every readable key with its decoded value
//   smclog watch [secs] [prefixes]  one line per second: SMC PLimits + keys starting with prefixes (default "PIVB")
#include <IOKit/IOKitLib.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

enum { CMD_READ_BYTES = 5, CMD_READ_INDEX = 8, CMD_READ_KEYINFO = 9, CMD_READ_PLIMIT = 11 };

typedef struct { char major, minor, build, reserved; UInt16 release; } Vers;
typedef struct { UInt16 version, length; UInt32 cpuPLimit, gpuPLimit, memPLimit; } PLimit;
typedef struct { UInt32 dataSize, dataType; char dataAttributes; } KeyInfo;
typedef struct {
    UInt32 key;
    Vers vers;
    PLimit pLimitData;
    KeyInfo keyInfo;
    char result, status, data8;
    UInt32 data32;
    unsigned char bytes[32];
} SMCData;

static io_connect_t conn;

static UInt32 fourcc(const char *s) { return (UInt32)s[0] << 24 | (UInt32)s[1] << 16 | (UInt32)s[2] << 8 | (UInt32)s[3]; }
static void unfourcc(UInt32 v, char *s) { s[0] = v >> 24; s[1] = v >> 16; s[2] = v >> 8; s[3] = v; s[4] = 0; }

static int call(SMCData *in, SMCData *out)
{
    size_t size = sizeof(SMCData);
    memset(out, 0, sizeof(*out));
    return IOConnectCallStructMethod(conn, 2, in, sizeof(SMCData), out, &size) == kIOReturnSuccess && out->result == 0;
}

static int read_key(UInt32 key, KeyInfo *info, unsigned char *bytes)
{
    SMCData in = {0}, out;
    in.key = key;
    in.data8 = CMD_READ_KEYINFO;
    if (!call(&in, &out))
        return 0;
    *info = out.keyInfo;
    if (info->dataSize == 0 || info->dataSize > 32)
        return 0;
    in.keyInfo.dataSize = info->dataSize;
    in.data8 = CMD_READ_BYTES;
    if (!call(&in, &out))
        return 0;
    memcpy(bytes, out.bytes, info->dataSize);
    return 1;
}

// Decodes the common numeric SMC types; returns 0 for types we don't interpret.
static int decode(UInt32 type, UInt32 size, const unsigned char *b, double *v)
{
    char t[5];
    unfourcc(type, t);
    if (!strcmp(t, "flt ") && size == 4) { float f; memcpy(&f, b, 4); *v = f; return 1; }
    if (!strcmp(t, "ui8 ") || !strcmp(t, "flag")) { *v = b[0]; return 1; }
    if (!strcmp(t, "ui16")) { *v = b[0] << 8 | b[1]; return 1; }
    if (!strcmp(t, "ui32")) { *v = (double)((UInt32)b[0] << 24 | (UInt32)b[1] << 16 | b[2] << 8 | b[3]); return 1; }
    if (!strcmp(t, "si8 ")) { *v = (signed char)b[0]; return 1; }
    if (!strcmp(t, "si16")) { *v = (SInt16)(b[0] << 8 | b[1]); return 1; }
    if (!strcmp(t, "sp78")) { *v = (SInt16)(b[0] << 8 | b[1]) / 256.0; return 1; }
    if (!strcmp(t, "sp87")) { *v = (SInt16)(b[0] << 8 | b[1]) / 128.0; return 1; }
    if (!strcmp(t, "sp96")) { *v = (SInt16)(b[0] << 8 | b[1]) / 64.0; return 1; }
    if (!strcmp(t, "sp4b")) { *v = (SInt16)(b[0] << 8 | b[1]) / 2048.0; return 1; }
    if (!strcmp(t, "sp5a")) { *v = (SInt16)(b[0] << 8 | b[1]) / 1024.0; return 1; }
    if (!strcmp(t, "fpe2")) { *v = (b[0] << 8 | b[1]) / 4.0; return 1; }
    if (!strcmp(t, "fp88")) { *v = (b[0] << 8 | b[1]) / 256.0; return 1; }
    return 0;
}

static UInt32 key_count(void)
{
    KeyInfo info;
    unsigned char b[32];
    return read_key(fourcc("#KEY"), &info, b) ? (UInt32)b[0] << 24 | (UInt32)b[1] << 16 | b[2] << 8 | b[3] : 0;
}

static UInt32 key_at(UInt32 i)
{
    SMCData in = {0}, out;
    in.data8 = CMD_READ_INDEX;
    in.data32 = i;
    return call(&in, &out) ? out.key : 0;
}

static void dump(void)
{
    UInt32 n = key_count();
    for (UInt32 i = 0; i < n; i++) {
        UInt32 k = key_at(i);
        KeyInfo info;
        unsigned char b[32];
        char name[5], type[5];
        double v;
        if (!k || !read_key(k, &info, b))
            continue;
        unfourcc(k, name);
        unfourcc(info.dataType, type);
        printf("%s [%s] ", name, type);
        if (decode(info.dataType, info.dataSize, b, &v))
            printf("%g\n", v);
        else {
            for (UInt32 j = 0; j < info.dataSize; j++)
                printf("%02x", b[j]);
            printf("\n");
        }
    }
}

static void watch(int secs, const char *prefixes)
{
    UInt32 n = key_count(), keys[4096], nk = 0;
    for (UInt32 i = 0; i < n && nk < 4096; i++) {
        UInt32 k = key_at(i);
        KeyInfo info;
        unsigned char b[32];
        double v;
        if (k && strchr(prefixes, (char)(k >> 24)) && read_key(k, &info, b) && decode(info.dataType, info.dataSize, b, &v))
            keys[nk++] = k;
    }
    fprintf(stderr, "watching %u keys\n", nk);
    for (int s = 0; secs == 0 || s < secs; s++) {
        SMCData in = {0}, out;
        char ts[16];
        time_t now = time(NULL);
        strftime(ts, sizeof(ts), "%H:%M:%S", localtime(&now));
        in.data8 = CMD_READ_PLIMIT;
        printf("%s", ts);
        if (call(&in, &out))
            printf(" PLIM=%u/%u/%u", out.pLimitData.cpuPLimit, out.pLimitData.gpuPLimit, out.pLimitData.memPLimit);
        for (UInt32 i = 0; i < nk; i++) {
            KeyInfo info;
            unsigned char b[32];
            char name[5];
            double v;
            if (read_key(keys[i], &info, b) && decode(info.dataType, info.dataSize, b, &v)) {
                unfourcc(keys[i], name);
                printf(" %s=%.3g", name, v);
            }
        }
        printf("\n");
        fflush(stdout);
        sleep(1);
    }
}

int main(int argc, char **argv)
{
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!svc || IOServiceOpen(svc, mach_task_self(), 0, &conn) != kIOReturnSuccess) {
        fprintf(stderr, "can't open AppleSMC\n");
        return 1;
    }
    if (argc > 1 && !strcmp(argv[1], "dump"))
        dump();
    else if (argc > 1 && !strcmp(argv[1], "watch"))
        watch(argc > 2 ? atoi(argv[2]) : 0, argc > 3 ? argv[3] : "PIVB");
    else
        fprintf(stderr, "usage: smclog dump | smclog watch [secs] [prefixes]\n");
    IOServiceClose(conn);
    return 0;
}
