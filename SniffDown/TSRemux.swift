import Foundation
import AVFoundation
import CoreMedia
import AudioToolbox

/// 自己解 MPEG-TS 再写 MP4：不依赖系统对 .ts / HLS 的解析能力。
/// 支持 H.264 / H.265 视频 + AAC 音频，直通不重编码。
final class TSRemuxer {

    enum RemuxError: LocalizedError {
        case failed(String)
        var errorDescription: String? {
            switch self {
            case .failed(let text): return text
            }
        }
    }

    private struct PESState {
        var pts: Int64?
        var dts: Int64?
        var data = Data()
    }

    private let tsFile: URL
    private let output: URL
    private let progress: ((Double) -> Void)?

    private var pmtPID = -1
    private var videoPID = -1
    private var audioPID = -1
    private var videoType: UInt8 = 0
    private var pes: [Int: PESState] = [:]

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var started = false

    private var videoFormat: CMFormatDescription?
    private var audioFormat: CMFormatDescription?
    private var sps: [[UInt8]] = []
    private var pps: [[UInt8]] = []
    private var vps: [[UInt8]] = []

    private var baseTime: Int64?
    private var lastVideoDTS: Int64 = -1
    private var audioFrames: Int64 = 0
    private var videoSampleCount = 0
    private var formatStatus: OSStatus = 0
    private var parameterStorage: [UnsafeMutablePointer<UInt8>] = []
    private var sampleFail = 0
    private var lastPTS: Int64 = -1
    private var videoPESCount = 0
    private var auCount = 0
    private var nalCount = 0

    init(tsFile: URL, output: URL, progress: ((Double) -> Void)?) {
        self.tsFile = tsFile
        self.output = output
        self.progress = progress
    }

    // MARK: 预扫（第一趟：只为拿到两轨的格式描述）

    private func preScan() {
        guard let reader = try? FileHandle(forReadingFrom: tsFile) else { return }
        defer { try? reader.close() }
        var carry = Data()
        var scanned: Int64 = 0
        while scanned < 8 * 1024 * 1024 {
            let chunk = reader.readData(ofLength: 1024 * 1024)
            if chunk.isEmpty { break }
            scanned += Int64(chunk.count)
            var buffer = carry
            buffer.append(chunk)
            var index = 0
            while index + 188 <= buffer.count {
                if buffer[index] != 0x47 { index += 1; continue }
                let pid = Int(buffer[index + 1] & 0x1F) << 8 | Int(buffer[index + 2])
                let pusi = (buffer[index + 1] & 0x40) != 0
                let afc = (buffer[index + 3] >> 4) & 0x03
                var start = index + 4
                if afc == 3 { start += 1 + Int(buffer[index + 4]) }
                if (afc == 1 || afc == 3), start < index + 188 {
                    let payload = Array(buffer[start..<(index + 188)])
                    if pid == 0, pusi {
                        parsePAT(payload)
                    } else if pid == pmtPID, pusi {
                        parsePIDS(payload)
                    } else if pid == videoPID, pusi, videoFormat == nil {
                        collectParameterSets(payload)
                        if videoFormat == nil, sps.isEmpty == false, pps.isEmpty == false {
                            videoFormat = makeVideoFormat(isHEVC: videoType == 0x24)
                        }
                    } else if pid == audioPID, pusi, audioFormat == nil {
                        let body = Self.pesBody(payload)
                        if let info = Self.firstADTS(body) {
                            audioFormat = Self.makeAudioFormat(objectType: info.objectType,
                                                               freqIndex: info.freqIndex,
                                                               channels: info.channels,
                                                               sampleRate: info.sampleRate)
                        }
                    }
                    if videoFormat != nil, audioFormat != nil, pmtPID >= 0, videoPID >= 0 { return }
                }
                index += 188
            }
            carry = Data(buffer[index...])
        }
    }

