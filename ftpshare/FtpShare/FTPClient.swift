import Foundation

protocol RemoteClient: AnyObject {
    func connect() async throws
    func list(_ path: String) async throws -> [RemoteEntry]
    func download(_ remote: String, to local: URL, progress: @escaping (Int64, Int64) -> Void) async throws
    func upload(_ local: URL, to remote: String, progress: @escaping (Int64, Int64) -> Void) async throws
    func mkdir(_ path: String) async throws
    func delete(_ path: String, isDir: Bool) async throws
    func rename(_ from: String, _ to: String) async throws
    func close()
}

/// 纯 Swift 实现的 FTP 客户端（PASV/EPSV + MLSD，回退 LIST）
final class FTPClient: RemoteClient {
    private let host: String
    private let port: UInt16
    private let user: String
    private let pass: String
    private var ctrl: NetConn?

    init(host: String, port: Int, user: String, pass: String) {
        self.host = host
        self.port = UInt16(port)
        self.user = user
        self.pass = pass
    }

    // MARK: 基础

    func connect() async throws {
        let conn = NetConn(host: host, port: port)
        try await conn.start()
        ctrl = conn
        let (code, _) = try await reply()
        guard code == 220 || code == 120 else {
            throw FileError("服务器未就绪（\(code)）")
        }
        _ = try? await command("OPTS UTF8 ON")
        var (c, msg) = try await command("USER \(user)")
        if c == 331 || c == 332 {
            (c, msg) = try await command("PASS \(pass)")
        }
        guard c == 230 || c == 202 else {
            throw FileError("登录失败：\(msg)")
        }
        let (typeCode, typeMsg) = try await command("TYPE I")
        guard typeCode == 200 else { throw FileError("无法切换二进制模式：\(typeMsg)") }
    }

    private func reply() async throws -> (Int, String) {
        guard let ctrl else { throw FileError("连接已关闭") }
        var line = try await ctrl.readLine()
        var code = Int(line.prefix(3)) ?? 0
        if line.count > 3, line[line.index(line.startIndex, offsetBy: 3)] == "-" {
            let prefix = String(line.prefix(3)) + " "
            while true {
                let next = try await ctrl.readLine()
                line = next
                if next.hasPrefix(prefix) { code = Int(next.prefix(3)) ?? code; break }
            }
        }
        return (code, line)
    }

    @discardableResult
    private func command(_ text: String) async throws -> (Int, String) {
        guard let ctrl else { throw FileError("连接已关闭") }
        try await ctrl.send(text + "\r\n")
        return try await reply()
    }

    private func enterPassive() async throws -> (String, UInt16) {
        let (code, msg) = try await command("EPSV")
        if code == 229, let open = msg.firstIndex(of: "("), let close = msg.firstIndex(of: ")") {
            let inner = msg[msg.index(after: open)..<close]
            let delim = inner.first ?? "|"
            let parts = inner.split(separator: delim)
            if let last = parts.last, let p = UInt16(last) {
                return (host, p)
            }
        }
        let (code2, msg2) = try await command("PASV")
        guard code2 == 227 else { throw FileError("服务器拒绝被动模式：\(msg2)") }
        guard let l = msg2.firstIndex(of: "("), let r = msg2.firstIndex(of: ")") else {
            throw FileError("被动模式响应无法解析")
        }
        let nums = msg2[msg2.index(after: l)..<r].split(separator: ",").compactMap { UInt16($0.trimmingCharacters(in: .whitespaces)) }
        guard nums.count == 6 else { throw FileError("被动模式端口无法解析") }
        let ip = "\(nums[0]).\(nums[1]).\(nums[2]).\(nums[3])"
        let p = nums[4] * 256 + nums[5]
        // 服务器常在 NAT 后返回内网地址，此时改用控制连接主机
        let useHost = (ip.hasPrefix("10.") || ip.hasPrefix("192.168.") || ip.hasPrefix("127.")
                       || ip.hasPrefix("0.") || ip.hasPrefix("169.254.")
                       || ip.hasPrefix("172.16.") || ip.hasPrefix("172.17.") || ip.hasPrefix("172.18.")
                       || ip.hasPrefix("172.19.") || ip.hasPrefix("172.2") || ip.hasPrefix("172.30.")
                       || ip.hasPrefix("172.31.")) ? host : ip
        return (useHost, p)
    }

    // MARK: 列目录

