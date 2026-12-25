// 页面内嗅探：网络请求记录 + DOM 视频标签 + 常见播放器全局变量
(function () {
  function abs(u) {
    try { return new URL(u, location.href).href; } catch (e) { return null; }
  }

  function looksLikeVideo(url) {
    if (!url) return false;
    const clean = url.split('#')[0].toLowerCase();
    return /\.(m3u8|mp4|m4v|mov|flv|ts|mpd)(\?|$)/.test(clean) ||
      clean.indexOf('.m3u8') > -1 ||
      clean.indexOf('/hls/') > -1 ||
      clean.indexOf('playlist.m3u8') > -1;
  }

  function collect() {
    const found = new Map();
    function push(url, type, note) {
      const full = abs(url);
      if (!full || full.indexOf('data:') === 0 || full.indexOf('blob:') === 0) return;
      if (!looksLikeVideo(full)) return;
      if (!found.has(full)) found.set(full, { url: full, type: type, note: note || '' });
    }

    try {
      performance.getEntriesByType('resource').forEach(function (entry) {
        push(entry.name, guessType(entry.name), '网络请求');
      });
    } catch (e) {}

    document.querySelectorAll('video').forEach(function (v) {
      if (v.currentSrc) push(v.currentSrc, guessType(v.currentSrc), 'video 标签');
      if (v.src) push(v.src, guessType(v.src), 'video 标签');
      v.querySelectorAll('source').forEach(function (s) {
        if (s.src) push(s.src, guessType(s.src), 'source 标签');
      });
    });

    document.querySelectorAll('a[href]').forEach(function (a) {
      if (looksLikeVideo(a.href)) push(a.href, guessType(a.href), '页面链接');
    });

    try {
      if (window.hls && window.hls.url) push(window.hls.url, 'm3u8', 'HLS 实例');
    } catch (e) {}

    return Array.from(found.values());
  }

  function guessType(url) {
    const clean = (url || '').toLowerCase();
    if (clean.indexOf('.m3u8') > -1) return 'm3u8';
    if (clean.indexOf('.mp4') > -1) return 'mp4';
    if (clean.indexOf('.ts') > -1) return 'ts';
    if (clean.indexOf('.mpd') > -1) return 'mpd';
    return 'video';
  }

  function reply() {
    return { items: collect(), page: location.href, title: document.title || '' };
  }

  try {
    browser.runtime.onMessage.addListener(function (message, sender, sendResponse) {
      if (message && message.action === 'scan') {
        sendResponse(reply());
      }
    });
  } catch (e) {}

  window.__sniffScan = reply;
})();
