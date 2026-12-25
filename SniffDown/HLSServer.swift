import Foundation
import Network
import AVFoundation

/// 本机 HTTP 服务：把下载好的分片以 HLS 形式暴露给系统，交给 AVFoundation 合并成 MP4。
final class LocalHLSServer {
    private var listener: NWListener?
    private var routes: [String: URL] = [:]      // 文件
    private var bodies: [String: Data] = [:]     // 内存内容
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private let queue = DispatchQueue(label: "sniffdown.hls")
    private(set) var port: UInt16 = 0

    func start(files: [String: URL], bodies: [String: Data]) throws -> UInt16 {
        self.routes = files
        self.bodies = bodies
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: .any)
        let semaphore = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { semaphore.signal() }
            if case .failed = state { semaphore.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.start(queue: queue)
        _ = semaphore.wait(timeout: .now() + 5)
        self.listener = listener
        self.port = listener.port?.rawValue ?? 0
        guard port > 0 else { throw M3U8Error.exportFailed("本地服务启动失败") }
        return port
    }

    func stop() {
        listener?.cancel()
        listener = nil
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
    }

    private func handle(_ connection: NWConnection) {
        connections[ObjectIdentifier(connection)] = connection
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.close(connection) }
            if case .cancelled = state { self?.close(connection) }
        }
        connection.start(queue: queue)
        receiveHeader(connection, buffer: Data())
    }

    private func close(_ connection: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        connection.cancel()
    }

    private func receiveHeader(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isDone, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(data: buffer[..<range.lowerBound], encoding: .utf8) ?? ""
                self.respond(head, on: connection)
                return
            }
            if error != nil || isDone || buffer.count > 65536 {
                self.close(connection)
                return
            }
            self.receiveHeader(connection, buffer: buffer)
        }
    }

    private func respond(_ head: String, on connection: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { close(connection); return }
        let parts = requestLine.components(separatedBy: " ")
        guard parts.count >= 2 else { close(connection); return }
        var path = parts[1]
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
        path = path.hasPrefix("/") ? String(path.dropFirst()) : path

        var rangeStart: Int64 = 0
        if let rangeLine = lines.first(where: { $0.lowercased().hasPrefix("range:") }),
           let eq = rangeLine.firstIndex(of: "=") {
            let value = rangeLine[rangeLine.index(after: eq)...].replacingOccurrences(of: "bytes=", with: "")
            if let first = value.split(separator: "-").first, let start = Int64(first) {
                rangeStart = start
            }
        }

        let mime = contentType(for: path)

        if let body = bodies[path] {
            let header = "HTTP/1.1 200 OK\r\nContent-Type: \(mime)\r\nContent-Length: \(body.count)\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n"
            var payload = Data(header.utf8)
            payload.append(body)
            connection.send(content: payload, completion: .contentProcessed { [weak self] _ in self?.close(connection) })
            return
        }

        guard let file = routes[path],
              let handle = try? FileHandle(forReadingFrom: file) else {
            let body = Data("not found".utf8)
            let header = "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { [weak self] _ in self?.close(connection) })
            return
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: file.path)
        let total = (attrs?[.size] as? Int64) ?? 0
        let start = min(rangeStart, total)
        let length = total - start
        let status = rangeStart > 0 ? "206 Partial Content" : "200 OK"
        var header = "HTTP/1.1 \(status)\r\nContent-Type: \(mime)\r\nContent-Length: \(length)\r\nAccept-Ranges: bytes\r\nConnection: close\r\n"
        if rangeStart > 0 {
            header += "Content-Range: bytes \(start)-\(total - 1)/\(total)\r\n"
        }
        header += "\r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in
            try? handle.seek(toOffset: UInt64(start))
            self.stream(handle: handle, length: length, on: connection)
        })
    }

    private func stream(handle: FileHandle, length: Int64, on connection: NWConnection) {
        var remaining = length
        func sendNext() {
            if remaining <= 0 {
                try? handle.close()
                close(connection)
                return
            }
            let chunk = handle.readData(ofLength: Int(min(remaining, 512 * 1024)))
            if chunk.isEmpty {
                try? handle.close()
                close(connection)
                return
            }
            remaining -= Int64(chunk.count)
            connection.send(content: chunk, completion: .contentProcessed { error in
                if error != nil { try? handle.close(); self.close(connection) } else { sendNext() }
            })
        }
        sendNext()
    }

    private func contentType(for path: String) -> String {
        if path.hasSuffix(".m3u8") { return "application/vnd.apple.mpegurl" }
        if path.hasSuffix(".ts") { return "video/mp2t" }
        if path.hasSuffix(".mp4") || path.hasSuffix(".m4s") || path.hasSuffix(".bin") { return "video/mp4" }
        if path.hasSuffix(".m4a") { return "audio/mp4" }
        return "application/octet-stream"
    }
}

