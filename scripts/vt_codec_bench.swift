import Foundation
import AVFoundation
import VideoToolbox
import CoreMedia
import CoreVideo
import Metal

// VideoToolbox codec benchmark for the NVCODEC TODO (auto/TODO.md §3).
//
// The 387 legacy RM on GP108 has no NVDEC class/engine and the NVMTL plugin registers no NVENC library for Pascal, so
// every H.264/HEVC decode and encode on this machine runs through Apple's VideoToolbox decoders/encoders. This tool
// measures those Apple paths directly and reports which engine VideoToolbox actually selected:
//   vt_codec_bench list
//   vt_codec_bench decode <file.mp4> [max_frames]
//   vt_codec_bench encode <h264|hevc> [width] [height] [frames]
// It always prints the Metal devices visible to the process (so an NVMTL-injected run shows the NVMTL device and
// triggers the plugin's NVDEC/NVENC registration/log lines) and a small per-session hardware flag from VideoToolbox.
// Output lines are key=value so the shell regression can assert on them.

func fourcc(_ v: FourCharCode) -> String {
    let b: [UInt8] = [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
    return String(bytes: b, encoding: .ascii) ?? "????"
}

func nowNs() -> UInt64 { return DispatchTime.now().uptimeNanoseconds }

func logLine(_ s: String) {
    FileHandle.standardOutput.write((s + "\n").data(using: .utf8)!)
}

func errLine(_ s: String) {
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
}

final class DecodeState {
    var frames = 0
    var sum: UInt64 = 0
    var cbErr: OSStatus = 0
    var pixFmt: UInt32 = 0
    var width = 0
    var height = 0
}

func checksumImage(_ ib: CVImageBuffer, _ st: DecodeState) {
    CVPixelBufferLockBaseAddress(ib, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(ib, .readOnly) }
    let pf = CVPixelBufferGetPixelFormatType(ib)
    st.pixFmt = pf
    let w = CVPixelBufferGetWidth(ib), h = CVPixelBufferGetHeight(ib)
    st.width = w; st.height = h
    guard w > 0, h > 0 else { return }
    var local: UInt64 = 1469598103934665603
    if pf == kCVPixelFormatType_32BGRA {
        guard let base = CVPixelBufferGetBaseAddress(ib) else { return }
        let p = base.assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(ib)
        for gy in 0..<8 {
            let y = min(h - 1, gy * h / 8)
            for gx in 0..<8 {
                let x = min(w - 1, gx * w / 8)
                let off = y * bpr + x * 4
                local = (local ^ UInt64(p[off])) &* 1099511628211
                local = (local ^ UInt64(p[off + 1])) &* 1099511628211
                local = (local ^ UInt64(p[off + 2])) &* 1099511628211
            }
        }
    } else if CVPixelBufferIsPlanar(ib) && CVPixelBufferGetPlaneCount(ib) > 0 {
        guard let base = CVPixelBufferGetBaseAddressOfPlane(ib, 0) else { return }
        let p = base.assumingMemoryBound(to: UInt8.self)
        let pw = CVPixelBufferGetWidthOfPlane(ib, 0), ph = CVPixelBufferGetHeightOfPlane(ib, 0)
        let bpr = CVPixelBufferGetBytesPerRowOfPlane(ib, 0)
        for gy in 0..<8 {
            let y = min(ph - 1, gy * ph / 8)
            for gx in 0..<8 {
                let x = min(pw - 1, gx * pw / 8)
                local = (local ^ UInt64(p[y * bpr + x])) &* 1099511628211
            }
        }
    }
    st.sum = (st.sum &+ local) ^ (local >> 7)
}

func metalProbe() {
    // Only when asked: enumerating Metal devices loads NVMTL (the plugin registers its codec policy on device
    // creation). The plain Intel baseline must not load NVMTL at all.
    if let e = getenv("NVMTL_BENCH_METAL"), String(cString: e) == "1" {
        let devs = MTLCopyAllDevices()
        let names = devs.map { $0.name }
        logLine("METAL devices=\(devs.count) [\(names.joined(separator: ", "))]")
    }
}

func cmdList() -> Int32 {
    var list: CFArray?
    let st = VTCopyVideoEncoderList(nil, &list)
    if st != noErr || list == nil { errLine("LIST_FAIL VTCopyVideoEncoderList -> \(st)"); return 2 }
    let arr = list! as NSArray
    var n = 0
    logLine("ENCODERS total=\(arr.count)")
    for case let d as NSDictionary in arr {
        let codec = (d[kVTVideoEncoderList_CodecType as String] as? NSNumber)?.uint32Value ?? 0
        let cs = fourcc(codec)
        if cs != "avc1" && cs != "hvc1" && cs != "hev1" { continue }
        let id = d[kVTVideoEncoderList_EncoderID as String] as? String ?? "?"
        let name = d[kVTVideoEncoderList_EncoderName as String] as? String ?? "?"
        let hw = (d[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool) ?? false
        let rating = (d[kVTVideoEncoderList_PerformanceRating as String] as? NSNumber)?.intValue ?? -1
        logLine("ENCODER codec=\(cs) id=\(id) name=\"\(name)\" hw=\(hw ? 1 : 0) rating=\(rating)")
        n += 1
    }
    logLine("ENCODERS_WITH_VIDEO \(n)")
    var hwH264 = false, hwHevc = false
    if #available(macOS 10.13, *) {
        hwH264 = VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)
        hwHevc = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
    }
    logLine("HW_DECODE_SUPPORTED h264=\(hwH264 ? 1 : 0) hevc=\(hwHevc ? 1 : 0)")
    return 0
}

