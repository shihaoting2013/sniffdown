import Foundation
import Combine
import UIKit
import UserNotifications

enum TaskState: String {
    case queued = "等待中"
    case running = "下载中"
    case merging = "合并中"
    case finished = "已完成"
    case failed = "失败"
    case cancelled = "已取消"
}

enum DownloadKind: String, CaseIterable {
    case mp4 = "MP4"
    case ts = "TS"
}

final class DownloadTask: ObservableObject, Identifiable {
    let id = UUID()
    let title: String
    let urlString: String
    let kind: DownloadKind
    let keyData: Data?
    let referer: String?
    @Published var state: TaskState = .queued
    @Published var progress: Double = 0
    @Published var speedText: String = ""
    @Published var note: String = ""
    @Published var outputPath: String?

    init(title: String, urlString: String, kind: DownloadKind, keyData: Data? = nil, referer: String? = nil) {
        self.title = title
        self.urlString = urlString
        self.kind = kind
        self.keyData = keyData
        self.referer = referer
    }
}

struct SniffSettings {
    var connections: Int = 8
    var retries: Int = 3
    var backgroundEnabled: Bool = true
    var notifyEnabled: Bool = true
    var resolution: Int = 1          // 0 标清 1 高清 2 超清
    var theme: Int = 0               // 0 跟随系统 1 亮色 2 暗色
    var autoMergeCount: Int = 1

    static let resolutionNames = ["流畅", "高清", "超清"]
    static let themeNames = ["跟随系统", "亮色", "暗色"]
}

final class TaskStore: ObservableObject {
    static let shared = TaskStore()

    @Published var tasks: [DownloadTask] = []
    @Published var settings = SniffSettings()
    @Published var pendingURL: String?     // 从扩展/Safari 唤起时待确认的地址

    private var running: [UUID: Task<Void, Never>] = [:]
    fileprivate var direct: [UUID: ParallelFileDownloader] = [:]
    private var backgroundIDs: [UUID: UIBackgroundTaskIdentifier] = [:]

    private init() {
        loadSettings()
    }

    // MARK: 设置持久化

    private let key = "sniff.settings"

