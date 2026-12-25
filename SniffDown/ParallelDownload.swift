import Foundation

/// 多线程（多连接 Range 分段）下载，带完整性校验与自动降级。
/// 关键防护：
/// 1. 先用 Range 0-0 探测服务器是否真的支持断点分段；
/// 2. 每个分段都校验返回码必须是 206，且落盘字节数必须与请求区间一致；
/// 3. 拼接后校验总字节数必须等于探测到的总长度；
/// 4. 任何一项不满足，整条链路自动退回单连接下载，绝不产出半截/错位的文件。
final class ParallelFileDownloader: NSObject, URLSessionDownloadDelegate {
    private let url: URL
    private let connections: Int
    private let referer: String?

    var progressHandler: ((Double, Int64) -> Void)?
    var completion: ((Result<URL, Error>) -> Void)?

    private lazy var session: URLSession = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    private var singleExpected: Int64 = 0
    private var singleReceived: Int64 = 0
    private var singleFile: URL?
    private var singleDone = false
    private var singleContinuation: CheckedContinuation<URL, Error>?

    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    init(url: URL, connections: Int, referer: String? = nil) {
        self.url = url
        self.connections = max(1, connections)
        self.referer = referer
        super.init()
    }

    func cancel() {
        session.invalidateAndCancel()
        singleDone = true
        singleContinuation?.resume(throwing: CancellationError())
        singleContinuation = nil
    }

    func start() {
        Task { [weak self] in
            guard let self else { return }
            do {
                let (rangeOK, size) = try await self.probe()
                if rangeOK, size >= 4 * 1024 * 1024, self.connections > 1 {
                    if let result = try? await self.rangeDownload(size: size) {
                        self.progressHandler?(1, result.1)
                        self.completion?(.success(result.0))
                        return
                    }
                }
                let file = try await self.singleDownload()
                self.completion?(.success(file))
            } catch {
                self.completion?(.failure(error))
            }
        }
    }

    // MARK: 请求

    private func request(_ range: String? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.timeoutInterval = 60
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let referer { req.setValue(referer, forHTTPHeaderField: "Referer") }
        if let range { req.setValue(range, forHTTPHeaderField: "Range") }
        return req
    }

    private func probe() async throws -> (Bool, Int64) {
        // 用流式请求只拿响应头：即使服务器忽略 Range 返回整包，也不会把整个文件读进内存
        let (bytes, response) = try await URLSession.shared.bytes(for: request("bytes=0-0"))
        _ = bytes
        guard let http = response as? HTTPURLResponse else { return (false, 0) }
        var total: Int64 = 0
        if let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
           let last = contentRange.split(separator: "/").last,
           let value = Int64(last) {
            total = value
        }
        if total == 0, let length = http.value(forHTTPHeaderField: "Content-Length"), let value = Int64(length) {
            total = value
        }
        let acceptsRange = http.statusCode == 206 ||
            (http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased().contains("bytes") ?? false)
        return (acceptsRange, total)
    }

    // MARK: 分段并发

