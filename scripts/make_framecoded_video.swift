import Foundation
import AVFoundation
import CoreVideo
import CoreGraphics

// Resolution is selectable (default 1280x720; e.g. 1920 1080 or 3840 2160 for high-resolution playback tests).
// All drawing coordinates are authored for 1280x720 and scaled by K = W/1280 so the frame barcode occupies the same
// relative position on screen (the slideshow scales any 16:9 video to the full display width).
let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "framecoded.mp4"
let W = CommandLine.arguments.count >= 4 ? (Int(CommandLine.arguments[2]) ?? 1280) : 1280
let H = CommandLine.arguments.count >= 4 ? (Int(CommandLine.arguments[3]) ?? 720) : 720
let K = Double(W) / 1280.0
func sc(_ v: Int) -> Int { Int((Double(v) * K).rounded()) }
let FPS: Int32 = 30, NFrames = 680
let url = URL(fileURLWithPath: outPath)
try? FileManager.default.removeItem(at: url)
let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
let bitrate = max(6_000_000, min(24_000_000, Int(6_000_000.0 * Double(W * H) / Double(1280 * 720))))
let settings: [String: Any] = [
    AVVideoCodecKey: AVVideoCodecType.h264,
    AVVideoWidthKey: W,
    AVVideoHeightKey: H,
    AVVideoCompressionPropertiesKey: [
        AVVideoAverageBitRateKey: bitrate,
        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        AVVideoMaxKeyFrameIntervalKey: 15,
        AVVideoExpectedSourceFrameRateKey: 30,
    ],
]
let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
input.expectsMediaDataInRealTime = false
let attrs: [String: Any] = [
    kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
    kCVPixelBufferWidthKey as String: W,
    kCVPixelBufferHeightKey as String: H,
    kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
]
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
writer.add(input)
writer.startWriting()
writer.startSession(atSourceTime: .zero)

var pool: CVPixelBufferPool?
CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)

func fillRect(_ base: UnsafeMutablePointer<UInt8>, _ bpr: Int, _ x: Int, _ y: Int, _ w: Int, _ h: Int, _ b: UInt8, _ g: UInt8, _ r: UInt8) {
    for yy in y..<(y+h) {
        var p = base + yy * bpr + x * 4
        for _ in 0..<w { p[0] = b; p[1] = g; p[2] = r; p[3] = 255; p += 4 }
    }
}
// 7-segment-ish big digits using rects, 5x7 font scaled
let digits: [[Int]] = [
 [0b01110,0b10001,0b10011,0b10101,0b11001,0b10001,0b01110], // 0
 [0b00100,0b01100,0b00100,0b00100,0b00100,0b00100,0b01110], // 1
 [0b01110,0b10001,0b00001,0b00110,0b01000,0b10000,0b11111], // 2
 [0b11110,0b00001,0b00001,0b01110,0b00001,0b00001,0b11110], // 3
 [0b00010,0b00110,0b01010,0b10010,0b11111,0b00010,0b00010], // 4
 [0b11111,0b10000,0b11110,0b00001,0b00001,0b10001,0b01110], // 5
 [0b00110,0b01000,0b10000,0b11110,0b10001,0b10001,0b01110], // 6
 [0b11111,0b00001,0b00010,0b00100,0b01000,0b01000,0b01000], // 7
 [0b01110,0b10001,0b10001,0b01110,0b10001,0b10001,0b01110], // 8
 [0b01110,0b10001,0b10001,0b01111,0b00001,0b00010,0b01100], // 9
]
func drawDigit(_ base: UnsafeMutablePointer<UInt8>, _ bpr: Int, _ d: Int, _ x0: Int, _ y0: Int, _ s: Int, _ b: UInt8, _ g: UInt8, _ r: UInt8) {
    let pat = digits[d]
    for row in 0..<7 { for col in 0..<5 where (pat[row] >> (4 - col)) & 1 == 1 {
        fillRect(base, bpr, x0 + col * s, y0 + row * s, s, s, b, g, r)
    } }
}
// Fast full-frame uniform background: build one row once and memcpy it for every scanline (high resolutions are 9x
// the pixels of 720p and a per-pixel loop for the background dominated generation time).
func fillBg(_ base: UnsafeMutablePointer<UInt8>, _ bpr: Int, _ w: Int, _ h: Int, _ b: UInt8, _ g: UInt8, _ r: UInt8) {
    var row = [UInt8](repeating: 255, count: w * 4)
    row.withUnsafeMutableBufferPointer { rp in
        var p = rp.baseAddress!
        for _ in 0..<w { p[0] = b; p[1] = g; p[2] = r; p[3] = 255; p += 4 }
        for y in 0..<h { memcpy(base + y * bpr, p - 4 * w, w * 4) }
    }
}

