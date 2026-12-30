/* ---------- 左栏：操作步骤 ---------- */
function setStep(el, done, now){
  const entering=now && !el.classList.contains('now');
  el.className = 'step' + (done ? ' done' : '') + (now ? ' now' : '');
  el.querySelector('.sn').textContent = done ? '✓' : el.dataset.n;
  if(entering && !reduceMotion() && el.animate){
    if(el._stepAnimation)el._stepAnimation.cancel();
    el._stepAnimation=el.animate([{opacity:0,translate:'-6px 0'},{opacity:1,translate:'0 0'}],
      {duration:300,easing:'cubic-bezier(.16,1,.3,1)'});
  }
}
function renderGuide(j, start = startDecision(j, startRuntime())){
  const scanning = j.state === 'scanning' || !!j.scan_proc;
  const s1 = start.edgeReady;                 /* ① Edge 已连接 */
  const s2 = start.pageReady;                 /* ② 章节/整课模式至少要课程页 */
  const busy = !!j.alive && !scanning;
  const s3 = start.scanReady;
  setStep($('st1'), s1, !s1);
  setStep($('st2'), s2, s1 && !s2 && !scanning);
  setStep($('st3'), s3, scanning || (s1 && s2 && !s3 && !busy));
  setStep($('st4'), busy, start.ok);
  $('leadLine').textContent = ['offline','record','stray','closing','stopping','starting','connecting'].includes(start.code)
    ? start.reason : scanning ? '正在更新课程清单'
    : j.state === 'attention' ? '请查看 Edge 中的提示'
    : busy ? '请留意课堂提示'
    : start.ok ? '' : start.reason;
}

/* ---------- 右栏：进度面板 ---------- */
/* 大 = 「正在看的那一讲」的进度（大数字 + 大进度条），小 = 本轮讲次进度 ——
   看视频时最关心的是"这一讲还要多久"，所以本讲进度占主位；
   "刷到第几讲"是背景信息，收到下面一行小字。空闲（没在播放）时维持原样：
   大数字显示本轮已完成数（那时没有"本讲"可显示）。 */
/* 只有真的变了才重播"换值"动效：3 秒一次轮询不该让人眼花。
   百分比把符号拆出来单独降一档（38 是主体、% 是单位），换值时也只换数字那半。 */
