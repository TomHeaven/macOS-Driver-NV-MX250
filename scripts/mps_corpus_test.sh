#!/bin/bash
# MPS / AIR corpus regression (normal Metal API only, no root).
# Runs a spread of Apple MetalPerformanceShaders kernels on the NVMTL device through Apple's precompiled
# AIR libraries (MPSImage / MPSCore / MPSMatrix default.metallib) and checks every numeric result plus the
# NVMTL translation/pipeline log. Covers image filters (Gaussian/box/tent/convolution/Sobel/threshold/
# morphology/median/transpose), resampling (bilinear/Lanczos), histogram + equalization, integral, image
# arithmetic/statistics, row/column reductions, matrix multiply (f32 NN/TN, f16), matrix-vector multiply,
# softmax/log-softmax, Laplacian, image statistics min/max, row/column max/min reductions, format conversion,
# fully-connected, neuron, triangular solve, LU decomposition+solve, Cholesky decomposition+solve and
# MPSNDArray matrix multiplication, MPSGraph matrix multiplication, FFT, 2D convolution, 2D max pooling,
# reduction sum, softmax and ReLU+transpose. Checks:
#   1) logged run: probe RESULT OK with all 42 cases PASS, MPSImage/MPSCore/MPSMatrix libraries loaded,
#      the expected MPS kernels got real compute pipeline keys, no translation failure, no driver fault.
#   2) quiet run (no NVMTL_PROCESS_ENV/log, what an ordinary app sees): probe RESULT OK, all 42 cases PASS,
#      no driver fault.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/mps_corpus_test"
SRC="$ROOT/scripts/mps_corpus_probe.m"
BIN="$WORK/mps_corpus_probe"
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -f "$SRC" ] || { echo "FAIL: missing $SRC"; exit 1; }
SDK="$(xcrun --show-sdk-path)"
xcrun clang -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -O2 -fobjc-arc \
    -framework Foundation -framework Metal -framework MetalPerformanceShaders -framework MetalPerformanceShadersGraph \
    -o "$BIN" "$SRC" 2>"$WORK/build.err" || { echo "FAIL: probe build failed"; cat "$WORK/build.err"; exit 1; }

CASES="gaussian_blur box_5x5 tent_5x5 convolution_5x3 sobel_rgba threshold_binary area_max_3x3 area_min_3x3 median_3x3 dilate_erode_3x3 transpose bilinear_scale_2x lanczos_scale histogram integral_f32 image_add_f32 statistics_mean_variance reduce_row_sum reduce_column_sum matmul_f32_nn matmul_f32_tn matmul_f16_nn matrix_vector_f32 matrix_softmax_f32 matrix_log_softmax_f32 image_laplacian_f32 image_stats_minmax_f32 image_reduce_ext_f32 image_conversion_f16_to_u8 matrix_fc_f32 matrix_neuron_relu_f32 matrix_solve_triangular_f32 matrix_lu_solve_f32 matrix_cholesky_solve_f32 ndarray_matmul_f32 mpsgraph_matmul_f32 mpsgraph_fft_f32 mpsgraph_conv2d_f32 mpsgraph_maxpool_f32 mpsgraph_reduce_sum_f32 mpsgraph_softmax_f32 mpsgraph_relu_transpose_f32"

check_probe() { # tag out err rc
    local tag=$1 out=$2 err=$3 rc=$4
    echo "== $tag (rc $rc) =="
    cat "$out"
    [ "$rc" = 0 ] || bad "$tag probe exited $rc"
    grep -q '^RESULT OK$' "$out" || bad "$tag RESULT OK missing"
    grep -q '^SUMMARY pass=42 fail=0$' "$out" || bad "$tag SUMMARY not pass=42 fail=0"
    for c in $CASES; do
        grep -q "^CASE $c status=PASS " "$out" || bad "$tag case $c did not pass"
    done
    if grep -q '^CASE .* status=FAIL' "$out"; then bad "$tag reported a FAIL case"; fi
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|panicked at' "$err" "$WORK/$tag.log" 2>/dev/null; then
        bad "$tag driver failure in log"; grep -aE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|panicked at' "$err" "$WORK/$tag.log" 2>/dev/null | head -5
    fi
}

