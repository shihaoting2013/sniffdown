import SafariServices

/// Safari Web Extension 的原生桥（本 App 的嗅探、下载逻辑都在主 App 里，这里只做最小实现）
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: ["ok": true]]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }
}
