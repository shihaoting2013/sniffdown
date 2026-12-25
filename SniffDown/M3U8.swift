import Foundation
import CommonCrypto

// MARK: - 解析结果

struct M3U8Variant {
    let url: URL
    let bandwidth: Int
    let height: Int
}

struct M3U8Key {
    let url: URL?
    let iv: Data?
    let method: String   // NONE / AES-128
}

struct M3U8Segment {
    let url: URL
    let duration: Double
}

struct M3U8Playlist {
    var variants: [M3U8Variant] = []
    var segments: [M3U8Segment] = []
    var mapURI: URL?
    var key: M3U8Key?
    var durations: [Double] = []

    var isMaster: Bool { variants.isEmpty == false }
    var totalDuration: Double { durations.reduce(0, +) }
}

enum M3U8Error: LocalizedError {
    case badResponse(Int)
    case emptyPlaylist
    case decryptFailed
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .badResponse(let code): return "服务器返回 \(code)"
        case .emptyPlaylist: return "播放列表里没有分片"
        case .decryptFailed: return "AES-128 解密失败"
        case .exportFailed(let msg): return "合并 MP4 失败：\(msg)"
        }
    }
}

// MARK: - 解析

enum M3U8Parser {
    static func parse(text: String, base: URL) -> M3U8Playlist {
        var playlist = M3U8Playlist()
        var pendingVariant: (bandwidth: Int, height: Int)?
        var pendingDuration: Double = 0
        var currentKey: M3U8Key?
        var sequence = 0

        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.isEmpty == false else { continue }

            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let attrs = attributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
                let bw = Int(attrs["BANDWIDTH"] ?? "") ?? 0
                var height = 0
                if let res = attrs["RESOLUTION"], let h = res.split(separator: "x").last {
                    height = Int(h) ?? 0
                }
                pendingVariant = (bw, height)
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                sequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let attrs = attributes(String(line.dropFirst("#EXT-X-KEY:".count)))
                let method = attrs["METHOD"] ?? "NONE"
                if method == "NONE" || method.isEmpty {
                    currentKey = nil
                } else {
                    let uri = attrs["URI"].flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }
                    var iv: Data?
                    if let ivText = attrs["IV"] {
                        iv = hexData(ivText)
                    }
                    currentKey = M3U8Key(url: uri, iv: iv, method: method)
                }
                playlist.key = currentKey
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let attrs = attributes(String(line.dropFirst("#EXT-X-MAP:".count)))
                if let uri = attrs["URI"] {
                    playlist.mapURI = URL(string: uri, relativeTo: base)?.absoluteURL
                }
            } else if line.hasPrefix("#EXTINF:") {
                let body = String(line.dropFirst("#EXTINF:".count))
                let value = body.split(separator: ",").first.map(String.init) ?? body
                pendingDuration = Double(value) ?? 0
            } else if line.hasPrefix("#") {
                continue
            } else if let url = URL(string: line, relativeTo: base)?.absoluteURL {
                if let variant = pendingVariant {
                    playlist.variants.append(M3U8Variant(url: url, bandwidth: variant.bandwidth, height: variant.height))
                    pendingVariant = nil
                } else {
                    playlist.segments.append(M3U8Segment(url: url, duration: pendingDuration))
                    playlist.durations.append(pendingDuration > 0 ? pendingDuration : 0)
                    if playlist.key?.iv == nil, let key = playlist.key, key.method == "AES-128" {
                        playlist.key = M3U8Key(url: key.url, iv: sequenceData(sequence + playlist.segments.count - 1), method: key.method)
                    }
                    pendingDuration = 0
                }
            }
        }
        return playlist
    }

    static func attributes(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        var key = ""
        var value = ""
        var inQuotes = false
        var expectValue = false
        for ch in text {
            if ch == "\"" {
                inQuotes.toggle()
                continue
            }
            if ch == "=" && inQuotes == false && expectValue == false {
                expectValue = true
                key = key.trimmingCharacters(in: .whitespaces)
                continue
            }
            if ch == "," && inQuotes == false {
                if key.isEmpty == false { result[key] = value }
                key = ""; value = ""; expectValue = false
                continue
            }
            if expectValue { value.append(ch) } else { key.append(ch) }
        }
        if key.isEmpty == false { result[key] = value }
        return result
    }

    static func hexData(_ text: String) -> Data? {
        var hex = text
        if hex.hasPrefix("0x") || hex.hasPrefix("0X") { hex = String(hex.dropFirst(2)) }
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    static func sequenceData(_ value: Int) -> Data {
        var big = UInt64(value).bigEndian
        var data = Data(count: 8)
        withUnsafeBytes(of: &big) { data = Data($0) }
        return Data(repeating: 0, count: 8) + data
    }
}

