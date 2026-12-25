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
    @Published var state: TaskState = .queued
    @Published var progress: Double = 0
    @Published var speedText: String = ""
    @Published var note: String = ""
    @Published var outputPath: String?

    init(title: String, urlString: String, kind: DownloadKind, keyData: Data? = nil) {
        self.title = title
        self.urlString = urlString
        self.kind = kind
        self.keyData = keyData
    }
}

struct SniffSettings {
    var connections: Int = 4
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
    fileprivate var direct: [UUID: DirectDownloader] = [:]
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

    func add(urlString: String, kind: DownloadKind, autoStart: Bool = true, manualKey: Data? = nil) {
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
        let task = DownloadTask(title: name.isEmpty ? "video" : name, urlString: trimmed, kind: kind, keyData: manualKey)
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

            do {
                guard let url = URL(string: task.urlString) else {
                    throw M3U8Error.badResponse(0)
                }
                let downloader = M3U8Downloader(
                    options: .init(connections: max(1, settings.connections), retries: max(0, settings.retries), manualKey: task.keyData),
                    referer: nil)
                let result = try await downloader.run(url: url, resolution: settings.resolution) { (done: Double, bytes: Int64) in
                    let speed = tracker.update(bytes: bytes)
                    let sizeText = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                    onMain {
                        task.progress = done
                        task.note = sizeText
                        if let speed { task.speedText = speed }
                    }
                }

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
                try await HLSBridge.export(videoFiles: files,
                                           durations: self.durations(segments: files.count, total: result.duration),
                                           initFile: result.mapFile,
                                           to: temp) { value in
                    onMain { task.progress = max(task.progress, value) }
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
                let message = error.localizedDescription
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

// MARK: - 直链文件下载（网页嗅探到的 mp4 等）

final class DirectDownloader: NSObject, URLSessionDownloadDelegate {
    private lazy var session: URLSession = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    private var finished = false
    var progressHandler: ((Double, Int64) -> Void)?
    var completion: ((Result<URL, Error>) -> Void)?

    func start(_ url: URL) {
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
                         forHTTPHeaderField: "User-Agent")
        session.downloadTask(with: request).resume()
    }

    func cancel() {
        session.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0 ? Double(totalBytesExpectedToWrite) : 0
        let value = total > 0 ? Double(totalBytesWritten) / total : 0
        progressHandler?(value, totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let ext = downloadTask.originalRequest?.url?.pathExtension ?? "mp4"
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("direct-\(UUID().uuidString)")
            .appendingPathExtension(ext.isEmpty ? "mp4" : ext)
        do {
            try FileManager.default.moveItem(at: location, to: target)
            guard finished == false else { return }
            finished = true
            completion?(.success(target))
        } catch {
            guard finished == false else { return }
            finished = true
            completion?(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, finished == false else { return }
        finished = true
        completion?(.failure(error))
    }
}

extension TaskStore {
    func downloadDirect(urlString: String) {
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
                                urlString: trimmed, kind: .mp4)
        tasks.insert(task, at: 0)
        task.state = .running
        beginBackground(for: task)
        let notifyOn = settings.notifyEnabled
        let downloader = DirectDownloader()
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
                switch result {
                case .success(let file):
                    do {
                        let ext = file.pathExtension.isEmpty ? "mp4" : file.pathExtension
                        let output = try self.moveToDocuments(file: file, name: task.title, ext: ext)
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
                    task.state = .failed
                    task.note = error.localizedDescription
                    task.speedText = ""
                }
                self.direct[task.id] = nil
                self.complete(task, notifyOn: notifyOn)
            }
        }
        direct[task.id] = downloader
        downloader.start(url)
    }
}
