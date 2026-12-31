import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 根视图

struct RootView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        TabView {
            ConnectionsTab()
                .tabItem { Label("连接", systemImage: "network") }
            TransfersTab()
                .tabItem { Label("传输", systemImage: "arrow.up.arrow.down") }
            LocalTab()
                .tabItem { Label("本地", systemImage: "folder") }
            ServerTab(root: model.downloadsDir)
                .tabItem { Label("服务", systemImage: "wifi.router") }
        }
    }
}

// MARK: - 连接列表

struct ConnectionsTab: View {
    @EnvironmentObject var model: AppModel
    @State private var editing: Connection?
    @State private var showNew = false

    var body: some View {
        NavigationStack {
            Group {
                if model.connections.isEmpty {
                    ContentUnavailableViewCompat(
                        title: "还没有服务器",
                        message: "点右上角 + 添加一个 FTP 或 SFTP 连接",
                        symbol: "server.rack")
                } else {
                    List {
                        ForEach(model.connections) { conn in
                            NavigationLink {
                                BrowserScreen(conn: conn)
                            } label: {
                                row(conn)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    model.remove(conn)
                                } label: { Label("删除", systemImage: "trash") }
                                Button {
                                    editing = conn
                                } label: { Label("编辑", systemImage: "pencil") }
                                .tint(.blue)
                            }
                        }
                    }
                }
            }
            .navigationTitle("连接")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showNew = true } label: { Image(systemName: "plus") }
                }
            }
            .sheet(isPresented: $showNew) {
                ConnectionEditor(conn: Connection()) { model.upsert($0) }
            }
            .sheet(item: $editing) { conn in
                ConnectionEditor(conn: conn) { model.upsert($0) }
            }
        }
    }

    private func row(_ conn: Connection) -> some View {
        HStack(spacing: 12) {
            Image(systemName: conn.kind == .sftp ? "lock.shield" : "network")
                .font(.title3)
                .frame(width: 34, height: 34)
                .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 2) {
                Text(conn.displayName).font(.body.weight(.medium))
                Text("\(conn.kind.title) · \(conn.user)@\(conn.host):\(conn.port)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 连接编辑

struct ConnectionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var conn: Connection
    var onSave: (Connection) -> Void

    @State private var testText: String?
    @State private var testing = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("协议", selection: $conn.kind) {
                        ForEach(ProtocolKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text(conn.kind.hint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("服务器") {
                    TextField("名称（随便起）", text: $conn.name)
                    TextField("主机地址或 IP", text: $conn.host)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    HStack {
                        Text("端口")
                        Spacer()
                        TextField("端口", value: $conn.port, format: .number)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 90)
                    }
                }

                Section("登录") {
                    TextField("用户名", text: $conn.user)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("密码", text: $conn.password)
                    TextField("初始目录", text: $conn.remotePath)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    Button {
                        Task { await test() }
                    } label: {
                        HStack {
                            Text("测试连接")
                            Spacer()
                            if testing { ProgressView() }
                        }
                    }
                    .disabled(conn.host.isEmpty || testing)
                    if let testText {
                        Text(testText)
                            .font(.caption)
                            .foregroundStyle(testText.hasPrefix("✅") ? Color.green : Color.red)
                    }
                }
            }
            .navigationTitle(conn.name.isEmpty ? "新建连接" : "编辑连接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if conn.port <= 0 { conn.port = conn.kind.defaultPort }
                        if conn.remotePath.isEmpty { conn.remotePath = "/" }
                        if conn.user.isEmpty { conn.user = "anonymous" }
                        onSave(conn)
                        dismiss()
                    }
                    .disabled(conn.host.isEmpty)
                }
            }
            .onChange(of: conn.kind) { newValue in
                if conn.port == 21 || conn.port == 22 || conn.port == 0 {
                    conn.port = newValue.defaultPort
                }
            }
        }
    }

    private func test() async {
        testing = true
        testText = nil
        let client = makeRemoteClient(conn)
        defer { client.close() }
        do {
            try await client.connect()
            let list = try await client.list(conn.remotePath.isEmpty ? "/" : conn.remotePath)
            testText = "✅ 连接成功，目录内 \(list.count) 项"
        } catch {
            testText = "❌ \(error.localizedDescription)"
        }
        testing = false
    }
}

// MARK: - 远程浏览