    func list(_ path: String) async throws -> [RemoteEntry] {
        if let entries = try? await listing(command: "MLSD \(path)", parser: Self.parseMLSD, path: path) {
            return entries
        }
        return try await listing(command: "LIST \(path)", parser: Self.parseLIST, path: path)
    }

    private func listing(command text: String,
                         parser: ([String], String) -> [RemoteEntry],
                         path: String) async throws -> [RemoteEntry] {
        let (h, p) = try await enterPassive()
        let dataConn = NetConn(host: h, port: p)
        try await dataConn.start()
        let (code, msg) = try await command(text)
        guard code == 125 || code == 150 || code == 226 else {
            dataConn.close()
            throw FileError("列目录失败：\(msg)")
        }
        var raw = Data()
        try await dataConn.readToEnd { chunk in raw.append(chunk) }
        dataConn.close()
        if code != 226 {
            let (finish, _) = try await reply()
            guard finish == 226 || finish == 250 else { throw FileError("列目录未完成（\(finish)）") }
        }
        let text = String(data: raw, encoding: .utf8) ?? String(decoding: raw, as: UTF8.self)
        let lines = text.split(whereSeparator: { $0 == "\r" || $0 == "\n" }).map(String.init)
        return parser(lines, path)
    }

    static func parseMLSD(_ lines: [String], path: String) -> [RemoteEntry] {
        var out: [RemoteEntry] = []
        for line in lines where !line.isEmpty {
            guard let space = line.firstIndex(of: " ") else { continue }
            let facts = line[line.startIndex..<space]
            let name = String(line[line.index(after: space)...]).trimmingCharacters(in: .newlines)
            if name.isEmpty || name == "." || name == ".." { continue }
            var isDir = false
            var size: Int64 = 0
            var mtime: Date?
            for fact in facts.split(separator: ";") {
                let kv = fact.split(separator: "=", maxSplits: 1)
                guard kv.count == 2 else { continue }
                let key = kv[0].lowercased()
                let value = String(kv[1])
                if key == "type" { isDir = value.lowercased() == "dir" }
                if key == "size", let v = Int64(value) { size = v }
                if key == "modify", value.count >= 14 {
                    let f = DateFormatter()
                    f.dateFormat = "yyyyMMddHHmmss"
                    f.timeZone = TimeZone(secondsFromGMT: 0)
                    mtime = f.date(from: String(value.prefix(14)))
                }
            }
            out.append(RemoteEntry(name: name, path: joinPath(path, name),
                                   isDir: isDir, size: isDir ? 0 : size, mtime: mtime))
        }
        return out
    }

