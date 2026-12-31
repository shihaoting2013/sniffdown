import Foundation
import Network

/// 明文 FTP 服务端（PASV/EPSV/PORT/EPRT，UTF-8，只读可拦截）
final class FTPServer {
    let root: URL
    var password: String?
    var readonly: Bool
    var port: UInt16
    let throttle: Throttle

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "ftp.server", qos: .userInitiated, attributes: .concurrent)
    private var sessions: [FTPSession] = []

    var onState: ((Bool, String?) -> Void)?
    var onLog: ((String) -> Void)?

    init(root: URL, port: UInt16, password: String?, readonly: Bool, rateKBps: Int = 0) {
        self.root = root
        self.throttle = Throttle(rateKBps: rateKBps)
        self.port = port
        self.password = (password?.isEmpty ?? true) ? nil : password
        self.readonly = readonly
    }

    var isRunning: Bool { listener != nil }

    func start() throws {
        stop()
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port) ?? 2121)
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            let session = FTPSession(conn: conn, server: self)
            self.sessions.append(session)
            self.queue.async {
                Task { await session.run() }
            }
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
        for session in sessions { session.close() }
        sessions.removeAll()
        listener?.cancel()
        listener = nil
        DispatchQueue.main.async { [weak self] in self?.onState?(false, nil) }
    }

    func log(_ text: String) {
        onLog?(text)
    }

    func remove(_ session: FTPSession) {
        sessions.removeAll { $0 === session }
    }
}

final class FTPSession {
    private let conn: NetConn
    private unowned let server: FTPServer
    private let lock = NSLock()

    private var cwd = "/"
    private var authed = false
    private var rest: Int64 = 0
    private var renameFrom: String?

    private var pasvListener: NWListener?
    private var pendingData: NWConnection?
    private var waiter: CheckedContinuation<NetConn, Error>?
    private var activeTarget: (String, UInt16)?
    private var dataTimeout: Double = 20

    init(conn: NWConnection, server: FTPServer) {
        self.conn = NetConn(incoming: conn)
        self.server = server
    }

    func close() {
        lock.lock()
        let w = waiter
        waiter = nil
        lock.unlock()
        w?.resume(throwing: FileError("连接已关闭"))
        pasvListener?.cancel()
        conn.close()
    }

    // MARK: 主循环

    func run() async {
        do {
            try await conn.start()
        } catch {
            server.remove(self)
            return
        }
        server.log("FTP 新连接")
        try? await conn.send("220 (FTP传输) 服务就绪\r\n")

        while true {
            do {
                let line = try await conn.readLine(timeout: 600)
                if line.isEmpty { continue }
                let quit = await handle(line)
                if quit { break }
            } catch {
                break
            }
        }
        cleanup()
    }

    private func cleanup() {
        lock.lock()
        waiter = nil
        pendingData = nil
        lock.unlock()
        pasvListener?.cancel()
        pasvListener = nil
        conn.close()
        server.remove(self)
    }

    private func reply(_ text: String) async {
        try? await conn.send(text.hasSuffix("\r\n") ? text : text + "\r\n")
    }

    // MARK: 命令