    /// 只解析 PID，不建轨道（预扫用）
    private func parsePIDS(_ payload: [UInt8]) {
        guard payload.count > 12 else { return }
        let q = 1 + Int(payload[0])
        guard q + 12 < payload.count, payload[q] == 0x02 else { return }
        let sectionLength = Int(payload[q + 1] & 0x0F) << 8 | Int(payload[q + 2])
        let programInfoLength = Int(payload[q + 10] & 0x0F) << 8 | Int(payload[q + 11])
        var r = q + 12 + programInfoLength
        let end = min(payload.count, q + 3 + sectionLength - 4)
        while r + 5 <= end {
            let streamType = payload[r]
            let pid = Int(payload[r + 1] & 0x1F) << 8 | Int(payload[r + 2])
            let esLength = Int(payload[r + 3] & 0x0F) << 8 | Int(payload[r + 4])
            if videoPID < 0, streamType == 0x1B || streamType == 0x24 || streamType == 0x02 || streamType == 0x01 {
                videoPID = pid
                videoType = streamType
            } else if audioPID < 0, streamType == 0x0F || streamType == 0x11 || streamType == 0x03 || streamType == 0x04 {
                audioPID = pid
            }
            r += 5 + esLength
        }
    }

    private func collectParameterSets(_ payload: [UInt8]) {
        let body = Self.pesBody(payload)
        let bytes = [UInt8](body)
        for nal in Self.splitNALUnits(bytes) {
            guard nal.isEmpty == false else { continue }
            let type = (videoType == 0x24) ? Int((nal[0] >> 1) & 0x3F) : Int(nal[0] & 0x1F)
            if videoType == 0x24 {
                if type == 32 { vps = [nal] }
                if type == 33 { sps = [nal] }
                if type == 34 { pps = [nal] }
            } else {
                if type == 7 { sps = [nal] }
                if type == 8 { pps = [nal] }
            }
        }
    }

    struct ADTSInfo {
        var objectType: Int
        var freqIndex: Int
        var channels: Int
        var sampleRate: Double
    }

    static func firstADTS(_ data: Data) -> ADTSInfo? {
        let rates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        let bytes = [UInt8](data.prefix(2048))
        var offset = 0
        while offset + 7 <= bytes.count {
            if bytes[offset] == 0xFF, (bytes[offset + 1] & 0xF6) == 0xF0 {
                let profile = Int((bytes[offset + 2] >> 6) & 0x03)
                let freqIndex = Int((bytes[offset + 2] >> 2) & 0x0F)
                let channels = Int((bytes[offset + 2] & 0x01) << 2 | (bytes[offset + 3] >> 6) & 0x03)
                if freqIndex < rates.count, channels > 0 {
                    return ADTSInfo(objectType: profile + 1, freqIndex: freqIndex, channels: channels, sampleRate: rates[freqIndex])
                }
            }
            offset += 1
        }
        return nil
    }

    static func pesBody(_ payload: [UInt8]) -> Data {
        guard payload.count > 9, payload[0] == 0, payload[1] == 0, payload[2] == 1 else {
            return Data(payload)
        }
        let headerLength = Int(payload[8])
        let start = min(9 + headerLength, payload.count)
        return Data(payload[start...])
    }

    // MARK: 入口

