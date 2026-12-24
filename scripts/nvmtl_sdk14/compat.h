/* Build-only compatibility declarations for compiling the release plugin against the macOS 14.4 SDK.
 * Newer SDK types (macOS 15 residency, macOS 26 sparse tiers / Metal 4 / MetalFX denoised + frame interpolation)
 * are declared here only so the source compiles; at runtime the macOS 26 paths are gated on the system classes. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#include <simd/simd.h>

/* ---- macOS 15: MTLResidencySet / MTLAllocation ---- */
@protocol MTLAllocation <NSObject>
- (NSUInteger)allocatedSize;
@end
@protocol MTLResidencySet <NSObject>
@property (readonly, copy) NSString *label;
@property (readonly) id<MTLDevice> device;
- (uint64_t)allocatedSize;
- (void)requestResidency;
- (void)endResidency;
- (void)addAllocation:(id<MTLAllocation>)allocation;
- (void)addAllocations:(const id<MTLAllocation> __unsafe_unretained [])allocations count:(NSUInteger)count;
- (void)removeAllocation:(id<MTLAllocation>)allocation;
- (void)removeAllocations:(const id<MTLAllocation> __unsafe_unretained [])allocations count:(NSUInteger)count;
- (void)removeAllAllocations;
- (BOOL)containsAllocation:(id<MTLAllocation>)allocation;
- (NSArray<id<MTLAllocation>> *)allAllocations;
- (NSUInteger)allocationCount;
- (void)commit;
@end
@interface MTLResidencySetDescriptor : NSObject <NSCopying>
@property (copy, nonatomic) NSString *label;
@property (nonatomic) NSUInteger initialCapacity;
@property (nonatomic) BOOL residencySetDescriptor;
@end

/* MTLCommandQueueDescriptor is only forward-declared in the 14.4 SDK. */
@interface MTLCommandQueueDescriptor : NSObject <NSCopying>
@property (copy, nonatomic) NSString *label;
@property (nonatomic) NSUInteger maxCommandBufferCount;
@property (nonatomic, strong) id logState;
@end

/* ---- macOS 26: texture sparse tiers / shader validation / matrix layout ---- */
typedef NS_ENUM(NSInteger, MTLTextureSparseTier) {
    MTLTextureSparseTierNone = 0,
    MTLTextureSparseTier1 = 1,
    MTLTextureSparseTier2 = 2,
};
typedef NS_ENUM(NSInteger, MTLShaderValidation) {
    MTLShaderValidationDefault = 0,
    MTLShaderValidationDisabled = 1,
    MTLShaderValidationEnabled = 2,
};
typedef NS_ENUM(NSInteger, MTLMatrixLayout) {
    MTLMatrixLayoutColumnMajor = 0,
    MTLMatrixLayoutRowMajor = 1,
};
@interface MTLInstanceAccelerationStructureDescriptor (NVMTLSDK15)
@property (nonatomic) MTLMatrixLayout instanceTransformationMatrixLayout;
@end
typedef NS_ENUM(NSInteger, MTL4CounterHeapType) {
    MTL4CounterHeapTypeTimestamp = 0,
};