    private func handle(_ line: String) async -> Bool {
        let parts = line.split(separator: " ", maxSplits: 1)
        guard let first = parts.first else { return false }
        let cmd = String(first).uppercased()
        let arg = parts.count > 1 ? String(parts[1]) : ""

        switch cmd {
        case "USER":
            authed = false
            await reply("331 需要密码")
            return false
        case "PASS":
            if server.password == nil || arg == server.password {
                authed = true
                await reply("230 登录成功")
            } else {
                await reply("530 密码错误")
            }
            return false
        case "QUIT":
            await reply("221 再见")
            return true
        case "NOOP":
            await reply("200 OK")
            return false
        case "SYST":
            await reply("215 UNIX Type: L8")
            return false
        case "FEAT":
            await reply("211-Features:\r\n UTF8\r\n SIZE\r\n MDTM\r\n REST STREAM\r\n TVFS\r\n EPSV\r\n PASV\r\n MLST type*;size*;modify*;perm*;\r\n MLSD\r\n211 End")
            return false
        case "OPTS":
            await reply("200 OK")
            return false
        case "AUTH":
            await reply("534 本服务为明文 FTP，不支持 TLS")
            return false
        case "HELP":
            await reply("214 USER PASS PWD CWD CDUP TYPE MODE STRU PASV EPSV PORT EPRT LIST NLST MLSD MLST RETR STOR APPE SIZE MDTM DELE MKD RMD RNFR RNTO STAT ABOR QUIT NOOP SYST FEAT OPTS")
            return false
        case "TYPE":
            await reply("200 Type set to I")
            return false
        case "MODE", "STRU":
            await reply("200 OK")
            return false
        case "ABOR":
            await reply("226 ABOR 完成")
            return false
        case "STAT":
            await reply("211 服务运行中，当前 \(cwd)")
            return false
        case "PWD", "XPWD":
            await reply("257 \"\(cwd)\" is current directory")
            return false
        case "CWD", "XCWD":
            guard authed else { await reply("530 请先登录"); return false }
            guard let target = resolve(arg) else { await reply("550 路径非法"); return false }
            if isDirectory(target.url) {
                cwd = target.virtual
                await reply("250 目录已切换")
            } else {
                await reply("550 目录不存在")
            }
            return false
        case "CDUP", "XCUP":
            guard authed else { await reply("530 请先登录"); return false }
            cwd = parentVirtual(cwd)
            await reply("250 已返回上一级")
            return false
        default:
            break
        }

        guard authed else {
            await reply("530 请先登录")
            return false
        }

        switch cmd {
        case "PASV":
            await enterPassive(extended: false)
            return false
        case "EPSV":
            await enterPassive(extended: true)
            return false
        case "PORT":
            let nums = arg.split(separator: ",").compactMap { UInt16($0) }
            if nums.count == 6 {
                activeTarget = ("\(nums[0]).\(nums[1]).\(nums[2]).\(nums[3])", nums[4] * 256 + nums[5])
                await reply("200 PORT 已接受")
            } else {
                await reply("501 参数错误")
            }
            return false
        case "EPRT":
            let fields = arg.split(separator: "|").map(String.init)
            if fields.count >= 4, let p = UInt16(fields[3]) {
                activeTarget = (fields[2], p)
                await reply("200 EPRT 已接受")
            } else {
                await reply("501 参数错误")
            }
            return false
        case "LIST", "NLST", "MLSD":
            await doList(cmd, arg)
            return false
        case "MLST":
            await doMlst(arg)
            return false
        case "RETR":
            await doRetr(arg)
            return false
        case "STOR", "APPE":
            await doStor(arg, append: cmd == "APPE")
            return false
        case "REST":
            rest = Int64(arg) ?? 0
            await reply("350 续传位置 \(rest)")
            return false
        case "SIZE":
            guard let t = resolve(arg), let size = fileSize(t.url) else { await reply("550 无法获取大小"); return false }
            await reply("213 \(size)")
            return false
        case "MDTM":
            guard let t = resolve(arg), let date = modDate(t.url) else { await reply("550 无法获取时间"); return false }
            let f = DateFormatter()
            f.dateFormat = "yyyyMMddHHmmss"
            f.timeZone = TimeZone(secondsFromGMT: 0)
            await reply("213 \(f.string(from: date))")
            return false
        case "DELE":
            guard !server.readonly else { await reply("550 只读模式，禁止删除"); return false }
            guard let t = resolve(arg), FileManager.default.fileExists(atPath: t.url.path) else {
                await reply("550 文件不存在"); return false
            }
            do {
                try FileManager.default.removeItem(at: t.url)
                await reply("250 已删除")
            } catch {
                await reply("550 删除失败")
            }
            return false
        case "MKD", "XMKD":
            guard !server.readonly else { await reply("550 只读模式，禁止新建"); return false }
            guard let t = resolve(arg) else { await reply("550 路径非法"); return false }
            do {
                try FileManager.default.createDirectory(at: t.url, withIntermediateDirectories: false)
                await reply("257 \"\(t.virtual)\" 已创建")
            } catch {
                await reply("550 创建失败")
            }
            return false
        case "RMD", "XRMD":
            guard !server.readonly else { await reply("550 只读模式，禁止删除"); return false }
            guard let t = resolve(arg) else { await reply("550 路径非法"); return false }
            do {
                try FileManager.default.removeItem(at: t.url)
                await reply("250 已删除目录")
            } catch {
                await reply("550 删除失败（可能非空）")
            }
            return false
        case "RNFR":
            guard !server.readonly else { await reply("550 只读模式，禁止改名"); return false }
            guard let t = resolve(arg) else { await reply("550 路径非法"); return false }
            renameFrom = t.url.path
            await reply("350 请给出新名称")
            return false
        case "RNTO":
            guard !server.readonly else { await reply("550 只读模式，禁止改名"); return false }
            guard let from = renameFrom, let t = resolve(arg) else {
                await reply("503 缺少 RNFR"); return false
            }
            renameFrom = nil
            do {
                try FileManager.default.moveItem(atPath: from, toPath: t.url.path)
                await reply("250 已重命名")
            } catch {
                await reply("550 重命名失败")
            }
            return false
        default:
            await reply("502 未实现的命令 \(cmd)")
            return false
        }
    }

