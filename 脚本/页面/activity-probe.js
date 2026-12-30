(async function () {
  var items = __ITEMS__;
  var PAUSE_MS = 250;
  function mimeKind(ct) {
    ct = String(ct || '').split(';')[0].trim().toLowerCase();
    if (/^video\//.test(ct) || /^(application\/(vnd\.apple\.mpegurl|x-mpegurl|dash\+xml)|audio\/x-mpegurl)$/.test(ct)) return 'video';
    if (/^(audio|image)\//.test(ct) || /^application\/(pdf|msword|vnd\.(openxmlformats-officedocument\.[\w.-]+|ms-excel|ms-powerpoint)|zip|x-rar-compressed|vnd\.rar|x-7z-compressed)$/.test(ct)) return 'doc';
    // octet-stream 只表示二进制，不证明是文档。
    return '';
  }
  function pathKind(src) {
    var path = '';
    try { path = decodeURIComponent(new URL(src, location.origin).pathname).toLowerCase(); } catch (e) { return ''; }
    if (/\.(mp4|m4v|mov|flv|mkv|webm|m3u8|mpd|ogv|mpeg|mpg|avi|wmv|ts)$/.test(path)) return 'video';
    if (/\.(pdf|docx?|pptx?|xlsx?|zip|rar|7z|txt|md|json|js|mp3|wav|m4a|png|jpe?g|gif|svg)$/.test(path)) return 'doc';
    // pluginfile.php 本身并不说明文件类型。
    return '';
  }
  function pageKind(main) {
    if (!main) return {kind:'unknown', by:'none', confidence:'low'};
    if (main.querySelector('video')) return {kind:'video', by:'video', confidence:'high'};
    var sawDoc = false, sawVideo = false;
    var nodes = main.querySelectorAll('source[src],a[href],iframe[src],embed[src],object[data]');
    for (var i = 0; i < nodes.length; i++) {
      var n = nodes[i], src = n.getAttribute('src') || n.getAttribute('href') || n.getAttribute('data') || '';
      var k = pathKind(src) || mimeKind(n.getAttribute('type'));
      if (n.tagName === 'IFRAME') {
        try {
          var u = new URL(src, location.origin);
          if ((u.hostname === 'player.vimeo.com' && /^\/video\//.test(u.pathname)) ||
              (/^(www\.)?youtube(-nocookie)?\.com$/.test(u.hostname) && /^\/embed\//.test(u.pathname))) k = 'video';
        } catch (e) {}
      }
      if (k === 'video') sawVideo = true;
      if (k === 'doc') sawDoc = true;
    }
    // 只接受播放器配置附近的媒体值，不把正文里提到 mp4 当作播放器。
    var scripts = main.querySelectorAll('script');
    for (var j = 0; j < scripts.length; j++) {
      var s = scripts[j].textContent || '';
      if (/\b(?:var|let|const)\s+playerdata\s*=\s*\{/.test(s) &&
          /["'][^"'\r\n]*\.(?:m3u8|mp4|m4v|flv)(?:[?#][^"'\r\n]*)?["']/i.test(s)) sawVideo = true;
    }
    if (sawVideo) return {kind:'video', by:'media', confidence:'medium'};
    if (sawDoc) return {kind:'doc', by:'file', confidence:'medium'};
    return {kind:'unknown', by:'none', confidence:'low'};
  }
  async function request(url, method) {
    var ctrl = new AbortController(), timer = setTimeout(function(){ctrl.abort();}, 10000);
    try {
      var r = await fetch(url, {method:method, credentials:'same-origin', mode:'same-origin', redirect:'follow', signal:ctrl.signal});
      if (r.status === 403 || r.status === 429) {
        if (r.body) r.body.cancel().catch(function(){});
        return { restricted: r.status };
      }
      var final = new URL(r.url || url, location.origin);
      if (!r.ok || final.origin !== location.origin || /\/login\//.test(final.pathname)) {
        if (r.body) await r.body.cancel();
        return null;
      }
      var mime = r.headers.get('content-type') || '', k = mimeKind(mime) || pathKind(final.href);
      // 二进制只看响应头；不下载视频、PDF 或不明文件正文。
      var html = '';
      if (method === 'GET' && !k && /^text\/html(?:;|$)/i.test(mime)) html = await r.text();
      else if (r.body) await r.body.cancel();
      return {kind:k, mime:mime.split(';')[0], html:html};
    } finally { clearTimeout(timer); }
  }
  var out = {};
  for (var b = 0; b < items.length; b++) {
    var it = items[b], rec = {kind:'unknown', by:'none', mime:'', confidence:'low'};
    if (!/^\d+$/.test(String(it.id)) || !/^[a-z][a-z0-9_]*$/i.test(String(it.mod))) { out[it.id] = rec; continue; }
    var url = '/mod/' + it.mod + '/view.php?id=' + it.id;
    try {
      // 页面正文同时提供 MIME 与内容证据；正常 HTML 路径不再重复 HEAD + GET。
      // GET 响应为二进制时 request 会立即取消 body，不下载媒体。
      var g = null;
      try { g = await request(url, 'GET'); } catch (e) {}
      if (g && g.restricted) return JSON.stringify({restricted:g.restricted});
      if (g) {
        if (g.kind) rec = {kind:g.kind, by:'mime-get', mime:g.mime, confidence:'high'};
        else if (g.html) {
          var doc = new DOMParser().parseFromString(g.html, 'text/html');
          rec = pageKind(doc.querySelector('[role="main"]') || doc.querySelector('#region-main'));
          rec.mime = g.mime;
        }
      } else {
        // 少数 GET 不可读、HEAD 仍能提供文件 MIME 的服务保留只读兜底。
        var h = null;
        try { h = await request(url, 'HEAD'); } catch (e) {}
        if (h && h.restricted) return JSON.stringify({restricted:h.restricted});
        if (h && h.kind) rec = {kind:h.kind, by:'mime', mime:h.mime, confidence:'high'};
      }
    } catch (e) { rec = {kind:'unknown', by:'error', mime:'', confidence:'low'}; }
    out[it.id] = rec;
    if (b + 1 < items.length) await new Promise(function(r){setTimeout(r, PAUSE_MS);});
  }
  return JSON.stringify(out);
})()