/* ---- macOS 26 MetalFX: denoised scaler and frame interpolator ---- */
@protocol MTLFXTemporalDenoisedScaler <NSObject>
@property (nonatomic, strong) id<MTLTexture> colorTexture;
@property (nonatomic, strong) id<MTLTexture> depthTexture;
@property (nonatomic, strong) id<MTLTexture> motionTexture;
@property (nonatomic, strong) id<MTLTexture> outputTexture;
@property (nonatomic, strong) id<MTLTexture> diffuseAlbedoTexture;
@property (nonatomic, strong) id<MTLTexture> specularAlbedoTexture;
@property (nonatomic, strong) id<MTLTexture> normalTexture;
@property (nonatomic, strong) id<MTLTexture> roughnessTexture;
@property (nonatomic, strong) id<MTLTexture> specularHitDistanceTexture;
@property (nonatomic, strong) id<MTLTexture> denoiseStrengthMaskTexture;
@property (nonatomic, strong) id<MTLTexture> transparencyOverlayTexture;
@property (nonatomic, strong) id<MTLTexture> exposureTexture;
@property (nonatomic, strong) id<MTLTexture> reactiveMaskTexture;
@property (nonatomic, strong) id<MTLFence> fence;
@property (nonatomic) float preExposure;
@property (nonatomic) float jitterOffsetX;
@property (nonatomic) float jitterOffsetY;
@property (nonatomic) float motionVectorScaleX;
@property (nonatomic) float motionVectorScaleY;
@property (nonatomic) BOOL shouldResetHistory;
@property (nonatomic) BOOL depthReversed;
@property (nonatomic) simd_float4x4 worldToViewMatrix;
@property (nonatomic) simd_float4x4 viewToClipMatrix;
- (void)encodeToCommandBuffer:(id<MTLCommandBuffer>)commandBuffer;
@end
@interface MTLFXTemporalDenoisedScalerDescriptor : NSObject <NSCopying>
@property (nonatomic) MTLPixelFormat colorTextureFormat;
@property (nonatomic) MTLPixelFormat depthTextureFormat;
@property (nonatomic) MTLPixelFormat motionTextureFormat;
@property (nonatomic) MTLPixelFormat outputTextureFormat;
@property (nonatomic) MTLPixelFormat diffuseAlbedoTextureFormat;
@property (nonatomic) MTLPixelFormat specularAlbedoTextureFormat;
@property (nonatomic) MTLPixelFormat normalTextureFormat;
@property (nonatomic) MTLPixelFormat roughnessTextureFormat;
@property (nonatomic) MTLPixelFormat specularHitDistanceTextureFormat;
@property (nonatomic) MTLPixelFormat denoiseStrengthMaskTextureFormat;
@property (nonatomic) MTLPixelFormat transparencyOverlayTextureFormat;
@property (nonatomic) MTLPixelFormat reactiveMaskTextureFormat;
@property (nonatomic) NSUInteger inputWidth;
@property (nonatomic) NSUInteger inputHeight;
@property (nonatomic) NSUInteger outputWidth;
@property (nonatomic) NSUInteger outputHeight;
@property (nonatomic, getter=isAutoExposureEnabled) BOOL autoExposureEnabled;
@property (nonatomic, getter=isReactiveMaskTextureEnabled) BOOL reactiveMaskTextureEnabled;
@property (nonatomic, getter=isSpecularHitDistanceTextureEnabled) BOOL specularHitDistanceTextureEnabled;
@end

@protocol MTLFXFrameInterpolatableScaler <NSObject>
@end
@protocol MTLFXFrameInterpolator <NSObject>
@property (nonatomic, strong) id<MTLTexture> colorTexture;
@property (nonatomic, strong) id<MTLTexture> prevColorTexture;
@property (nonatomic, strong) id<MTLTexture> depthTexture;
@property (nonatomic, strong) id<MTLTexture> motionTexture;
@property (nonatomic, strong) id<MTLTexture> outputTexture;
@property (nonatomic, strong) id<MTLTexture> uiTexture;
@property (nonatomic, strong) id<MTLFence> fence;
@property (nonatomic) float motionVectorScaleX;
@property (nonatomic) float motionVectorScaleY;
@property (nonatomic) float deltaTime;
@property (nonatomic) float nearPlane;
@property (nonatomic) float farPlane;
@property (nonatomic) float fieldOfView;
@property (nonatomic) float aspectRatio;
@property (nonatomic) float jitterOffsetX;
@property (nonatomic) float jitterOffsetY;
@property (nonatomic) BOOL uiTextureComposited;
@property (nonatomic) BOOL shouldResetHistory;
@property (nonatomic) BOOL depthReversed;
- (void)encodeToCommandBuffer:(id<MTLCommandBuffer>)commandBuffer;
@end
@interface MTLFXFrameInterpolatorDescriptor : NSObject <NSCopying>
@property (nonatomic) NSUInteger inputWidth;
@property (nonatomic) NSUInteger inputHeight;
@property (nonatomic) NSUInteger outputWidth;
@property (nonatomic) NSUInteger outputHeight;
@property (nonatomic) MTLPixelFormat colorTextureFormat;
@property (nonatomic) MTLPixelFormat depthTextureFormat;
@property (nonatomic) MTLPixelFormat motionTextureFormat;
@property (nonatomic) MTLPixelFormat outputTextureFormat;
@property (nonatomic) MTLPixelFormat uiTextureFormat;
@property (nonatomic, strong) id<MTLFXFrameInterpolatableScaler> scaler;
@end