// MARK: - 下载

final class M3U8Downloader {
    struct Options {
        var connections = 4
        var retries = 3
        var manualKey: Data? = nil
    }

    private let options: Options
    private let referer: String
    private let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.1 Mobile/15E148 Safari/604.1"
    private let session: URLSession

    init(options: Options, referer: String?) {
        self.options = options
        self.referer = referer ?? ""
        let conf = URLSessionConfiguration.default
        conf.timeoutIntervalForRequest = 30
        conf.timeoutIntervalForResource = 60 * 30
        conf.httpMaximumConnectionsPerHost = max(6, options.connections)
        self.session = URLSession(configuration: conf)
    }

    struct Result {
        let file: URL        // .ts 或 fMP4
        let duration: Double
        let isFMP4: Bool
        let segments: [URL]  // fMP4 用：分片本地路径（按顺序）
        let mapFile: URL?
    }

    func run(url: URL,
             resolution: Int,
             progress: @escaping (Double, Int64) -> Void) async throws -> Result {
        var playlist = try await load(url)
        if playlist.isMaster {
            let chosen = pick(from: playlist.variants, resolution: resolution)
            guard let chosen else { throw M3U8Error.emptyPlaylist }
            playlist = try await load(chosen.url)
        }
        guard playlist.segments.isEmpty == false else { throw M3U8Error.emptyPlaylist }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sniff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 加密的播放列表：先取 key
        var keyData = options.manualKey
        var ivData = playlist.key?.iv
        if keyData == nil, let key = playlist.key, key.method == "AES-128", let keyURL = key.url {
            keyData = try await fetch(keyURL)
        }
        if keyData != nil, ivData == nil {
            ivData = Data(repeating: 0, count: 16)
        }

        let mapFile: URL?
        if let mapURI = playlist.mapURI {
            let file = dir.appendingPathComponent("init.mp4")
            let data = try await fetch(mapURI)
            try data.write(to: file)
            mapFile = file
        } else {
            mapFile = nil
        }

        let finalKey = keyData
        let finalIV = ivData
        let total = Int64(playlist.segments.count)
        let counter = Counter()
        var files: [URL] = Array(repeating: URL(fileURLWithPath: "/dev/null"), count: playlist.segments.count)
        var bytesDone: Int64 = 0
        let lock = NSLock()

        try await withThrowingTaskGroup(of: (Int, URL, Int64).self) { group in
            var iterator = playlist.segments.enumerated().makeIterator()
            var inFlight = 0

            func addNext() throws {
                guard let (index, segment) = iterator.next() else { return }
                inFlight += 1
                group.addTask {
                    let data = try await self.downloadSegment(segment.url, key: finalKey, iv: finalIV)
                    let file = dir.appendingPathComponent(String(format: "seg-%05d.bin", index))
                    try data.write(to: file)
                    return (index, file, Int64(data.count))
                }
            }

            for _ in 0..<max(1, options.connections) { try addNext() }

            while let (index, file, size) = try await group.next() {
                files[index] = file
                let done: Double = lock.withLock {
                    bytesDone += size
                    return Double(counter.increment())
                }
                progress(done / Double(total), bytesDone)
                inFlight -= 1
                try addNext()
            }
        }

        if let mapFile {
            return Result(file: mapFile, duration: playlist.totalDuration, isFMP4: true, segments: files, mapFile: mapFile)
        }

        // 传统 TS：顺序拼成一个 .ts
        let output = dir.appendingPathComponent("video.ts")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        for file in files {
            let input = try FileHandle(forReadingFrom: file)
            while true {
                let chunk = input.readData(ofLength: 4 * 1024 * 1024)
                if chunk.isEmpty { break }
                try handle.write(contentsOf: chunk)
            }
            try? input.close()
        }
        return Result(file: output, duration: playlist.totalDuration, isFMP4: false, segments: files, mapFile: nil)
    }

