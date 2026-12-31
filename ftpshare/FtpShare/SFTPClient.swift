import Foundation

final class ProgressBox {
    let handler: (Int64, Int64) -> Void
    init(_ h: @escaping (Int64, Int64) -> Void) { handler = h }
    func report(_ done: Int64, _ total: Int64) { handler(done, total) }
}

private func sshProgressCallback(_ ctx: UnsafeMutableRawPointer?, _ done: Int64, _ total: Int64) {
    guard let ctx else { return }
    let box = Unmanaged<ProgressBox>.fromOpaque(ctx).takeUnretainedValue()
    box.report(done, total)
}

/// SFTP 客户端（libssh2 桥接，阻塞调用放到后台线程）
final class SFTPClient: RemoteClient {
    private let host: String
    private let port: Int
    private let user: String
    private let pass: String
    private var handle: OpaquePointer?

    init(host: String, port: Int, user: String, pass: String) {
        self.host = host
        self.port = port
        self.user = user
        self.pass = pass
    }

    // MARK: 工具

    private func message(_ buf: [CChar]) -> String {
        let text = String(cString: buf)
        return text.isEmpty ? "操作失败" : text
    }

    private func runVoid(_ work: @escaping () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try work()
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    cont.resume(returning: try work())
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    // MARK: 连接

    func connect() async throws {
        let h = try await run { [host, port, user, pass] () -> OpaquePointer in
            var err = [CChar](repeating: 0, count: 512)
            let opened: OpaquePointer? = host.withCString { hp in
                user.withCString { up in
                    pass.withCString { pp in
                        ssh_open(hp, Int32(port), up, pp, 15000, &err, 512)
                    }
                }
            }
            guard let opened else { throw FileError(self.message(err)) }
            return opened
        }
        handle = h
    }

    // MARK: 列目录

    func list(_ path: String) async throws -> [RemoteEntry] {
        guard let handle else { throw FileError("未连接") }
        return try await run { [path] () -> [RemoteEntry] in
            var out: UnsafeMutablePointer<CChar>?
            var err = [CChar](repeating: 0, count: 512)
            let rc = path.withCString { ssh_list(handle, $0, &out, &err, 512) }
            guard rc == 0, let out else { throw FileError(self.message(err)) }
            defer { ssh_free_string(out) }
            let json = String(cString: out)
            guard let data = json.data(using: .utf8),
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw FileError("目录数据解析失败")
            }
            return arr.compactMap { item -> RemoteEntry? in
                guard let name = item["name"] as? String, !name.isEmpty else { return nil }
                let isDir = (item["dir"] as? Bool) ?? false
                let isLink = (item["link"] as? Bool) ?? false
                let size = (item["size"] as? NSNumber)?.int64Value ?? 0
                let mtime = (item["mtime"] as? NSNumber)?.doubleValue ?? 0
                let date = mtime > 0 ? Date(timeIntervalSince1970: mtime) : nil
                return RemoteEntry(name: name, path: joinPath(path, name),
                                   isDir: isDir, isLink: isLink,
                                   size: isDir ? 0 : size, mtime: date)
            }
        }
    }

    // MARK: 传输

    func download(_ remote: String, to local: URL, progress: @escaping (Int64, Int64) -> Void) async throws {
        guard let handle else { throw FileError("未连接") }
        try await runVoid { [remote] in
            let box = ProgressBox(progress)
            let ctx = Unmanaged.passUnretained(box).toOpaque()
            var err = [CChar](repeating: 0, count: 512)
            let rc = remote.withCString { rp in
                local.path.withCString { lp in
                    ssh_download(handle, rp, lp, sshProgressCallback, ctx, &err, 512)
                }
            }
            if rc != 0 {
                try? FileManager.default.removeItem(at: local)
                throw FileError(self.message(err))
            }
        }
    }

    func upload(_ local: URL, to remote: String, progress: @escaping (Int64, Int64) -> Void) async throws {
        guard let handle else { throw FileError("未连接") }
        try await runVoid { [remote] in
            let box = ProgressBox(progress)
            let ctx = Unmanaged.passUnretained(box).toOpaque()
            var err = [CChar](repeating: 0, count: 512)
            let rc = local.path.withCString { lp in
                remote.withCString { rp in
                    ssh_upload(handle, lp, rp, sshProgressCallback, ctx, &err, 512)
                }
            }
            if rc != 0 { throw FileError(self.message(err)) }
        }
    }

    // MARK: 操作

    func mkdir(_ path: String) async throws {
        guard let handle else { throw FileError("未连接") }
        try await runVoid { [path] in
            var err = [CChar](repeating: 0, count: 512)
            if path.withCString({ ssh_mkdir(handle, $0, &err, 512) }) != 0 {
                throw FileError(self.message(err))
            }
        }
    }

    func delete(_ path: String, isDir: Bool) async throws {
        guard let handle else { throw FileError("未连接") }
        try await runVoid { [path] in
            var err = [CChar](repeating: 0, count: 512)
            let rc = path.withCString { ptr -> Int32 in
                isDir ? ssh_rmdir(handle, ptr, &err, 512) : ssh_unlink(handle, ptr, &err, 512)
            }
            if rc != 0 { throw FileError(self.message(err)) }
        }
    }

    func rename(_ from: String, _ to: String) async throws {
        guard let handle else { throw FileError("未连接") }
        try await runVoid { [from, to] in
            var err = [CChar](repeating: 0, count: 512)
            let rc = from.withCString { fp in
                to.withCString { tp in
                    ssh_rename(handle, fp, tp, &err, 512)
                }
            }
            if rc != 0 { throw FileError(self.message(err)) }
        }
    }

    func close() {
        if let handle { ssh_close(handle) }
        handle = nil
    }

    deinit {
        if let handle { ssh_close(handle) }
    }
}
