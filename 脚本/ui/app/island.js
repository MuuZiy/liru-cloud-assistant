const $ = id => document.getElementById(id);

/* ---------- 小工具 ---------- */
const esc = s => String(s == null ? '' : s).replace(/[&<>"']/g,
  c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const mmss = s => {
  s = Math.floor(s || 0);
  const h = Math.floor(s/3600), m = Math.floor(s%3600/60), x = s%60;
  return (h ? h+':' : '') + String(m).padStart(h?2:1,'0') + ':' + String(x).padStart(2,'0');
};
const shortName = n => (n || '').replace(/-(教学视频|课件|作业|测验)$/, '');
/* 讲次状态图标：视框 20、渲染 20px ⇒ 1:1，描边 1.5 就是渲染 1.5px，
   正好对上条目名称的 400 字重。同一图标集**只用一个描边粗细**，混着写会显得不齐。
   唯一例外是 done：它是实心圆上的"挖空"对勾，挖空描边按惯例要比描边型图标重一档。 */
const ICON = {
  done:'<svg viewBox="0 0 20 20" fill="none" aria-hidden="true"><circle cx="10" cy="10" r="9" fill="currentColor"/><path d="M6.1 10.3l2.5 2.5L13.9 7.5" stroke="#fff" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"/></svg>',
  run :'<svg viewBox="0 0 20 20" fill="none" aria-hidden="true"><circle cx="10" cy="10" r="8.6" stroke="currentColor" stroke-width="1.5" opacity=".38"/><circle cx="10" cy="10" r="4.1" fill="currentColor"/></svg>',
  wait:'<svg viewBox="0 0 20 20" fill="none" aria-hidden="true"><circle cx="10" cy="10" r="8.4" stroke="currentColor" stroke-width="1.5"/></svg>',
  bad :'<svg viewBox="0 0 20 20" fill="none" aria-hidden="true"><circle cx="10" cy="10" r="9" fill="currentColor" opacity=".18"/><path d="M10 5.6v5.2" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"/><circle cx="10" cy="14.1" r="1.05" fill="currentColor"/></svg>',
  fail:'<svg viewBox="0 0 20 20" fill="none" aria-hidden="true"><circle cx="10" cy="10" r="8.4" stroke="currentColor" stroke-width="1.5"/><path d="M7.3 7.3l5.4 5.4M12.7 7.3l-5.4 5.4" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"/></svg>'
};
/* 空状态插画：纯几何、单色、零外部请求。
   内部 opacity 别调太低：底色本身已经是很淡的灰（--ink-48），再叠一层低透明度
   最终会淡到几乎看不见，看起来像渲染残影而不是插画。 */
const ILLO = {
  items:'<svg class="illo" viewBox="0 0 48 48" fill="none" aria-hidden="true">' +
    '<rect x="6" y="10" width="36" height="23" rx="6.5" stroke="currentColor" stroke-width="1.6" opacity=".55"/>' +
    '<path d="M20.6 16.6v10l8.6-5z" fill="currentColor" opacity=".75"/>' +
    '<rect x="12" y="37.5" width="24" height="3" rx="1.5" fill="currentColor" opacity=".28"/>' +
    '<rect x="12" y="37.5" width="10" height="3" rx="1.5" fill="currentColor" opacity=".68"/></svg>',
  feed:'<svg class="illo" viewBox="0 0 48 48" fill="none" aria-hidden="true">' +
    '<path d="M15 12v24" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" opacity=".38"/>' +
    '<circle cx="15" cy="13" r="3" fill="currentColor" opacity=".68"/>' +
    '<circle cx="15" cy="24" r="3" fill="currentColor" opacity=".48"/>' +
    '<circle cx="15" cy="35" r="3" fill="currentColor" opacity=".30"/>' +
    '<rect x="23" y="10.5" width="19" height="4" rx="2" fill="currentColor" opacity=".38"/>' +
    '<rect x="23" y="21.5" width="14" height="4" rx="2" fill="currentColor" opacity=".30"/>' +
    '<rect x="23" y="32.5" width="17" height="4" rx="2" fill="currentColor" opacity=".22"/></svg>'
};

function shortWarn(t){const m=LiruInterface.message(t);return m.detail ? m.title : m.text;}

/* ---------- 胶囊弹窗 ---------- */
/* 岛内文本按「段」渲染：
   每段有稳定的 k（骨架）和会变的 v。
     · v 变了的段才动 DOM；
     · 带 t:1 的段（百分比、时长这类数字）变化 → 只播 segTick（段内小动）；
     · 不带 t 的段（讲次名、状态词）变化 → 说明换讲了/换状态了 → 才走整行 swap 分镜。
   这样同一讲里 38%→41%，屏幕上动的只有那三个数字。 */
let notice = null, manualOpen = false, manualCloseTimer = null, notifyTimer = null;
const SEG_TICK = {pct:1, time:1, txt:1};
const S = (k, v, tick) => ({k:k, v:v, t:!!tick});
const segsOf = (brief, full) => ({segs:[S('txt', brief)], segsFull:[S('txt', full || brief)]});

function islandData(j){
  const cur = j.current || {}, p = j.progress || {}, wk = cur.week;
  /* index 为 0 = 后端从页面标题/课程结构**推**出来的讲次，不是引擎报的序号。
     这时只能显示讲次名；硬写「第 0/2 讲」是错的（真实 bug：岛上曾出现"第 0/2 讲"）。 */
  const pos = wk ? ('第 ' + wk.k + '/' + wk.n + ' 讲') : (cur.index > 0 ? ('第 ' + cur.index + '/' + cur.total + ' 讲') : '');
  if(simpleLost)return Object.assign({dot:'warn',cls:'err'},segsOf('控制台连接中断','正在尝试重新连接控制台'));
  if(simplePending==='stop')return Object.assign({dot:'warn',cls:'warn'},segsOf('正在停止…'));
  if(simplePending==='start')return Object.assign({dot:'run',cls:''},segsOf('正在启动…'));
  if(simplePending==='edge')return Object.assign({dot:'run',cls:''},segsOf('正在接管 Edge…'));
  const stray = (j.strays || []).length;
  if(!j.alive && stray){
    return Object.assign({dot:'warn', cls:'att',
      actions:[{k:'stop', label:'停止任务'}]},
      segsOf('脚本还在后台运行', '请先停止上次的任务'));
  }
  if(j.warn){
    const w = j.warn.text || '';
    return Object.assign({dot:'warn', cls:'att',
      actions:[{k:'details',label:'详细原因'},{k:'dismiss',label:'知道了',ghost:true}]},
      segsOf(shortWarn(w),LiruInterface.userText(w)));
  }
  if(j.state === 'scanning' || j.scan_proc){
    return Object.assign({dot:'run', cls:'ok'},
      segsOf('正在重新识别…', '正在更新清单，不播放视频'));
  }
  if(j.edge_connection && j.edge_connection.state === 'connecting'){
    return Object.assign({dot:'run', cls:''}, segsOf('等待 Edge 授权', LiruInterface.userText(j.edge_connection.message || '请在 Edge 中确认连接')));
  }
  if(j.alive){
    /* 刷课途中登录过期：引擎在登录页等着，岛却会一直显示"正在刷课"——
       必须顶出来让用户去重新登录（脚本会自动继续）。 */
    if(j.page === 'login'){
      return Object.assign({dot:'warn', cls:'att',
        actions:[{k:'dismiss', label:'知道了', ghost:true}]},
        segsOf('需要重新登录', '请在 Edge 中重新登录，处理网页提示后再继续'));
    }
    /* 开登录窗口那一轮（alive 但不是在刷课）：不能落进"正在刷课"的默认文案 */
    if(j.state === 'edge'){
      return Object.assign({dot:'run', cls:''},
        segsOf('正在连接已有 Edge', '请在 Edge 中确认调试连接授权'));
    }
    if(j.state === 'starting'){
      return Object.assign({dot:'run', cls:''},
        segsOf('正在连接浏览器', '正在核对课程'));
    }
    const timeTxt = p.cur != null ? ('已看 ' + mmss(p.cur) + ' / ' + mmss(p.dur)) : '正在连接浏览器';
    /* 收缩态：骨架（讲次/讲名）与数字（百分比）分开；
       展开态：把百分比换成"已看 12分03秒 / 共 45分00秒"。
       ⚠ 两套的**段键必须完全一致**（缺的位写空值，分隔符按"后面还有没有内容"决定）。
       只要键序列变了，renderSegs 就会判"整行换了"→ 整行重播 swap，
       展开瞬间看到的就是整行字重新对焦，而不是同一个东西长大。
       空段的宽度是 0（inline-block + white-space:pre 只管空格），所以不会漏出间隔。 */
    /* 岛只负责**一件事**：还要多久。
       这是刷课时唯一需要随时瞥一眼的信息，也是它在吸顶栏里的唯一价值
       （往下滚清单时，右栏仪表会滚走，岛还在）。
       讲名 / 章节 / 百分比都在右栏仪表里 —— 岛再写一遍就是纯重复。
       点开才给全量信息，这正是灵动岛"瞥一眼 → 点开看详情"的本义。 */
    const remTxt = (p.cur != null && p.dur != null)
      ? ('还剩 ' + mmss(Math.max(p.dur - p.cur, 0)))
      : (p.pct != null ? ('还剩 ' + Math.max(100 - (p.pct || 0), 0) + '%') : '正在连接浏览器');
    const pctTxt = p.pct != null ? ((p.pct || 0) + '%') : '';
    const mk = (lead, tailK, tailV, withName) => [
      S('lead', lead),
      S('sep1', pos ? ' · ' : ''), S('pos', pos || ''),
      S('sep2', (withName && cur.name) ? ' · ' : ''), S('name', withName ? (cur.name || '') : ''),
      S('sep3', tailV ? ' · ' : ''), S('pct', tailK === 'pct' ? tailV : '', 1),
      S('sep4', ''), S('time', tailK === 'time' ? tailV : '', 1),
    ];
    return {dot:'run', cls:'ok', segs:mk('正在刷课', 'pct', remTxt, false),
      segsFull:mk('播放中', 'time', timeTxt, true), bar: p.pct != null ? p.pct : null};
  }
  if(j.classroom_tabs>1)return Object.assign({dot:'warn',cls:'warn'},segsOf('检测到多个课堂标签','请只保留要使用的课堂标签'));
  if(j.cdp_up){
    /* 端口还在、窗口已经关了：不能再引导"去窗口里点视频"——窗口不存在 */
    if(j.page === 'none'){
      return Object.assign({dot:'warn', cls:'warn',
        actions:[{k:'edge', label:'接管 Edge'}]},
        segsOf('未找到课堂标签', LiruInterface.userText((j.edge_connection && j.edge_connection.message) || '请在 Edge 中打开课程页面')));
    }
    if(j.page === 'login') return Object.assign({dot:'warn', cls:'warn'},
      segsOf('等待登录', '在 Edge 中完成登录，点开一节视频'));
    if(j.start_course_issue) return Object.assign({dot:'warn', cls:'warn'},
      segsOf('课程清单还未就绪', j.start_course_issue));
    if((j.page === 'video' || j.page === 'course') && chapterIssue(j))
      return Object.assign({dot:'warn', cls:'warn'}, segsOf('请重新选择范围', chapterIssue(j)));
    if(j.page === 'video' && startReady(j)) return Object.assign({dot:'ok', cls:'ok',
        actions:[{k:'start', label:'开始刷课'}]},
      segsOf('已就绪', '已打开课程视频'));
    if(j.page === 'course'){
      if(startReady(j)) return Object.assign({dot:'ok', cls:'ok',
        actions:[{k:'start', label:'开始刷课'}]},
        segsOf('已就绪', '将从所选章节开始'));
      return Object.assign({dot:'warn', cls:'warn'},
        segsOf('请打开课程视频', '也可以在控制台选择章节'));
    }
    if(j.page === 'activity') return Object.assign({dot:'warn', cls:'warn'},
      segsOf('这一页不是视频', '回到课程页，点开带播放器的那一讲'));
    if(j.page === 'unverified') return Object.assign({dot:'warn', cls:'warn',
        actions:j.scanned ? [{k:'review',label:'查看内容'}] : [{k:'scan', label:'重新识别'}]},
      j.scanned ? segsOf('这项内容需手动查看', '请在课堂查看，其他视频可照常播放')
        : segsOf('先核对视频清单', '点「重新识别」核对当前课程'));
    if(j.page === 'moodle') return Object.assign({dot:'warn', cls:'warn'},
      segsOf('请打开课程页', '先回到课程页，或点开一讲视频'));
    return Object.assign({dot:'warn', cls:'warn'},
      segsOf('请打开课程视频', '在 Edge 中点开要刷的那一节'));
  }
  return Object.assign({dot:'off', cls:'',
    actions:[{k:'edge', label:'接管 Edge'}]},
    segsOf('尚未接管 Edge', LiruInterface.userText((j.edge_connection && j.edge_connection.message) || '先打开 Edge，再点「接管 Edge」')));
}

/* 定点渲染：结构没变就只改变了的段；返回 true 表示"骨架变了"（调用方据此播整行动画） */
function renderSegs(wrap, segs, skipTick){
  if(!wrap) return false;
  const structKey = segs.map(s => s.k).join('|');
  const skeleton = segs.filter(s => !SEG_TICK[s.k]).map(s => s.k + '=' + s.v).join('|');
  if(wrap.dataset.struct !== structKey){
    /* 段的数量/种类变了 → 一次性带内容重建。
       带内容而不是"先建空壳再填"，是为了避免空 span 让这一行的高度/基线闪一帧。 */
    wrap.dataset.struct = structKey;
    wrap.innerHTML = segs.map(s => '<span class="sg" data-k="' + esc(s.k) + '">' + esc(s.v) + '</span>').join('');
    wrap.dataset.skel = skeleton;
    return true;
  }
  let skeletonChanged = false;
  for(const s of segs){
    const n = wrap.querySelector('[data-k="' + s.k + '"]');
    if(!n || n.textContent === s.v) continue;       // 内容没变 → 一个字节都不动
    n.textContent = s.v;
    if(SEG_TICK[s.k]){
      /* 开合时只更新数字，避免叠加淡入和强制重排。 */
      if(!skipTick){
        n.classList.remove('tick'); void n.offsetWidth; n.classList.add('tick');
      }
    }else{
      skeletonChanged = true;
    }
  }
  if(skeletonChanged) wrap.dataset.skel = skeleton;
  return skeletonChanged;
}
