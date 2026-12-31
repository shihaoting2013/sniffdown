import SwiftUI
import CoreImage.CIFilterBuiltins
import UIKit

@MainActor
final class ServerModel: ObservableObject {
    @Published var webRunning = false
    @Published var ftpRunning = false
    @Published var webPort: Int = 2122
    @Published var ftpPort: Int = 2121
    @Published var password: String = ""
    @Published var readonly: Bool = false
    @Published var rateKBps: Int = 0
    @Published var errorText: String?
    @Published var log: [String] = []

    let root: URL
    private var web: WebShareServer?
    private var ftp: FTPServer?

    init(root: URL) { self.root = root }

    var running: Bool { webRunning || ftpRunning }

    func start() {
        errorText = nil
        guard let webValue = UInt16(exactly: webPort), let ftpValue = UInt16(exactly: ftpPort) else {
            errorText = "端口要在 1–65535 之间"
            return
        }

        let webServer = WebShareServer(root: root, port: webValue, password: password,
                                       readonly: readonly, rateKBps: rateKBps)
        webServer.onState = { [weak self] ok, err in
            guard let self else { return }
            self.webRunning = ok
            if let err { self.errorText = "网页：\(err)" }
        }
        webServer.onRequest = { [weak self] line in self?.append(line) }

        let ftpServer = FTPServer(root: root, port: ftpValue, password: password,
                                  readonly: readonly, rateKBps: rateKBps)
        ftpServer.onState = { [weak self] ok, err in
            guard let self else { return }
            self.ftpRunning = ok
            if let err { self.errorText = "FTP：\(err)" }
        }
        ftpServer.onLog = { [weak self] line in self?.append(line) }

        do {
            try webServer.start(port: webValue)
            try ftpServer.start()
            web = webServer
            ftp = ftpServer
            webRunning = true
            ftpRunning = true
        } catch {
            errorText = error.localizedDescription
            webServer.stop()
            ftpServer.stop()
        }
    }

    func stop() {
        web?.stop()
        ftp?.stop()
        web = nil
        ftp = nil
        webRunning = false
        ftpRunning = false
    }

    private func append(_ line: String) {
        log.insert(line, at: 0)
        if log.count > 60 { log.removeLast() }
    }
}

struct ServerTab: View {
    @StateObject private var server: ServerModel

    init(root: URL) {
        _server = StateObject(wrappedValue: ServerModel(root: root))
    }

    private var ips: [String] { LocalNetwork.addresses() }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Circle()
                            .fill(server.running ? Color.green : Color.gray.opacity(0.4))
                            .frame(width: 9, height: 9)
                        Text(server.running ? "服务运行中" : "服务已停止")
                            .font(.body.weight(.medium))
                        Spacer()
                        Toggle("", isOn: Binding(get: { server.running },
                                                set: { on in on ? server.start() : server.stop() }))
                            .labelsHidden()
                    }
                    if let err = server.errorText {
                        Text(err).font(.caption).foregroundStyle(.red)
                    }
                    Text("共享目录：App 内「传输文件」文件夹（可在“本地”页导出）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("FTP 传输")
                } footer: {
                    Text("App 需要保持在前台。网页和 FTP 都是明文传输，只适合局域网，别把端口映射到公网。")
                }

                if server.running {
                    Section("网页访问（浏览器）") {
                        ForEach(ips.isEmpty ? ["未获取到局域网 IP"] : ips.map { "http://\($0):\(server.webPort)/" },
                                id: \.self) { addr in
                            HStack {
                                Text(addr)
                                    .font(.callout.monospaced())
                                    .foregroundStyle(addr.hasPrefix("http") ? Color.primary : Color.orange)
                                Spacer()
                                if addr.hasPrefix("http"), let u = URL(string: addr) {
                                    ShareLink(item: u) { Image(systemName: "square.and.arrow.up") }
                                }
                            }
                        }
                        if let first = ips.first, let image = qr("http://\(first):\(server.webPort)/") {
                            HStack {
                                Spacer()
                                Image(uiImage: image)
                                    .interpolation(.none)
                                    .resizable()
                                    .frame(width: 150, height: 150)
                                    .padding(8)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                                Spacer()
                            }
                        }
                    }

                    Section("FTP 连接") {
                        ForEach(ips.isEmpty ? ["未获取到局域网 IP"] : ips, id: \.self) { ip in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("ftp://\(ip):\(server.ftpPort)")
                                    .font(.callout.monospaced())
                                Text("账号 anonymous（或任意），密码 \(server.password.isEmpty ? "无，直接回车" : server.password)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section("设置") {
                    HStack {
                        Text("网页端口")
                        Spacer()
                        TextField("2122", value: $server.webPort, format: .number)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 100)
                            .disabled(server.running)
                    }
                    HStack {
                        Text("FTP 端口")
                        Spacer()
                        TextField("2121", value: $server.ftpPort, format: .number)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 100)
                            .disabled(server.running)
                    }
                    SecureField("访问密码（网页和 FTP 共用，可留空）", text: $server.password)
                        .disabled(server.running)
                    HStack {
                        Text("限速")
                        Spacer()
                        TextField("0 = 不限", value: $server.rateKBps, format: .number)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 100)
                            .disabled(server.running)
                        Text("KB/s").font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("只读（禁止上传/删除/改名/新建）", isOn: $server.readonly)
                        .disabled(server.running)
                }

                if !server.log.isEmpty {
                    Section("运行日志") {
                        ForEach(server.log.prefix(20), id: \.self) { line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .navigationTitle("服务")
            .onDisappear { server.stop() }
        }
    }

    private func qr(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