    func loadSettings() {
        var value = SniffSettings()
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "s.connections") != nil {
            value.connections = defaults.integer(forKey: "s.connections")
            value.retries = defaults.integer(forKey: "s.retries")
            value.backgroundEnabled = defaults.bool(forKey: "s.background")
            value.notifyEnabled = defaults.bool(forKey: "s.notify")
            value.resolution = defaults.integer(forKey: "s.resolution")
            value.theme = defaults.integer(forKey: "s.theme")
            value.autoMergeCount = max(1, defaults.integer(forKey: "s.merge"))
        }
        settings = value
    }

    func saveSettings() {
        let defaults = UserDefaults.standard
        defaults.set(settings.connections, forKey: "s.connections")
        defaults.set(settings.retries, forKey: "s.retries")
        defaults.set(settings.backgroundEnabled, forKey: "s.background")
        defaults.set(settings.notifyEnabled, forKey: "s.notify")
        defaults.set(settings.resolution, forKey: "s.resolution")
        defaults.set(settings.theme, forKey: "s.theme")
        defaults.set(settings.autoMergeCount, forKey: "s.merge")
    }

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // MARK: 任务

    func add(urlString: String, kind: DownloadKind, autoStart: Bool = true, manualKey: Data? = nil, referer: String? = nil) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            let task = DownloadTask(title: trimmed, urlString: trimmed, kind: kind)
            task.state = .failed
            task.note = "不是有效的 http/https 地址"
            tasks.insert(task, at: 0)
            return
        }
        let name = url.deletingPathExtension().lastPathComponent
        let task = DownloadTask(title: name.isEmpty ? "video" : name, urlString: trimmed, kind: kind, keyData: manualKey, referer: referer)
        tasks.insert(task, at: 0)
        if autoStart { start(task) }
    }

    func start(_ task: DownloadTask) {
        guard running[task.id] == nil else { return }
        task.state = .running
        task.note = ""
        beginBackground(for: task)
        let settings = self.settings
        let notifyOn = settings.notifyEnabled
        if notifyOn { notify(title: "开始下载", body: task.title) }

        let work = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let tracker = SpeedTracker()
            func onMain(_ block: @escaping () -> Void) { DispatchQueue.main.async(execute: block) }

            var diag = ""
            do {
                guard let url = URL(string: task.urlString) else {
                    throw M3U8Error.badResponse(0)
                }
                let downloader = M3U8Downloader(
                    options: .init(connections: max(1, settings.connections), retries: max(0, settings.retries), manualKey: task.keyData),
                    referer: task.referer ?? TaskStore.inferredReferer(for: url))
                let result = try await downloader.run(url: url, resolution: settings.resolution) { (done: Double, bytes: Int64) in
                    let speed = tracker.update(bytes: bytes)
                    let sizeText = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                    onMain {
                        task.progress = done
                        task.note = sizeText
                        if let speed { task.speedText = speed }
                    }
                }

                diag = Self.diagnose(result: result)
                if task.kind == .ts && result.isFMP4 == false {
                    onMain {
                        task.state = .merging
                        task.note = "保存 TS"
                    }
                    let output = try self.moveToDocuments(file: result.file, name: task.title, ext: "ts")
                    let sizeText = self.sizeText(output)
                    onMain {
                        task.progress = 1
                        task.outputPath = output.path
                        task.state = .finished
                        task.note = sizeText
                        task.speedText = ""
                    }
                    self.complete(task, notifyOn: notifyOn)
                    return
                }

                onMain {
                    task.state = .merging
                    task.note = "合并成 MP4"
                }
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent("merge-\(UUID().uuidString).mp4")
                let files = result.isFMP4 ? result.segments : [result.file]

                // 首选：把分片直接拼成一个本地文件，再用系统解码器导出（不经过本地 HTTP 服务，最稳）
                var directFile: URL?
                do {
                    if result.isFMP4 {
                        var list = result.segments
                        if let map = result.mapFile { list.insert(map, at: 0) }
                        let merged = FileManager.default.temporaryDirectory
                            .appendingPathComponent("frag-\(UUID().uuidString).mp4")
                        try Self.concat(list, to: merged)
                        directFile = merged
                    } else {
                        directFile = result.file
                    }
                } catch {
                    directFile = nil
                }

                // 第一选择：自己解 TS 再写 MP4，不依赖系统对 .ts 的解析
                if result.isFMP4 == false {
                    do {
                        try TSRemuxer(tsFile: result.file, output: temp) { value in
                            onMain { task.progress = max(task.progress, value) }
                        }.run()
                        let attrs = try? FileManager.default.attributesOfItem(atPath: temp.path)
                        let size = (attrs?[.size] as? Int64) ?? 0
                        if size < 2048 {
                            throw TSRemuxer.RemuxError.failed("输出文件为空")
                        }
                    } catch {
                        diag += " TS解封装:" + error.localizedDescription
                        try? FileManager.default.removeItem(at: temp)
                    }
                }

                func hasOutput() -> Bool {
                    let attrs = try? FileManager.default.attributesOfItem(atPath: temp.path)
                    let size = (attrs?[.size] as? Int64) ?? 0
                    return size >= 2048
                }

                var directError: Error?
                if hasOutput() == false, let directFile {
                    do {
                        try await Exporter.export(assetURL: directFile, output: temp) { value in
                            onMain { task.progress = max(task.progress, value) }
                        }
                    } catch {
                        directError = error
                        diag += " 直拼导出失败:" + error.localizedDescription
                        try? FileManager.default.removeItem(at: temp)
                    }
                }

                if hasOutput() == false {
                    // 回退：本机 HLS 服务
                    try await HLSBridge.export(videoFiles: files,
                                               durations: self.durations(segments: files.count, total: result.duration),
                                               initFile: result.mapFile,
                                               isFMP4: result.isFMP4,
                                               to: temp) { value in
                        onMain { task.progress = max(task.progress, value) }
                    }
                }
                let output = try self.moveToDocuments(file: temp, name: task.title, ext: "mp4")
                let sizeText = self.sizeText(output)
                onMain {
                    task.progress = 1
                    task.outputPath = output.path
                    task.state = .finished
                    task.note = sizeText
                    task.speedText = ""
                }
                self.complete(task, notifyOn: notifyOn)
            } catch {
                let cancelled = (error is CancellationError)
                let shortURL = task.urlString.count > 150 ? String(task.urlString.prefix(150)) + "…" : task.urlString
                let message = error.localizedDescription + (diag.isEmpty ? "" : "\n诊断：" + diag) + "\n来源：" + shortURL
                onMain {
                    task.state = cancelled ? .cancelled : .failed
                    task.note = message
                    task.speedText = ""
                }
                self.complete(task, notifyOn: cancelled ? false : notifyOn)
            }
        }
        running[task.id] = work
    }

    static func concat(_ files: [URL], to output: URL) throws {
        try? FileManager.default.removeItem(at: output)
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let handle = try FileHandle(forWritingTo: output)
        for file in files {
            let input = try FileHandle(forReadingFrom: file)
            while true {
                let data = input.readData(ofLength: 4 * 1024 * 1024)
                if data.isEmpty { break }
                try handle.write(contentsOf: data)
            }
            try? input.close()
        }
        try handle.close()
    }

    static func diagnose(result: M3U8Downloader.Result) -> String {
        let head = M3U8Downloader.firstBytes(of: result.file, count: 8)
        let hex = head.map { String(format: "%02x", $0) }.joined()
        var size: Int64 = 0
        if result.isFMP4 {
            for file in result.segments {
                size += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        } else {
            size = Int64((try? result.file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        var text = "\(result.isFMP4 ? "fMP4" : "TS") 分片\(result.segments.count) 首字节\(hex) 合计\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))"
        if result.isFMP4 == false {
            text += "\n" + TSInspector.describe(result.file)
        }
        return text
    }

    static func inferredReferer(for url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        if host.contains("bilivideo") || host.contains("hdslb") || host.contains("bilibili") {
            return "https://www.bilibili.com/"
        }
        if host.contains("douyinvod") || host.contains("bytev") || host.contains("bytedance") || host.contains("douyin") {
            return "https://www.douyin.com/"
        }
        guard let scheme = url.scheme else { return nil }
        return "\(scheme)://\(host)/"
    }

    private func complete(_ task: DownloadTask, notifyOn: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.running[task.id] = nil
            self.endBackground(for: task)
            if notifyOn {
                self.notify(title: task.state == .finished ? "下载完成" : "下载失败",
                            body: task.state == .finished ? task.title : "\(task.title)\n\(task.note)")
            }
        }
    }

    func cancel(_ task: DownloadTask) {
        running[task.id]?.cancel()
        running[task.id] = nil
        direct[task.id]?.cancel()
        direct[task.id] = nil
        task.state = .cancelled
        task.speedText = ""
        endBackground(for: task)
    }

    func remove(_ task: DownloadTask) {
        cancel(task)
        tasks.removeAll { $0.id == task.id }
    }

    private func durations(segments: Int, total: Double) -> [Double] {
        guard segments > 0 else { return [] }
        let per = total > 0 ? total / Double(segments) : 5
        return Array(repeating: max(0.5, per), count: segments)
    }

    // MARK: 文件

    var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    func moveToDocuments(file: URL, name: String, ext: String) throws -> URL {
        let safe = name.replacingOccurrences(of: "/", with: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        var base = safe.isEmpty ? "video" : safe
        if base.count > 60 { base = String(base.prefix(60)) }
        var target = documentsURL.appendingPathComponent(base).appendingPathExtension(ext)
        var index = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = documentsURL.appendingPathComponent("\(base)-\(index)").appendingPathExtension(ext)
            index += 1
        }
        try FileManager.default.moveItem(at: file, to: target)
        return target
    }

    func sizeText(_ url: URL) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? Int64) ?? 0
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    func cacheSize() -> String {
        let temp = FileManager.default.temporaryDirectory
        var total: Int64 = 0
        if let items = try? FileManager.default.contentsOfDirectory(at: temp, includingPropertiesForKeys: [.fileSizeKey]) {
            for item in items {
                let attrs = try? FileManager.default.attributesOfItem(atPath: item.path)
                total += (attrs?[.size] as? Int64) ?? 0
            }
        }
        return ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
    }

    func clearCache() {
        let temp = FileManager.default.temporaryDirectory
        if let items = try? FileManager.default.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil) {
            for item in items { try? FileManager.default.removeItem(at: item) }
        }
    }

    // MARK: Safari 扩展 / URL Scheme

    func handleIncoming(_ url: URL) {
        guard url.scheme?.lowercased() == "sniffdown" else { return }
        var text = url.absoluteString
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let target = comps.queryItems?.first(where: { $0.name == "url" })?.value,
           target.isEmpty == false {
            text = target
        } else {
            text = String(text.dropFirst("sniffdown://".count))
            if text.hasPrefix("download") {
                text = String(text.dropFirst("download".count))
            }
            text = text.trimmingCharacters(in: CharacterSet(charactersIn: "?/"))
            text = text.removingPercentEncoding ?? text
        }
        guard text.lowercased().hasPrefix("http") else { return }
        DispatchQueue.main.async {
            self.pendingURL = text
        }
    }

    // MARK: 后台与通知

    private func beginBackground(for task: DownloadTask) {
        guard settings.backgroundEnabled else { return }
        let id = UIApplication.shared.beginBackgroundTask(withName: "download") { [weak self] in
            self?.endBackground(for: task)
        }
        backgroundIDs[task.id] = id
    }

    private func endBackground(for task: DownloadTask) {
        guard let id = backgroundIDs[task.id] else { return }
        UIApplication.shared.endBackgroundTask(id)
        backgroundIDs[task.id] = nil
    }

    private func notify(title: String, body: String) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request)
        }
    }

    // MARK: 合并本地 ts

    func mergeLocalTS(files: [URL], completion: @escaping (Result<URL, Error>) -> Void) {
        guard files.isEmpty == false else { return }
        let sorted = files.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        Task.detached {
            do {
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent("tsmerge-\(UUID().uuidString).ts")
                FileManager.default.createFile(atPath: temp.path, contents: nil)
                let handle = try FileHandle(forWritingTo: temp)
                for file in sorted {
                    let input = try FileHandle(forReadingFrom: file)
                    while true {
                        let chunk = input.readData(ofLength: 4 * 1024 * 1024)
                        if chunk.isEmpty { break }
                        try handle.write(contentsOf: chunk)
                    }
                    try? input.close()
                }
                try handle.close()
                let output = FileManager.default.temporaryDirectory.appendingPathComponent("tsmerge-\(UUID().uuidString).mp4")
                let attrs = try? FileManager.default.attributesOfItem(atPath: temp.path)
                let size = (attrs?[.size] as? Int64) ?? 0
                let estimate = max(1.0, Double(size) / 200000.0)
                try await HLSBridge.export(videoFiles: [temp], durations: [estimate], initFile: nil, to: output)
                let name = sorted.first?.deletingPathExtension().lastPathComponent ?? "merged"
                let saved = try self.moveToDocuments(file: output, name: name, ext: "mp4")
                await MainActor.run { completion(.success(saved)) }
            } catch {
                await MainActor.run { completion(.failure(error)) }
            }
        }
    }
}

