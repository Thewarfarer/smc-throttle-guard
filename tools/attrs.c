// Prints SMC key info (type, size, attribute bits) for the keys given; read-only.
#include <IOKit/IOKitLib.h>
#include <stdio.h>
#include <string.h>
typedef struct { char major, minor, build, reserved; UInt16 release; } Vers;
typedef struct { UInt16 version, length; UInt32 cpuPLimit, gpuPLimit, memPLimit; } PLimit;
typedef struct { UInt32 dataSize, dataType; char dataAttributes; } KeyInfo;
typedef struct { UInt32 key; Vers vers; PLimit p; KeyInfo keyInfo; char result, status, data8; UInt32 data32; unsigned char bytes[32]; } SMCData;
int main(int argc, char **argv)
{
    io_connect_t c;
    io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (IOServiceOpen(s, mach_task_self(), 0, &c)) return 1;
    for (int i = 1; i < argc; i++) {
        SMCData in = {0}, out = {0};
        size_t sz = sizeof out;
        const char *k = argv[i];
        in.key = (UInt32)k[0] << 24 | (UInt32)k[1] << 16 | (UInt32)k[2] << 8 | (UInt32)k[3];
        in.data8 = 9;
        IOConnectCallStructMethod(c, 2, &in, sizeof in, &out, &sz);
        UInt32 t = out.keyInfo.dataType;
        printf("%s type=%c%c%c%c size=%u attr=0x%02x result=%d\n", k, t >> 24, t >> 16, t >> 8, t,
               out.keyInfo.dataSize, (unsigned char)out.keyInfo.dataAttributes, out.result);
    }
    return 0;
}
