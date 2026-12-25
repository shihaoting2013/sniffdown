import SwiftUI
import WebKit

// MARK: - 嗅探结果

struct SniffedMedia: Identifiable, Hashable {
    let url: String
    let kind: MediaKind
    var pageTitle: String
    var id: String { url }

    enum MediaKind: String {
        case hls = "M3U8"
        case file = "MP4"
    }
}

// MARK: - 浏览器模型

final class BrowserModel: NSObject, ObservableObject {
    @Published var found: [SniffedMedia] = []
    @Published var progress: Double = 0
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var currentURL: String = ""
    @Published var pageTitle: String = ""
    @Published var loading = false

    weak var webView: WKWebView?
    private var observations: [NSKeyValueObservation] = []

    func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(source: Self.snifferJS,
                                              injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false))
        controller.add(self, name: "sniff")
        config.userContentController = controller

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = self
        wv.allowsBackForwardNavigationGestures = true
        wv.allowsLinkPreview = true
        webView = wv

        observations = [
            wv.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                let value = view.estimatedProgress
                DispatchQueue.main.async { self?.progress = value }
            },
            wv.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                let value = view.canGoBack
                DispatchQueue.main.async { self?.canGoBack = value }
            },
            wv.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                let value = view.canGoForward
                DispatchQueue.main.async { self?.canGoForward = value }
            },
            wv.observe(\.url, options: [.new]) { [weak self] view, _ in
                let value = view.url?.absoluteString ?? ""
                DispatchQueue.main.async { self?.currentURL = value }
            },
            wv.observe(\.title, options: [.new]) { [weak self] view, _ in
                let value = view.title ?? ""
                DispatchQueue.main.async { self?.pageTitle = value }
            }
        ]
        return wv
    }

    func load(_ text: String) {
        var raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.isEmpty == false else { return }
        if raw.contains("://") == false { raw = "https://" + raw }
        guard let url = URL(string: raw) else { return }
        webView?.load(URLRequest(url: url))
    }

    func clear() { found.removeAll() }

    private func accept(raw: String, title: String) {
        let lower = raw.lowercased()
        guard lower.hasPrefix("http") else { return }
        guard lower.contains(".m3u8") || lower.contains(".mp4") || lower.contains(".m4v")
            || lower.contains(".mov") || lower.contains(".flv") || lower.contains(".ts?")
            || lower.hasSuffix(".ts") || lower.contains("mime=video") else { return }
        // 过滤极小分片与明显广告素材
        if lower.contains("favicon") || lower.contains(".gif") { return }
        let kind: SniffedMedia.MediaKind = lower.contains(".m3u8") ? .hls : .file
        guard found.contains(where: { $0.url == raw }) == false else { return }
        let item = SniffedMedia(url: raw, kind: kind, pageTitle: pageTitle)
        DispatchQueue.main.async { [weak self] in
            self?.found.insert(item, at: 0)
        }
    }

    // MARK: 嗅探脚本

    static let snifferJS = #"""
    (function () {
      if (window.__sniffDownInstalled) { return; }
      window.__sniffDownInstalled = true;
      var seen = {};
      function abs(u) {
        try { return new URL(u, location.href).href; } catch (e) { return u; }
      }
      function report(u, t) {
        if (!u) { return; }
        u = abs(u);
        if (seen[u]) { return; }
        seen[u] = 1;
        try {
          window.webkit.messageHandlers.sniff.postMessage({
            url: u, type: t || '', title: (document && document.title) || location.host
          });
        } catch (e) {}
      }
      function check(u, t) {
        if (typeof u !== 'string' || u.length < 8) { return; }
        var l = u.toLowerCase();
        if (l.indexOf('.m3u8') >= 0 || l.indexOf('.mp4') >= 0 || l.indexOf('.m4v') >= 0 ||
            l.indexOf('.mov') >= 0 || l.indexOf('.flv') >= 0 || l.indexOf('mime=video') >= 0) {
          report(u, t);
        }
      }
      // 1. XHR
      try {
        var open = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function (method, url) {
          check(String(url), 'xhr');
          return open.apply(this, arguments);
        };
      } catch (e) {}
      // 2. fetch
      try {
        var origFetch = window.fetch;
        if (origFetch) {
          window.fetch = function (input) {
            try {
              if (typeof input === 'string') { check(input, 'fetch'); }
              else if (input && input.url) { check(input.url, 'fetch'); }
            } catch (e) {}
            return origFetch.apply(this, arguments);
          };
        }
      } catch (e) {}
      // 3. media 元素
      try {
        var props = ['src', 'currentSrc'];
        var desc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
        if (desc && desc.set) {
          Object.defineProperty(HTMLMediaElement.prototype, 'src', {
            set: function (v) { check(String(v), 'media'); return desc.set.call(this, v); },
            get: function () { return desc.get.call(this); }
          });
        }
        var srcDesc = Object.getOwnPropertyDescriptor(HTMLSourceElement.prototype, 'src');
        if (srcDesc && srcDesc.set) {
          Object.defineProperty(HTMLSourceElement.prototype, 'src', {
            set: function (v) { check(String(v), 'source'); return srcDesc.set.call(this, v); },
            get: function () { return srcDesc.get.call(this); }
          });
        }
      } catch (e) {}
      // 4. 定期扫描 DOM 与性能条目
      function scan() {
        try {
          var list = document.querySelectorAll('video, source, video source');
          for (var i = 0; i < list.length; i++) {
            check(list[i].src || list[i].getAttribute('src') || '', 'dom');
            check(list[i].getAttribute('data-src') || '', 'dom');
          }
        } catch (e) {}
        try {
          var entries = performance.getEntriesByType('resource');
          for (var j = 0; j < entries.length; j++) { check(entries[j].name, 'perf'); }
        } catch (e) {}
        try {
          // 页面里明文写着的播放地址
          var html = document.documentElement ? document.documentElement.innerHTML : '';
          var re = /https?:\/\/[^\s"'<>\\]+?\.(m3u8|mp4)(\?[^\s"'<>\\]*)?/gi, m;
          var guardCount = 0;
          while ((m = re.exec(html)) !== null && guardCount < 40) { guardCount++; report(m[0], 'html'); }
        } catch (e) {}
      }
      scan();
      setInterval(scan, 1200);
      document.addEventListener('DOMContentLoaded', scan);
      window.addEventListener('load', scan);
    })();
    """#

    deinit { observations.forEach { $0.invalidate() } }
}

extension BrowserModel: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let url = body["url"] as? String else { return }
        let title = (body["title"] as? String) ?? "video"
        accept(raw: url, title: title)
    }
}

extension BrowserModel: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loading = true
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        // 页面加载完再强制扫一遍（有些站点用 JS 动态插入）
        webView.evaluateJavaScript("try{document.dispatchEvent(new Event('load'));}catch(e){}")
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loading = false
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loading = false
    }
}

// MARK: - UIViewRepresentable

struct BrowserWebView: UIViewRepresentable {
    let model: BrowserModel

    func makeUIView(context: Context) -> WKWebView {
        model.makeWebView()
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - 网页嗅探页

struct WebSniffView: View {
    @EnvironmentObject var store: TaskStore
    @StateObject private var model = BrowserModel()
    @State private var text = ""
    @State private var showList = false
    @FocusState private var editing: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchBar
                ZStack(alignment: .top) {
                    BrowserWebView(model: model)
                        .ignoresSafeArea(edges: .bottom)
                    if model.progress > 0 && model.progress < 1 {
                        ProgressView(value: model.progress)
                            .progressViewStyle(.linear)
                    }
                }
                bottomBar
            }
            .navigationTitle("网页嗅探")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showList) {
                SniffedListSheet(items: model.found, referer: model.currentURL) { clear in
                    if clear { model.clear() }
                    showList = false
                }
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Button {
                model.webView?.goBack()
            } label: { Image(systemName: "chevron.left") }
                .disabled(!model.canGoBack)

            TextField("输入网址或搜索", text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .textFieldStyle(.roundedBorder)
                .focused($editing)
                .onSubmit {
                    editing = false
                    model.load(text)
                }
                .onChange(of: model.currentURL) { value in
                    if editing == false, value.isEmpty == false { text = value }
                }

            Button {
                if let board = UIPasteboard.general.string, board.isEmpty == false {
                    text = board
                }
            } label: { Image(systemName: "doc.on.clipboard") }

            Button {
                if model.loading { model.webView?.stopLoading() }
                else { model.load(text) }
            } label: { Image(systemName: model.loading ? "xmark" : "arrow.clockwise") }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var bottomBar: some View {
        HStack {
            Text(model.found.isEmpty ? "正在等待网页视频资源…" : "已嗅探到 \(model.found.count) 个资源")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                showList = true
            } label: {
                Label("查看", systemImage: "dot.radiowaves.left.and.right")
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.found.isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

// MARK: - 嗅探结果列表

struct SniffedListSheet: View {
    @EnvironmentObject var store: TaskStore
    @Environment(\.dismiss) private var dismiss
    let items: [SniffedMedia]
    let referer: String
    let onClose: (Bool) -> Void

    var body: some View {
        NavigationStack {
            List {
                if items.isEmpty {
                    Text("还没抓到资源，滚动播放一下页面或点一下播放按钮试试。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(item.kind.rawValue)
                                .font(.caption2)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.15))
                                .clipShape(Capsule())
                            Spacer()
                            Text(item.pageTitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Text(item.url).font(.footnote).lineLimit(3)
                        HStack(spacing: 10) {
                            if item.kind == .hls {
                                Button("下载为 MP4") {
                                    store.add(urlString: item.url, kind: .mp4, referer: referer)
                                    onClose(false)
                                }
                                .buttonStyle(.borderedProminent)
                                Button("下载为 TS") {
                                    store.add(urlString: item.url, kind: .ts, referer: referer)
                                    onClose(false)
                                }
                                .buttonStyle(.bordered)
                            } else {
                                Button("下载文件") {
                                    store.downloadDirect(urlString: item.url, referer: referer)
                                    onClose(false)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            Button {
                                UIPasteboard.general.string = item.url
                            } label: { Image(systemName: "doc.on.doc") }
                                .buttonStyle(.bordered)
                        }
                        .font(.footnote)
                        .buttonBorderShape(.capsule)
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("嗅探结果")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { onClose(false) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("清空") { onClose(true) }
                        .disabled(items.isEmpty)
                }
            }
        }
    }
}
