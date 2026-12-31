import Foundation
import Network

/// 一条 TCP 连接（控制连接 / 数据连接通用），提供行读取与整段读取
final class NetConn {
    private let conn: NWConnection
    private var buffer = Data()
    private var eof = false
    private var failure: Error?
    private var waiter: CheckedContinuation<Void, Error>?
    private let lock = NSLock()

    init(host: String, port: UInt16, timeout: TimeInterval = 20) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = Int(timeout)
        let params = NWParameters(tls: nil, tcp: tcp)
        conn = NWConnection(host: NWEndpoint.Host(host),
                            port: NWEndpoint.Port(rawValue: port) ?? 21,
                            using: params)
    }

    /// 包装一条已经建立的连接（服务端用）
    init(incoming connection: NWConnection) {
        self.conn = connection
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let box = ResumeOnce(c)
            conn.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    box.finish(.success(()))
                    self?.pump()
                case .failed(let err):
                    box.finish(.failure(err))
                    self?.fail(err)
                case .cancelled:
                    box.finish(.failure(NSError(domain: "FTP", code: -100,
                                                userInfo: [NSLocalizedDescriptionKey: "连接已断开"])))
                    self?.fail(nil)
                default:
                    break
                }
            }
            conn.start(queue: .global(qos: .userInitiated))
        }
    }

    private func pump() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, complete, err in
            guard let self else { return }
            self.lock.lock()
            if let data, !data.isEmpty { self.buffer.append(data) }
            let w = self.waiter
            self.waiter = nil
            self.lock.unlock()
            w?.resume()

            if let err {
                self.fail(err)
                return
            }
            if complete {
                self.fail(nil)
                return
            }
            self.pump()
        }
    }

    private func fail(_ err: Error?) {
        lock.lock()
        if failure == nil { failure = err }
        eof = true
        let w = waiter
        waiter = nil
        lock.unlock()
        w?.resume()
    }

    private func waitSignal() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            lock.lock()
            if !buffer.isEmpty || eof {
                lock.unlock()
                c.resume()
                return
            }
            waiter = c
            lock.unlock()
        }
    }

    /// 读一行（不含行尾），超时抛错
    func readLine(timeout: TimeInterval = 20) async throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            lock.lock()
            if let range = buffer.range(of: Data("\r\n".utf8)) {
                let lineData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
                buffer.removeSubrange(buffer.startIndex..<range.upperBound)
                let err = failure
                lock.unlock()
                if let text = String(data: lineData, encoding: .utf8) {
                    return text
                }
                if let text = String(data: lineData, encoding: .isoLatin1) {
                    return text
                }
                if err != nil { throw err! }
                return ""
            }
            let empty = buffer.isEmpty
            let done = eof
            let err = failure
            lock.unlock()
            if done {
                if let err { throw err }
                throw NSError(domain: "FTP", code: -101,
                              userInfo: [NSLocalizedDescriptionKey: "服务器关闭了连接"])
            }
            if !empty { continue }
            if Date() > deadline {
                throw NSError(domain: "FTP", code: -102,
                              userInfo: [NSLocalizedDescriptionKey: "等待响应超时"])
            }
            try await waitSignal()
        }
    }

    /// 取出已缓冲的数据（不等待新数据）
    func drain() -> Data {
        lock.lock()
        defer { lock.unlock() }
        let d = buffer
        buffer.removeAll()
        return d
    }

    func send(_ text: String) async throws {
        try await send(Data(text.utf8))
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { err in
                if let err { c.resume(throwing: err) } else { c.resume() }
            })
        }
    }

    /// 一直读到对端关闭，逐块回调
    func readToEnd(timeout: TimeInterval = 120, onChunk: (Data) async throws -> Void) async throws {
        var idleSince = Date()
        while true {
            let chunk = drain()
            if !chunk.isEmpty {
                idleSince = Date()
                try await onChunk(chunk)
                continue
            }
            lock.lock()
            let done = eof
            let err = failure
            lock.unlock()
            if done {
                if let err { throw err }
                return
            }
            if Date().timeIntervalSince(idleSince) > timeout {
                throw NSError(domain: "FTP", code: -103,
                              userInfo: [NSLocalizedDescriptionKey: "数据传输超时"])
            }
            try await waitSignal()
        }
    }

    func close() {
        conn.cancel()
        fail(nil)
    }
}

/// 保证 continuation 只 resume 一次
final class ResumeOnce {
    private var cont: CheckedContinuation<Void, Error>?
    private let lock = NSLock()
    init(_ cont: CheckedContinuation<Void, Error>) { self.cont = cont }
    func finish(_ result: Result<Void, Error>) {
        lock.lock()
        let c = cont
        cont = nil
        lock.unlock()
        guard let c else { return }
        switch result {
        case .success: c.resume()
        case .failure(let err): c.resume(throwing: err)
        }
    }
}
