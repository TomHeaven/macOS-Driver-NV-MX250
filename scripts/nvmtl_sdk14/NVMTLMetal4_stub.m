// Build-only stub for a macOS 15-hosted build compiled against the 14.4 SDK (no Metal 4 headers there).
// Metal 4 is a macOS 26 API; nvmtl_m4_enabled() is NO on macOS 15 either way (the MTL4 classes are absent).
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
static BOOL nvmtl_m4_enabled(void)
{
    static int on = -1;
    if (on < 0) {
        on = 0;
        nvlog("Metal 4: off (plugin built with the macOS 14.4 SDK compatibility stub)");
    }
    return on == 1;
}
static id<MTLCommandBuffer> nvmtl_m4_underlying(id cb) { return nil; (void)cb; }
int nvmtl_m4_note_current(_Atomic uint64_t note[3], uint64_t addr, uint64_t length) { (void)note; (void)addr; (void)length; return 1; }
void nvmtl_m4_note_buffer(id buf, uint64_t addr, uint64_t length) { (void)buf; (void)addr; (void)length; }
void nvmtl_m4_note_buffer_cached(id buf, uint64_t addr, uint64_t length, _Atomic uint64_t note[3]) { (void)buf; (void)addr; (void)length; (void)note; }
