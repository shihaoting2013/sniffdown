import SwiftUI
import UniformTypeIdentifiers
import StoreKit
import QuickLook

struct ContentView: View {
    @EnvironmentObject var store: TaskStore
    @State private var selection = 0
    @State private var sheet: ActiveSheet?

    enum ActiveSheet: Identifiable {
        case url(DownloadKind)
        case keyed
        case merge
        case files

        var id: String {
            switch self {
            case .url(let kind): return "url-\(kind.rawValue)"
            case .keyed: return "keyed"
            case .merge: return "merge"
            case .files: return "files"
            }
        }
    }

    var body: some View {
        TabView(selection: $selection) {
            DownloadTab(sheet: $sheet)
                .tabItem { Label("M3U8", systemImage: "square.and.arrow.down") }
                .tag(0)

            WebSniffView()
                .tabItem { Label("网页", systemImage: "globe") }
                .tag(1)

            TasksTab()
                .tabItem { Label("任务", systemImage: "list.bullet.rectangle") }
                .tag(2)

            SettingsTab()
                .tabItem { Label("设置", systemImage: "gearshape") }
                .tag(3)
        }
        .sheet(item: $sheet) { item in
            switch item {
            case .url(let kind):
                URLInputSheet(kind: kind, prefilled: store.pendingURL) { url, key in
                    store.pendingURL = nil
                    store.add(urlString: url, kind: kind)
                }
            case .keyed:
                URLInputSheet(kind: .mp4, prefilled: store.pendingURL, keyed: true) { url, key in
                    store.pendingURL = nil
                    store.add(urlString: url, kind: .mp4, manualKey: key)
                }
            case .merge:
                MergeSheet()
            case .files:
                FilesSheet()
            }
        }
        .onChange(of: store.pendingURL) { value in
            if value != nil { sheet = .url(.mp4) }
        }
        .onAppear {
            store.requestNotificationPermission()
            if store.pendingURL != nil { sheet = .url(.mp4) }
        }
    }
}

// MARK: - M3U8 页

struct DownloadTab: View {
    @EnvironmentObject var store: TaskStore
    @Binding var sheet: ContentView.ActiveSheet?

    private var finished: [DownloadTask] {
        store.tasks.filter { $0.kind == .mp4 && $0.state == .finished }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottomTrailing) {
                VStack(spacing: 0) {
                    if let pending = store.pendingURL {
                        PendingBanner(url: pending)
                            .padding(.horizontal)
                            .padding(.top, 8)
                    }
                    Group {
                        if finished.isEmpty && store.pendingURL == nil {
                            VStack(spacing: 10) {
                                Image(systemName: "square.and.arrow.down")
                                    .font(.system(size: 44))
                                    .foregroundStyle(.tertiary)
                                Text("无数据")
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            List {
                                Section("已下载") {
                                    ForEach(finished) { task in
                                        FileRow(task: task)
                                    }
                                }
                            }
                        }
                    }
                }

                Menu {
                    Button { sheet = .url(.mp4) } label: { Label("创建 / 下载 M3U8", systemImage: "plus.circle") }
                    Button { sheet = .files } label: { Label("文件", systemImage: "folder") }
                    Button { sheet = .url(.mp4) } label: { Label("下载 M3U8", systemImage: "arrow.down.doc") }
                    Button { sheet = .url(.mp4) } label: { Label("下载 M3U8 为 MP4", systemImage: "film") }
                    Button { sheet = .url(.ts) } label: { Label("下载 M3U8 为 TS", systemImage: "doc") }
                    Button { sheet = .merge } label: { Label("合并 ts 片段文件", systemImage: "arrow.triangle.merge") }
                    Button { sheet = .keyed } label: { Label("带密码的 M3U8", systemImage: "lock.doc") }
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: { Label("Safari 扩展设置", systemImage: "safari") }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 56, height: 56)
                        .background(Circle().fill(Color.accentColor))
                        .shadow(radius: 6, y: 3)
                }
                .padding(22)
            }
            .navigationTitle("视频嗅探")
        }
    }
}

struct PendingBanner: View {
    @EnvironmentObject var store: TaskStore
    let url: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("来自 Safari 的嗅探结果").font(.footnote).foregroundStyle(.secondary)
            Text(url).font(.footnote).lineLimit(2)
            HStack {
                Button("下载为 MP4") {
                    store.add(urlString: url, kind: .mp4)
                    store.pendingURL = nil
                }
                .buttonStyle(.borderedProminent)
                Button("忽略") { store.pendingURL = nil }
                    .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}

struct FileRow: View {
    @EnvironmentObject var store: TaskStore
    let task: DownloadTask
    @State private var preview: URL?

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(task.title).lineLimit(1)
                Text(task.note).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let path = task.outputPath {
                let url = URL(fileURLWithPath: path)
                ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                Button { preview = url } label: { Image(systemName: "play.circle") }
            }
        }
        .quickLookPreview($preview)
    }
}

// MARK: - 任务页

struct TasksTab: View {
    @EnvironmentObject var store: TaskStore

    var body: some View {
        NavigationStack {
            Group {
                if store.tasks.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "tray")
                            .font(.system(size: 44))
                            .foregroundStyle(.tertiary)
                        Text("无数据").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(store.tasks) { task in
                            TaskRow(task: task)
                                .swipeActions {
                                    Button(role: .destructive) {
                                        store.remove(task)
                                    } label: { Label("删除", systemImage: "trash") }
                                    if task.state == .running || task.state == .queued {
                                        Button { store.cancel(task) } label: { Label("取消", systemImage: "xmark") }
                                            .tint(.orange)
                                    }
                                }
                        }
                    }
                }
            }
            .navigationTitle("任务")
        }
    }
}

