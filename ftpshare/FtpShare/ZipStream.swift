import Foundation

/// 只做「打包」不做压缩的流式 zip 写入器：
/// 逐个文件读盘 → 输出本地头 → 输出数据 → 记中央目录；结束时输出中央目录与 EOCD。
/// 支持 zip64（> 4 GB 或总分片数超限），全程不生成临时文件。
final class ZipStreamWriter {
    private let emit: (Data) throws -> Void
    private var offset: Int64 = 0
    private var central = Data()
    private var entries = 0
    private var useZip64 = false

    private static let crcTable: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) == 1 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            table[i] = c
        }
        return table
    }()

    init(emit: @escaping (Data) throws -> Void) {
        self.emit = emit
    }

    private static func crc32(_ data: Data, seed: UInt32 = 0) -> UInt32 {
        var crc = seed ^ 0xFFFFFFFF
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for byte in raw {
                crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFFFFFF
    }

    private static func dosTime(_ date: Date) -> (UInt16, UInt16) {
        let cal = Calendar(identifier: .gregorian)
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, min(2107, c.year ?? 2000))
        let time = UInt16((c.hour ?? 0) << 11 | (c.minute ?? 0) << 5 | (c.second ?? 0) / 2)
        let day = UInt16((year - 1980) << 9 | (c.month ?? 1) << 5 | (c.day ?? 1))
        return (time, day)
    }

    private func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        try emit(data)
        offset += Int64(data.count)
    }

    private func append(_ value: UInt16) -> Data {
        var v = value.littleEndian
        return Data(bytes: &v, count: 2)
    }

    private func append(_ value: UInt32) -> Data {
        var v = value.littleEndian
        return Data(bytes: &v, count: 4)
    }

    private func append(_ value: UInt64) -> Data {
        var v = value.littleEndian
        return Data(bytes: &v, count: 8)
    }

    /// 添加一个文件（name 为 zip 内的相对路径，用 / 分隔）
    func addFile(name: String, url: URL) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? Int64) ?? 0
        let date = (attrs[.modificationDate] as? Date) ?? Date()
        let (time, day) = Self.dosTime(date)
        let nameData = Data(name.utf8)

        // 第一遍：算 CRC
        var crc: UInt32 = 0
        if let fh = try? FileHandle(forReadingFrom: url) {
            defer { try? fh.close() }
            while true {
                let chunk = fh.readData(ofLength: 1024 * 1024)
                if chunk.isEmpty { break }
                crc = Self.crc32(chunk, seed: crc)
            }
        }

        let big = size >= 0xFFFFFFFE
        if big { useZip64 = true }

        let localOffset = offset
        var header = Data()
        header.append(contentsOf: [0x50, 0x4B, 0x03, 0x04])
        header.append(big ? append(UInt16(45)) : append(UInt16(20)))
        header.append(append(UInt16(0x0808)))           // 数据描述符 + UTF-8 名称
        header.append(append(UInt16(0)))                // 存储，不压缩
        header.append(append(time))
        header.append(append(day))
        header.append(append(crc))
        header.append(big ? append(UInt32(0xFFFFFFFF)) : append(UInt32(truncatingIfNeeded: size)))
        header.append(big ? append(UInt32(0xFFFFFFFF)) : append(UInt32(truncatingIfNeeded: size)))
        header.append(append(UInt16(nameData.count)))
        if big {
            header.append(append(UInt16(20)))            // zip64 扩展字段
            header.append(append(UInt16(0x0001)))
            header.append(append(UInt64(size)))
            header.append(append(UInt64(size)))
        } else {
            header.append(append(UInt16(0)))
        }
        header.append(nameData)
        try write(header)

        // 第二遍：写数据
        if let fh = try? FileHandle(forReadingFrom: url) {
            defer { try? fh.close() }
            while true {
                let chunk = fh.readData(ofLength: 1024 * 1024)
                if chunk.isEmpty { break }
                try write(chunk)
            }
        }

        // 中央目录记录
        var record = Data()
        record.append(contentsOf: [0x50, 0x4B, 0x01, 0x02])
        record.append(append(UInt16(45)))               // made by (unix, 4.5)
        record.append(append(big ? UInt16(45) : UInt16(20)))
        record.append(append(UInt16(0x0808)))
        record.append(append(UInt16(0)))
        record.append(append(time))
        record.append(append(day))
        record.append(append(crc))
        record.append(big ? append(UInt32(0xFFFFFFFF)) : append(UInt32(truncatingIfNeeded: size)))
        record.append(big ? append(UInt32(0xFFFFFFFF)) : append(UInt32(truncatingIfNeeded: size)))
        record.append(append(UInt16(nameData.count)))
        if big {
            record.append(append(UInt16(20)))
            record.append(append(UInt16(0x0001)))
            record.append(append(UInt64(size)))
            record.append(append(UInt64(size)))
        } else {
            record.append(append(UInt16(0)))
        }
        record.append(append(UInt16(0)))                // 注释长度
        record.append(append(UInt16(0)))                // 磁盘号
        record.append(append(UInt16(0)))                // 内部属性
        record.append(append(UInt32(0)))                // 外部属性
        record.append(big ? append(UInt32(0xFFFFFFFF)) : append(UInt32(truncatingIfNeeded: localOffset)))
        record.append(nameData)
        central.append(record)
        entries += 1
    }

    func finish() throws {
        let centralOffset = offset
        try write(central)
        let centralSize = Int64(central.count)

        let needZip64 = useZip64 || offset > 0xFFFFFFFE || Int64(entries) > 0xFFFF
        if needZip64 {
            var z = Data()
            z.append(contentsOf: [0x50, 0x4B, 0x06, 0x06])
            z.append(append(UInt64(44)))
            z.append(append(UInt16(45)))
            z.append(append(UInt16(45)))
            z.append(append(UInt32(0)))
            z.append(append(UInt32(0)))
            z.append(append(UInt64(UInt64(entries))))
            z.append(append(UInt64(UInt64(entries))))
            z.append(append(UInt64(UInt64(centralSize))))
            z.append(append(UInt64(UInt64(centralOffset))))
            try write(z)
        }

        var eocd = Data()
        eocd.append(contentsOf: [0x50, 0x4B, 0x05, 0x06])
        eocd.append(append(UInt16(0)))
        eocd.append(append(UInt16(0)))
        eocd.append(append(needZip64 ? UInt16(0xFFFF) : UInt16(entries)))
        eocd.append(append(needZip64 ? UInt16(0xFFFF) : UInt16(entries)))
        eocd.append(append(needZip64 ? UInt32(0xFFFFFFFF) : UInt32(truncatingIfNeeded: centralSize)))
        eocd.append(append(needZip64 ? UInt32(0xFFFFFFFF) : UInt32(truncatingIfNeeded: centralOffset)))
        eocd.append(append(UInt16(0)))
        try write(eocd)
    }
}