    static func parseLIST(_ lines: [String], path: String) -> [RemoteEntry] {
        var out: [RemoteEntry] = []
        let unix = try? NSRegularExpression(
            pattern: #"^([\-dlbcps])[rwxsStT\-]{9}\S*\s+\d+\s+\S+\s+\S+\s+(\d+)\s+(\w{3})\s+(\d{1,2})\s+(\d{2}:\d{2}(?::\d{2})?|\d{4})\s+(.+)$"#)
        let dos = try? NSRegularExpression(
            pattern: #"^(\d{2}-\d{2}-\d{2,4})\s+(\d{1,2}:\d{2}(?:[AaPp][Mm])?)\s+(<DIR>|\d+)\s+(.+)$"#)

        for line in lines where !line.isEmpty {
            let ns = line as NSString
            let range = NSRange(location: 0, length: ns.length)

            if let m = unix?.firstMatch(in: line, range: range), m.numberOfRanges >= 6 {
                let kind = ns.substring(with: m.range(at: 1))
                let size = Int64(ns.substring(with: m.range(at: 2))) ?? 0
                let mon = ns.substring(with: m.range(at: 3))
                let day = ns.substring(with: m.range(at: 4))
                let timeOrYear = ns.substring(with: m.range(at: 5))
                var name = ns.substring(with: m.range(at: 6))
                if let arrow = name.range(of: " -> ") { name = String(name[..<arrow.lowerBound]) }
                if name == "." || name == ".." { continue }
                let f = DateFormatter()
                f.locale = Locale(identifier: "en_US_POSIX")
                var date: Date?
                if timeOrYear.contains(":") {
                    f.dateFormat = "yyyy MMM d HH:mm"
                    let year = Calendar.current.component(.year, from: Date())
                    date = f.date(from: "\(year) \(mon) \(day) \(timeOrYear.prefix(5))")
                } else {
                    f.dateFormat = "yyyy MMM d"
                    date = f.date(from: "\(timeOrYear) \(mon) \(day)")
                }
                out.append(RemoteEntry(name: name, path: joinPath(path, name),
                                       isDir: kind == "d", isLink: kind == "l",
                                       size: kind == "d" ? 0 : size, mtime: date))
                continue
            }

            if let m = dos?.firstMatch(in: line, range: range), m.numberOfRanges >= 4 {
                let sizeText = ns.substring(with: m.range(at: 3))
                var name = ns.substring(with: m.range(at: 4))
                if name == "." || name == ".." { continue }
                let isDir = sizeText == "<DIR>"
                let size = Int64(sizeText) ?? 0
                if let arrow = name.range(of: " -> ") { name = String(name[..<arrow.lowerBound]) }
                out.append(RemoteEntry(name: name, path: joinPath(path, name),
                                       isDir: isDir, size: isDir ? 0 : size, mtime: nil))
            }
        }
        return out
    }

    // MARK: 下载 / 上传

    private func remoteSize(_ path: String) async -> Int64 {
        let (code, msg) = (try? await command("SIZE \(path)")) ?? (0, "")
        if code == 213, let v = Int64(msg.dropFirst(4).trimmingCharacters(in: .whitespacesAndNewlines)) {
            return v
        }
        return -1
    }

    func download(_ remote: String, to local: URL, progress: @escaping (Int64, Int64) -> Void) async throws {
        let total = await remoteSize(remote)
        let (h, p) = try await enterPassive()
        let dataConn = NetConn(host: h, port: p, timeout: 30)
        try await dataConn.start()
        let (code, msg) = try await command("RETR \(remote)")
        guard code == 125 || code == 150 else {
            dataConn.close()
            throw FileError("下载失败：\(msg)")
        }
        FileManager.default.createFile(atPath: local.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: local) else {
            dataConn.close()
            throw FileError("无法写入本地文件")
        }
        var done: Int64 = 0
        do {
            try await dataConn.readToEnd(timeout: 180) { chunk in
                try fh.write(contentsOf: chunk)
                done += Int64(chunk.count)
                progress(done, total)
            }
            try fh.close()
        } catch {
            try? fh.close()
            dataConn.close()
            try? FileManager.default.removeItem(at: local)
            throw error
        }
        dataConn.close()
        let (finish, finishMsg) = try await reply()
        guard finish == 226 || finish == 250 else {
            throw FileError("下载未完成：\(finishMsg)")
        }
    }

    func upload(_ local: URL, to remote: String, progress: @escaping (Int64, Int64) -> Void) async throws {
        let attrs = try? FileManager.default.attributesOfItem(atPath: local.path)
        let total = (attrs?[.size] as? Int64) ?? 0
        guard let fh = try? FileHandle(forReadingFrom: local) else {
            throw FileError("无法读取本地文件")
        }
        defer { try? fh.close() }

        let (h, p) = try await enterPassive()
        let dataConn = NetConn(host: h, port: p, timeout: 30)
        try await dataConn.start()
        let (code, msg) = try await command("STOR \(remote)")
        guard code == 125 || code == 150 else {
            dataConn.close()
            throw FileError("上传失败：\(msg)")
        }
        var done: Int64 = 0
        while true {
            let chunk = fh.readData(ofLength: 256 * 1024)
            if chunk.isEmpty { break }
            try await dataConn.send(chunk)
            done += Int64(chunk.count)
            progress(done, total)
        }
        dataConn.close()
        let (finish, finishMsg) = try await reply()
        guard finish == 226 || finish == 250 else {
            throw FileError("上传未完成：\(finishMsg)")
        }
    }

    // MARK: 操作

    func mkdir(_ path: String) async throws {
        let (code, msg) = try await command("MKD \(path)")
        guard code == 257 || code == 250 else { throw FileError("新建目录失败：\(msg)") }
    }

    func delete(_ path: String, isDir: Bool) async throws {
        let (code, msg) = try await command(isDir ? "RMD \(path)" : "DELE \(path)")
        guard code == 250 || code == 200 else { throw FileError("删除失败：\(msg)") }
    }

    func rename(_ from: String, _ to: String) async throws {
        let (c1, m1) = try await command("RNFR \(from)")
        guard c1 == 350 else { throw FileError("重命名失败：\(m1)") }
        let (c2, m2) = try await command("RNTO \(to)")
        guard c2 == 250 else { throw FileError("重命名失败：\(m2)") }
    }

    func close() {
        if let ctrl { Task { try? await ctrl.send("QUIT\r\n") } }
        ctrl?.close()
        ctrl = nil
    }
}