    private func rangeDownload(size: Int64) async throws -> (URL, Int64) {
        let count = Int(min(connections, 16))
        let chunk = size / Int64(count)
        guard chunk > 0 else { throw NSError(domain: "SniffDown", code: -1,
                                             userInfo: [NSLocalizedDescriptionKey: "文件太小"]) }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("parts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var parts: [(index: Int, start: Int64, end: Int64, length: Int64)] = []
        for index in 0..<count {
            let start = Int64(index) * chunk
            let end = index == count - 1 ? size - 1 : start + chunk - 1
            parts.append((index, start, end, end - start + 1))
        }

        let poller = Task { [weak self] in
            guard let self else { return }
            var last: Int64 = 0
            while Task.isCancelled == false {
                var sum: Int64 = 0
                if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
                    for file in files {
                        sum += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    }
                }
                if sum > last {
                    last = sum
                    let value = size > 0 ? Double(sum) / Double(size) : 0
                    self.progressHandler?(min(value, 0.99), sum)
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        defer { poller.cancel() }

        let srcURL = url
        let ref = referer
        let files: [URL] = try await withThrowingTaskGroup(of: (Int, URL).self) { group -> [URL] in
            for part in parts {
                group.addTask {
                    var req = URLRequest(url: srcURL)
                    req.timeoutInterval = 120
                    req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
                    if let ref { req.setValue(ref, forHTTPHeaderField: "Referer") }
                    req.setValue("bytes=\(part.start)-\(part.end)", forHTTPHeaderField: "Range")
                    let (tmp, response) = try await URLSession.shared.download(for: req)
                    guard let http = response as? HTTPURLResponse else {
                        throw NSError(domain: "SniffDown", code: -2,
                                      userInfo: [NSLocalizedDescriptionKey: "分段无响应"])
                    }
                    guard http.statusCode == 206 else {
                        throw NSError(domain: "SniffDown", code: http.statusCode,
                                      userInfo: [NSLocalizedDescriptionKey: "分段返回 \(http.statusCode)"])
                    }
                    let actual = Int64((try? tmp.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    guard actual == part.length else {
                        throw NSError(domain: "SniffDown", code: -3,
                                      userInfo: [NSLocalizedDescriptionKey: "分段长度不符 \(actual)/\(part.length)"])
                    }
                    let target = dir.appendingPathComponent(String(format: "part-%03d", part.index))
                    try? FileManager.default.removeItem(at: target)
                    try FileManager.default.moveItem(at: tmp, to: target)
                    return (part.index, target)
                }
            }
            var collected: [(Int, URL)] = []
            for try await item in group { collected.append(item) }
            return collected.sorted { $0.0 < $1.0 }.map { $0.1 }
        }

        let ext = url.pathExtension.isEmpty ? "mp4" : url.pathExtension
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("multi-\(UUID().uuidString)")
            .appendingPathExtension(ext)
        FileManager.default.createFile(atPath: output.path, contents: nil)
        do {
            let handle = try FileHandle(forWritingTo: output)
            var written: Int64 = 0
            for file in files {
                let input = try FileHandle(forReadingFrom: file)
                while true {
                    let data = input.readData(ofLength: 4 * 1024 * 1024)
                    if data.isEmpty { break }
                    try handle.write(contentsOf: data)
                    written += Int64(data.count)
                }
                try? input.close()
            }
            try handle.close()
            guard written == size else {
                try? FileManager.default.removeItem(at: output)
                throw NSError(domain: "SniffDown", code: -4,
                              userInfo: [NSLocalizedDescriptionKey: "拼接长度不符 \(written)/\(size)"])
            }
            return (output, written)
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    // MARK: 单连接（带真实进度）

    private func singleDownload() async throws -> URL {
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("single-\(UUID().uuidString)")
            .appendingPathExtension(url.pathExtension.isEmpty ? "mp4" : url.pathExtension)
        singleFile = target
        singleReceived = 0
        singleExpected = 0
        singleDone = false
        try? FileManager.default.removeItem(at: target)

        return try await withCheckedThrowingContinuation { continuation in
            singleContinuation = continuation
            var req = request()
            req.timeoutInterval = 120
            let task = session.downloadTask(with: req)
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 { singleExpected = totalBytesExpectedToWrite }
        singleReceived = totalBytesWritten
        let value = singleExpected > 0 ? Double(totalBytesWritten) / Double(singleExpected) : 0
        progressHandler?(min(value, 0.99), totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard singleDone == false else { return }
        singleDone = true
        guard let target = singleFile else {
            singleContinuation?.resume(throwing: NSError(domain: "SniffDown", code: -5,
                                                          userInfo: [NSLocalizedDescriptionKey: "无目标文件"]))
            singleContinuation = nil
            return
        }
        do {
            if let http = downloadTask.response as? HTTPURLResponse, http.statusCode >= 400 {
                throw NSError(domain: "SniffDown", code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "服务器返回 \(http.statusCode)"])
            }
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: location, to: target)
            let size = Int64((try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            guard size > 0 else {
                throw NSError(domain: "SniffDown", code: -6,
                              userInfo: [NSLocalizedDescriptionKey: "下载到的文件为空"])
            }
            progressHandler?(1, size)
            singleContinuation?.resume(returning: target)
            singleContinuation = nil
        } catch {
            singleContinuation?.resume(throwing: error)
            singleContinuation = nil
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, singleDone == false else { return }
        singleDone = true
        singleContinuation?.resume(throwing: error)
        singleContinuation = nil
    }
}