    func run() throws {
        let attrs = try? FileManager.default.attributesOfItem(atPath: tsFile.path)
        let total = (attrs?[.size] as? Int64) ?? 0
        guard total > 0 else { throw RemuxError.failed("分片文件为空") }
        guard let reader = try? FileHandle(forReadingFrom: tsFile) else {
            throw RemuxError.failed("读不出分片文件")
        }
        try? FileManager.default.removeItem(at: output)
        if let problem = Self.alignmentProblem(tsFile, total: total) {
            throw RemuxError.failed(problem)
        }
        preScan()
        guard videoFormat != nil else {
            throw RemuxError.failed("解不出版本格式（SPS/PPS 缺失）")
        }
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        self.writer = writer
        try ensureInputs()

        var carry = Data()
        var read: Int64 = 0
        while true {
            let chunk = reader.readData(ofLength: 4 * 1024 * 1024)
            if chunk.isEmpty { break }
            read += Int64(chunk.count)
            var buffer = carry
            buffer.append(chunk)
            var index = 0
            while index + 188 <= buffer.count {
                if buffer[index] != 0x47 { index += 1; continue }
                let pid = Int(buffer[index + 1] & 0x1F) << 8 | Int(buffer[index + 2])
                let pusi = (buffer[index + 1] & 0x40) != 0
                let afc = (buffer[index + 3] >> 4) & 0x03
                var start = index + 4
                if afc == 3 { start += 1 + Int(buffer[index + 4]) }
                if (afc == 1 || afc == 3), start < index + 188 {
                    try process(pid: pid, pusi: pusi, payload: Array(buffer[start..<(index + 188)]))
                }
                index += 188
            }
            carry = Data(buffer[index...])
            progress?(min(0.9, Double(read) / Double(max(total, 1)) * 0.9))
        }
        try? reader.close()

        for (pid, state) in pes {
            if pid == videoPID { try flushVideo(state) }
            if pid == audioPID { try flushAudio(state) }
        }

        guard started, videoSampleCount > 0 else {
            throw RemuxError.failed(hintForFailure())
        }
        videoInput?.markAsFinished()
        audioInput?.markAsFinished()
        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting { semaphore.signal() }
        semaphore.wait()
        guard writer.status == .completed else {
            throw RemuxError.failed(writer.error?.localizedDescription ?? "写 MP4 失败")
        }
        progress?(1)
    }