    private final class Counter {
        private var value = 0
        private let lock = NSLock()
        func increment() -> Int {
            lock.lock(); value += 1; let v = value; lock.unlock(); return v
        }
    }

    private func pick(from variants: [M3U8Variant], resolution: Int) -> M3U8Variant? {
        let sorted = variants.sorted { $0.height < $1.height }
        guard sorted.isEmpty == false else { return nil }
        switch resolution {
        case 0: return sorted.first
        case 2: return sorted.last
        default: return sorted[sorted.count / 2]
        }
    }

    private func load(_ url: URL) async throws -> M3U8Playlist {
        let data = try await fetch(url)
        let text = String(data: data, encoding: .utf8) ?? ""
        return M3U8Parser.parse(text: text, base: url)
    }

    private func looksLikeHTML(_ data: Data) -> Bool {
        let head = data.prefix(256)
        guard var text = String(data: head, encoding: .utf8) else { return false }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return text.hasPrefix("<") || text.hasPrefix("<!doctype")
    }

    private func fetch(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue(ua, forHTTPHeaderField: "User-Agent")
        if referer.isEmpty == false { request.setValue(referer, forHTTPHeaderField: "Referer") }
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) == false {
            throw M3U8Error.badResponse(http.statusCode)
        }
        return data
    }

    private func downloadSegment(_ url: URL, key: Data?, iv: Data?) async throws -> Data {
        var lastError: Error?
        for _ in 0...max(0, options.retries) {
            do {
                var data = try await fetch(url)
                if looksLikeHTML(data) {
                    throw M3U8Error.exportFailed("分片返回的是网页内容，通常是缺少 Referer 或需要登录（B 站等站点请从「网页」里嗅探后直接下载）")
                }
                if let key, let iv {
                    data = try AES128.decrypt(data: data, key: key, iv: iv)
                }
                return data
            } catch {
                lastError = error
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        throw lastError ?? M3U8Error.emptyPlaylist
    }
}

// MARK: - AES-128-CBC

enum AES128 {
    static func decrypt(data: Data, key: Data, iv: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128 else { throw M3U8Error.decryptFailed }
        let inputCount = data.count
        let keyCount = key.count
        let outCount = inputCount + kCCBlockSizeAES128
        var out = Data(count: outCount)
        var moved = 0

        let status: CCCryptorStatus = out.withUnsafeMutableBytes { rawOut -> CCCryptorStatus in
            guard let outPtr = rawOut.baseAddress else { return CCCryptorStatus(kCCMemoryFailure) }
            return data.withUnsafeBytes { rawIn -> CCCryptorStatus in
                key.withUnsafeBytes { rawKey -> CCCryptorStatus in
                    iv.withUnsafeBytes { rawIV -> CCCryptorStatus in
                        CCCrypt(CCOperation(kCCDecrypt),
                                CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                rawKey.baseAddress, keyCount,
                                rawIV.baseAddress,
                                rawIn.baseAddress, inputCount,
                                outPtr, outCount,
                                &moved)
                    }
                }
            }
        }
        guard status == CCCryptorStatus(kCCSuccess) else { throw M3U8Error.decryptFailed }
        return out.prefix(moved)
    }
}
