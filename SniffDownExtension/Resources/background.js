// 后台：接收 popup 或页面内容，统一处理“发到 App”
browser.runtime.onMessage.addListener(function (message, sender, sendResponse) {
  if (message && message.action === 'openApp' && message.url) {
    const target = 'sniffdown://download?url=' + encodeURIComponent(message.url);
    browser.tabs.create({ url: target }).then(function () {
      sendResponse({ ok: true });
    }).catch(function (error) {
      sendResponse({ ok: false, error: String(error) });
    });
    return true;
  }
  return false;
});
