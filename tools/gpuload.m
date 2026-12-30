// gpuload: runs a heavy Metal compute kernel on the discrete GPU for N seconds and reports throughput.
//   gpuload [seconds]
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>

static NSString *const kSrc = @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "kernel void burn(device float *out [[buffer(0)]], uint id [[thread_position_in_grid]]) {\n"
    "  float a = id * 0.001f, b = 1.0001f;\n"
    "  for (int i = 0; i < 4096; i++) { a = fma(a, b, 0.5f); b = fma(b, 0.9999f, 0.0001f); }\n"
    "  out[id] = a + b;\n"
    "}\n";

int main(int argc, char **argv)
{
    @autoreleasepool {
        double secs = argc > 1 ? atof(argv[1]) : 12;
        id<MTLDevice> dev = nil;
        BOOL igpu = getenv("IGPU") != NULL;  // IGPU=1 picks the integrated (low-power) GPU
        for (id<MTLDevice> d in MTLCopyAllDevices())
            if (d.lowPower == igpu)
                dev = d;
        if (!dev) {
            fprintf(stderr, "no discrete GPU\n");
            return 1;
        }
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kSrc options:nil error:&err];
        id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"burn"] error:&err];
        if (!pso) {
            fprintf(stderr, "%s\n", err.localizedDescription.UTF8String);
            return 1;
        }
        const NSUInteger n = 1 << 20;
        id<MTLBuffer> buf = [dev newBufferWithLength:n * sizeof(float) options:MTLResourceStorageModePrivate];
        id<MTLCommandQueue> q = [dev newCommandQueue];
        printf("GPU: %s\n", dev.name.UTF8String);
        NSDate *start = [NSDate date];
        long batches = 0;
        while (-[start timeIntervalSinceNow] < secs) {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
            [enc setComputePipelineState:pso];
            [enc setBuffer:buf offset:0 atIndex:0];
            [enc dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            batches++;
        }
        double el = -[start timeIntervalSinceNow];
        printf("throughput: %.2f GFLOP/s (%ld batches in %.1f s)\n", batches * (double)n * 4096 * 4 / el / 1e9, batches, el);
    }
    return 0;
}