// MARK: - HLS 桥接 + 导出 MP4

enum HLSBridge {
    /// 把若干个已下载的分片按顺序包成一个 HLS 列表，再由系统合成 MP4。
    static func export(videoFiles: [URL],
                       durations: [Double],
                       initFile: URL?,
                       isFMP4: Bool = false,
                       to output: URL,
                       progress: ((Double) -> Void)? = nil) async throws {
        guard videoFiles.isEmpty == false else { throw M3U8Error.emptyPlaylist }
        let server = LocalHLSServer()
        var files: [String: URL] = [:]
        var lines: [String] = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-PLAYLIST-TYPE:VOD", "#EXT-X-TARGETDURATION:6"]
        var duration = 0.0

        if initFile != nil {
            files["init.mp4"] = initFile
            lines.append("#EXT-X-MAP:URI=\"init.mp4\"")
        }
        for (index, file) in videoFiles.enumerated() {
            let name = isFMP4 ? String(format: "seg-%05d.mp4", index) : String(format: "seg-%05d.ts", index)
            files[name] = file
            let d = index < durations.count ? durations[index] : 5.0
            duration += d
            lines.append("#EXTINF:\(String(format: "%.3f", d)),")
            lines.append(name)
        }
        lines.append("#EXT-X-ENDLIST")
        let playlist = Data(lines.joined(separator: "\n").utf8)

        let port = try server.start(files: files, bodies: ["index.m3u8": playlist])
        defer { server.stop() }
        guard let url = URL(string: "http://127.0.0.1:\(port)/index.m3u8") else {
            throw M3U8Error.exportFailed("本地地址无效")
        }
        try? FileManager.default.removeItem(at: output)
        try await Exporter.export(assetURL: url, output: output, progress: progress)
    }
}

enum Exporter {
    static func export(assetURL: URL, output: URL, progress: ((Double) -> Void)? = nil) async throws {
        let asset = AVURLAsset(url: assetURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        guard tracks.isEmpty == false else {
            let audios = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
            if audios.isEmpty == false {
                throw M3U8Error.exportFailed("这条链接只有音频，没有视频轨")
            }
            throw M3U8Error.exportFailed("没有可用的视频轨：分片可能不是有效视频（常见原因是缺少 Referer、链接已过期或需要登录）")
        }

        var lastError = "未知错误"
        for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality] {
            guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { continue }
            session.outputURL = output
            session.outputFileType = .mp4
            session.shouldOptimizeForNetworkUse = false
            let duration = (try? await asset.load(.duration)) ?? .zero
            if duration.seconds > 0 {
                session.timeRange = CMTimeRange(start: .zero, duration: duration)
            }

            let monitor = Task {
                while Task.isCancelled == false {
                    progress?(Double(session.progress))
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    session.exportAsynchronously {
                        switch session.status {
                        case .completed: continuation.resume()
                        case .failed, .cancelled:
                            continuation.resume(throwing: M3U8Error.exportFailed(session.error?.localizedDescription ?? "导出结束状态异常"))
                        default:
                            continuation.resume(throwing: M3U8Error.exportFailed("导出未完成"))
                        }
                    }
                }
                monitor.cancel()
                progress?(1)
                let outAttrs = try? FileManager.default.attributesOfItem(atPath: output.path)
                let outSize = (outAttrs?[.size] as? Int64) ?? 0
                if outSize > 1024 {
                    return
                }
                lastError = "输出文件为空"
            } catch {
                monitor.cancel()
                lastError = error.localizedDescription
            }
        }
        throw M3U8Error.exportFailed(lastError)
    }
}
