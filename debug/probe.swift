import Foundation
import AVFoundation
import CoreMedia

let spsHex = "674d4020965280a60b7cfe02d404040500000303e80000ea60e0000057b0000015ec3cbbca23e38532c0"
let ppsHex = "68eb8f20"

func bytes(_ hex: String) -> [UInt8] {
    var out: [UInt8] = []
    var i = hex.startIndex
    while i < hex.endIndex {
        let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
        if let b = UInt8(hex[i..<j], radix: 16) { out.append(b) }
        i = j
    }
    return out
}

let sps = bytes(spsHex), pps = bytes(ppsHex)
var fmt: CMFormatDescription?
_ = sps.withUnsafeBufferPointer { s1 in
    pps.withUnsafeBufferPointer { p2 in
        let pointers: [UnsafePointer<UInt8>] = [s1.baseAddress!, p2.baseAddress!]
        return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                                                                  parameterSetCount: 2,
                                                                  parameterSetPointers: pointers,
                                                                  parameterSetSizes: [sps.count, pps.count],
                                                                  nalUnitHeaderLength: 4,
                                                                  formatDescriptionOut: &fmt)
    }
}
guard let fmt else { print("no fmt"); exit(1) }
print("fmt ok", CMVideoFormatDescriptionGetDimensions(fmt))

func makeSample(pts: Int64, dts: Int64, idr: Bool) -> CMSampleBuffer? {
    let payload = idr ? Data([0,0,0,10,0x65,0x88,0x84,0x00,0x21,0xff,0x5f,0xe0,0x40,0x00]) : Data([0,0,0,6,0x41,0x9a,0x24,0x2c,0x80,0x00])
    var block: CMBlockBuffer?
    _ = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: payload.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: payload.count, flags: 0, blockBufferOut: &block)
    _ = payload.withUnsafeBytes { raw in
        CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: payload.count)
    }
    var timing = CMSampleTimingInfo(duration: CMTime(value: 3000, timescale: 90000), presentationTimeStamp: CMTime(value: pts, timescale: 90000), decodeTimeStamp: CMTime(value: dts, timescale: 90000))
    var sample: CMSampleBuffer?
    let st = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block!, formatDescription: fmt, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: [payload.count], sampleBufferOut: &sample)
    if st != 0 { print("sample err", st) }
    return sample
}

func attempt(_ name: String, configure: (AVAssetWriter) -> AVAssetWriterInput?) {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("p-\(name)-\(UUID().uuidString).mp4")
    do {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        guard let input = configure(writer) else { print("[\(name)] no input"); return }
        print("[\(name)] canAdd=", writer.canAdd(input))
        guard writer.canAdd(input) else { return }
        writer.add(input)
        print("[\(name)] inputs=", writer.inputs.count, "start=", writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var ok = 0
        for index in 0..<10 {
            while !input.isReadyForMoreMediaData { usleep(2000) }
            if let s = makeSample(pts: Int64(index) * 3000, dts: Int64(index) * 3000, idr: index == 0), input.append(s) { ok += 1 }
        }
        print("[\(name)] appended", ok)
        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        print("[\(name)] status=", writer.status.rawValue, "size=", size as Any, "err=", writer.error?.localizedDescription ?? "nil")
        let asset = AVURLAsset(url: url)
        let sem2 = DispatchSemaphore(value: 0)
        Task {
            let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
            print("[\(name)] tracks=", tracks.count, "dur=", (try? await asset.load(.duration))?.seconds ?? -1)
            sem2.signal()
        }
        sem2.wait()
    } catch {
        print("[\(name)] error", error)
    }
}

attempt("hint") { _ in AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: fmt) }
attempt("plain") { _ in AVAssetWriterInput(mediaType: .video, outputSettings: nil) }
attempt("settings") { w in
    let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264,
                                   AVVideoWidthKey: 1316, AVVideoHeightKey: 720,
                                   AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 2_000_000]]
    return AVAssetWriterInput(mediaType: .video, outputSettings: settings)
}