struct TaskRow: View {
    @EnvironmentObject var store: TaskStore
    @ObservedObject var task: DownloadTask
    @State private var preview: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(task.title).lineLimit(1)
                Spacer()
                Text(task.kind.rawValue)
                    .font(.caption2)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.15))
                    .clipShape(Capsule())
            }
            if task.state == .running || task.state == .merging {
                ProgressView(value: min(max(task.progress, 0), 1))
                HStack {
                    Text(task.state.rawValue).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text(task.speedText).font(.caption).foregroundStyle(.secondary)
                }
            } else {
                if task.state == .failed {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(task.state.rawValue)
                            .font(.caption)
                            .foregroundStyle(.red)
                        Text(task.note)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                } else {
                    HStack {
                        Text(task.state.rawValue)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(task.note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                if let path = task.outputPath {
                    HStack(spacing: 10) {
                        let url = URL(fileURLWithPath: path)
                        ShareLink(item: url) { Label("分享", systemImage: "square.and.arrow.up").font(.caption) }
                        Button { preview = url } label: {
                            Label("预览", systemImage: "play.circle").font(.caption)
                        }
                        if task.state == .failed {
                            Button {
                                store.start(task)
                            } label: { Label("重试", systemImage: "arrow.clockwise").font(.caption) }
                        }
                    }
                    .buttonStyle(.borderless)
                } else if task.state == .failed {
                    Button {
                        store.start(task)
                    } label: { Label("重试", systemImage: "arrow.clockwise").font(.caption) }
                }
            }
        }
        .quickLookPreview($preview)
    }
}

// MARK: - URL 输入

struct URLInputSheet: View {
    let kind: DownloadKind
    var prefilled: String? = nil
    var keyed: Bool = false
    let onConfirm: (String, Data?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var url: String = ""
    @State private var key: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://192.168.1.1:8080/demo.m3u8", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                } header: {
                    Text(keyed ? "请输入带密码的 m3u8 地址" : "视频地址（m3u8 / mp4）")
                }
                if keyed {
                    Section {
                        TextField("32 位十六进制密钥，可留空", text: $key)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } header: { Text("解密密钥") }
                }
                Section {
                    Button {
                        if let text = UIPasteboard.general.string { url = text }
                    } label: { Label("从剪贴板粘贴", systemImage: "doc.on.clipboard") }
                }
            }
            .navigationTitle(keyed ? "带密码的 M3U8" : "下载为 \(kind.rawValue)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确定") {
                        onConfirm(url, parseKey())
                        dismiss()
                    }
                    .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear {
                if let prefilled, url.isEmpty { url = prefilled }
            }
        }
    }

    private func parseKey() -> Data? {
        let text = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.isEmpty == false else { return nil }
        if text.count == 32, let data = M3U8Parser.hexData(text) { return data }
        return Data(base64Encoded: text)
    }
}

// MARK: - 本地 ts 合并

struct MergeSheet: View {
    @EnvironmentObject var store: TaskStore
    @Environment(\.dismiss) private var dismiss
    @State private var picking = false
    @State private var files: [URL] = []
    @State private var status = ""
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button { picking = true } label: { Label("选择 ts 片段", systemImage: "doc.badge.plus") }
                    if files.isEmpty == false {
                        ForEach(files, id: \.self) { file in
                            Text(file.lastPathComponent).font(.footnote)
                        }
                    }
                } header: { Text("按文件名顺序合并") }

                if busy || status.isEmpty == false {
                    Section { Text(status).font(.footnote) }
                }
            }
            .navigationTitle("合并 ts 片段")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("合并") { merge() }
                        .disabled(files.isEmpty || busy)
                }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.movie, .data, UTType(filenameExtension: "ts") ?? .data], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { files = urls }
            }
        }
    }

    private func merge() {
        busy = true
        status = "合并中…"
        let picked = files
        store.mergeLocalTS(files: picked) { result in
            busy = false
            switch result {
            case .success(let url): status = "完成：\(url.lastPathComponent)"
            case .failure(let error): status = "失败：\(error.localizedDescription)"
            }
        }
    }
}

// MARK: - 文件页

struct FilesSheet: View {
    @EnvironmentObject var store: TaskStore
    @Environment(\.dismiss) private var dismiss
    @State private var items: [URL] = []
    @State private var preview: URL?

    var body: some View {
        NavigationStack {
            List {
                if items.isEmpty {
                    Text("无数据").foregroundStyle(.secondary)
                }
                ForEach(items, id: \.self) { url in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(url.lastPathComponent).lineLimit(1)
                            Text(store.sizeText(url)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                        Button { preview = url } label: { Image(systemName: "play.circle") }
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            try? FileManager.default.removeItem(at: url)
                            reload()
                        } label: { Label("删除", systemImage: "trash") }
                    }
                }
            }
            .navigationTitle("文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .quickLookPreview($preview)
            .onAppear(perform: reload)
        }
    }

    private func reload() {
        items = (try? FileManager.default.contentsOfDirectory(at: store.documentsURL, includingPropertiesForKeys: nil))?
            .sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
    }
}
