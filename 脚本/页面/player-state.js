(function () {
  var v = document.querySelector('video');
  var st = { hasVideo: false, current: 0, duration: 0, paused: true, ended: false, rate: 1, dialog: false, completed: false, completedKnown: false, platPct: null, activityId: '', href: location.href };
  // 另一个播放器已在播放时，不应再对第一个播放器发输入，也不应清除媒体。
  st.otherPlaying = Array.from(document.querySelectorAll('video,audio')).some(function(media) {
    return media !== v && media.paused === false && media.ended === false;
  });
  if (v) {
    st.hasVideo = true;
    st.current  = v.currentTime || 0;
    st.duration = v.duration || 0;
    st.paused   = !!v.paused;
    st.ended    = !!v.ended;
    st.rate     = v.playbackRate || 1;
  }
  // 所有阶段使用同一份观察。只有可见弹窗才读提示文字，背景说明不能证明正在等待。
  st.documentTime = performance.timeOrigin;
  st.sampleMs = window.performance.now();
  st.seeking = !!(v && v.seeking);
  st.visible = document.visibilityState === 'visible';
  function shown(n) {
    var r = n.getBoundingClientRect();
    if (r.width < 10 || r.height < 8) return false;
    for (var a=n; a; a=a.parentElement) {
      var s = window.getComputedStyle(a);
      if (a.hidden || a.getAttribute('aria-hidden') === 'true' || s.display === 'none' ||
          s.visibility === 'hidden' || s.opacity === '0') return false;
    }
    return true;
  }
  var modalSelector = '[role="dialog"],[role="alertdialog"],[aria-modal="true"],dialog[open],.modal.show,.moodle-dialogue,.modal-dialog,.layui-layer,.swal2-popup';
  var modals = document.querySelectorAll(modalSelector);
  var controls = 'button,[role="button"],a';
  var candidates = new Set();
  function inspect(n, inModal) {
    var text = (n.textContent || '').replace(/\s+/g,'');
    if (!/^按住(确认|通过)$/.test(text) || !shown(n)) return;
    var button = n.closest(controls);
    if (!inModal) {
      // 旧播放器用自定义 div。只接受带考勤提示的浮层，排除教程里的孤立文字。
      var box = n.parentElement;
      while (box && box !== document.body) {
        if (/^(fixed|absolute)$/.test(getComputedStyle(box).position) &&
            /考勤确认|学习确认|确认你仍在观看|请长按/.test(box.innerText || '')) break;
        box = box.parentElement;
      }
      if (!box || box === document.body) return;
    }
    if (!button && n.children.length) return;
    candidates.add(button || n);
  }
  for (var m=0; m<modals.length; m++) {
    var modal = modals[m];
    if (!shown(modal)) continue;
    var prompt = (modal.innerText || '').replace(/\s+/g,'');
    if (!/考勤确认|学习确认|请长按|按住确认|按住通过|确认你仍在观看/.test(prompt)) continue;
    if (/^(?:考勤|学习)(?:确认|校验)?(?:已通过|成功|完成|已完成)[!！。]?$/.test(prompt)) continue;
    st.dialog = true;
    modal.querySelectorAll(controls+',div,span,p').forEach(function(n){inspect(n,true);});
  }
  if (!st.dialog && document.body && /按\s*住/.test(document.body.textContent || '')) {
    document.querySelectorAll(controls+',div,span,p').forEach(function(n){
      if (!n.children.length && !n.closest(modalSelector)) inspect(n,false);
    });
  }
  if (candidates.size) st.dialog = true;
  if (candidates.size === 1) {
    var hold = candidates.values().next().value;
    var rect = hold.getBoundingClientRect();
    var x = Math.round(rect.left+rect.width/2), y = Math.round(rect.top+rect.height/2);
    var topNode = document.elementFromPoint(x,y);
    if (shown(hold) && !hold.disabled && !hold.closest('[inert],[aria-disabled="true"]') &&
        topNode && hold.contains(topNode)) {
      st.holdX = x; st.holdY = y;
    }
  }
  // 当前页面是哪个活动（供调用方校验"确实切到目标讲了"，别把上一讲的状态当成本讲的）
  var activityUrl = new URL(location.href), activityId = activityUrl.searchParams.get('id') || '';
  st.activityId = /^\/mod\/[a-z][a-z0-9_]*\/view\.php$/.test(activityUrl.pathname) &&
      activityUrl.searchParams.getAll('id').length === 1 && /^\d+$/.test(activityId) ? activityId : '';
  var main = document.querySelector('[role="main"]') || document.querySelector('#region-main') || document.body;
  __JUDGE__
  // 平台记录的**真实观看进度**：优先读插件卡片的专用节点（.num-bfjd），
  // 比全文正则更稳：不会咬到"需要达到100%"这类说明文字，也省一次整段文本扫描。
  // 读不到再退回"我的播放进度"文本匹配（其它插件/主题的兜底）。
  var platRoot = main || document;
  var platEl = platRoot.querySelector('.fsresource-info .num-bfjd, .num-bfjd');
  if (platEl) {
    // 只取第一个数字：元素里若出现 "0 / 100" 这类文本，直接剥非数字会拼成 0100。
    var pm = (platEl.textContent || '').match(/(\d+(?:\.\d+)?)/);
    var pv = pm ? parseFloat(pm[1]) : NaN;
    if (!isNaN(pv) && pv >= 0 && pv <= 100) { st.platPct = pv; }
  }
  if (st.platPct === null) {
    var mPlat = ((main && main.textContent) || '').replace(/\s+/g, ' ').match(/我的播放进度[\s:：]{0,4}?(\d{1,3}(?:\.\d+)?)\s*[%％]/);
    st.platPct = mPlat ? parseFloat(mPlat[1]) : null;
  }
  // 只有唯一播放器与唯一明确为零的进度卡片才允许自动刷新。正文、分数和缺失值仅供展示。
  st.zeroCard = !!(v && platEl && st.platPct === 0 && /^\s*0(?:\.0+)?\s*[%％]?\s*$/.test(platEl.textContent) &&
      platRoot.querySelectorAll('.num-bfjd').length === 1 && document.querySelectorAll('video').length === 1);
  st.startDelayMs = 0;
  if (st.zeroCard && st.paused && !st.ended) {
    // load 之后播放器仍可能在装配。只为新页面留出短暂缓冲，不能据此认定网站已开始计时。
    var nav = window.performance.getEntriesByType('navigation')[0];
    if (nav && nav.loadEventEnd > 0) {
      st.startDelayMs = Math.max(0, Math.ceil(nav.loadEventEnd + 2500 - st.sampleMs));
    } else if (document.readyState !== 'complete') {
      st.startDelayMs = 2500;
    }
  }
  // 专用数字优先。尚未到 100% 时，旁边其它活动的完成标记不能覆盖本讲进度。
  var jc = st.platPct === null ? judgeCompletion(document, main) : st.platPct >= 100;
  st.completed = jc === true;
  st.completedKnown = jc !== null;
  return JSON.stringify(st);
})()
