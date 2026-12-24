// Arm / disarm the NVRMLegacy test43 NVDEC probe for one pid (selector 10: scalar input = pid, 0 = off).
// The probe is opt-in per process: only the pid named here sees class 0xc2b0 in its classlist, gets the
// synthetic Turing usermode doorbell object/controls and may allocate the NVDEC decoder object.
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv)
{
    long pid = argc > 1 ? atol(argv[1]) : 0;
    if (pid < 0 || pid > 0x7fffffffL) { fprintf(stderr, "usage: nvdec_probe <pid|0>\n"); return 2; }
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVRMLegacy"));
    if (!svc) { fprintf(stderr, "nvdec_probe: no NVRMLegacy service\n"); return 1; }
    io_connect_t conn = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceOpen(svc, mach_task_self(), 0, &conn);
    IOObjectRelease(svc);
    if (kr != KERN_SUCCESS) { fprintf(stderr, "nvdec_probe: open failed 0x%x\n", (unsigned)kr); return 1; }
    uint64_t in = (uint64_t)pid;
    kr = IOConnectCallScalarMethod(conn, 10, &in, 1, NULL, NULL);
    IOServiceClose(conn);
    printf("nvdec_probe pid %ld -> 0x%x\n", pid, (unsigned)kr);
    return kr == KERN_SUCCESS ? 0 : 1;
}