function setNum(el, txt, tick){
  if(!el || el.dataset.v === txt) return;
  el.dataset.v = txt;
  const m = /^(-?[\d.]+)(%?)$/.exec(txt);
  if(m && m[2]) el.innerHTML = '<span class="pn">' + m[1] + '</span><span class="pu">' + m[2] + '</span>';
  else el.textContent = txt;
  /* 时长这种"每 3 秒都在变"的数不播换值动效 —— 否则整块仪表每 3 秒抖一下。
     只给"跨了一档"的百分比/讲数播。 */
  if(tick === false) return;
  el.classList.remove('numTick'); void el.offsetWidth; el.classList.add('numTick');
}
let deckWasLive = false;
function renderHero(j){
  /* 运行中：左栏的"开机向导"已经没用了（四步全绿只是反复告诉你"做完了"），
     收起来把面积让给进度与操作。用 class 驱动，收起才是可过渡的。 */
  const ops = document.querySelector('.ops');
  if(ops) ops.classList.toggle('live', !!j.alive);
  const cur = j.current, p = j.progress || {};
  const scanning = j.state === 'scanning' || !!j.scan_proc;
  const runView = !scanning && !!j.alive && !!(cur && cur.name);
  const done = j.done_count || 0;
  const planned = j.planned || 0;
  /* 顶栏底边的细线始终 = 本轮整体完成度（它是"整场"的进度，与大面板的本讲进度是两回事） */
  const roundPct = (planned && done) ? Math.round(done / planned * 100) : 0;
  $('tbProg').style.width = (j.alive && planned) ? roundPct + '%' : '0';
  let deckPct = roundPct;
  if(runView && p.pct != null){
    setNum($('doneNum'), p.pct + '%');
    setNum($('planNum'), (p.cur != null && p.dur) ? (' ' + mmss(p.cur) + ' / ' + mmss(p.dur)) : '', false);
    $('pgCap').textContent = '本讲进度';
    deckPct = p.pct;
    $('track').className = 'track live';
  } else {
    const pct = (planned && done) ? Math.round(done / planned * 100) : 0;
    setNum($('doneNum'), runView || done ? String(done) : '—');
    setNum($('planNum'), planned ? ('/ ' + planned + ' 讲') : '/ — 讲');
    $('pgCap').textContent = runView ? '本轮已完成' : (done ? '上一轮完成' : '本轮已完成');
    deckPct = pct;
    $('track').className = 'track' + (j.alive ? ' live' : '');
  }
  /* 游标与轨道共用同一条 .6s 过渡，不会各走各的。 */
  $('bar').style.width = deckPct + '%';
  $('track').style.setProperty('--p', deckPct + '%');
  /* 未开始 → 刷课中：仪表"点亮"一次（blur 对焦 + 上浮，一次性，不循环） */
  const liveNow = !!(j.alive && runView);
  if(liveNow !== deckWasLive){
    deckWasLive = liveNow;
    const deck = $('deck');
    deck.classList.remove('lit'); void deck.offsetWidth;
    if(liveNow) deck.classList.add('lit');
  }
  if(scanning){
    /* 识别期间不显示"第 N/M 讲"—— 那会说成"正在播放某一讲"，而它只是在核对 */
    $('curLine').textContent = '正在更新清单…';
  } else if(runView){
    /* cur.index 为 0 = 后端从课程结构/页面标题**推**出来的讲次，不是引擎报的序号。
       这时硬写「第 0/3 讲」会露馅，所以只显示章节 + 讲次名（信息是真的，序号不编）。 */
    const seq = cur.index ? '<span class="tag acc">第 ' + cur.index + '/' + cur.total + ' 讲</span>' : '';
    $('curLine').innerHTML = seq +
      (cur.chapter_short ? '<span class="tag">' + esc(cur.chapter_short) + '</span>' : '') + esc(cur.name);
  } else {
    $('curLine').textContent = j.page_title || (done ? '上次播放' : '等待开始');
  }
  /* 小字行：播放中 = 本轮讲次进度；其余状态 = 占位 */
  if(runView && planned){
    const left = Math.max(planned - done, 0);
    $('pgMeta').innerHTML = '<span>本轮进度 <b class="num">' + done + ' / ' + planned + ' 讲</b></span>' +
      '<span>还剩 <b class="num">' + left + ' 讲</b></span>';
  } else if(runView){
    $('pgMeta').innerHTML = '<span>正在播放</span>';
  } else if(scanning){
    $('pgMeta').innerHTML = '<span>正在核对每一讲的完成情况</span>';
  } else {
    $('pgMeta').innerHTML = planned
      ? '<span>本轮 <b class="num">' + done + ' / ' + planned + ' 讲</b></span>'
      : '<span>本讲 <b class="num">—</b></span><span>当前进度 <b class="num">—</b></span>';
  }
}

/* ---------- 右栏：讲次清单 ---------- */
let prevStatus = {}, lastItemsKey = null;
function statusCls(st){
  if(st === '已完成') return 'done';
  if(st === '播放中' || st === '进行中') return 'play';
  if(st === '等待中' || st === '未开始') return 'wait';
  if(st === '中断' || st === '已停止') return 'wait';
  if(/失败/.test(st)) return 'fail';
  return 'bad';
}
/* r75 列表原位交接：按稳定键复用行节点，只更新真变化的字段；移动过的行用 FLIP
   从旧位置滑到位，新行短距入场（280/400ms + cubic-bezier(.16,1,.3,1)）。
   以前是整表重建 —— 内容没变的行也换新节点：悬停态丢、进度微条
   从头画、换讲时行序变化直接跳。重复键用出现序号消歧（同秒同名记录不丢）。 */
function patchRows(ul, entries, keyOf, paint){
  const reduce = window.matchMedia && matchMedia('(prefers-reduced-motion:reduce)').matches;
  const before = new Map(), pos = new Map();
  Array.from(ul.children).forEach(li => {
    if(li.dataset.k == null){ li.remove(); return; }   // 空态/骨架行不进交接，先清掉
    before.set(li.dataset.k, li);
    pos.set(li, li.getBoundingClientRect().top);
  });
  const used = new Set(), rows = [], seen = new Map();
  entries.forEach((en, i) => {
    const base = String(keyOf(en, i));
    const occ = seen.get(base) || 0; seen.set(base, occ + 1);
    const k = base + '#' + occ;
    let li = before.get(k);
    const fresh = !li;
    if(fresh){ li = document.createElement('li'); li.dataset.k = k; }
    used.add(li);
    paint(li, en, i, fresh, base);
    rows.push(li);
  });
  before.forEach(li => { if(!used.has(li)) li.remove(); });
  const frag = document.createDocumentFragment();
  rows.forEach(li => frag.appendChild(li));   // appendChild 把旧节点按新顺序搬位
  ul.appendChild(frag);
  if(reduce || !liAnimate()) return;
  let fi = 0;
  rows.forEach(li => {
    const top0 = pos.get(li);
    if(top0 == null){
      li.animate([{opacity:0, translate:'0 6px'},{opacity:1, translate:'0 0'}],
        {duration:400, delay:Math.min(fi++,5)*30, easing:'cubic-bezier(.16,1,.3,1)', fill:'backwards'});
    } else {
      const d = top0 - li.getBoundingClientRect().top;
      if(Math.abs(d) > .5 && Math.abs(d) < 180)
        li.animate([{translate:'0 ' + d + 'px'},{translate:'0 0'}],
          {duration:280, easing:'cubic-bezier(.16,1,.3,1)'});
    }
  });
}
function liAnimate(){ return !!Element.prototype.animate; }

