import Foundation

/// 直接读 TS 分片头部，判断是不是标准 188 字节 TS、里面装的是什么编码。
enum TSInspector {
    private static let streamTypes: [UInt8: String] = [
        0x01: "MPEG1", 0x02: "MPEG2", 0x03: "MP3", 0x04: "MP3", 0x0F: "AAC", 0x11: "AAC-LATM",
        0x1B: "H.264", 0x24: "H.265", 0x27: "H.266", 0x51: "AV1?", 0x81: "AC-3", 0x87: "E-AC3"
    ]

    static func describe(_ file: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return "读不出分片" }
        let head = handle.readData(ofLength: 600 * 1024)
        try? handle.close()
        guard head.count > 1880 else { return "分片太小" }
        let bytes = [UInt8](head)

        // 找对齐
        var stride = 188
        var base = 0
        var best = 0
        for candidate in [188, 192, 204] {
            for offset in 0..<min(candidate, bytes.count) {
                var hits = 0
                var i = offset
                var checked = 0
                while i < bytes.count && checked < 40 {
                    if bytes[i] == 0x47 { hits += 1 }
                    checked += 1
                    i += candidate
                }
                if hits > best { best = hits; stride = candidate; base = offset }
            }
        }
        guard best >= 32 else { return "字节不是 TS 同步结构（0x47 命中 \(best)/40）" }
        let syncRate = best * 100 / 40

        func pidAndPayload(_ offset: Int) -> (Int, [UInt8], Bool) {
            let p = offset
            guard p + 188 <= bytes.count, bytes[p] == 0x47 else { return (0, [], false) }
            let pid = (Int(bytes[p + 1] & 0x1F) << 8) | Int(bytes[p + 2])
            let pusi = (bytes[p + 1] & 0x40) != 0
            let afc = (bytes[p + 3] >> 4) & 0x03
            var payloadStart = p + 4
            if afc == 3 { payloadStart += 1 + Int(bytes[p + 4]) }
            guard afc == 1 || afc == 3, payloadStart < p + 188 else { return (pid, [], pusi) }
            return (pid, Array(bytes[payloadStart..<(p + 188)]), pusi)
        }

        // PAT -> PMT PID
        var pmtPID = -1
        var index = base
        while index + 188 <= bytes.count {
            let (pid, payload, pusi) = pidAndPayload(index)
            if pid == 0 && pusi && payload.count > 8 {
                var q = 1 + Int(payload[0])   // pointer_field
                if q + 8 < payload.count, payload[q] == 0x00 {
                    let sectionLength = (Int(payload[q + 1] & 0x0F) << 8) | Int(payload[q + 2])
                    var r = q + 8
                    let end = min(payload.count, q + 3 + sectionLength - 4)
                    while r + 4 <= end {
                        let program = (Int(payload[r]) << 8) | Int(payload[r + 1])
                        let pmt = (Int(payload[r + 2] & 0x1F) << 8) | Int(payload[r + 3])
                        if program != 0 { pmtPID = pmt; break }
                        r += 4
                    }
                }
                if pmtPID >= 0 { break }
            }
            index += 188
        }

        var codecs: [String] = []
        if pmtPID >= 0 {
            index = base
            while index + 188 <= bytes.count {
                let (pid, payload, pusi) = pidAndPayload(index)
                if pid == pmtPID && pusi && payload.count > 12 {
                    let q = 1 + Int(payload[0])
                    guard q + 12 < payload.count, payload[q] == 0x02 else { index += 188; continue }
                    let sectionLength = (Int(payload[q + 1] & 0x0F) << 8) | Int(payload[q + 2])
                    let end = min(payload.count, q + 3 + sectionLength - 4)
                    let programInfoLength = (Int(payload[q + 10] & 0x0F) << 8) | Int(payload[q + 11])
                    var r = q + 12 + programInfoLength
                    while r + 5 <= end {
                        let streamType = payload[r]
                        let esLength = (Int(payload[r + 3] & 0x0F) << 8) | Int(payload[r + 4])
                        codecs.append(streamTypes[streamType] ?? String(format: "0x%02X", streamType))
                        r += 5 + esLength
                    }
                    break
                }
                index += 188
            }
        }

        // 找 H.264/H.265 起始码
        var hasSPS = false
        var i = 0
        while i + 4 < min(bytes.count, 400 * 1024) {
            if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1, (bytes[i + 3] & 0x1F) == 7 {
                hasSPS = true
                break
            }
            i += 1
        }

        var text = "同步率\(syncRate)% · 包长\(stride)"
        text += " · 编码:" + (codecs.isEmpty ? "PMT未找到" : codecs.joined(separator: "+"))
        text += hasSPS ? " · 有SPS" : " · 无SPS"
        return text + (base > 0 ? " · 偏移\(base)" : "")
    }
}
