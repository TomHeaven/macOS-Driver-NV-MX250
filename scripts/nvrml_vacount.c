// nvrml_vacount: NVRMLegacy dynamic object/resource table probe.
// Allocates N virtual-address (class 0x50a0) objects in one client and frees them all, then allocates once more
// to verify that a freed VA range can be reused. N > 1024 exercises the object table growth, N > 8192 the old
// fixed 8192 limit and N > 4096 the old fixed fVirts ring (which silently evicted the oldest records).
// The 0x50a0 allocation needs the 0x20000 VA flag bit on the 387 RM: flags 0x80100 fail with 0x1f
// NV_ERR_INVALID_ARGUMENT (verified with tmp/vac_flags on the 387 RM: 0xa0100/0xa0300 succeed, 0x80100 does not),
// so the after-free allocation uses the same 0xa0300 flags as the allocation loop.
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <stdlib.h>
typedef uint32_t NvU32; typedef uint64_t NvU64;
typedef struct { NvU32 hRoot,hObjectParent,hObjectNew,hClass; NvU64 pAllocParms; NvU32 paramsSize; int32_t status; } NVOS21;
typedef struct { NvU32 hRoot,hObjectParent,hObjectOld; int32_t status; } NVOS00;
static io_connect_t conn;
static int esc(uint32_t cmd, void *data, size_t size){ uint64_t in=cmd; size_t out=size;
 return IOConnectCallMethod(conn,1,&in,1,data,size,NULL,NULL,data,&out)==KERN_SUCCESS?0:-1; }
static int32_t alloc(NvU32 root,NvU32 parent,NvU32 *hnew,NvU32 cls,void *parms){
 NVOS21 p; memset(&p,0,sizeof p); p.hRoot=root;p.hObjectParent=parent;p.hObjectNew=*hnew;p.hClass=cls;p.pAllocParms=(NvU64)(uintptr_t)parms;
 if(esc(0x2B,&p,sizeof p)) return -1; if(p.status==0)*hnew=p.hObjectNew; return p.status; }
static int32_t fre(NvU32 root,NvU32 par,NvU32 h){NVOS00 p; memset(&p,0,sizeof p); p.hRoot=root;p.hObjectParent=par;p.hObjectOld=h; esc(0x29,&p,sizeof p); return p.status;}
static void p32(unsigned char*b,int off,NvU32 v){memcpy(b+off,&v,4);} static void p64(unsigned char*b,int off,NvU64 v){memcpy(b+off,&v,8);}
int main(int argc, char **argv){
 int n = argc>1?atoi(argv[1]):1200;
 io_service_t svc=IOServiceGetMatchingService(kIOMainPortDefault,IOServiceMatching("NVRMLegacy"));
 if(!svc){printf("no svc\n");return 1;} if(IOServiceOpen(svc,mach_task_self(),0,&conn)!=KERN_SUCCESS){printf("open fail\n");return 1;}
 NvU32 root=0; if(alloc(0,0,&root,0x41,NULL)){printf("root fail\n");return 1;}
 NvU32 a80[14]; memset(a80,0,sizeof a80); a80[1]=root; NvU32 dev=0; if(alloc(root,root,&dev,0x80,a80)){printf("dev fail\n");return 1;}
 if(n<0 || n>65000){printf("count out of range\n");return 2;}
 NvU32 *hs=malloc((size_t)(n>0?n:1)*sizeof(NvU32)); if(!hs){printf("oom\n");return 2;}
 int ok=0, fail=0, failst=0;
 for(int i=0;i<n;i++){
  unsigned char b[128]; memset(b,0,sizeof b);
  p32(b,0,root); p32(b,4,0); p32(b,8,0x80000u|0x100u|0x20000u); p32(b,24,0x20000u); p32(b,32,0);
  p64(b,48,0x200000000ull); p64(b,56,0xffffffffffull); p64(b,64,0x10000); p64(b,72,0x10000); p32(b,108,0);
  NvU32 h=0; int32_t s=alloc(root,dev,&h,0x50a0,b);
  if(s==0){ hs[ok++]=h; } else { fail=i; failst=s; break; }
 }
 printf("allocated %d VA objects, first failure at i=%d status=0x%x\n", ok, fail, failst);
 int freeFail = 0;
 for(int i=0;i<ok;i++){ if(fre(root,dev,hs[i]) != 0) freeFail++; }
 free(hs);
 // try once after freeing all (same flags as the loop: 0xa0300; 0x80100 is rejected by the 387 RM with 0x1f)
 unsigned char b[128]; memset(b,0,sizeof b); p32(b,0,root); p32(b,8,0x80000u|0x100u|0x20000u); p32(b,24,0x20000u);
 p64(b,48,0x200000000ull); p64(b,56,0xffffffffffull); p64(b,64,0x10000); p64(b,72,0x10000);
 NvU32 h=0; int32_t s=alloc(root,dev,&h,0x50a0,b); printf("after free all: status=0x%x h=0x%x\n",s,h); if(s==0) fre(root,dev,h);
 if (fail || ok != n || freeFail || s != 0) { printf("RESULT FAIL (freeFail=%d)\n", freeFail); return 1; }
 printf("RESULT OK\n");
 return 0;
}
