import Foundation
import Network

/// 极简 HTTP 文件服务：浏览器可浏览目录、下载（支持 Range）、PUT 上传
final class WebShareServer {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "web.share", qos: .userInitiated)
    private var root: URL
    private var password: String?
    private let base64Auth: String?

    var onState: ((Bool, String?) -> Void)?
    var onRequest: ((String) -> Void)?

    init(root: URL, port: UInt16, password: String?) {
        self.root = root
        self.password = (password?.isEmpty ?? true) ? nil : password
        if let p = self.password {
            base64Auth = "Basic " + Data("admin:\(p)".utf8).base64EncodedString()
        } else {
            base64Auth = nil
        }
    }

    func start(port: UInt16) throws {
        stop()
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port) ?? 8080)
        listener.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                DispatchQueue.main.async { self.onState?(true, nil) }
            case .failed(let err):
                DispatchQueue.main.async { self.onState?(false, err.localizedDescription) }
                self.stop()
            default:
                break
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
        DispatchQueue.main.async { [weak self] in self?.onState?(false, nil) }
    }

    var isRunning: Bool { listener != nil }

    // MARK: 连接处理

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        readHead(conn, buffer: Data())
    }

    private func readHead(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { [weak self] data, _, complete, err in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data, !data.isEmpty { buf.append(data) }
            if let range = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[buf.startIndex..<range.lowerBound], as: UTF8.self)
                let rest = Data(buf[range.upperBound...])
                self.route(conn, head: head, initialBody: rest)
                return
            }
            if buf.count > 64 * 1024 || err != nil || complete {
                conn.cancel()
                return
            }
            self.readHead(conn, buffer: buf)
        }
    }

    private func route(_ conn: NWConnection, head: String, initialBody: Data) {
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { conn.cancel(); return }
        let parts = first.split(separator: " ")
        guard parts.count >= 3 else { conn.cancel(); return }
        let method = String(parts[0])
        var target = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                let key = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        if let expected = base64Auth {
            let given = headers["authorization"] ?? ""
            if given != expected {
                let body = Data("需要密码".utf8)
                send(conn, status: "401 Unauthorized",
                     extra: ["WWW-Authenticate": "Basic realm=\"FTP传输\""],
                     body: body, type: "text/plain; charset=utf-8")
                return
            }
        }

        if let q = target.firstIndex(of: "?") {
            target = String(target[..<q])
        }
        target = target.removingPercentEncoding ?? target
        onRequest?("\(method) \(target)")

        if method == "GET" || method == "HEAD" {
            if target == "/" || target == "" {
                sendListing(conn, rel: "")
            } else if target.hasPrefix("/f/") {
                let rel = String(target.dropFirst(3))
                sendFile(conn, rel: rel, headers: headers, headOnly: method == "HEAD")
            } else if target == "/favicon.ico" {
                conn.cancel()
            } else {
                sendListing(conn, rel: String(target.dropFirst()))
            }
            return
        }

        if method == "PUT" {
            // /put?name=xxx&dir=yyy
            let query = String(parts[1].split(separator: "?").dropFirst().joined())
            var name = ""
            var dir = ""
            for pair in query.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard kv.count == 2 else { continue }
                let value = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                if kv[0] == "name" { name = value }
                if kv[0] == "dir" { dir = value }
            }
            guard !name.isEmpty else {
                send(conn, status: "400 Bad Request", extra: [:], body: Data("缺少文件名".utf8))
                return
            }
            let length = Int64(headers["content-length"] ?? "0") ?? 0
            let targetDir = dir.isEmpty ? root : root.appendingPathComponent(dir)
            try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            let dest = targetDir.appendingPathComponent(name)
            FileManager.default.createFile(atPath: dest.path, contents: nil)
            guard let fh = try? FileHandle(forWritingTo: dest) else {
                send(conn, status: "500 Internal Server Error", extra: [:], body: Data("无法写入".utf8))
                return
            }
            if !initialBody.isEmpty { try? fh.write(contentsOf: initialBody) }
            receiveBody(conn, handle: fh, remaining: length - Int64(initialBody.count), dest: dest)
            return
        }

        send(conn, status: "405 Method Not Allowed", extra: [:], body: Data("不支持的方法".utf8))
    }

    private func receiveBody(_ conn: NWConnection, handle: FileHandle, remaining: Int64, dest: URL) {
        if remaining <= 0 {
            try? handle.close()
            send(conn, status: "200 OK", extra: [:], body: Data("上传完成".utf8))
            return
        }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, complete, err in
            guard let self else { return }
            var left = remaining
            if let data, !data.isEmpty {
                try? handle.write(contentsOf: data)
                left -= Int64(data.count)
            }
            if left <= 0 {
                try? handle.close()
                self.send(conn, status: "200 OK", extra: [:], body: Data("上传完成".utf8))
                return
            }
            if err != nil || complete {
                try? handle.close()
                conn.cancel()
                return
            }
            self.receiveBody(conn, handle: handle, remaining: left, dest: dest)
        }
    }

    // MARK: 响应

    private func send(_ conn: NWConnection, status: String, extra: [String: String],
                      body: Data, type: String = "text/plain; charset=utf-8") {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: \(type)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n"
        for (k, v) in extra { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        conn.send(content: payload, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private func safeURL(_ rel: String) -> URL? {
        let clean = rel.split(separator: "/").filter { $0 != ".." && $0 != "." }.joined(separator: "/")
        let url = clean.isEmpty ? root : root.appendingPathComponent(clean)
        let rootPath = root.standardizedFileURL.path
        let target = url.standardizedFileURL.path
        guard target == rootPath || target.hasPrefix(rootPath + "/") else { return nil }
        return url
    }

    private func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private func href(_ rel: String) -> String {
        rel.split(separator: "/").map { seg in
            String(seg).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(seg)
        }.joined(separator: "/")
    }

    private func sendListing(_ conn: NWConnection, rel: String) {
        guard let dir = safeURL(rel) else {
            send(conn, status: "403 Forbidden", extra: [:], body: Data("路径非法".utf8))
            return
        }
        let items = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])) ?? []
        let sorted = items.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let db = (try? b.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if da != db { return da }
            return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
        }

        var rows = ""
        if !rel.isEmpty {
            let parent = rel.split(separator: "/").dropLast().joined(separator: "/")
            rows += "<tr><td><a href=\"/\(href(parent))\">⬆️ 上一级</a></td><td></td><td></td></tr>"
        }
        for url in sorted {
            let name = url.lastPathComponent
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            let f = DateFormatter()
            f.dateFormat = "MM-dd HH:mm"
            let child = rel.isEmpty ? name : rel + "/" + name
            let link = isDir ? "/\(href(child))" : "/f/\(href(child))"
            let sizeText = isDir ? "—" : ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            rows += """
            <tr><td><a href="\(link)">\(isDir ? "📁" : "📄") \(escape(name))</a></td>\
            <td class="s">\(sizeText)</td><td class="s">\(f.string(from: date))</td></tr>
            """
        }

        let html = """
        <!doctype html><html lang="zh"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>FTP传输 · /\(escape(rel))</title>
        <style>
        body{margin:0;font:15px -apple-system,system-ui,"PingFang SC";background:#0f1115;color:#e5e7eb}
        header{padding:16px 18px;border-bottom:1px solid #23262d;display:flex;align-items:center;gap:10px}
        h1{font-size:16px;margin:0;font-weight:600;color:#f3f4f6}
        .path{color:#8b93a1;font-size:12px;margin-top:4px;word-break:break-all}
        table{width:100%;border-collapse:collapse}
        td{padding:11px 18px;border-bottom:1px solid #1c1f25}
        td.s{color:#8b93a1;font-size:12px;text-align:right;white-space:nowrap;width:1%}
        a{color:#7ab8ff;text-decoration:none} a:hover{text-decoration:underline}
        .up{display:inline-block;margin:14px 18px 4px;padding:8px 14px;border:1px solid #2a2f38;border-radius:9px;color:#cbd5e1}
        #drop{margin:16px 18px 30px;padding:18px;border:1px dashed #333a45;border-radius:12px;color:#8b93a1;font-size:13px}
        input[type=file]{color:#cbd5e1}
        .bar{margin-left:auto;font-size:12px;color:#8b93a1}
        </style></head><body>
        <header><div><h1>FTP传输 · 文件分享</h1><div class="path">/\(escape(rel))</div></div>
        <div class="bar">只读浏览 · 可上传</div></header>
        <table>\(rows)</table>
        <div id="drop">
        <div style="margin-bottom:8px">上传到当前目录</div>
        <input id="file" type="file" multiple>
        <div id="msg" style="margin-top:8px"></div>
        </div>
        <script>
        const dir = "\(rel.replacingOccurrences(of: "\"", with: ""))";
        document.getElementById('file').addEventListener('change', async (e) => {
          const msg = document.getElementById('msg');
          for (const f of e.target.files) {
            msg.textContent = '上传中：' + f.name;
            const url = '/put?dir=' + encodeURIComponent(dir) + '&name=' + encodeURIComponent(f.name);
            const r = await fetch(url, {method:'PUT', body:f});
            msg.textContent = (r.ok ? '✅ ' : '❌ ') + f.name;
          }
          location.reload();
        });
        </script></body></html>
        """
        send(conn, status: "200 OK", extra: [:], body: Data(html.utf8), type: "text/html; charset=utf-8")
    }

    private func sendFile(_ conn: NWConnection, rel: String, headers: [String: String], headOnly: Bool) {
        guard let url = safeURL(rel), let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular else {
            send(conn, status: "404 Not Found", extra: [:], body: Data("文件不存在".utf8))
            return
        }
        let total = (attrs[.size] as? Int64) ?? 0
        let mime = Self.mimeType(for: url.pathExtension)
        var start: Int64 = 0
        var end: Int64 = total - 1
        var partial = false
        if let range = headers["range"], range.hasPrefix("bytes=") {
            let spec = range.dropFirst(6).split(separator: "-", maxSplits: 1)
            if let s = Int64(spec.first ?? ""), !spec.first!.isEmpty { start = s }
            if spec.count == 2, let e = Int64(spec[1]) { end = min(e, total - 1) }
            partial = true
        }
        guard start < total else {
            send(conn, status: "416 Range Not Satisfiable", extra: ["Content-Range": "bytes */\(total)"], body: Data())
            return
        }
        let length = end - start + 1

        var head = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        head += "Content-Type: \(mime)\r\n"
        head += "Content-Length: \(length)\r\n"
        head += "Accept-Ranges: bytes\r\n"
        if partial { head += "Content-Range: bytes \(start)-\(end)/\(total)\r\n" }
        head += "Content-Disposition: inline; filename*=UTF-8''\(url.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "file")\r\n"
        head += "Connection: close\r\n\r\n"

        guard let fh = try? FileHandle(forReadingFrom: url) else {
            send(conn, status: "500 Internal Server Error", extra: [:], body: Data())
            return
        }
        try? fh.seek(toOffset: UInt64(start))
        conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in
            if headOnly {
                try? fh.close()
                conn.cancel()
                return
            }
            var left = length
            func chunk() {
                if left <= 0 || Task.isCancelled {
                    try? fh.close()
                    conn.cancel()
                    return
                }
                let want = Int(min(left, 512 * 1024))
                let data = fh.readData(ofLength: want)
                if data.isEmpty {
                    try? fh.close()
                    conn.cancel()
                    return
                }
                left -= Int64(data.count)
                conn.send(content: data, completion: .contentProcessed { err in
                    if err != nil {
                        try? fh.close()
                        conn.cancel()
                        return
                    }
                    chunk()
                })
            }
            chunk()
        })
    }

    static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "css": return "text/css"
        case "js": return "text/javascript"
        case "json": return "application/json"
        case "txt", "md", "log": return "text/plain; charset=utf-8"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "wav": return "audio/wav"
        case "pdf": return "application/pdf"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }
}

enum LocalNetwork {
    /// 取当前 Wi-Fi / 有线 的 IPv4 地址
    static func addresses() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }
        var ptr = first
        while true {
            let flags = Int32(ptr.pointee.ifa_flags)
            if let addr = ptr.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
               (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    if ip != "127.0.0.1" { result.append(ip) }
                }
            }
            guard let next = ptr.pointee.ifa_next else { break }
            ptr = next
        }
        return result
    }
}