struct BrowserScreen: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var session: Session
    @State private var showImporter = false
    @State private var newFolderName = ""
    @State private var showNewFolder = false
    @State private var renameTarget: RemoteEntry?
    @State private var renameText = ""
    @State private var deleteTarget: RemoteEntry?

    init(conn: Connection) {
        _session = StateObject(wrappedValue: Session(conn: conn))
    }

    var body: some View {
        List {
            if let err = session.errorText {
                Section {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            Section {
                if session.entries.isEmpty && !session.loading {
                    Text("这个目录是空的")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(session.entries) { entry in
                    Button {
                        tap(entry)
                    } label: {
                        row(entry)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        if !entry.isDir {
                            Button {
                                model.addDownload(entry, conn: session.conn)
                            } label: { Label("下载到本机", systemImage: "arrow.down.circle") }
                        }
                        Button {
                            renameTarget = entry
                            renameText = entry.name
                        } label: { Label("重命名", systemImage: "pencil") }
                        Button(role: .destructive) {
                            deleteTarget = entry
                        } label: { Label("删除", systemImage: "trash") }
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle(session.conn.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top) {
            HStack(spacing: 8) {
                Button {
                    Task { await session.goUp() }
                } label: {
                    Image(systemName: "chevron.up")
                }
                .disabled(session.path == "/")
                Text(session.path)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer()
                if session.loading { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.bar)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { showImporter = true } label: { Label("上传文件", systemImage: "arrow.up.circle") }
                    Button { showNewFolder = true } label: { Label("新建文件夹", systemImage: "folder.badge.plus") }
                    Button { Task { await session.refresh() } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .task {
            if !session.connected { await session.connect() }
        }
        .onDisappear { session.close() }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
                try? FileManager.default.removeItem(at: temp)
                if (try? FileManager.default.copyItem(at: url, to: temp)) != nil {
                    model.addUpload(temp, to: session.path, conn: session.conn)
                }
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
        }
        .alert("新建文件夹", isPresented: $showNewFolder) {
            TextField("名称", text: $newFolderName)
            Button("取消", role: .cancel) { newFolderName = "" }
            Button("创建") {
                let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                newFolderName = ""
                guard !name.isEmpty else { return }
                Task { await session.mkdir(name) }
            }
        }
        .alert("重命名", isPresented: Binding(get: { renameTarget != nil },
                                            set: { if !$0 { renameTarget = nil } })) {
            TextField("新名称", text: $renameText)
            Button("取消", role: .cancel) { renameTarget = nil }
            Button("确定") {
                guard let target = renameTarget else { return }
                let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                renameTarget = nil
                guard !name.isEmpty, name != target.name else { return }
                Task { await session.rename(target, to: name) }
            }
        }
        .confirmationDialog("确定删除？", isPresented: Binding(get: { deleteTarget != nil },
                                                          set: { if !$0 { deleteTarget = nil } }),
                            presenting: deleteTarget) { target in
            Button("删除 \(target.name)", role: .destructive) {
                deleteTarget = nil
                Task { await session.delete(target) }
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
        } message: { target in
            Text(target.isDir ? "目录及其内容可能无法删除（服务器通常要求目录为空）。" : "删除后不可恢复。")
        }
    }

    private func tap(_ entry: RemoteEntry) {
        if entry.isDir {
            Task { await session.open(entry) }
        } else {
            model.addDownload(entry, conn: session.conn)
        }
    }

    private func row(_ entry: RemoteEntry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: entry.isDir ? "folder.fill" : icon(for: entry.name))
                .foregroundStyle(entry.isDir ? Color.blue : Color.secondary)
                .font(.title3)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(entry.isDir ? "文件夹" : entry.sizeText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if entry.isDir {
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
        .padding(.vertical, 2)
    }

    private func icon(for name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "mp4", "mov", "mkv", "avi", "m4v": return "play.rectangle.fill"
        case "jpg", "jpeg", "png", "gif", "heic", "webp": return "photo.fill"
        case "mp3", "flac", "wav", "aac", "m4a": return "music.note"
        case "zip", "rar", "7z", "tar", "gz": return "doc.zipper"
        case "pdf": return "doc.richtext.fill"
        case "txt", "md", "json", "log", "swift", "py", "c", "h": return "doc.text.fill"
        case "exe", "dmg", "ipa", "apk": return "shippingbox.fill"
        default: return "doc.fill"
        }
    }
}

// MARK: - 传输

struct TransfersTab: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationStack {
            Group {
                if model.transfers.isEmpty {
                    ContentUnavailableViewCompat(title: "没有传输任务",
                                                 message: "在远程目录里点文件即可下载，或用菜单上传",
                                                 symbol: "arrow.up.arrow.down.circle")
                } else {
                    List {
                        ForEach(model.transfers) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Image(systemName: item.kind == .download ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                                        .foregroundStyle(item.kind == .download ? Color.blue : Color.green)
                                    Text(item.name).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text(item.kind.title).font(.caption2).foregroundStyle(.secondary)
                                }
                                if item.status == .running || item.status == .waiting {
                                    ProgressView(value: item.progress)
                                    Text(item.detail).font(.caption2).foregroundStyle(.secondary)
                                } else {
                                    Text(item.status.text)
                                        .font(.caption2)
                                        .foregroundStyle(statusColor(item.status))
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle("传输")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清空") { model.transfers.removeAll() }
                        .disabled(model.transfers.isEmpty)
                }
            }
        }
    }

    private func statusColor(_ status: TransferItem.Status) -> Color {
        switch status {
        case .done: return .secondary
        case .failed: return .red
        default: return .secondary
        }
    }
}

// MARK: - 本地文件

struct LocalTab: View {
    @EnvironmentObject var model: AppModel
    @State private var files: [URL] = []

    var body: some View {
        NavigationStack {
            Group {
                if files.isEmpty {
                    ContentUnavailableViewCompat(title: "还没有下载的文件",
                                                 message: "从远程目录下载的文件会出现在这里",
                                                 symbol: "tray")
                } else {
                    List {
                        ForEach(files, id: \.self) { url in
                            HStack {
                                Image(systemName: "doc.fill").foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                    Text(sizeText(url)).font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                            }
                            .contextMenu {
                                Button(role: .destructive) {
                                    try? FileManager.default.removeItem(at: url)
                                    reload()
                                } label: { Label("删除", systemImage: "trash") }
                            }
                        }
                    }
                }
            }
            .navigationTitle("本地文件")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { reload() } label: { Image(systemName: "arrow.clockwise") }
                }
            }
            .task { reload() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                reload()
            }
        }
    }

    private func reload() {
        let list = (try? FileManager.default.contentsOfDirectory(at: model.downloadsDir,
                                                                 includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        files = list.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
    }

    private func sizeText(_ url: URL) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: Int64(size))
    }
}

// MARK: - 兼容 iOS 16 的空状态

struct ContentUnavailableViewCompat: View {
    let title: String
    let message: String
    let symbol: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 44))
                .foregroundStyle(.tertiary)
            Text(title).font(.headline)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
