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

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = 16
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 3600
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    /// 分段专用会话（不占单连接那套 delegate，连接数与超时单独放宽）
    private lazy var partSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = 16
        cfg.timeoutIntervalForRequest = 45
        cfg.timeoutIntervalForResource = 3600
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()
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
        let (tmp, response) = try await partSession.download(for: request("bytes=0-0"))
        try? FileManager.default.removeItem(at: tmp)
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
        let maxPart: Int64 = 32 * 1024 * 1024
        var count = Int(min(connections, 16))
        if size / Int64(count) > maxPart {
            count = Int(min(16, (size + maxPart - 1) / maxPart))
        }
        count = max(1, count)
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
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        defer { poller.cancel() }

        let srcURL = url
        let ref = referer
        let session = self.partSession
        let sockets = count

        // 每段独立重试；某段最终失败只标记该段，其它段照常跑完，最后整体降级单连接
        let results: [Result<URL, Error>] = await withTaskGroup(of: (Int, Result<URL, Error>).self) { group -> [Result<URL, Error>] in
            for part in parts {
                group.addTask {
                    do {
                        let file = try await ParallelFileDownloader.fetchPart(
                            part: part, session: session, url: srcURL, referer: ref, dir: dir)
                        return (part.index, .success(file))
                    } catch {
                        return (part.index, .failure(error))
                    }
                }
            }
            var collected: [(Int, Result<URL, Error>)] = []
            for await item in group { collected.append(item) }
            return collected.sorted { $0.0 < $1.0 }.map { $0.1 }
        }

        if let failure = results.first(where: { if case .failure = $0 { return true }; return false }) {
            if case .failure(let error) = failure { throw error }
        }
        let files: [URL] = results.compactMap { try? $0.get() }
        guard files.count == parts.count else {
            throw NSError(domain: "SniffDown", code: -7,
                          userInfo: [NSLocalizedDescriptionKey: "分段数不符 \(files.count)/\(parts.count)"])
        }
        _ = sockets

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

    private static func fetchPart(part: (index: Int, start: Int64, end: Int64, length: Int64),
                                  session: URLSession, url: URL, referer: String?, dir: URL) async throws -> URL {
        let target = dir.appendingPathComponent(String(format: "part-%03d", part.index))
        var lastError: Error = NSError(domain: "SniffDown", code: -8,
                                       userInfo: [NSLocalizedDescriptionKey: "分段未知错误"])
        for attempt in 1...4 {
            if Task.isCancelled { throw CancellationError() }
            do {
                var req = URLRequest(url: url)
                req.timeoutInterval = 45
                req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
                if let referer { req.setValue(referer, forHTTPHeaderField: "Referer") }
                req.setValue("bytes=\(part.start)-\(part.end)", forHTTPHeaderField: "Range")
                let (tmp, response) = try await session.download(for: req)
                guard let http = response as? HTTPURLResponse else {
                    throw NSError(domain: "SniffDown", code: -2,
                                  userInfo: [NSLocalizedDescriptionKey: "分段无响应"])
                }
                guard http.statusCode == 206 else {
                    try? FileManager.default.removeItem(at: tmp)
                    throw NSError(domain: "SniffDown", code: http.statusCode,
                                  userInfo: [NSLocalizedDescriptionKey: "分段返回 \(http.statusCode)"])
                }
                if let cr = http.value(forHTTPHeaderField: "Content-Range"),
                   let startText = cr.split(separator: "-").first.flatMap({ Int64($0.trimmingCharacters(in: .whitespaces)) }),
                   startText != part.start {
                    try? FileManager.default.removeItem(at: tmp)
                    throw NSError(domain: "SniffDown", code: -9,
                                  userInfo: [NSLocalizedDescriptionKey: "分段起点错位 \(startText)"])
                }
                let actual = Int64((try? tmp.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                guard actual == part.length else {
                    try? FileManager.default.removeItem(at: tmp)
                    throw NSError(domain: "SniffDown", code: -3,
                                  userInfo: [NSLocalizedDescriptionKey: "分段长度不符 \(actual)/\(part.length)"])
                }
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.moveItem(at: tmp, to: target)
                return target
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 700_000_000)
            }
        }
        throw lastError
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
