const listEl = document.getElementById('list');
const hintEl = document.getElementById('hint');

function escapeHtml(text) {
  return String(text).replace(/[&<>"]/g, function (ch) {
    return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[ch];
  });
}

function render(items) {
  listEl.innerHTML = '';
  if (!items || items.length === 0) {
    hintEl.textContent = '没嗅到视频。先播放一下网页里的视频，再点「重新嗅探」。';
    return;
  }
  hintEl.textContent = '共找到 ' + items.length + ' 个视频资源';
  items.forEach(function (item) {
    const li = document.createElement('li');
    li.className = 'item';
    const kind = item.type || 'video';
    const canCopy = kind !== 'mpd';
    li.innerHTML =
      '<div class="url"><span class="badge">' + escapeHtml(kind.toUpperCase()) + '</span>' +
      escapeHtml(item.url) + '</div>' +
      '<div class="row">' +
      (canCopy ? '<button data-url="' + escapeHtml(item.url) + '">发到 App 下载</button>' : '') +
      '<button class="ghost" data-copy="' + escapeHtml(item.url) + '">复制链接</button>' +
      '</div>';
    listEl.appendChild(li);
  });
}

function scan() {
  hintEl.textContent = '正在扫描当前网页…';
  browser.tabs.query({ active: true, currentWindow: true }).then(function (tabs) {
    const tab = tabs[0];
    if (!tab || !tab.id) { hintEl.textContent = '拿不到当前标签页'; return; }
    browser.tabs.sendMessage(tab.id, { action: 'scan' }).then(function (data) {
      if (data && data.items) { render(data.items); return; }
      throw new Error('no data');
    }).catch(function () {
      browser.scripting.executeScript({
        target: { tabId: tab.id },
        func: function () {
          const found = [];
          const seen = {};
          const add = function (u) {
            if (!u || seen[u]) return;
            seen[u] = 1;
            found.push({ url: u, type: /m3u8/i.test(u) ? 'm3u8' : (/\.mp4/i.test(u) ? 'mp4' : 'video') });
          };
          try {
            performance.getEntriesByType('resource').forEach(function (e) {
              if (/\.(m3u8|mp4|ts|m4v|flv)(\?|$)/i.test(e.name) || /\.m3u8/i.test(e.name)) add(e.name);
            });
          } catch (err) {}
          document.querySelectorAll('video, video source').forEach(function (v) {
            if (v.currentSrc) add(v.currentSrc);
            if (v.src) add(v.src);
          });
          return found;
        }
      }).then(function (results) {
        const items = (results && results[0] && results[0].result) || [];
        render(items);
      }).catch(function (error) {
        hintEl.textContent = '扫描失败：' + error;
      });
    });
  });
}

listEl.addEventListener('click', function (event) {
  const target = event.target;
  if (!target || target.tagName !== 'BUTTON') return;
  const url = target.getAttribute('data-url');
  const copy = target.getAttribute('data-copy');
  if (url) {
    browser.runtime.sendMessage({ action: 'openApp', url: url }).then(function () {
      target.textContent = '已发送';
    }).catch(function () {
      browser.tabs.create({ url: 'sniffdown://download?url=' + encodeURIComponent(url) });
    });
  } else if (copy) {
    navigator.clipboard.writeText(copy).then(function () {
      target.textContent = '已复制';
    });
  }
});

document.getElementById('rescan').addEventListener('click', scan);
scan();