# 1) logged run: translation / pipeline evidence
LOG="$WORK/default.log" OUT="$WORK/default.out" ERR="$WORK/default.err"
rm -f "$LOG" "$OUT" "$ERR"
env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$LOG" \
    "$ROOT/auto/bin/run_timeout.py" 300 "$BIN" > "$OUT" 2> "$ERR"
check_probe default "$OUT" "$ERR" "$?"
for lib in MPSImage MPSCore MPSMatrix; do
    grep -aq "newLibraryWithFile: .*/$lib.framework/Resources/default.metallib ->" "$LOG" \
        || bad "default log missing $lib default.metallib load"
done
for k in F11H F11V k5x1RGBA1X1Yf kNxNRGBA1X1Yf sobel_4_2x_1y threshold_binary_2x2_luma_float \
         threshold_tozero_2x2_luma_float MaxFilter4Radius1 MinFilter4Radius1 median_3x3 \
         image_rgba_1x1_transpose bilinear_scale lanczosVerticalUpScale lanczosHorizontalUpScale \
         lanczosVerticalScale lanczosHorizontalScale clear_histogram_buffer \
         image_rgba_histogram_local_atomics_2x2 prefixsum_256_bins equalize_256_bins_1x1_rgba_image \
         MPSImageMath_Arithmetic_float image_statistics_threadgroup_mean_variance_float_rgba \
         reduce_mean_row_simd_rgba reduce_mean_column_simd_rgba MatrixMultiplyNN MatrixMultiplyNT \
         f16MatrixMultiplyNN_aligned MatrixVectorMultiplyN softmax_common_matrix_float \
         laplacian_rgba2x2 image_statistics_threadgroup_min_max_float_rgba \
         reduce_max_row_simd_rgba reduce_max_column_simd_rgba reduce_min_row_simd_rgba \
         MatrixFullyConnected_AnyM MatrixNeuron_float MPSMatrixLUUpdate MPSMatrixRowSwap \
         MPSMatrixIsamaxFirst MPSMatrixCholeskyPivot NDArrayVectorMatrixMultiply_5_8 ndArrayFFTRadix16 \
         ndArrayConvolution2D ndArrayPooling reduce_multiple_passes_axes_add reduce_stitched ndArrayIdentity; do
    grep -aq "pipeline key: kernel $k " "$LOG" || bad "default log missing pipeline key for $k"
done
if grep -aq "FAILED" "$LOG"; then
    bad "default log has a translation failure"; grep -a "FAILED" "$LOG" | head -5
fi
if grep -aq "kept buffer descriptors see the dummy" "$LOG"; then
    bad "default log has a buffer descriptor bound at an unsupported offset"; grep -a "kept buffer descriptors see the dummy" "$LOG" | head -3
fi
if grep -aqE "nvk-reason: [EW] |Internal compiler error in NAK|UnmapMemoryDma|Bind operation failed|device lost" "$LOG"; then
    bad "default log has an NVK error or device loss"; grep -aE "nvk-reason: [EW] |Internal compiler error in NAK|UnmapMemoryDma|Bind operation failed|device lost" "$LOG" | head -5
fi

# 2) quiet run: ordinary app path
rm -f "$WORK/quiet.log" "$WORK/quiet.out" "$WORK/quiet.err"
env -u NVMTL_PROCESS_ENV -u NVMTL_LOG_PATH \
    "$ROOT/auto/bin/run_timeout.py" 300 "$BIN" > "$WORK/quiet.out" 2> "$WORK/quiet.err"
check_probe quiet "$WORK/quiet.out" "$WORK/quiet.err" "$?"

if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