function itemKeyOf(it, i){
  return it.id || (it.name + '|' + (it.index == null ? i : it.index) + '|' + (it.chapter || ''));
}
function renderItems(j){
  const items = j.items || [];
  /* 识别中：放三行骨架脉冲，而不是"空插画 + 一句灰字"。
     等待本身要有"在干活"的样子 —— 否则用户分不清是在核对还是卡住了。 */
  if(j.state === 'scanning' || !!j.scan_proc){
    const sk = '<li class="skelrow"><span class="sk1"></span><span class="sk2"></span><span class="sk3"></span></li>';
    $('items').innerHTML = sk + sk + sk;
    if($('itemsCnt')) $('itemsCnt').textContent = '';
    lastItemsKey = null;
    return;
  }
  // 后端 JSON 里的 time 每轮都变，但清单内容通常没变；没变就不动 DOM。
  const itemsKey = items.map(it => it.name + '|' + it.status + '|' + (it.pct || 0)).join('~');
  if(itemsKey === lastItemsKey) return;
  lastItemsKey = itemsKey;
  const cnt = $('itemsCnt');
  if(!items.length){
    $('items').innerHTML = '<li class="empty">' + ILLO.items +
      '<span>暂无讲次</span></li>';
    prevStatus = {};
    if(cnt) cnt.textContent = '';
    return;
  }
  patchRows($('items'), items, itemKeyOf, (li, it, i, fresh, base) => {
    const cls = statusCls(it.status);
    const done = cls === 'done', play = cls === 'play';
    const wantCls = 'item ' + cls;
    if(li.className !== wantCls) li.className = wantCls;
    let ic = li.querySelector('.ic'), nm = li.querySelector('.nm'), st = li.querySelector('.st');
    if(!ic){
      li.innerHTML = '<span class="ic"></span><span class="nm"></span><span class="st"></span>';
      ic = li.querySelector('.ic'); nm = li.querySelector('.nm'); st = li.querySelector('.st');
    }
    /* 完成那一刻图标弹一次；判定按稳定键（原来按名字，重名讲会互相误触） */
    const was = prevStatus[base];
    ic.className = 'ic' + (done && was && was !== '已完成' ? ' pop' : '');
    const icoKey = done ? 'done' : play ? 'run' : (cls === 'fail' ? 'fail' : (cls === 'wait' ? 'wait' : 'bad'));
    if(ic.dataset.ico !== icoKey){ ic.dataset.ico = icoKey; ic.innerHTML = ICON[icoKey]; }
    if(nm.textContent !== it.name) nm.textContent = it.name || '';
    /* 状态文字真的变了才重建 st；播放中的微进度条只改 width（.6s 过渡在 CSS） */
    const stTxt = it.status || '';
    const txt = done ? '已完成'
      : (it.pct ? esc(stTxt) + '<i class="micro"><b></b></i>' : esc(stTxt));
    if(st.dataset.v !== txt){ st.dataset.v = txt; st.innerHTML = txt; }
    const mb = st.querySelector('.micro b');
    if(mb) mb.style.width = Math.max(0, Math.min(100, it.pct)) + '%';
  });
  prevStatus = {};
  items.forEach((it, i) => { prevStatus[String(itemKeyOf(it, i))] = it.status; });
  if(cnt) swapText(cnt, items.length ? (items.length + ' 讲') : '');
}