    // MARK: 路径

    private func resolve(_ arg: String) -> (virtual: String, url: URL)? {
        var p = arg.isEmpty ? cwd : arg
        if !p.hasPrefix("/") {
            p = cwd == "/" ? "/" + p : cwd + "/" + p
        }
        var comps: [String] = []
        for part in p.split(separator: "/") {
            let seg = String(part)
            if seg == "." { continue }
            if seg == ".." {
                if !comps.isEmpty { comps.removeLast() }
                continue
            }
            comps.append(seg)
        }
        let virtual = "/" + comps.joined(separator: "/")
        let url = comps.isEmpty ? server.root : server.root.appendingPathComponent(comps.joined(separator: "/"))
        return (virtual, url)
    }

    private func parentVirtual(_ path: String) -> String {
        guard path != "/" else { return "/" }
        var comps = path.split(separator: "/").map(String.init)
        if !comps.isEmpty { comps.removeLast() }
        return "/" + comps.joined(separator: "/")
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? nil
    }

    private func modDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? nil
    }

    // MARK: 数据连接

    private func endDataPhase() {
        pasvListener?.cancel()
        pasvListener = nil
        lock.lock()
        if let extra = pendingData { extra.cancel() }
        pendingData = nil
        lock.unlock()
    }

    private func enterPassive(extended: Bool) async {
        pasvListener?.cancel()
        lock.lock()
        if let extra = pendingData { extra.cancel() }
        pendingData = nil
        lock.unlock()
        do {
            let listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { [weak self] nwc in
                guard let self else { nwc.cancel(); return }
                self.lock.lock()
                if let w = self.waiter {
                    self.waiter = nil
                    self.lock.unlock()
                    let wrapped = NetConn(incoming: nwc)
                    Task {
                        try? await wrapped.start()
                        w.resume(returning: wrapped)
                    }
                } else {
                    self.pendingData = nwc
                    self.lock.unlock()
                }
            }
            listener.start(queue: .global())
            pasvListener = listener
            // 等端口就绪
            for _ in 0..<50 {
                if let p = listener.port?.rawValue, p > 0 {
                    let ip = LocalNetwork.addresses().first ?? "127.0.0.1"
                    if extended {
                        await reply("229 Entering Extended Passive Mode (|||\(p)|)")
                    } else {
                        let octets = ip.split(separator: ".").joined(separator: ",")
                        await reply("227 Entering Passive Mode (\(octets),\(p / 256),\(p % 256))")
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            await reply("425 无法打开被动端口")
        } catch {
            await reply("425 无法打开被动端口")
        }
    }

    private func dataConnection() async throws -> NetConn {
        lock.lock()
        if let pending = pendingData {
            pendingData = nil
            lock.unlock()
            let wrapped = NetConn(incoming: pending)
            try await wrapped.start()
            return wrapped
        }
        if let target = activeTarget {
            activeTarget = nil
            lock.unlock()
            let wrapped = NetConn(host: target.0, port: target.1)
            try await wrapped.start()
            return wrapped
        }
        lock.unlock()

        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<NetConn, Error>) in
            lock.lock()
            waiter = c
            lock.unlock()
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(dataTimeout * 1_000_000_000))
                guard let self else { return }
                self.lock.lock()
                let w = self.waiter
                self.waiter = nil
                self.lock.unlock()
                w?.resume(throwing: FileError("数据连接超时"))
            }
        }
    }

    private func closeData(_ c: NetConn?) {
        c?.close()
    }

    // MARK: 列目录

    private func listing(for url: URL) -> [(name: String, isDir: Bool, size: Int64, date: Date)] {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])) ?? []
        return items.compactMap { item in
            let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let size = (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let date = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            return (item.lastPathComponent, isDir, Int64(size), date)
        }.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    private func doList(_ command: String, _ arg: String) async {
        var target = resolve(arg)
        // LIST 的 "-la" 之类的参数忽略
        if arg.hasPrefix("-") { target = resolve("") }
        guard let t = target, isDirectory(t.url) else {
            await reply("550 目录不存在")
            return
        }
        var lines = ""
        let f = DateFormatter()
        f.dateFormat = "MMM dd HH:mm"
        f.locale = Locale(identifier: "en_US_POSIX")
        let ml = DateFormatter()
        ml.dateFormat = "yyyyMMddHHmmss"
        ml.timeZone = TimeZone(secondsFromGMT: 0)

        for item in listing(for: t.url) {
            switch command {
            case "NLST":
                lines += item.name + "\r\n"
            case "MLSD":
                lines += "type=\(item.isDir ? "dir" : "file");size=\(item.size);modify=\(ml.string(from: item.date)); name=\(item.name)\r\n"
            default:
                let perms = item.isDir ? "drwxr-xr-x" : "-rw-r--r--"
                let name = item.name.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
                lines += "\(perms) 1 owner group \(item.size) \(f.string(from: item.date)) \(name)\r\n"
            }
        }
        await sendData(Data(lines.utf8), opening: "150 开始传输")
    }

    private func doMlst(_ arg: String) async {
        guard let t = resolve(arg), FileManager.default.fileExists(atPath: t.url.path) else {
            await reply("550 不存在")
            return
        }
        let isDir = isDirectory(t.url)
        let size = fileSize(t.url) ?? 0
        let ml = DateFormatter()
        ml.dateFormat = "yyyyMMddHHmmss"
        ml.timeZone = TimeZone(secondsFromGMT: 0)
        let name = t.url.lastPathComponent.isEmpty ? "/" : t.url.lastPathComponent
        let date = modDate(t.url) ?? Date()
        await reply("250-MLST\r\n type=\(isDir ? "dir" : "file");size=\(size);modify=\(ml.string(from: date)); name=\(name)\r\n250 End")
    }

    private func sendData(_ data: Data, opening: String) async {
        do {
            let dc = try await dataConnection()
            await reply(opening)
            try await dc.send(data)
            dc.close()
            endDataPhase()
            await reply("226 传输完成")
        } catch {
            await reply("425 无法建立数据连接")
        }
    }

    // MARK: RETR / STOR

    private func doRetr(_ arg: String) async {
        guard let t = resolve(arg), FileManager.default.fileExists(atPath: t.url.path),
              !isDirectory(t.url) else {
            await reply("550 文件不存在")
            return
        }
        guard let fh = try? FileHandle(forReadingFrom: t.url) else {
            await reply("550 无法读取文件")
            return
        }
        defer { try? fh.close() }
        let start = rest
        rest = 0
        if start > 0 { try? fh.seek(toOffset: UInt64(start)) }

        do {
            let dc = try await dataConnection()
            await reply("150 开始传输")
            while true {
                let chunk = fh.readData(ofLength: 256 * 1024)
                if chunk.isEmpty { break }
                await server.throttle.sleepAsync(chunk.count)
                try await dc.send(chunk)
            }
            dc.close()
            endDataPhase()
            await reply("226 传输完成")
        } catch {
            endDataPhase()
            await reply("426 传输中断")
        }
    }

    private func doStor(_ arg: String, append: Bool) async {
        guard !server.readonly else {
            await reply("550 只读模式，禁止上传")
            return
        }
        guard let t = resolve(arg) else {
            await reply("550 路径非法")
            return
        }
        let fm = FileManager.default
        if append {
            if !fm.fileExists(atPath: t.url.path) {
                fm.createFile(atPath: t.url.path, contents: nil)
            }
        } else if rest == 0 {
            fm.createFile(atPath: t.url.path, contents: nil)
        } else if !fm.fileExists(atPath: t.url.path) {
            fm.createFile(atPath: t.url.path, contents: nil)
        }

        guard let fh = try? FileHandle(forWritingTo: t.url) else {
            await reply("550 无法写入")
            return
        }
        defer { try? fh.close() }
        let offset = rest
        rest = 0
        try? fh.seekToEnd()
        if offset > 0 { try? fh.seek(toOffset: UInt64(offset)) }

        do {
            let dc = try await dataConnection()
            await reply("150 准备接收")
            try await dc.readToEnd(timeout: 120) { chunk in
                try fh.write(contentsOf: chunk)
                await self.server.throttle.sleepAsync(chunk.count)
            }
            dc.close()
            endDataPhase()
            await reply("226 上传完成")
        } catch {
            await reply("426 传输中断")
        }
    }
}
