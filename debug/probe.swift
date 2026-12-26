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

let sps = bytes(spsHex)
let pps = bytes(ppsHex)
print("probe sps=\(sps.count) pps=\(pps.count)")

// 1. AVAssetWriter + canAdd
let out = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("probe-\(UUID().uuidString).mp4")
do {
    let writer = try AVAssetWriter(outputURL: out, fileType: .mp4)
    print("writer status=\(writer.status.rawValue)")
    let v = AVAssetWriterInput(mediaType: .video, outputSettings: nil)
    v.expectsMediaDataInRealTime = false
    print("canAdd video =", writer.canAdd(v))
    if writer.canAdd(v) { writer.add(v) }
    let a = AVAssetWriterInput(mediaType: .audio, outputSettings: nil)
    a.expectsMediaDataInRealTime = false
    print("canAdd audio =", writer.canAdd(a))
    if writer.canAdd(a) { writer.add(a) }
} catch {
    print("writer error", error)
}

// 2. 格式描述
var spsBuf = sps, ppsBuf = pps
var fmt: CMFormatDescription?
let st: OSStatus = spsBuf.withUnsafeMutableBufferPointer { s1 in
    ppsBuf.withUnsafeMutableBufferPointer { p2 in
        var pointers: [UnsafePointer<UInt8>] = [UnsafePointer(s1.baseAddress!), UnsafePointer(p2.baseAddress!)]
        let sizes: [Int] = [sps.count, pps.count]
        return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                                                                  parameterSetCount: 2,
                                                                  parameterSetPointers: pointers,
                                                                  parameterSetSizes: sizes,
                                                                  nalUnitHeaderLength: 4,
                                                                  formatDescriptionOut: &fmt)
    }
}
print("format status=", st, "fmt=", fmt != nil)
if let fmt {
    let dims = CMVideoFormatDescriptionGetDimensions(fmt)
    print("dims", dims.width, dims.height)
    // 3. sample buffer
    var sample: CMSampleBuffer?
    let payload = Data([0,0,0,4,0x65,0x88,0x84,0x00])
    var block: CMBlockBuffer?
    let s1 = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: payload.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: payload.count, flags: 0, blockBufferOut: &block)
    let s2 = payload.withUnsafeBytes { raw -> OSStatus in
        CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: payload.count)
    }
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 90000), presentationTimeStamp: .zero, decodeTimeStamp: .zero)
    let s3 = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block!, formatDescription: fmt, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: [payload.count], sampleBufferOut: &sample)
    print("block", s1, s2, "sample status=", s3, "sample=", sample != nil)
}
