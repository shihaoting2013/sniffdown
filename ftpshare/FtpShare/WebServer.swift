import Foundation
import Network

/// 网页文件服务：目录浏览 / 下载（Range）/ 多选打包 zip（流式、zip64）/ 上传 / 增删改名 / 只读
final class WebShareServer {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "web.share", qos: .userInitiated, attributes: .concurrent)
    private let root: URL
    private let password: String?
    private let readonly: Bool
    private let base64Auth: String?
    private let throttle: Throttle

    var onState: ((Bool, String?) -> Void)?
    var onRequest: ((String) -> Void)?

    init(root: URL, port: UInt16, password: String?, readonly: Bool, rateKBps: Int = 0) {
        self.root = root
        self.throttle = Throttle(rateKBps: rateKBps)
        self.password = (password?.isEmpty ?? true) ? nil : password
        self.readonly = readonly
        if let p = self.password {
            base64Auth = "Basic " + Data("admin:\(p)".utf8).base64EncodedString()
        } else {
            base64Auth = nil
        }
    }

    var isRunning: Bool { listener != nil }

    func start(port: UInt16) throws {
        stop()
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port) ?? 2122)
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

    // MARK: 请求解析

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
        guard parts.count >= 2 else { conn.cancel(); return }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                let key = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        if let expected = base64Auth, (headers["authorization"] ?? "") != expected {
            send(conn, status: "401 Unauthorized",
                 extra: ["WWW-Authenticate": "Basic realm=\"FTP传输\""],
                 body: Data("需要密码".utf8))
            return
        }

        var path = rawTarget
        var query = ""
        if let q = rawTarget.firstIndex(of: "?") {
            path = String(rawTarget[..<q])
            query = String(rawTarget[rawTarget.index(after: q)...])
        }
        path = path.removingPercentEncoding ?? path

        var params: [String: String] = [:]
        var multi: [String: [String]] = [:]
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let key = String(kv[0])
            let value = String(kv[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[1])
            params[key] = value
            multi[key, default: []].append(value)
        }
        let rel = (params["p"] ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        onRequest?("\(method) \(path)\(rel.isEmpty ? "" : " /" + rel)")

        switch (method, path) {
        case ("GET", "/"), ("HEAD", "/"), ("GET", ""):
            sendListing(conn, rel: rel, headOnly: method == "HEAD")
            return
        case ("GET", "/favicon.ico"):
            conn.cancel()
            return
        case ("GET", "/zip"):
            sendZip(conn, rel: rel, names: multi["f"] ?? [])
            return
        case ("POST", "/mkdir"):
            guard allowWrite(conn) else { return }
            guard let name = params["name"], !name.isEmpty, let dir = safeURL(rel) else {
                send(conn, status: "400 Bad Request", extra: [:], body: Data("参数错误".utf8)); return
            }
            do {
                try FileManager.default.createDirectory(at: dir.appendingPathComponent(name),
                                                        withIntermediateDirectories: false)
                sendJSON(conn, ["ok": true])
            } catch {
                sendJSON(conn, ["ok": false, "error": error.localizedDescription])
            }
            return
        case ("POST", "/rename"):
            guard allowWrite(conn) else { return }
            guard let from = params["from"], let to = params["to"], !to.isEmpty, let dir = safeURL(rel) else {
                send(conn, status: "400 Bad Request", extra: [:], body: Data("参数错误".utf8)); return
            }
            do {
                try FileManager.default.moveItem(at: dir.appendingPathComponent(from),
                                                to: dir.appendingPathComponent(to))
                sendJSON(conn, ["ok": true])
            } catch {
                sendJSON(conn, ["ok": false, "error": "重命名失败"])
            }
            return
        case ("POST", "/del"):
            guard allowWrite(conn) else { return }
            guard let dir = safeURL(rel), let names = multi["name"], !names.isEmpty else {
                send(conn, status: "400 Bad Request", extra: [:], body: Data("参数错误".utf8)); return
            }
            var failed: [String] = []
            for name in names {
                let target = dir.appendingPathComponent(name)
                do { try FileManager.default.removeItem(at: target) } catch { failed.append(name) }
            }
            sendJSON(conn, ["ok": failed.isEmpty, "failed": failed.joined(separator: ",")])
            return
        case ("PUT", "/put"):
            guard allowWrite(conn) else { return }
            guard let name = params["name"], !name.isEmpty, let dir = safeURL(rel) else {
                send(conn, status: "400 Bad Request", extra: [:], body: Data("参数错误".utf8)); return
            }
            let length = Int64(headers["content-length"] ?? "0") ?? 0
            let dest = dir.appendingPathComponent(name)
            FileManager.default.createFile(atPath: dest.path, contents: nil)
            guard let fh = try? FileHandle(forWritingTo: dest) else {
                send(conn, status: "500 Internal Server Error", extra: [:], body: Data("无法写入".utf8)); return
            }
            if !initialBody.isEmpty { try? fh.write(contentsOf: initialBody) }
            receiveBody(conn, handle: fh, remaining: length - Int64(initialBody.count))
            return
        default:
            if path.hasPrefix("/f/") {
                let fileRel = String(path.dropFirst(3)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                sendFile(conn, rel: fileRel, headers: headers, headOnly: method == "HEAD")
                return
            }
            if method == "GET" {
                let childRel = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                sendListing(conn, rel: childRel, headOnly: false)
                return
            }
            send(conn, status: "404 Not Found", extra: [:], body: Data("未找到".utf8))
        }
    }

    private func allowWrite(_ conn: NWConnection) -> Bool {
        if readonly {
            send(conn, status: "403 Forbidden", extra: [:], body: Data("只读模式，禁止修改".utf8))
            return false
        }
        return true
    }

    private func receiveBody(_ conn: NWConnection, handle: FileHandle, remaining: Int64) {
        if remaining <= 0 {
            try? handle.close()
            sendJSON(conn, ["ok": true])
            return
        }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, complete, err in
            guard let self else { return }
            var left = remaining
            if let data, !data.isEmpty {
                try? handle.write(contentsOf: data)
                left -= Int64(data.count)
                self.throttle.sleepSync(data.count)
            }
            if left <= 0 {
                try? handle.close()
                self.sendJSON(conn, ["ok": true])
                return
            }
            if err != nil || complete {
                try? handle.close()
                conn.cancel()
                return
            }
            self.receiveBody(conn, handle: handle, remaining: left)
        }
    }

    // MARK: 响应

    private func send(_ conn: NWConnection, status: String, extra: [String: String],
                      body: Data, type: String = "text/plain; charset=utf-8") {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: \(type)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n"
        for (k, v) in extra { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func sendJSON(_ conn: NWConnection, _ obj: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        send(conn, status: "200 OK", extra: [:], body: data, type: "application/json; charset=utf-8")
    }

    private func safeURL(_ rel: String) -> URL? {
        var comps: [String] = []
        for part in rel.split(separator: "/") {
            let seg = String(part)
            if seg == "." || seg.isEmpty { continue }
            if seg == ".." { return nil }
            comps.append(seg)
        }
        let url = comps.isEmpty ? root : root.appendingPathComponent(comps.joined(separator: "/"))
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
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
    }

    private func pathEnc(_ s: String) -> String {
        s.split(separator: "/").map { seg in
            String(seg).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(seg)
        }.joined(separator: "/")
    }

    private static func icon(for name: String, isDir: Bool) -> String {
        if isDir { return "📁" }
        switch (name as NSString).pathExtension.lowercased() {
        case "mp4", "mov", "mkv", "avi", "m4v", "ts": return "🎬"
        case "jpg", "jpeg", "png", "gif", "heic", "webp": return "🖼️"
        case "mp3", "flac", "wav", "aac", "m4a": return "🎵"
        case "zip", "rar", "7z", "tar", "gz": return "🗜️"
        case "pdf": return "📕"
        case "txt", "md", "log", "json", "swift", "c", "h", "py": return "📄"
        default: return "📦"
        }
    }

    // MARK: 列表页

    private func sendListing(_ conn: NWConnection, rel: String, headOnly: Bool) {
        guard let dir = safeURL(rel) else {
            send(conn, status: "403 Forbidden", extra: [:], body: Data("路径非法".utf8))
            return
        }
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir)
        if !isDir.boolValue {
            send(conn, status: "404 Not Found", extra: [:], body: Data("目录不存在".utf8))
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

        // 面包屑
        var crumbs = "<a href=\"/\">根目录</a>"
        if !rel.isEmpty {
            var acc = ""
            for seg in rel.split(separator: "/") {
                acc += (acc.isEmpty ? "" : "/") + String(seg)
                crumbs += " <span class=\"sep\">/</span> <a href=\"/?p=\(enc(acc))\">\(escape(String(seg)))</a>"
            }
        }

        var rows = ""
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm"
        for url in sorted {
            let name = url.lastPathComponent
            let itemIsDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            let child = rel.isEmpty ? name : rel + "/" + name
            let link = itemIsDir ? "/?p=\(enc(child))" : "/f/\(pathEnc(child))"
            let sizeText = itemIsDir ? "—" : ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            rows += """
            <tr>
              <td class="cb"><input type="checkbox" class="pick" value="\(escape(name))"></td>
              <td><a href="\(link)">\(Self.icon(for: name, isDir: itemIsDir)) \(escape(name))</a></td>
              <td class="s">\(sizeText)</td><td class="s">\(df.string(from: date))</td>
              <td class="s">\(itemIsDir ? "文件夹" : (name as NSString).pathExtension.uppercased())</td>
            </tr>
            """
        }
        if rows.isEmpty {
            rows = "<tr><td colspan=\"5\" class=\"empty\">这个文件夹是空的</td></tr>"
        }

        let writeUI = readonly ? "" : """
        <div class="tools">
          <button onclick="mkdir()">＋ 新建文件夹</button>
          <button onclick="renameSel()">✎ 重命名</button>
          <button class="danger" onclick="delSel()">🗑 删除</button>
        </div>
        """

        let uploadUI = readonly ? "" : """
        <div class="drop" id="drop">
          <div class="label">上传到当前目录（可多选，也可直接把文件拖进来）</div>
          <input id="files" type="file" multiple>
          <div class="queue" id="queue"></div>
        </div>
        """

        let html = """
        <!doctype html><html lang="zh"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>FTP传输 · 网页分享</title>
        <style>
        *{box-sizing:border-box}
        body{margin:0;font:15px -apple-system,system-ui,"PingFang SC";background:#0f1115;color:#e5e7eb}
        header{padding:14px 16px;border-bottom:1px solid #23262d;display:flex;align-items:center;gap:8px;flex-wrap:wrap}
        h1{font-size:15px;margin:0;font-weight:600}
        .crumbs{font-size:12px;color:#8b93a1;margin-top:6px;width:100%;word-break:break-all}
        .crumbs a{color:#7ab8ff;text-decoration:none}
        .sep{color:#4b5563;margin:0 2px}
        table{width:100%;border-collapse:collapse}
        td{padding:10px 12px;border-bottom:1px solid #1c1f25;vertical-align:middle}
        td.cb{width:34px;padding-right:0}
        td.s{color:#8b93a1;font-size:12px;text-align:right;white-space:nowrap;width:1%}
        a{color:#7ab8ff;text-decoration:none}
        a:hover{text-decoration:underline}
        .empty{color:#8b93a1;text-align:center;padding:40px 0}
        .tools{display:flex;gap:8px;padding:12px 16px;border-bottom:1px solid #1c1f25;flex-wrap:wrap}
        button{background:#1b1f26;color:#cbd5e1;border:1px solid #2a2f38;border-radius:9px;padding:8px 13px;font-size:13px}
        button:active{background:#232936}
        button.danger{color:#ff8a8a}
        .drop{margin:14px 16px 40px;padding:16px;border:1px dashed #333a45;border-radius:12px}
        .drop .label{font-size:13px;color:#8b93a1;margin-bottom:10px}
        input[type=file]{color:#cbd5e1;max-width:100%}
        .queue{margin-top:12px;font-size:12px;color:#9aa4b2}
        .qi{margin:6px 0}
        .bar{height:5px;background:#23262d;border-radius:3px;overflow:hidden;margin-top:4px}
        .bar>i{display:block;height:100%;width:0;background:#3b82f6}
        .top{display:flex;align-items:center;gap:10px}
        .zip{margin-left:auto}
        </style></head><body>
        <header>
          <div class="top"><h1>FTP传输 · 网页分享</h1><span class="crumbs">\(crumbs)</span></div>
        </header>
        <div class="tools" style="border-bottom:none;padding-bottom:0">
          <button class="zip" onclick="zipSel()">⬇ 打包下载所选</button>
          <button onclick="location.href='/?p=\(enc(rel))'">↻ 刷新</button>
        </div>
        \(writeUI)
        <table>
          <thead><tr><th class="cb"><input type="checkbox" id="all"></th><th style="text-align:left;font-size:12px;color:#8b93a1;padding:8px 12px">名称</th><th></th><th></th><th></th></tr></thead>
          <tbody>\(rows)</tbody>
        </table>
        \(uploadUI)
        <script>
        const P = "\(rel.replacingOccurrences(of: "\\\"", with: "\\\\\\\""))";
        const RO = \(readonly ? "true" : "false");
        const all = document.getElementById('all');
        if (all) all.addEventListener('change', e => document.querySelectorAll('.pick').forEach(c => c.checked = e.target.checked));
        function picked(){ return [...document.querySelectorAll('.pick:checked')].map(c=>c.value); }
        async function post(url, body){
          const r = await fetch(url, {method:'POST', headers:{'Content-Type':'application/x-www-form-urlencoded'}, body});
          return r.json();
        }
        async function zipSel(){
          const names = picked();
          if (!names.length) { alert('先勾选文件或文件夹'); return; }
          const q = names.map(n => 'f=' + encodeURIComponent(n)).join('&');
          location.href = '/zip?p=' + encodeURIComponent(P) + '&' + q;
        }
        async function mkdir(){
          const name = prompt('新文件夹名称');
          if (!name) return;
          const r = await post('/mkdir?p='+encodeURIComponent(P)+'&name='+encodeURIComponent(name), '');
          if (!r.ok) alert('创建失败');
          location.reload();
        }
        async function renameSel(){
          const names = picked();
          if (names.length !== 1) { alert('一次只能重命名一个'); return; }
          const name = prompt('新名称', names[0]);
          if (!name || name === names[0]) return;
          await post('/rename?p='+encodeURIComponent(P)+'&from='+encodeURIComponent(names[0])+'&to='+encodeURIComponent(name), '');
          location.reload();
        }
        async function delSel(){
          const names = picked();
          if (!names.length) return;
          if (!confirm('确定删除 ' + names.length + ' 项？')) return;
          const body = names.map(n => 'name=' + encodeURIComponent(n)).join('&');
          const r = await post('/del?p='+encodeURIComponent(P), body);
          if (r.failed) alert('部分失败：' + r.failed);
          location.reload();
        }
        const input = document.getElementById('files');
        const queue = document.getElementById('queue');
        if (input) {
          input.addEventListener('change', () => upload([...input.files]));
          const drop = document.getElementById('drop');
          drop.addEventListener('dragover', e => { e.preventDefault(); });
          drop.addEventListener('drop', e => { e.preventDefault(); upload([...e.dataTransfer.files]); });
        }
        function upload(list){
          if (RO || !list.length) return;
          list.reduce((chain, f) => chain.then(() => one(f)), Promise.resolve()).then(() => setTimeout(()=>location.reload(), 400));
        }
        function one(file){
          return new Promise(resolve => {
            const row = document.createElement('div');
            row.className = 'qi';
            row.innerHTML = '<div>⏳ ' + file.name + '</div><div class="bar"><i></i></div>';
            queue.appendChild(row);
            const bar = row.querySelector('i');
            const xhr = new XMLHttpRequest();
            xhr.open('PUT', '/put?p=' + encodeURIComponent(P) + '&name=' + encodeURIComponent(file.name));
            xhr.upload.onprogress = e => { if (e.lengthComputable) bar.style.width = (e.loaded/e.total*100) + '%'; };
            xhr.onload = () => { row.firstChild.textContent = (xhr.status === 200 ? '✅ ' : '❌ ') + file.name; resolve(); };
            xhr.onerror = () => { row.firstChild.textContent = '❌ ' + file.name; resolve(); };
            xhr.send(file);
          });
        }
        </script></body></html>
        """
        send(conn, status: "200 OK", extra: [:], body: headOnly ? Data() : Data(html.utf8),
             type: "text/html; charset=utf-8")
    }

    // MARK: 下载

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
            if let firstValue = spec.first, !firstValue.isEmpty, let s = Int64(firstValue) { start = s }
            if spec.count == 2, let e = Int64(spec[1]) { end = min(e, total - 1) }
            partial = true
        }
        guard start >= 0, start < max(total, 1) else {
            send(conn, status: "416 Range Not Satisfiable", extra: ["Content-Range": "bytes */\(total)"], body: Data())
            return
        }
        let length = max(0, end - start + 1)

        var head = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        head += "Content-Type: \(mime)\r\n"
        head += "Content-Length: \(length)\r\n"
        head += "Accept-Ranges: bytes\r\n"
        if partial { head += "Content-Range: bytes \(start)-\(end)/\(total)\r\n" }
        let encodedName = url.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "file"
        head += "Content-Disposition: inline; filename*=UTF-8''\(encodedName)\r\n"
        head += "Connection: close\r\n\r\n"

        guard let fh = try? FileHandle(forReadingFrom: url) else {
            send(conn, status: "500 Internal Server Error", extra: [:], body: Data())
            return
        }
        if start > 0 { try? fh.seek(toOffset: UInt64(start)) }
        conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in
            if headOnly {
                try? fh.close()
                conn.cancel()
                return
            }
            var left = length
            func chunk() {
                if left <= 0 {
                    try? fh.close()
                    conn.cancel()
                    return
                }
                let data = fh.readData(ofLength: Int(min(left, 512 * 1024)))
                if data.isEmpty {
                    try? fh.close()
                    conn.cancel()
                    return
                }
                left -= Int64(data.count)
                self.throttle.sleepSync(data.count)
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

    // MARK: 打包下载（流式，不落临时文件）

    private func sendZip(_ conn: NWConnection, rel: String, names: [String]) {
        guard !names.isEmpty, let dir = safeURL(rel) else {
            send(conn, status: "400 Bad Request", extra: [:], body: Data("没有选择文件".utf8))
            return
        }
        // 先把文件清单摊平，目录递归
        var files: [(name: String, url: URL)] = []
        func collect(_ url: URL, prefix: String) {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return }
            if isDir.boolValue {
                let children = (try? FileManager.default.contentsOfDirectory(at: url,
                                                                            includingPropertiesForKeys: nil)) ?? []
                for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    collect(child, prefix: prefix + url.lastPathComponent + "/")
                }
            } else {
                files.append((prefix + url.lastPathComponent, url))
            }
        }
        for name in names {
            collect(dir.appendingPathComponent(name), prefix: "")
        }
        guard !files.isEmpty else {
            send(conn, status: "400 Bad Request", extra: [:], body: Data("没有可打包的文件".utf8))
            return
        }

        let zipName = URL(fileURLWithPath: rel).lastPathComponent
        let base = zipName.isEmpty ? "download" : zipName
        var head = "HTTP/1.0 200 OK\r\n"
        head += "Content-Type: application/zip\r\n"
        head += "Content-Disposition: attachment; filename*=UTF-8''\(enc(base + ".zip"))\r\n"
        head += "Connection: close\r\n\r\n"

        do { try Self.sendBlocking(conn, Data(head.utf8)) } catch { conn.cancel(); return }

        let limiter = throttle
        let writer = ZipStreamWriter { data in
            limiter.sleepSync(data.count)
            try Self.sendBlocking(conn, data)
        }
        do {
            for file in files {
                try writer.addFile(name: file.name, url: file.url)
            }
            try writer.finish()
        } catch {
            // 中途出错就断掉连接，浏览器会显示下载失败
        }
        conn.cancel()
    }

    private static func sendBlocking(_ conn: NWConnection, _ data: Data) throws {
        let sem = DispatchSemaphore(value: 0)
        var failure: Error?
        conn.send(content: data, completion: .contentProcessed { err in
            failure = err
            sem.signal()
        })
        if sem.wait(timeout: .now() + 60) == .timedOut {
            throw FileError("发送超时")
        }
        if let failure { throw failure }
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
    /// 取当前 Wi-Fi / 有线 的 IPv4 地址（多条网卡就多行）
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
