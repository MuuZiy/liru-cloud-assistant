/* ---------- 刷课范围 ---------- */
let scopeSel = { mode:'forward', chapter:'' };
let scopeOpen = false;
function syncMenu(){
  const menu=$('scopeMenu');
  const opening=scopeOpen && !menu.classList.contains('open');
  if(opening){
    menu.querySelectorAll('.mitem').forEach(row=>{row.classList.remove('vin');row.style.removeProperty('--mi');});
  }
  if(!scopeOpen && menu.contains(document.activeElement))$('scopeBtn').focus();
  menu.inert=!scopeOpen;
  menu.setAttribute('aria-hidden',String(!scopeOpen));
  $('scopeMenu').classList.toggle('open', scopeOpen);
  $('scopeBtn').classList.toggle('open', scopeOpen);
  $('scopeBtn').setAttribute('aria-expanded', scopeOpen ? 'true' : 'false');
  if(opening && !matchMedia('(prefers-reduced-motion:reduce)').matches){
    // 只为当前滚动视口里的行编排；第一条可见行从0开始，视口外行直接保持终态。
    const top=menu.scrollTop,bottom=top+menu.clientHeight;
    const visibleRows=Array.from(menu.querySelectorAll('.mitem')).filter(row=>{
      const y=row.offsetTop;
      return y+row.offsetHeight>top+1 && y<bottom-1;
    });
    visibleRows.forEach((row,index)=>{
      row.style.setProperty('--mi',index);row.classList.add('vin');
    });
  }
}
function chaptersForMenu(j){
  return (j.chapters || []).filter(c => !c.known || c.remain > 0);
}
function chapterIssue(j){
  return chapterIssueFor(j, scopeSel);
}
function startRuntime(){
  return {scope:scopeSel, busy, simpleScan, simplePending, simpleStartWait, simpleLost, quitting,
    scanWait:LiruPoll.readWaitText(lastStatus)};
}
function scopeLabel(j){
  if(scopeSel.mode === 'chapter' && scopeSel.chapter){
    const c = (j.chapters || []).find(x => x.name === scopeSel.chapter);
    const left = (c && c.known && c.remain != null) ? '（剩 ' + c.remain + ' 讲）' : '';
    return shortName(scopeSel.chapter) + left;
  }
  return '从当前讲到课程结束';
}
/* 明示本地清单的读取时间。 */
function courseStamp(j){
  const t = String(j.course_time || '');
  if(t.length < 19) return '';
  const day = t.slice(0, 10), hm = t.slice(11, 16);
  const now = new Date(), pad = n => String(n).padStart(2, '0');
  const today = now.getFullYear() + '-' + pad(now.getMonth() + 1) + '-' + pad(now.getDate());
  const when = (day === today) ? ('今天 ' + hm) : (day + ' ' + hm);
  let ageH = NaN;
  try { ageH = (now - new Date(day + 'T' + t.slice(11, 19))) / 3600000; } catch(e){}
  /* 超过 6 小时（或时间戳看不懂）就明说"可能已过期"：完成状态是会长腿的 ——
     用户在平台网页上自己看完一讲、老师新加了资源，界面拿旧数据当现状就是在误导。 */
  if(!(ageH < 6))
    return ' · ' + when + ' · 清单可能已过期';
  return ' · 识别于 ' + when;
}
function renderScope(j, start){
  const chapters = chaptersForMenu(j);
  const menu = $('scopeMenu');
  const sig = JSON.stringify([chapters.map(c=>[c.name,c.known,c.remain,c.current]),scopeSel]);
  if(menu.dataset.sig !== sig){
    const scrollTop=menu.scrollTop;
    menu.dataset.sig = sig;
    menu.innerHTML = '';
    const add = (mode, chapter, label, num, on) => {
      const b = document.createElement('button');
      b.type = 'button';
      b.className = 'mitem' + (on ? ' on' : '');
      b.setAttribute('role', 'option');
      b.setAttribute('aria-selected',String(on));
      b.innerHTML = '<span class="chk"><svg viewBox="0 0 20 20" fill="none" aria-hidden="true">' +
        '<path d="M4.4 10.5l3.5 3.5L15.6 6.2" stroke="currentColor" stroke-width="2.2" ' +
        'stroke-linecap="round" stroke-linejoin="round"/></svg></span>' +
        '<span class="nm">' + esc(label) + '</span>' +
        (num != null ? '<span class="n num">剩 ' + num + ' 讲</span>' : '');
      b.onclick = (e) => {
        e.stopPropagation();
        if(!scopeOpen || $('scopeBtn').disabled || !menu.contains(b)) return;
        scopeSel = { mode:mode, chapter:chapter };
        scopeOpen = false; syncMenu(); if(lastStatus) render(lastStatus);
      };
      menu.appendChild(b);
    };
    add('forward', '', '从当前讲到课程结束', null, scopeSel.mode === 'forward');
    chapters.forEach(c => add('chapter', c.name,
      shortName(c.name) + (c.current ? '（当前章）' : ''), c.known ? c.remain : null,
      scopeSel.mode === 'chapter' && scopeSel.chapter === c.name));
    menu.scrollTop=scrollTop;
  }
  swapText($('scopeTxt'),scopeLabel(j));
  $('scopeBtn').disabled = !!start.controls.scope;
  $('scopeBtn').title = start.controls.scope;
  if($('scopeBtn').disabled) scopeOpen=false;
  syncMenu();
  const hint = $('rangeHint');
  const unknown = chapters.filter(c => !c.known).length;
  const stamp = courseStamp(j);
  if(!hasCap(j, 'scan')) hint.textContent = '请重新打开控制台，再使用「重新识别」';
  else if(start.controls.scope && start.code !== 'running') hint.textContent = start.controls.scope;
  else if(start.controls.multi) hint.textContent = start.controls.multi;
  else if(j.state === 'scanning' || !!j.scan_proc) hint.textContent = '识别期间可选择范围';
  else if(j.alive) hint.textContent = '停止后可更改范围';
  else if(j.start_course_issue) hint.textContent = j.start_course_issue;
  else if(start.chapterIssue) hint.textContent = start.chapterIssue;
  else if(!chapters.length && (j.chapters || []).length) hint.textContent = j.unverified_count ? '已识别的视频已完成，另有待确认内容' : '已识别的视频已完成';
  else if(scopeSel.mode === 'forward') hint.textContent = stamp.slice(3);
  else if(scopeSel.mode === 'chapter') hint.textContent = '只播放本章未完成的视频' + stamp;
  else if(unknown) hint.textContent = '开始后核对剩余讲次';
  else hint.textContent = '选择章节';
}
$('scopeBtn').onclick = (e) => { e.stopPropagation(); if($('scopeBtn').disabled)return; scopeOpen = !scopeOpen; syncMenu(); };
/* 「点别处就收起」统一收口在 capture 阶段。
   以前只管菜单、且挂在冒泡阶段 —— 岛上的动作按钮等组件会 stopPropagation，
   冒泡监听被拦掉，点那些地方菜单/岛都收不起来。
   capture 先于一切组件处理器跑，上面两件事就都管得到了。 */
document.addEventListener('click', (e) => {
  const t = e.target;
  const inIsland = t && t.closest && t.closest('#island');
  /* 灵动岛：有提示/手动展开时，点岛外面 → 立即收起（不等计时器）。
     点岛内部不动 —— 展开收起与动作按钮由岛自己的处理器管。 */
  if(!inIsland && (notice || manualOpen)){
    notice = null; closeIslandManual(); clearTimeout(notifyTimer); drawIsland();
  }
  /* 刷课范围菜单：点 .range 之外 → 收起。芯片与菜单项都在 .range 里，
     各自的 toggle/选中逻辑不受影响。 */
  if(scopeOpen && !(t && t.closest && t.closest('.range'))){
    scopeOpen = false; syncMenu();
  }
}, true);
document.addEventListener('keydown', (e) => {
  if(e.key !== 'Escape') return;
  if(notice || manualOpen){
    notice = null; closeIslandManual(); clearTimeout(notifyTimer); drawIsland();
  }
  if(scopeOpen){ scopeOpen = false; syncMenu(); }
});