func cmdDecode(_ path: String, _ maxFrames: Int) -> Int32 {
    let url = URL(fileURLWithPath: path)
    guard FileManager.default.fileExists(atPath: path) else { errLine("DECODE_FAIL missing \(path)"); return 2 }
    let tTotal0 = nowNs()
    let asset = AVURLAsset(url: url)
    guard let track = asset.tracks(withMediaType: .video).first else { errLine("DECODE_FAIL no video track in \(path)"); return 2 }
    let reader: AVAssetReader
    do { reader = try AVAssetReader(asset: asset) } catch { errLine("DECODE_FAIL reader \(error)"); return 2 }
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { errLine("DECODE_FAIL cannot add reader output"); return 2 }
    reader.add(output)
    guard reader.startReading() else { errLine("DECODE_FAIL startReading \(String(describing: reader.error))"); return 2 }

    var session: VTDecompressionSession?
    var codec = "?"
    var dims = "0x0"
    var hwUsed = -1
    var srcCount = 0
    let st = DecodeState()
    var tDecode0 = nowNs()
    var tDecode1 = tDecode0
    var trackFmt: CMFormatDescription? = nil
    if let f = track.formatDescriptions.first { trackFmt = (f as! CMFormatDescription) }

    while st.frames < maxFrames {
        guard let sb = output.copyNextSampleBuffer() else { break }
        if CMSampleBufferGetImageBuffer(sb) == nil && CMSampleBufferGetNumSamples(sb) == 0 { continue }
        srcCount += 1
        if session == nil {
            let fd = CMSampleBufferGetFormatDescription(sb) ?? trackFmt
            guard let fd = fd else { errLine("DECODE_FAIL sample without format description"); return 2 }
            let c = CMFormatDescriptionGetMediaSubType(fd)
            codec = fourcc(c)
            let dm = CMVideoFormatDescriptionGetDimensions(fd)
            dims = "\(dm.width)x\(dm.height)"
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
            let spec: [String: Any] = [
                kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: true,
            ]
            let rc = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fd,
                                                  decoderSpecification: spec as CFDictionary,
                                                  imageBufferAttributes: attrs as CFDictionary,
                                                  outputCallback: nil, decompressionSessionOut: &session)
            if rc != noErr || session == nil { errLine("DECODE_FAIL session create status=\(rc) codec=\(codec) file=\(path)"); return 2 }
            if let s = session {
                var val: CFTypeRef?
                let q = VTSessionCopyProperty(s, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                              allocator: kCFAllocatorDefault, valueOut: &val)
                if q == noErr, let b = val as? NSNumber { hwUsed = b.intValue }
                else if q == noErr, let b = val as? Bool { hwUsed = b ? 1 : 0 }
            }
            tDecode0 = nowNs()
        }
        guard let s = session else { break }
        var infoFlags = VTDecodeInfoFlags()
        let rc = VTDecompressionSessionDecodeFrame(s, sampleBuffer: sb, flags: [], infoFlagsOut: &infoFlags) { status, _, imageBuffer, _, _ in
            if status != noErr { st.cbErr = status }
            if let ib = imageBuffer { checksumImage(ib, st) }
            st.frames += 1
            tDecode1 = nowNs()
        }
        if rc != noErr { errLine("DECODE_FAIL decode status=\(rc) codec=\(codec) file=\(path)"); return 2 }
        if st.cbErr != noErr { errLine("DECODE_FAIL callback status=\(st.cbErr) codec=\(codec) file=\(path)"); return 2 }
    }
    if let s = session { VTDecompressionSessionWaitForAsynchronousFrames(s); VTDecompressionSessionInvalidate(s) }
    let tTotal1 = nowNs()
    let readStatus = reader.status
    if readStatus == .failed { errLine("DECODE_FAIL reader failed: \(String(describing: reader.error))"); return 2 }
    if let e = reader.error, st.frames == 0 { errLine("DECODE_FAIL reader error: \(e)"); return 2 }
    if st.frames == 0 { errLine("DECODE_FAIL decoded 0 frames from \(path)"); return 2 }
    let msTotal = Double(tTotal1 - tTotal0) / 1e6
    let msDecode = Double(tDecode1 - tDecode0) / 1e6
    let fps = msDecode > 0 ? Double(st.frames) * 1000.0 / msDecode : 0
    let fmt = fourcc(st.pixFmt)
    logLine(String(format: "DECODE file=%@ codec=%@ size=%@ out=%@ hw=%d frames=%d samples=%d ms_total=%.1f ms_decode=%.1f fps=%.2f checksum=%016llx",
                   url.lastPathComponent, codec, dims, fmt, hwUsed, st.frames, srcCount, msTotal, msDecode, fps, st.sum))
    return 0
}

