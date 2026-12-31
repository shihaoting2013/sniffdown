import SwiftUI
import CoreImage.CIFilterBuiltins
import UIKit

@MainActor
final class ShareModel: ObservableObject {
    @Published var running = false
    @Published var errorText: String?
    @Published var port: Int = 8080
    @Published var password: String = ""
    @Published var log: [String] = []

    let root: URL
    private var server: WebShareServer?

    init(root: URL) { self.root = root }

    func toggle() {
        if running { stop() } else { start() }
    }

    func start() {
        errorText = nil
        let srv = WebShareServer(root: root, port: UInt16(port), password: password)
        srv.onState = { [weak self] ok, err in
            guard let self else { return }
            self.running = ok
            self.errorText = err
        }
        srv.onRequest = { [weak self] line in
            guard let self else { return }
            self.log.insert(line, at: 0)
            if self.log.count > 30 { self.log.removeLast() }
        }
        do {
            try srv.start(port: UInt16(port))
            server = srv
            running = true
        } catch {
            errorText = error.localizedDescription
        }
    }

    func stop() {
        server?.stop()
        server = nil
        running = false
    }
}

struct ShareTab: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var share: ShareModel

    init(root: URL) {
        _share = StateObject(wrappedValue: ShareModel(root: root))
    }

    private var urls: [String] {
        LocalNetwork.addresses().map { "http://\($0):\(share.port)/" }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text(share.running ? "服务运行中" : "服务已停止")
                            .font(.body.weight(.medium))
                            .foregroundStyle(share.running ? Color.green : Color.secondary)
                        Spacer()
                        Toggle("", isOn: Binding(get: { share.running }, set: { _ in share.toggle() }))
                            .labelsHidden()
                    }
                    if let err = share.errorText {
                        Text(err).font(.caption).foregroundStyle(.red)
                    }
                    Text("分享目录：\(share.root.lastPathComponent)（App 内的“传输文件”）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("网页分享")
                } footer: {
                    Text("在同一 Wi-Fi 下，用电脑或手机浏览器打开下面的网址即可浏览、下载、上传。App 需要保持在前台。")
                }

                if share.running {
                    Section("访问地址") {
                        ForEach(urls, id: \.self) { url in
                            HStack {
                                Text(url).font(.callout.monospaced())
                                Spacer()
                                ShareLink(item: URL(string: url)!) {
                                    Image(systemName: "square.and.arrow.up")
                                }
                            }
                        }
                        if urls.isEmpty {
                            Text("未获取到局域网 IP，确认已连接 Wi-Fi")
                                .font(.caption).foregroundStyle(.orange)
                        }
                        if let first = urls.first, let img = qr(first) {
                            HStack {
                                Spacer()
                                Image(uiImage: img)
                                    .interpolation(.none)
                                    .resizable()
                                    .frame(width: 160, height: 160)
                                    .padding(8)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                                Spacer()
                            }
                        }
                    }

                    Section("最近访问") {
                        if share.log.isEmpty {
                            Text("还没有访问").font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(share.log.prefix(8), id: \.self) { line in
                            Text(line).font(.caption.monospaced()).foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }

                Section("设置") {
                    HStack {
                        Text("端口")
                        Spacer()
                        TextField("8080", value: $share.port, format: .number)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 100)
                            .disabled(share.running)
                    }
                    SecureField("访问密码（可留空）", text: $share.password)
                        .disabled(share.running)
                }
            }
            .navigationTitle("分享")
            .onDisappear { share.stop() }
        }
    }

    private func qr(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
