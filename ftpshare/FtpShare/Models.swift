import Foundation

enum ProtocolKind: String, Codable, CaseIterable, Identifiable {
    case ftp
    case sftp
    var id: String { rawValue }
    var title: String { self == .ftp ? "FTP" : "SFTP" }
    var defaultPort: Int { self == .ftp ? 21 : 22 }
    var hint: String {
        self == .ftp ? "明文传输，端口一般 21"
                     : "SSH 加密传输，端口一般 22"
    }
}

struct Connection: Codable, Identifiable, Hashable {
    var id = UUID()
    var name = ""
    var kind: ProtocolKind = .ftp
    var host = ""
    var port = 21
    var user = "anonymous"
    var password = ""
    var remotePath = "/"

    var displayName: String { name.isEmpty ? host : name }

    static func load() -> [Connection] {
        guard let data = UserDefaults.standard.data(forKey: "connections"),
              let list = try? JSONDecoder().decode([Connection].self, from: data) else { return [] }
        return list
    }

    static func save(_ list: [Connection]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: "connections")
        }
    }
}

struct RemoteEntry: Identifiable, Hashable {
    var name: String
    var path: String
    var isDir: Bool
    var isLink: Bool = false
    var size: Int64 = 0
    var mtime: Date?
    var id: String { path }

    var sizeText: String {
        if isDir { return "文件夹" }
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: size)
    }

    var dateText: String {
        guard let mtime else { return "" }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: mtime)
    }
}

enum TransferKind: String, Codable {
    case download
    case upload
    var title: String { self == .download ? "下载" : "上传" }
}

struct FileError: LocalizedError {
    var message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

func joinPath(_ base: String, _ name: String) -> String {
    if base.isEmpty { return name }
    if base == "/" { return "/" + name }
    if base.hasSuffix("/") { return base + name }
    return base + "/" + name
}

func parentPath(_ path: String) -> String {
    var p = path
    while p.count > 1, p.hasSuffix("/") { p.removeLast() }
    guard let idx = p.lastIndex(of: "/") else { return "/" }
    if idx == p.startIndex { return "/" }
    return String(p[p.startIndex..<idx])
}