final class EncodeState {
    var frames = 0
    var bytes = 0
    var err: OSStatus = 0
    var firstCbNs: UInt64 = 0
    var lastCbNs: UInt64 = 0
    let lock = NSLock()
}

func fillPattern(_ pb: CVPixelBuffer, _ seed: Int, _ w: Int, _ h: Int) {
    CVPixelBufferLockBaseAddress(pb, [])
    defer { CVPixelBufferUnlockBaseAddress(pb, []) }
    let pf = CVPixelBufferGetPixelFormatType(pb)
    if pf == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || pf == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
        // NV12: a moving luma pattern plus neutral chroma (64 / 128) so every frame differs in Y only.
        if let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            let p = base.assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let full = pf == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            for y in 0..<h {
                let row = p + y * bpr
                let v = UInt8(((seed * 13 + y * 3) & 0xff))
                for x in 0..<w {
                    // moving vertical stripes keep the frame compressible but distinct per seed
                    row[x] = full ? (24 + (v >> 1)) : (16 + (v >> 1))
                }
            }
        }
        if CVPixelBufferGetPlaneCount(pb) > 1, let base = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            let p = base.assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            let full = pf == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            let uv: UInt8 = full ? 128 : 128
            for y in 0..<(h / 2) {
                let row = p + y * bpr
                for x in 0..<w { row[x] = uv }
            }
        }
        return
    }
    guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
    let p = base.assumingMemoryBound(to: UInt8.self)
    let bpr = CVPixelBufferGetBytesPerRow(pb)
    for y in 0..<h {
        let row = p + y * bpr
        let b = UInt8((seed * 13 + y) & 0xff)
        let g = UInt8((seed * 7 + y * 3) & 0xff)
        let r = UInt8((seed * 5 + y * 7) & 0xff)
        var x = 0
        while x < w {
            row[x * 4] = b
            row[x * 4 + 1] = g
            row[x * 4 + 2] = r
            row[x * 4 + 3] = 255
            x += 1
        }
    }
}

