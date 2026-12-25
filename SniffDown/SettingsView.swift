import SwiftUI
import StoreKit

struct SettingsTab: View {
    @EnvironmentObject var store: TaskStore
    @State private var showSchemes = false
    @State private var showCacheAlert = false
    @State private var showExtensionHelp = false
    @State private var cacheText = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper(value: Binding(
                        get: { store.settings.autoMergeCount },
                        set: { store.settings.autoMergeCount = $0; store.saveSettings() }
                    ), in: 1...4) {
                        HStack {
                            Text("同时合并 m3u8 数量")
                            Spacer()
                            Text("\(store.settings.autoMergeCount)").foregroundStyle(.secondary)
                        }
                    }

                    Stepper(value: Binding(
                        get: { store.settings.connections },
                        set: { store.settings.connections = $0; store.saveSettings() }
                    ), in: 1...32) {
                        HStack {
                            Text("下载线程数")
                            Spacer()
                            Text("\(store.settings.connections)").foregroundStyle(.secondary)
                        }
                    }

                    Stepper(value: Binding(
                        get: { store.settings.retries },
                        set: { store.settings.retries = $0; store.saveSettings() }
                    ), in: 0...10) {
                        HStack {
                            Text("重试次数")
                            Spacer()
                            Text("\(store.settings.retries)").foregroundStyle(.secondary)
                        }
                    }

                    Toggle("后台任务", isOn: Binding(
                        get: { store.settings.backgroundEnabled },
                        set: { store.settings.backgroundEnabled = $0; store.saveSettings() }
                    ))

                    Toggle("状态更改通知", isOn: Binding(
                        get: { store.settings.notifyEnabled },
                        set: {
                            store.settings.notifyEnabled = $0
                            store.saveSettings()
                            if $0 { store.requestNotificationPermission() }
                        }
                    ))

                    Picker("分辨率", selection: Binding(
                        get: { store.settings.resolution },
                        set: { store.settings.resolution = $0; store.saveSettings() }
                    )) {
                        ForEach(0..<SniffSettings.resolutionNames.count, id: \.self) { index in
                            Text(SniffSettings.resolutionNames[index]).tag(index)
                        }
                    }

                    Button { showSchemes = true } label: {
                        HStack {
                            Text("URL Schemes").foregroundStyle(.primary)
                            Spacer()
                            Text("sniffdown://").foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("M3U8")
                }

                Section {
                    Picker("系统主题", selection: Binding(
                        get: { store.settings.theme },
                        set: { store.settings.theme = $0; store.saveSettings() }
                    )) {
                        ForEach(0..<SniffSettings.themeNames.count, id: \.self) { index in
                            Text(SniffSettings.themeNames[index]).tag(index)
                        }
                    }

                    Button("Safari 扩展怎么开") { showExtensionHelp = true }

                    Button("反馈") {
                        if let url = URL(string: "mailto:feedback@example.com?subject=视频嗅探反馈") {
                            UIApplication.shared.open(url)
                        }
                    }

                    ShareLink(item: "视频嗅探：网页视频一键嗅探、m3u8 下载并合并 MP4。") {
                        Text("分享").foregroundStyle(.primary)
                    }

                    Button("赏个好评") { requestReview() }

                    Button {
                        cacheText = store.cacheSize()
                        showCacheAlert = true
                    } label: {
                        HStack {
                            Text("清除缓存").foregroundStyle(.primary)
                            Spacer()
                            Text(store.cacheSize()).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("常规")
                }

                Section {
                    LabeledContent("版本", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")
                    LabeledContent("广告", value: "无")
                    Text("本 App 不含任何广告，也不收集你的浏览内容。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("更多")
                }
            }
            .navigationTitle("设置")
            .alert("URL Schemes", isPresented: $showSchemes) {
                Button("好", role: .cancel) {}
            } message: {
                Text("sniffdown://fromPasteboard —— 从剪贴板取地址直接下载\nsniffdown://https://example.com/a.m3u8 —— 直接把地址交给 App\nsniffdown://download?url=... —— 扩展发过来的嗅探结果")
            }
            .alert("清除缓存", isPresented: $showCacheAlert) {
                Button("取消", role: .cancel) {}
                Button("清除", role: .destructive) { store.clearCache() }
            } message: {
                Text("当前临时文件约 \(cacheText)，已下载的视频不会被删除。")
            }
            .alert("开启 Safari 扩展", isPresented: $showExtensionHelp) {
                Button("打开设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                Button("好", role: .cancel) {}
            } message: {
                Text("设置 → Safari 浏览器 → 扩展 → 视频嗅探 → 打开。之后在网页上点扩展图标即可自动嗅探视频地址。")
            }
        }
    }

    private func requestReview() {
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            SKStoreReviewController.requestReview(in: scene)
        }
    }
}