var frame = 0
while frame < NFrames {
    if !input.isReadyForMoreMediaData { usleep(2000); continue }
    var pb: CVPixelBuffer?
    if let p = pool { CVPixelBufferPoolCreatePixelBuffer(nil, p, &pb) }
    guard let buf = pb else { fatalError("no pixel buffer") }
    CVPixelBufferLockBaseAddress(buf, [])
    let base = CVPixelBufferGetBaseAddress(buf)!.assumingMemoryBound(to: UInt8.self)
    let bpr = CVPixelBufferGetBytesPerRow(buf)
    // background colour varies with frame index so old frames are obvious to the eye
    let hue = (frame * 7) % 256
    let bgR = UInt8(40 + (hue % 80)); let bgG = UInt8(30 + ((frame * 3) % 80)); let bgB = UInt8(60 + ((frame) % 90))
    fillBg(base, bpr, W, H, bgB, bgG, bgR)
    // white barcode panel at top: 16 bits of frame index, MSB first? LSB first from left = bit i of frame
    fillRect(base, bpr, sc(24), sc(24), sc(16 * 72 + 24), sc(136), 20, 20, 20) // dark panel
    for bit in 0..<16 {
        let on = (frame >> bit) & 1 == 1
        let v: UInt8 = on ? 245 : 8
        fillRect(base, bpr, sc(36 + bit * 72), sc(36), sc(60), sc(112), v, v, v)
    }
    // big frame number digits (5 digits) in the middle
    let s = sc(18)
    let str = String(format: "%05d", frame)
    let x0 = sc(250), y0 = sc(260)
    for (i, ch) in str.enumerated() {
        if let d = ch.wholeNumberValue { drawDigit(base, bpr, d, x0 + i * 6 * s, y0, s, 250, 250, 250) }
    }
    // moving progress bar at bottom
    let bx = sc(80), bwTotal = W - sc(160)
    let bw = bwTotal * frame / (NFrames - 1)
    fillRect(base, bpr, bx, sc(600), bwTotal, sc(36), 40, 40, 40)
    fillRect(base, bpr, bx, sc(600), max(1, bw), sc(36), 40, 220, 60)
    // alternating tick stripes along bar
    fillRect(base, bpr, bx + (frame % 16) * sc(70) % bwTotal, sc(560), sc(20), sc(20), 255, 255, 255)
    CVPixelBufferUnlockBaseAddress(buf, [])
    let t = CMTime(value: CMTimeValue(frame), timescale: FPS)
    if !adaptor.append(buf, withPresentationTime: t) {
        print("append failed at \(frame): \(String(describing: writer.error))"); exit(1)
    }
    frame += 1
}
input.markAsFinished()
let sem = DispatchSemaphore(value: 0)
writer.finishWriting { sem.signal() }
sem.wait()
print("done status=\(writer.status.rawValue) error=\(String(describing: writer.error)) bytes=\((try? FileManager.default.attributesOfItem(atPath: outPath)[.size] as? Int) ?? nil ?? 0)")