    /// 检查整段文件在 188 字节步长上是否对齐（抽样三段）。
    private static func alignmentProblem(_ file: URL, total: Int64) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return "读不出分片文件" }
        defer { try? handle.close() }
        let window = 188 * 400
        let spots: [Int64] = [0, max(0, total / 2), max(0, total - Int64(window))]
        for spot in spots {
            try? handle.seek(toOffset: UInt64(spot))
            let data = handle.readData(ofLength: window)
            guard data.count >= 188 * 20 else { continue }
            let bytes = [UInt8](data)
            var hits = 0
            var checked = 0
            var index = 0
            while index + 188 <= bytes.count {
                checked += 1
                if bytes[index] == 0x47 { hits += 1 }
                index += 188
            }
            if checked > 0, Double(hits) / Double(checked) < 0.9 {
                return "TS 未对齐（偏移 \(spot) 处同步率 \(hits)/\(checked)），分片可能被截断"
            }
        }
        return nil
    }

    private func stats() -> String {
        "视频PID=\(videoPID) PES=\(videoPESCount) AU=\(auCount) NAL=\(nalCount) SPS=\(sps.count) PPS=\(pps.count) 已写帧=\(videoSampleCount) 输入=\(videoInput != nil) 格式码=\(formatStatus) 建样失败=\(sampleFail)"
    }

    private func hintForFailure() -> String {
        let detail = stats()
        switch videoType {
        case 0x02, 0x01: return "这条流是 MPEG-2 视频，本机解不了（\(detail)）"
        case 0x1B: return "H.264 没解出完整帧（\(detail)）"
        case 0x24: return "H.265 没解出完整帧（\(detail)）"
        default:
            return (videoPID < 0 ? "TS 里找不到视频轨" : "视频流解不出来") + "（\(detail)）"
        }
    }

    // MARK: 输入准备

    private func ensureInputs() throws {
        guard let writer else { return }
        if videoInput == nil, writer.status == .unknown, let format = videoFormat {
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                videoInput = input
            } else {
                formatStatus = -777
            }
        }
        if audioInput == nil, writer.status == .unknown, let format = audioFormat {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format)
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }
    }

    private func beginIfNeeded() throws {
        guard started == false, let writer else { return }
        guard writer.startWriting() else {
            throw RemuxError.failed(writer.error?.localizedDescription ?? "启动写文件失败")
        }
        writer.startSession(atSourceTime: .zero)
        started = true
    }

    private func waitReady(_ input: AVAssetWriterInput) throws {
        var count = 0
        while input.isReadyForMoreMediaData == false {
            if writer?.status == .failed {
                throw RemuxError.failed(writer?.error?.localizedDescription ?? "写文件失败")
            }
            usleep(2000)
            count += 1
            if count > 20000 { throw RemuxError.failed("写入超时") }
        }
    }

    // MARK: PSI

    private func process(pid: Int, pusi: Bool, payload: [UInt8]) throws {
        if pid == 0, pusi { parsePAT(payload); return }
        if pid == pmtPID, pusi { try parsePMT(payload); return }
        guard pid == videoPID || pid == audioPID else { return }

        if pusi {
            if let old = pes[pid] {
                if pid == videoPID { try flushVideo(old) } else { try flushAudio(old) }
            }
            var state = PESState()
            var body = payload
            if payload.count > 9, payload[0] == 0, payload[1] == 0, payload[2] == 1 {
                let flags = payload[7]
                let headerLength = Int(payload[8])
                if flags & 0x80 != 0, payload.count >= 14 {
                    let value = Int64(payload[9]) << 32 | Int64(payload[10]) << 24 | Int64(payload[11]) << 16 | Int64(payload[12]) << 8 | Int64(payload[13])
                    state.pts = ((value >> 33) & 0x07) << 30 | ((value >> 17) & 0x7FFF) << 15 | ((value >> 1) & 0x7FFF)
                    state.dts = state.pts
                    if flags & 0x40 != 0, payload.count >= 19 {
                        let value2 = Int64(payload[14]) << 32 | Int64(payload[15]) << 24 | Int64(payload[16]) << 16 | Int64(payload[17]) << 8 | Int64(payload[18])
                        state.dts = ((value2 >> 33) & 0x07) << 30 | ((value2 >> 17) & 0x7FFF) << 15 | ((value2 >> 1) & 0x7FFF)
                    }
                }
                let start = min(9 + headerLength, payload.count)
                body = Array(payload[start...])
            }
            state.data = Data(body)
            pes[pid] = state
        } else if var state = pes[pid] {
            state.data.append(contentsOf: payload)
            pes[pid] = state
        }
    }

    private func parsePAT(_ payload: [UInt8]) {
        guard payload.count > 8 else { return }
        let q = 1 + Int(payload[0])
        guard q + 8 < payload.count, payload[q] == 0x00 else { return }
        let sectionLength = Int(payload[q + 1] & 0x0F) << 8 | Int(payload[q + 2])
        var r = q + 8
        let end = min(payload.count, q + 3 + sectionLength - 4)
        while r + 4 <= end {
            let program = Int(payload[r]) << 8 | Int(payload[r + 1])
            let pid = Int(payload[r + 2] & 0x1F) << 8 | Int(payload[r + 3])
            if program != 0 { pmtPID = pid; return }
            r += 4
        }
    }

    private func parsePMT(_ payload: [UInt8]) throws {
        guard payload.count > 12 else { return }
        let q = 1 + Int(payload[0])
        guard q + 12 < payload.count, payload[q] == 0x02 else { return }
        let sectionLength = Int(payload[q + 1] & 0x0F) << 8 | Int(payload[q + 2])
        let programInfoLength = Int(payload[q + 10] & 0x0F) << 8 | Int(payload[q + 11])
        var r = q + 12 + programInfoLength
        let end = min(payload.count, q + 3 + sectionLength - 4)
        while r + 5 <= end {
            let streamType = payload[r]
            let pid = Int(payload[r + 1] & 0x1F) << 8 | Int(payload[r + 2])
            let esLength = Int(payload[r + 3] & 0x0F) << 8 | Int(payload[r + 4])
            if streamType == 0x1B || streamType == 0x24 || streamType == 0x02 || streamType == 0x01 {
                if videoPID < 0 { videoPID = pid; videoType = streamType }
            } else if streamType == 0x0F || streamType == 0x11 || streamType == 0x03 || streamType == 0x04 {
                if audioPID < 0 { audioPID = pid }
            }
            r += 5 + esLength
        }
        try ensureInputs()
    }

    // MARK: 视频

    private func flushVideo(_ state: PESState) throws {
        guard state.data.isEmpty == false, videoType != 0 else { return }
        videoPESCount += 1
        let bytes = [UInt8](state.data)
        let isHEVC = (videoType == 0x24)
        let units = Self.splitAccessUnits(bytes, isHEVC: isHEVC)
        guard units.isEmpty == false else { return }

        var pts = state.pts ?? 0
        var dts = state.dts ?? pts
        if dts < lastVideoDTS { dts = lastVideoDTS }
        if pts < dts { pts = dts }
        lastVideoDTS = dts

        auCount += units.count
        for (index, nals) in units.enumerated() {
            nalCount += nals.count
            for nal in nals {
                guard nal.isEmpty == false else { continue }
                let type: Int = isHEVC ? Int((nal[0] >> 1) & 0x3F) : Int(nal[0] & 0x1F)
                if isHEVC {
                    if type == 32 { vps = [nal] }
                    if type == 33 { sps = [nal] }
                    if type == 34 { pps = [nal] }
                } else {
                    if type == 7 { sps = [nal] }
                    if type == 8 { pps = [nal] }
                }
            }
            if videoFormat == nil {
                videoFormat = makeVideoFormat(isHEVC: isHEVC)
            }
            guard let format = videoFormat else { continue }
            let avcc = Self.toAVCC(nals)
            try appendVideo(avcc, pts: pts + Int64(index), dts: dts + Int64(index), format: format)
        }
    }

    private func appendVideo(_ bytes: [UInt8], pts: Int64, dts: Int64, format: CMFormatDescription) throws {
        guard let writer else { return }
        if videoInput == nil {
            try ensureInputs()
        }
        guard let input = videoInput else { return }
        try beginIfNeeded()
        let base = baseTime ?? dts
        if baseTime == nil { baseTime = base }
        var showTime = max(0, pts - base)
        var decodeTime = max(0, dts - base)
        if showTime <= lastPTS { showTime = lastPTS + 1 }
        if decodeTime > showTime { decodeTime = showTime }
        lastPTS = showTime
        try waitReady(input)
        guard let sample = Self.makeVideoSample(bytes, format: format, pts: showTime, dts: decodeTime) else {
            sampleFail += 1
            return
        }
        if input.append(sample) {
            videoSampleCount += 1
        } else {
            throw RemuxError.failed(writer.error?.localizedDescription ?? "视频帧写入失败")
        }
    }

    private func makeVideoFormat(isHEVC: Bool) -> CMFormatDescription? {
        let sets: [[UInt8]]
        if isHEVC {
            guard sps.isEmpty == false, pps.isEmpty == false else { return nil }
            sets = vps + sps + pps
        } else {
            guard sps.isEmpty == false, pps.isEmpty == false else { return nil }
            sets = sps + pps
        }
        var storage: [UnsafeMutablePointer<UInt8>] = []
        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        for set in sets where set.isEmpty == false {
            let memory = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            memory.initialize(from: set, count: set.count)
            storage.append(memory)
            pointers.append(UnsafePointer(memory))
            sizes.append(set.count)
        }
        // 不释放：格式描述可能引用这块内存，生命周期跟随本对象
        parameterStorage.append(contentsOf: storage)
        var format: CMFormatDescription?
        let status: OSStatus
        if isHEVC {
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault,
                                                                        parameterSetCount: pointers.count,
                                                                        parameterSetPointers: pointers,
                                                                        parameterSetSizes: sizes,
                                                                        nalUnitHeaderLength: 4,
                                                                        extensions: nil,
                                                                        formatDescriptionOut: &format)
        } else {
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                                                                        parameterSetCount: pointers.count,
                                                                        parameterSetPointers: pointers,
                                                                        parameterSetSizes: sizes,
                                                                        nalUnitHeaderLength: 4,
                                                                        formatDescriptionOut: &format)
        }
        formatStatus = status
        return status == noErr ? format : nil
    }

    // MARK: 音频

    private func flushAudio(_ state: PESState) throws {
        guard state.data.isEmpty == false else { return }
        if audioInput == nil { try ensureInputs() }
        guard audioInput != nil else { return }
        let bytes = [UInt8](state.data)
        let rates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        var offset = 0
        while offset + 7 <= bytes.count {
            guard bytes[offset] == 0xFF, (bytes[offset + 1] & 0xF6) == 0xF0 else { offset += 1; continue }
            let hasCRC = (bytes[offset + 1] & 0x01) == 0
            let profile = Int((bytes[offset + 2] >> 6) & 0x03)
            let freqIndex = Int((bytes[offset + 2] >> 2) & 0x0F)
            let channels = Int((bytes[offset + 2] & 0x01) << 2 | (bytes[offset + 3] >> 6) & 0x03)
            let frameLength = Int(bytes[offset + 3] & 0x03) << 11 | Int(bytes[offset + 4]) << 3 | Int((bytes[offset + 5] >> 5) & 0x07)
            guard frameLength > 7, offset + frameLength <= bytes.count else { break }
            let sampleRate = freqIndex < rates.count ? rates[freqIndex] : 44100
            let headerSize = hasCRC ? 7 : 9
            if audioFormat == nil, channels > 0, freqIndex < rates.count {
                audioFormat = Self.makeAudioFormat(objectType: profile + 1, freqIndex: freqIndex, channels: channels, sampleRate: sampleRate)
            }
            if let format = audioFormat {
                try beginIfNeeded()
                let frame = Data(bytes[(offset + headerSize)..<(offset + frameLength)])
                try appendAudio(frame, format: format, sampleRate: sampleRate)
            }
            offset += frameLength
        }
    }

    private func appendAudio(_ data: Data, format: CMFormatDescription, sampleRate: Double) throws {
        guard let input = audioInput else { return }
        try beginIfNeeded()
        try waitReady(input)
        let timescale = CMTimeScale(sampleRate.rounded())
        let pts = CMTime(value: audioFrames, timescale: timescale)
        audioFrames += 1024
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1024, timescale: timescale),
                                        presentationTimeStamp: pts,
                                        decodeTimeStamp: .invalid)
        guard let block = Self.makeBlockBuffer(data) else { return }
        var sample: CMSampleBuffer?
        let size = data.count
        let status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault,
                                               dataBuffer: block,
                                               formatDescription: format,
                                               sampleCount: 1,
                                               sampleTimingEntryCount: 1,
                                               sampleTimingArray: &timing,
                                               sampleSizeEntryCount: 1,
                                               sampleSizeArray: [size],
                                               sampleBufferOut: &sample)
        guard status == noErr, let sample else { return }
        if input.append(sample) == false {
            throw RemuxError.failed(writer?.error?.localizedDescription ?? "音频帧写入失败")
        }
    }

    // MARK: 工具

    private static func splitNALUnits(_ bytes: [UInt8]) -> [[UInt8]] {
        var starts: [Int] = []
        var index = 0
        while index + 3 < bytes.count {
            if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
                starts.append(index + 3)
                index += 3
            } else {
                index += 1
            }
        }
        var result: [[UInt8]] = []
        for (position, start) in starts.enumerated() {
            var end = position + 1 < starts.count ? starts[position + 1] - 3 : bytes.count
            while end > start, bytes[end - 1] == 0 { end -= 1 }
            if end > start { result.append(Array(bytes[start..<end])) }
        }
        return result
    }

    private static func splitAccessUnits(_ bytes: [UInt8], isHEVC: Bool) -> [[[UInt8]]] {
        let nals = splitNALUnits(bytes)
        guard nals.isEmpty == false else { return [] }
        var units: [[[UInt8]]] = []
        var current: [[UInt8]] = []
        for nal in nals {
            let type: Int = isHEVC ? Int((nal[0] >> 1) & 0x3F) : Int(nal[0] & 0x1F)
            let isAUD = isHEVC ? (type == 35) : (type == 9)
            if isAUD, current.isEmpty == false {
                units.append(current)
                current = []
            }
            current.append(nal)
        }
        if current.isEmpty == false { units.append(current) }
        return units
    }

    private static func toAVCC(_ nals: [[UInt8]]) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(1024)
        for nal in nals where nal.isEmpty == false {
            let length = UInt32(nal.count)
            output.append(UInt8((length >> 24) & 0xFF))
            output.append(UInt8((length >> 16) & 0xFF))
            output.append(UInt8((length >> 8) & 0xFF))
            output.append(UInt8(length & 0xFF))
            output.append(contentsOf: nal)
        }
        return output
    }

    private static func makeBlockBuffer(_ data: Data) -> CMBlockBuffer? {
        var block: CMBlockBuffer?
        let created = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                                                         memoryBlock: nil,
                                                         blockLength: data.count,
                                                         blockAllocator: kCFAllocatorDefault,
                                                         customBlockSource: nil,
                                                         offsetToData: 0,
                                                         dataLength: data.count,
                                                         flags: 0,
                                                         blockBufferOut: &block)
        guard created == kCMBlockBufferNoErr, let block else { return nil }
        let copied = data.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return OSStatus(-1) }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        return block
    }

    private static func makeVideoSample(_ bytes: [UInt8], format: CMFormatDescription, pts: Int64, dts: Int64) -> CMSampleBuffer? {
        let data = Data(bytes)
        guard let block = makeBlockBuffer(data) else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 90_000),
                                        presentationTimeStamp: CMTime(value: pts, timescale: 90_000),
                                        decodeTimeStamp: CMTime(value: dts, timescale: 90_000))
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault,
                                               dataBuffer: block,
                                               formatDescription: format,
                                               sampleCount: 1,
                                               sampleTimingEntryCount: 1,
                                               sampleTimingArray: &timing,
                                               sampleSizeEntryCount: 1,
                                               sampleSizeArray: [data.count],
                                               sampleBufferOut: &sample)
        guard status == noErr else { return nil }
        return sample
    }

    private static func makeAudioFormat(objectType: Int, freqIndex: Int, channels: Int, sampleRate: Double) -> CMFormatDescription? {
        var description = AudioStreamBasicDescription(mSampleRate: sampleRate,
                                                      mFormatID: kAudioFormatMPEG4AAC,
                                                      mFormatFlags: 0,
                                                      mBytesPerPacket: 0,
                                                      mFramesPerPacket: 1024,
                                                      mBytesPerFrame: 0,
                                                      mChannelsPerFrame: UInt32(channels),
                                                      mBitsPerChannel: 0,
                                                      mReserved: 0)
        var cookie: [UInt8] = [UInt8((objectType << 3) | (freqIndex >> 1)),
                               UInt8(((freqIndex & 0x01) << 7) | ((channels & 0x0F) << 3))]
        var format: CMFormatDescription?
        let status = cookie.withUnsafeMutableBufferPointer { pointer -> OSStatus in
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                           asbd: &description,
                                           layoutSize: 0,
                                           layout: nil,
                                           magicCookieSize: pointer.count,
                                           magicCookie: pointer.baseAddress,
                                           extensions: nil,
                                           formatDescriptionOut: &format)
        }
        return status == noErr ? format : nil
    }
}
