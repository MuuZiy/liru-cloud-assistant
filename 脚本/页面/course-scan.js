(async function () {
  function abs(u) { try { return new URL(u, location.href).href; } catch (e) { return u || ''; } }
  function txt(el) { return (el && el.textContent || '').replace(/\s+/g, ' ').trim(); }
  function courseId() {
    var here = new URL(location.href);
    if (/\/course\/view\.php$/.test(here.pathname) && /^\d+$/.test(here.searchParams.get('id') || '')) return here.searchParams.get('id');
    if (window.M && M.cfg && /^\d+$/.test(String(M.cfg.courseId || ''))) { return String(M.cfg.courseId); }
    var links = document.querySelectorAll('.breadcrumb a[href*="course/view.php"], a[href*="course/view.php"]');
    for (var i = 0; i < links.length; i++) {
      try {
        var u = new URL(links[i].getAttribute('href'), location.href), id = u.searchParams.get('id') || '';
        if (u.origin === location.origin && /\/course\/view\.php$/.test(u.pathname) && /^\d+$/.test(id)) return id;
      } catch (e) {}
    }
    return '';
  }
  // 活动图标：平台对"这个活动里装的是什么"的结论
  function iconOf(li) {
    var img = li.querySelector('img[data-region="activity-icon"]') || li.querySelector('img.activityicon');
    if (!img) { return { src: '', file: '', plugin: '' }; }
    var src = img.getAttribute('src') || '';
    var file = (src.match(/\/f\/([a-z0-9]+)/i) || [])[1] || '';
    if (!file) {
      try { file = (new URL(src, location.origin).searchParams.get('image') || '').replace(/^f\//, ''); } catch (e) {}
    }
    var plugin = '';
    var pm = src.match(/theme\/image\.php\/[^\/]+\/([^\/]+)\//i);
    if (pm && pm[1] !== 'core') { plugin = pm[1]; }
    return { src: src, file: file.toLowerCase(), plugin: plugin.toLowerCase() };
  }
  // 完成状态：三种平台原生标记，按可靠性依次尝试
  function completionOf(li) {
    var stateNode = li.matches('[data-completionstate]') ? li : li.querySelector('[data-completionstate]');
    if (stateNode) {
      var state = stateNode.getAttribute('data-completionstate');
      if (state === '0' || state === '1' || state === '2') return {done:state !== '0', tracked:true, by:'state'};
    }
    var dd = li.querySelector('.completion-dropdown');
    if (dd) {
      var t = txt(dd);
      if (/^完成/.test(t)) { return { done: true, tracked: true, by: 'dropdown' }; }
      if (/^待办/.test(t)) { return { done: false, tracked: true, by: 'dropdown' }; }
      return { done: null, tracked: true, by: 'dropdown' };
    }
    var btn = li.querySelector('[data-action="toggle-manual-completion"]');
    if (btn) {
      var tt = String(btn.getAttribute('data-toggletype') || '');
      if (/undo/.test(tt)) { return { done: true, tracked: true, by: 'manual' }; }
      if (/mark-done/.test(tt)) { return { done: false, tracked: true, by: 'manual' }; }
      return { done: null, tracked: true, by: 'manual' };
    }
    var info = li.querySelector('[data-region="completion-info"]');
    if (info) {
      var it = txt(info);
      if (it === '完成') { return { done: true, tracked: true, by: 'info' }; }
      if (it === '标记完成') { return { done: false, tracked: true, by: 'info' }; }
      if (it) { return { done: null, tracked: true, by: 'info' }; }
    }
    return { done: null, tracked: false, by: 'none' };
  }
  // 标题：去掉 accesshide 里的"资源库文件/讨论区"等副标题
  function cleanTitle(a) {
    var inst = a.querySelector('.instancename');
    if (inst) {
      var clone = inst.cloneNode(true);
      var hid = clone.querySelectorAll('.accesshide');
      for (var k = 0; k < hid.length; k++) { hid[k].parentNode.removeChild(hid[k]); }
      var t = txt(clone);
      if (t) { return t; }
    }
    return txt(a);
  }
  var seen = new Set();
  var sectionSelector = 'li.section, div.section, .course-section';
  var activitySelector = 'li.activity[id^="module-"], li[data-for="cmitem"][data-id]';
  function collect(scope, sectionOnly) {
    var arr = [];
    var nodes = scope.querySelectorAll(activitySelector);
    for (var i = 0; i < nodes.length; i++) {
      var li = nodes[i];
      if (sectionOnly && li.closest(sectionSelector) !== scope) continue;
      var domId = (li.id.match(/^module-(\d+)$/) || [])[1] || li.getAttribute('data-id') || '';
      if (!/^\d+$/.test(domId) || seen.has(domId)) continue;
      var links = li.querySelectorAll('a[href*="/mod/"][href*="view.php"]');
      var a = null, target = null, hm = null;
      for (var k = 0; k < links.length; k++) {
        if (links[k].closest(activitySelector) !== li) continue;
        try {
          var candidate = new URL(links[k].getAttribute('href'), location.href);
          var match = candidate.pathname.match(/\/mod\/([a-z][a-z0-9_]*)\/view\.php$/i);
          if (candidate.origin !== location.origin || !match || candidate.searchParams.get('id') !== domId) continue;
          a = links[k]; target = candidate; hm = match; break;
        } catch (e) {}
      }
      // 限制说明中的前置活动链接不是本卡片；不猜测被锁定活动的入口。
      if (!a) continue;
      var activityId = domId;
      var mod = hm[1].toLowerCase();
      if (mod === 'label') { continue; }
      seen.add(activityId);
      var ic = iconOf(li);
      var cp = completionOf(li);
      arr.push({
        id: activityId, title: cleanTitle(a), mod: mod, url: target.href,
        icon: ic.src, iconFile: ic.file, iconPlugin: ic.plugin,
        className: li.className || '', activityName: li.getAttribute('data-activityname') || '',
        done: cp.done, tracked: cp.tracked, doneBy: cp.by
      });
    }
    return arr;
  }
  var cid = courseId();
  if (!cid) { return JSON.stringify({ status: 'NOCOURSE' }); }
  var html, code = 0;
  var ctrl = new AbortController(), timer = setTimeout(function(){ctrl.abort();}, 12000);
  try {
    var resp = await fetch('/course/view.php?id=' + cid, { credentials: 'same-origin', mode: 'same-origin', signal: ctrl.signal });
    code = resp.status;
    var final = new URL(resp.url || '/course/view.php?id=' + cid, location.origin);
    if (!resp.ok || final.origin !== location.origin || !/\/course\/view\.php$/.test(final.pathname) || final.searchParams.get('id') !== cid) {
      if (resp.body) await resp.body.cancel();
      return JSON.stringify({status:resp.ok ? 'WRONGPAGE' : 'HTTPERR', code:code});
    }
    html = await resp.text();
  } catch (e) { return JSON.stringify({status:'HTTPERR', code:code}); }
  finally { clearTimeout(timer); }
  var doc = new DOMParser().parseFromString(html, 'text/html');
  if (doc.querySelector('form#login, form[action*="/login/index.php"]')) return JSON.stringify({status:'LOGIN'});
  var bodyCourse = ((doc.body && doc.body.className || '').match(/(?:^|\s)course-(\d+)(?:\s|$)/) || [])[1];
  if (bodyCourse && bodyCourse !== cid) return JSON.stringify({status:'WRONGCOURSE'});
  var out = [];
  var secEls = doc.querySelectorAll(sectionSelector);
  for (var s = 0; s < secEls.length; s++) {
    var sec = secEls[s];
    var name = String(sec.getAttribute('data-sectionname') || '').trim();
    if (!name) { name = txt(sec.querySelector('.sectionname, h3, h2')); }
    var items = collect(sec, true);
    if (items.length) { out.push({ id: sec.getAttribute('data-id') || sec.id || '', name: name || ('第 ' + (s + 1) + ' 部分'), url: '', items: items }); }
  }
  if (!out.length) {
    var all = collect(doc);
    if (all.length) { out.push({ name: txt(doc.querySelector('h1')) || '全部讲次', url: '', items: all }); }
  }
  if (!out.length) { return JSON.stringify({ status: 'EMPTY' }); }
  var here = new URL(location.href), cur = /\/mod\/[^/]+\/view\.php$/.test(here.pathname) ? here.searchParams.get('id') || '' : '';
  if (!/^\d+$/.test(cur)) cur = '';
  return JSON.stringify({ status: 'OK', courseid: cid, origin: location.origin, current: cur, sections: out });
})()
