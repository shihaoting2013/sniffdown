import Foundation
import Combine

@MainActor
final class TransferItem: ObservableObject, Identifiable {
    enum Status: Equatable {
        case waiting
        case running
        case done
        case failed(String)

        var text: String {
            switch self {
            case .waiting: return "等待中"
            case .running: return "传输中"
            case .done: return "已完成"
            case .failed(let m): return "失败：\(m)"
            }
        }
    }

    let id = UUID()
    let name: String
    let kind: TransferKind
    let remotePath: String
    let localURL: URL
    let conn: Connection

    @Published var progress: Double = 0
    @Published var received: Int64 = 0
    @Published var total: Int64 = 0
    @Published var status: Status = .waiting

    init(name: String, kind: TransferKind, remotePath: String, localURL: URL, conn: Connection) {
        self.name = name
        self.kind = kind
        self.remotePath = remotePath
        self.localURL = localURL
        self.conn = conn
    }

    var detail: String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        if total > 0 {
            return "\(f.string(fromByteCount: received)) / \(f.string(fromByteCount: total))"
        }
        return f.string(fromByteCount: received)
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var connections: [Connection] = Connection.load()
    @Published var transfers: [TransferItem] = []
    @Published var activeSession: Connection?

    let downloadsDir: URL

    init() {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        downloadsDir = base.appendingPathComponent("传输文件", isDirectory: true)
        try? FileManager.default.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
    }

    func saveConnections() { Connection.save(connections) }

    func upsert(_ conn: Connection) {
        if let idx = connections.firstIndex(where: { $0.id == conn.id }) {
            connections[idx] = conn
        } else {
            connections.append(conn)
        }
        saveConnections()
    }

    func remove(_ conn: Connection) {
        connections.removeAll { $0.id == conn.id }
        saveConnections()
    }

    func makeClient(_ conn: Connection) -> RemoteClient { makeRemoteClient(conn) }

    // MARK: 传输

    func addDownload(_ entry: RemoteEntry, conn: Connection) {
        let target = uniqueURL(in: downloadsDir, name: entry.name)
        let item = TransferItem(name: entry.name, kind: .download,
                                remotePath: entry.path, localURL: target, conn: conn)
        transfers.insert(item, at: 0)
        Task { await run(item) }
    }

    func addUpload(_ url: URL, to dir: String, conn: Connection) {
        let remote = joinPath(dir, url.lastPathComponent)
        let item = TransferItem(name: url.lastPathComponent, kind: .upload,
                                remotePath: remote, localURL: url, conn: conn)
        transfers.insert(item, at: 0)
        Task { await run(item) }
    }

    private func uniqueURL(in dir: URL, name: String) -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = dir.appendingPathComponent(name)
        var index = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let suffix = ext.isEmpty ? "\(base) (\(index))" : "\(base) (\(index)).\(ext)"
            candidate = dir.appendingPathComponent(suffix)
            index += 1
        }
        return candidate
    }

    private func run(_ item: TransferItem) async {
        item.status = .running
        let client = makeClient(item.conn)
        defer { client.close() }
        do {
            try await client.connect()
            switch item.kind {
            case .download:
                try await client.download(item.remotePath, to: item.localURL) { done, total in
                    DispatchQueue.main.async {
                        item.received = done
                        item.total = total
                        item.progress = total > 0 ? min(Double(done) / Double(total), 0.999) : 0
                    }
                }
            case .upload:
                try await client.upload(item.localURL, to: item.remotePath) { done, total in
                    DispatchQueue.main.async {
                        item.received = done
                        item.total = total
                        item.progress = total > 0 ? min(Double(done) / Double(total), 0.999) : 0
                    }
                }
            }
            item.progress = 1
            item.status = .done
        } catch {
            item.status = .failed(error.localizedDescription)
        }
    }
}

@MainActor
final class Session: ObservableObject {
    let conn: Connection
    private let client: RemoteClient

    @Published var path: String
    @Published var entries: [RemoteEntry] = []
    @Published var loading = false
    @Published var errorText: String?
    @Published var connected = false

    init(conn: Connection) {
        self.conn = conn
        self.client = makeRemoteClient(conn)
        self.path = conn.remotePath.isEmpty ? "/" : conn.remotePath
    }

    func connect() async {
        loading = true
        errorText = nil
        do {
            try await client.connect()
            connected = true
            await load(path)
        } catch {
            errorText = error.localizedDescription
        }
        loading = false
    }

    func load(_ target: String) async {
        loading = true
        do {
            var list = try await client.list(target)
            list.sort { a, b in
                if a.name == ".." { return true }
                if b.name == ".." { return false }
                if a.isDir != b.isDir { return a.isDir && !b.isDir }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            entries = list
            path = target
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
        loading = false
    }

    func open(_ entry: RemoteEntry) async {
        guard entry.isDir else { return }
        await load(entry.path)
    }

    func goUp() async {
        await load(parentPath(path))
    }

    func refresh() async {
        await load(path)
    }

    func mkdir(_ name: String) async {
        do {
            try await client.mkdir(joinPath(path, name))
            await load(path)
        } catch {
            errorText = error.localizedDescription
        }
    }

    func rename(_ entry: RemoteEntry, to newName: String) async {
        do {
            try await client.rename(entry.path, joinPath(path, newName))
            await load(path)
        } catch {
            errorText = error.localizedDescription
        }
    }

    func delete(_ entry: RemoteEntry) async {
        do {
            try await client.delete(entry.path, isDir: entry.isDir)
            await load(path)
        } catch {
            errorText = error.localizedDescription
        }
    }

    func close() { client.close() }
}


func makeRemoteClient(_ conn: Connection) -> RemoteClient {
    switch conn.kind {
    case .ftp:
        return FTPClient(host: conn.host, port: conn.port, user: conn.user, pass: conn.password)
    case .sftp:
        return SFTPClient(host: conn.host, port: conn.port, user: conn.user, pass: conn.password)
    }
}