/* ---------- 右栏：时间轴 ---------- */
let lastFeedKey = '', lastFeedFullKey = null;
function renderFeed(j){
  /* 识别中同样给骨架：这一块在核对期间本来就没有新动态，空着会以为是坏了。 */
  if((j.state === 'scanning' || !!j.scan_proc) && !(j.feed || []).length){
    const sk = '<li class="skelrow"><span class="sk1"></span><span class="sk2"></span><span class="sk3"></span></li>';
    $('feed').innerHTML = sk + sk + sk;
    if($('feedCnt')) $('feedCnt').textContent = '';
    lastFeedFullKey = null;
    return;
  }
  const feed = (j.feed || []).slice(-10).reverse();
  const fullKey = feed.map(f => f.time + '|' + f.text + '|' + f.tone).join('~');
  if(fullKey === lastFeedFullKey) return;
  lastFeedFullKey = fullKey;
  const cnt = $('feedCnt');
  if(!feed.length){
    $('feed').innerHTML = '<li class="empty">' + ILLO.feed +
      '<span>暂无动态</span></li>';
    lastFeedKey = '';
    if(cnt) cnt.textContent = '0 条';
    return;
  }
  const feedFirst = lastFeedKey === '';
  const rmReduce = window.matchMedia && matchMedia('(prefers-reduced-motion:reduce)').matches;
  patchRows($('feed'), feed, (f) => f.time + '|' + f.text, (li, f, i, fresh) => {
    const tone = ['ok','warn','err','info'].indexOf(f.tone) >= 0 ? f.tone : 'info';
    const wantCls = 'frow ' + tone;
    if(li.className !== wantCls) li.className = wantCls;
    let ft = li.querySelector('.ft'), fd = li.querySelector('.fd'), fx = li.querySelector('.fx');
    if(!fx){
      li.innerHTML = '<span class="ft num"></span><span class="fd"></span><span class="fx"></span>';
      ft = li.querySelector('.ft'); fd = li.querySelector('.fd'); fx = li.querySelector('.fx');
    }
    if(ft.textContent !== String(f.time || '')) ft.textContent = f.time || '';
    const message=LiruInterface.message(f.text);
    const want=esc(message.detail ? message.title : message.text)+(message.detail ? '<button class="retry" type="button" data-detail="1">详细原因</button>' : '');
    li._detail=message.detail;
    if(fx.dataset.v !== want){ fx.dataset.v = want; fx.innerHTML = want; }
    /* 新动态的圆点点亮一次（#145 Timeline 的语言）；首屏不弹，只弹增量 */
    if(fresh && !feedFirst && !rmReduce && li.animate)
      fd.animate([{transform:'scale(.3)',opacity:0},{transform:'scale(1)',opacity:1}],
        {duration:280, easing:'cubic-bezier(.16,1,.3,1)'});
  });
  lastFeedKey = feed.length ? feed[0].time + feed[0].text : '';
  if(cnt) swapText(cnt, feed.length + ' 条');
}
$('feed').addEventListener('click', (e) => {
  const detail=e.target.closest('[data-detail]');
  if(detail)return LiruInterface.showDetails(detail.closest('.frow')._detail);
  const b = e.target.closest('[data-retry]');
  if(b) act('/api/start', $('btnStart'), '正在重新开始…', scopeSel);
});

/* ---------- 折叠（讲次清单 / 最近动态） ----------
   行数一多，这两块会拖得很长。标题是一颗可点的开关：点一下把清单收起来，
   右侧计数（"N 讲 / N 条"）仍会告诉你里面有几条，不必展开就能心里有数。
   折叠状态存 localStorage（跨刷新记住）；隐私模式读不到就回退默认展开，绝不报错。 */
function foldPref(id){
  try { if (typeof localStorage !== 'undefined') return localStorage.getItem(id); } catch(e){}
  return null;
}
function setFoldPref(id, v){
  try { if (typeof localStorage !== 'undefined') localStorage.setItem(id, v); } catch(e){}
}
function applyFold(btnId, wrapId, folded){
  const btn = $(btnId), wrap = $(wrapId);
  if(!btn || !wrap) return folded;
  btn.classList.toggle('folded', folded);
  btn.setAttribute('aria-expanded', folded ? 'false' : 'true');
  if(folded && wrap.contains(document.activeElement))btn.focus();
  wrap.inert=folded;wrap.setAttribute('aria-hidden',String(folded));
  wrap.classList.toggle('folded', folded);
  return folded;
}
function toggleFold(btnId, wrapId){
  const wrap = $(wrapId);
  const next = wrap ? !wrap.classList.contains('folded') : true;
  applyFold(btnId, wrapId, next);
  setFoldPref(btnId, next ? '1' : '0');
  return next;
}
/* 恢复上次的折叠状态（默认展开） */
[['foldItems','itemsWrap'], ['foldFeed','feedWrap']].forEach(([b, w]) => {
  const bEl = $(b);
  if(bEl) bEl.addEventListener('click', () => toggleFold(b, w));
  applyFold(b, w, foldPref(b) === '1');
});