final class SpeedTracker {
    private var lastBytes: Int64 = 0
    private var lastTime = Date()
    func update(bytes: Int64) -> String? {
        let now = Date()
        let delta = now.timeIntervalSince(lastTime)
        guard delta >= 0.5 else { return nil }
        let speed = Double(bytes - lastBytes) / delta
        lastBytes = bytes
        lastTime = now
        guard speed > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + "/s"
    }
}

// MARK: - 直链文件下载（网页嗅探到的 mp4 等，多线程 Range 分段）

extension TaskStore {
    func downloadDirect(urlString: String, referer: String? = nil) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = URL(string: trimmed)?.deletingPathExtension().lastPathComponent ?? "video"
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            let bad = DownloadTask(title: trimmed, urlString: trimmed, kind: .mp4)
            bad.state = .failed
            bad.note = "不是有效的 http/https 地址"
            tasks.insert(bad, at: 0)
            return
        }
        let task = DownloadTask(title: fallbackName.isEmpty ? "video" : fallbackName,
                                urlString: trimmed, kind: .mp4, referer: referer)
        tasks.insert(task, at: 0)
        task.state = .running
        beginBackground(for: task)
        let notifyOn = settings.notifyEnabled
        let threads = max(1, settings.connections)
        let downloader = ParallelFileDownloader(url: url, connections: threads, referer: referer)
        let tracker = SpeedTracker()
        downloader.progressHandler = { [weak task] value, bytes in
            DispatchQueue.main.async {
                task?.progress = value
                task?.note = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                if let speed = tracker.update(bytes: bytes) { task?.speedText = speed }
            }
        }
        downloader.completion = { [weak self] result in
            guard let self else { return }
            DispatchQueue.main.async {
                let name = task.title + " · \(threads) 线程"
                switch result {
                case .success(let file):
                    do {
                        let ext = file.pathExtension.isEmpty ? "mp4" : file.pathExtension
                        let output = try self.moveToDocuments(file: file, name: name, ext: ext)
                        task.progress = 1
                        task.outputPath = output.path
                        task.state = .finished
                        task.note = self.sizeText(output)
                        task.speedText = ""
                    } catch {
                        task.state = .failed
                        task.note = error.localizedDescription
                        task.speedText = ""
                    }
                case .failure(let error):
                    if error is CancellationError {
                        task.state = .cancelled
                    } else {
                        task.state = .failed
                        task.note = error.localizedDescription
                    }
                    task.speedText = ""
                }
                self.direct[task.id] = nil
                self.complete(task, notifyOn: notifyOn)
            }
        }
        direct[task.id] = downloader
        downloader.start()
    }
}