func cmdEncode(_ codecName: String, _ width: Int, _ height: Int, _ frames: Int, _ pixName: String) -> Int32 {
    let isHevc = codecName.lowercased() == "hevc"
    let ct: CMVideoCodecType = isHevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
    let pixFmt: OSType = (pixName == "420f" || pixName == "nv12") ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA
    let attrs: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: Int(pixFmt),
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
    ]
    let spec: [String: Any] = [
        kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true,
    ]
    var session: VTCompressionSession?
    let tCreate0 = nowNs()
    let rc = VTCompressionSessionCreate(allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
                                        codecType: ct, encoderSpecification: spec as CFDictionary,
                                        imageBufferAttributes: attrs as CFDictionary, compressedDataAllocator: nil,
                                        outputCallback: nil, refcon: nil, compressionSessionOut: &session)
    let tCreate1 = nowNs()
    if rc != noErr || session == nil { errLine("ENCODE_FAIL session create status=\(rc) codec=\(codecName) size=\(width)x\(height)"); return 2 }
    guard let s = session else { return 2 }
    let props: [String: Any] = [
        kVTCompressionPropertyKey_RealTime as String: false,
        kVTCompressionPropertyKey_ExpectedFrameRate as String: 30,
        kVTCompressionPropertyKey_AverageBitRate as String: 8_000_000,
        kVTCompressionPropertyKey_MaxKeyFrameInterval as String: 30,
    ]
    VTSessionSetProperties(s, propertyDictionary: props as CFDictionary)
    if !isHevc {
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
    }
    let tPrep0 = nowNs()
    let prep = VTCompressionSessionPrepareToEncodeFrames(s)
    let tPrep1 = nowNs()
    if prep != noErr { errLine("ENCODE_FAIL prepare status=\(prep) codec=\(codecName)"); return 2 }
    var hwUsed = -1
    var val: CFTypeRef?
    let q = VTSessionCopyProperty(s, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                  allocator: kCFAllocatorDefault, valueOut: &val)
    if q == noErr, let b = val as? NSNumber { hwUsed = b.intValue }
    else if q == noErr, let b = val as? Bool { hwUsed = b ? 1 : 0 }

    // Pre-build one distinct IOSurface-backed BGRA frame per timestamp (outside the timed region).
    let poolAttrs: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: Int(pixFmt),
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
    ]
    var pixelBuffers: [CVPixelBuffer] = []
    pixelBuffers.reserveCapacity(frames)
    for i in 0..<frames {
        var pb: CVPixelBuffer?
        let prc = CVPixelBufferCreate(kCFAllocatorDefault, width, height, pixFmt, poolAttrs as CFDictionary, &pb)
        if prc != kCVReturnSuccess || pb == nil { errLine("ENCODE_FAIL pixel buffer create \(prc) frame=\(i)"); return 2 }
        fillPattern(pb!, i, width, height)
        pixelBuffers.append(pb!)
    }

    let st = EncodeState()
    let group = DispatchGroup()
    let t0 = nowNs()
    for i in 0..<frames {
        let pts = CMTime(value: Int64(i), timescale: 30)
        let dur = CMTime(value: 1, timescale: 30)
        group.enter()
        let erc = VTCompressionSessionEncodeFrame(s, imageBuffer: pixelBuffers[i], presentationTimeStamp: pts,
                                                                   duration: dur, frameProperties: nil, infoFlagsOut: nil) { status, _, sb in
            st.lock.lock()
            if status != noErr { st.err = status }
            let cbNow = nowNs()
            if st.firstCbNs == 0 { st.firstCbNs = cbNow }
            st.lastCbNs = cbNow
            if let sb = sb, CMSampleBufferGetImageBuffer(sb) == nil {
                let dataLen = CMSampleBufferGetTotalSampleSize(sb)
                st.bytes += dataLen
                st.frames += 1
            }
            st.lock.unlock()
            group.leave()
        }
        if erc != noErr { errLine("ENCODE_FAIL encode call status=\(erc) frame=\(i) codec=\(codecName)"); return 2 }
    }
    _ = VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
    let wait = group.wait(timeout: .now() + 120)
    let t1 = nowNs()
    VTCompressionSessionInvalidate(s)
    if wait != .success { errLine("ENCODE_FAIL timed out waiting for frames codec=\(codecName)"); return 2 }
    if st.err != noErr { errLine("ENCODE_FAIL callback status=\(st.err) codec=\(codecName)"); return 2 }
    if st.frames == 0 { errLine("ENCODE_FAIL produced 0 frames codec=\(codecName)"); return 2 }
    let ms = Double(t1 - t0) / 1e6
    let fps = ms > 0 ? Double(st.frames) * 1000.0 / ms : 0
    let msFirst = Double(st.firstCbNs >= t0 ? st.firstCbNs - t0 : 0) / 1e6
    let msSpan = Double(st.lastCbNs >= st.firstCbNs ? st.lastCbNs - st.firstCbNs : 0) / 1e6
    let steadyFps = (st.frames > 1 && msSpan > 0) ? Double(st.frames - 1) * 1000.0 / msSpan : 0
    logLine(String(format: "ENCODE codec=%@ in=%@ size=%dx%d hw=%d frames=%d ms=%.1f fps=%.2f ms_first=%.1f ms_span=%.1f steady_fps=%.2f bytes=%d create_ms=%.1f prep_ms=%.1f",
                   codecName.lowercased(), pixName, width, height, hwUsed, st.frames, ms, fps, msFirst, msSpan, steadyFps, st.bytes,
                   Double(tCreate1 - tCreate0) / 1e6, Double(tPrep1 - tPrep0) / 1e6))
    return 0
}

// ---- main ----
setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
if args.count < 2 {
    errLine("usage: vt_codec_bench list | decode <file> [max_frames] | encode <h264|hevc> [w] [h] [frames]")
    exit(2)
}
metalProbe()
switch args[1] {
case "list":
    exit(cmdList())
case "decode":
    guard args.count >= 3 else { errLine("decode needs a file"); exit(2) }
    let maxFrames = args.count >= 4 ? (Int(args[3]) ?? 300) : 300
    exit(cmdDecode(args[2], maxFrames))
case "encode":
    let codec = args.count >= 3 ? args[2] : "h264"
    let w = args.count >= 4 ? (Int(args[3]) ?? 1280) : 1280
    let h = args.count >= 5 ? (Int(args[4]) ?? 720) : 720
    let n = args.count >= 6 ? (Int(args[5]) ?? 30) : 30
    let pix = args.count >= 7 ? args[6] : "bgra"
    exit(cmdEncode(codec, w, h, n, pix))
default:
    errLine("unknown command \(args[1])")
    exit(2)
}
