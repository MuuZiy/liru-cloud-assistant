/* ---------- 状态迁移提示 ---------- */
let prevState = null, lastWarnKey = '', prevItems = [], prevPage = '';
function transitions(j){
  // 常规状态由按钮和顶栏显示。只在首次出现需要处理的问题时展开。
  const key = j.state === 'attention' && ((j.warn && j.warn.text) || ((j.strays || []).length ? '有残留任务' : ''));
  if(key && key !== lastWarnKey) notify(key,7000,'att');
  lastWarnKey = key || '';
  if(prevState !== null && j.state === 'login' && prevState !== j.state) notify('请在 Edge 中登录课堂',5000);
  /* 登录窗口被关掉（端口还在、页面没了）：state 仍是 stopped，不盯 page 就永远没提示 */
  if(prevPage && prevPage !== 'none' && j.page === 'none' && j.cdp_up && !j.alive)
    notify('课堂标签已关闭或离开网站', 5000);
  prevPage = j.page || '';
  const cur = j.items || [];
  const identity = it => it.id || JSON.stringify([it.chapter,it.index,it.name]);
  const before = new Map(prevItems.map(it=>[identity(it),it.status]));
  const finished = cur.find(it=>it.status==='已完成' && ['播放中','进行中'].includes(before.get(identity(it))));
  if(finished && !key && !j.warn && !j.scan_proc){
    notify(j.planned && j.done_count === j.planned ? '本轮已完成 ' + j.planned + ' 讲' : '「' + finished.name + '」已完成', 5000);
  }
  prevItems = cur;
  prevState = j.state;
}

/* ---------- 顶栏 ---------- */
function renderTop(j, start){
  const map = {stopped:['', j.state_text || '已停止'], setup:['warn','等待选讲'], ready:['ok','可以开始'], login:['warn','等待登录'],
               edge:['warn','正在接管 Edge'], scanning:['run','正在重新识别'],
               starting:['run','准备中'], running:['run','正在刷课'],
               attention:['warn', (j.strays||[]).length && !j.alive ? '有残留脚本' : (j.state_text || '需要留意')]};
  let m=map[j.state] || ['','—'];
  if(simpleLost)m=['warn','控制台连接中断'];
  else if(quitting)m=['warn','正在关闭'];
  else if(simplePending==='stop')m=['warn','正在停止'];
  else if(start.code==='connecting')m=map.edge;
  else if(start.code==='stray')m=['warn','有残留脚本'];
  else if(start.controls.multi && !j.alive && !j.scan_proc)m=['warn','请保留一个课堂标签'];
  else if(start.ok && j.state==='setup')m=map.ready;
  else if(!start.ok && j.state==='ready')m=['warn',start.chapterIssue ? '请重新选择范围' : '准备中'];
  $('tbDot').className = 'sdot ' + m[0];
  $('tbStateText').textContent = m[1];
  $('clock').textContent = j.time || '';
  /* 版本号挂在品牌名的悬停提示里：改版后只要把鼠标放到「刷课控制台」上就能确认
     页面是不是新的（时钟一直在走，看不出页面加载于何时 —— 2026-09-16 排查分界线时踩过） */
  const brand = $('tbBrand');
  if (brand && j.ver) brand.title = '控制台版本 ' + j.ver + '';
}

/* ---------- 渲染入口 ---------- */
/* 范围、页面、清单须同时满足启动条件。后端在启动前再核对一次。 */
function startReady(j){
  return startDecision(j, startRuntime()).ok;
}
/* 服务常驻，加载新页面时可能遇到旧后端。 */
function hasCap(j, c){
  return Array.isArray(j.caps) && j.caps.indexOf(c) >= 0;
}
let backendOldAlerted = false;   // 后端旧版本的提醒每次页面加载只弹一遍

function render(j){
  syncConfirmations(j);
  transitions(j);
  const start=startDecision(j,startRuntime());
  const c=start.controls;
  j=simpleView(j);
  renderSimpleStart(j, start);
  renderTop(j, start);
  for(const [id,reason,hint] of [
    ['btnStart',start.reason,''],['btnStop',c.stop,'停止当前任务'],
    ['btnEdge',c.edge,'接管已有 Edge'],['btnScan',c.scan,'更新清单和进度，不播放视频'],
    ['btnQuit',c.quit,simpleLost ? '仅关闭此标签页，可按 Ctrl + W' : j.console_tabs>1 ?
      '选择仅关本页或退出全部' : c.task ? '先停止任务，再关闭控制台' : '关闭控制台']
  ]){
    $(id).disabled=!!reason;
    $(id).title=reason || hint;
  }
  const scanBusy=c.scanning && simplePending!=='stop';
  $('btnScan').classList.toggle('loading',scanBusy);
  $('btnScan').setAttribute('aria-busy',String(scanBusy));
  swapText($('btnScan'),scanBusy ? '正在识别…' : '重新识别');
  $('btnEdge').classList.toggle('loading',c.connecting);
  $('btnEdge').setAttribute('aria-busy',String(c.connecting));
  swapText($('btnEdge'),c.connecting ? '正在接管…' : '接管 Edge');
  /* 「停止」与「关闭控制台」都是会中断当前事情的动作 → 红调玻璃。
     「停止」用 .stop，「关闭控制台」用 .quit。两个都常驻红调（不是只在悬停时红），
     因为"这是危险动作"必须一眼可见，悬停才变色等于把提示藏起来了。 */
  $('btnStop').classList.add('stop');
  $('btnQuit').classList.add('quit');
  if(!quitArm)swapText($('btnQuit'),simpleLost ? '关闭本页' : '关闭控制台');
  renderScope(j, start);
  LiruInterface.mountReview(j,$('reviewSummary'));
  if(j.warn)$('reviewSummary').hidden=true;
  /* 页面是新的、后端是旧的（改了 webui.py 没重启控制台）→ 用灵动岛提示一次，
     并给一个一键重启的出口。只提示一次，用户要是不想立刻弄可以先忽略；
     范围提示里还有一条常驻的说明兜底。刷新页面会重新提示（flag 随页面重置）。 */
  if(!hasCap(j, 'scan') && !backendOldAlerted){
    backendOldAlerted = true;
    notify('请重新打开控制台，以使用「重新识别」', 3600000, 'att',
           [{k:'restart', label:'重启控制台'}]);
  }
  renderGuide(j, start);
  renderHero(j);
  renderItems(j);
  renderFeed(j);
  drawIsland();
  syncSteps();
}

let lastStatus = null, lastJson = '', pollBusy = false, pollQueued = false;
async function poll(force){
  if(quitting || busy)return;
  if(pollBusy){if(force)pollQueued=true;return;}
  pollBusy=true;
  const epoch=actionEpoch;
  try{
    let j;
    try{
      j=await LiruPoll.fetchStatus('/api/status');
    }catch(e){
      if(quitting || epoch!==actionEpoch)return;
      if(e.changed)return retirePage(true);
      simplePending='';
      if(simpleLost)return;
      simpleLost=true;
      if(lastStatus)render(lastStatus);
      else swapText($('btnQuit'),'关闭本页');
      notify('控制台连接中断',12000,'err',[{k:'reconnect',label:'重新连接'}]);
      return;
    }
    if(quitting || epoch!==actionEpoch)return;
    const refresh=force || simpleLost || !!simplePending;
    if(simpleLost && notice?.actions?.some(a=>a.k==='reconnect')){
      clearTimeout(notifyTimer);
      notice=null;
    }
    simpleLost=false;simplePending='';
    lastStatus=j;
    const starting=!!simpleStartWait, scanning=!!simpleScan;
    updateSimpleStart(j);
    updateSimpleScan(j);
    // 本地回执改变也要刷新按钮，即使服务端只变了时钟。
    const s=LiruPoll.statusKey(j);
    if(refresh || starting!==!!simpleStartWait || scanning!==!!simpleScan || s!==lastJson){
      render(j);lastJson=s;
    }else{$('clock').textContent=j.time || '';drawIsland();}
  }catch(e){
    lastJson='';
    console.error('控制台状态显示失败',e);
    notify('状态显示失败，正在重新读取',5000,'att');
  }finally{
    pollBusy=false;
    if(pollQueued && !quitting){pollQueued=false;setTimeout(()=>poll(true),0);}
  }
}

/* 四步引导的序号写进 data-n，setStep 才能还原 */
['st1','st2','st3','st4'].forEach((id, i) => { $(id).dataset.n = String(i + 1); });
/* 步骤变化时同步进度线。 */
function syncSteps(){
  const st = document.querySelector('.steps');
  if(!st) return;
  const all = st.querySelectorAll('.step');
  const done = st.querySelectorAll('.step.done').length;
  const now = st.querySelector('.step.now');
  st.style.setProperty('--sp', (all.length ? done / all.length * 100 : 0).toFixed(1) + '%');
  st.dataset.n = (now && now.dataset.n) || String(Math.min(all.length, done + 1));
}
syncSteps();

if(!document.documentElement.classList.contains('missing-asset')){
  pollLoop=LiruPoll.createLoop(()=>poll(false),()=>LiruPoll.pollDelay(lastStatus,busy || !!simpleScan || !!simpleStartWait));
}

/* 只在最后一个页面离开后倒计时。刷新有新页面编号，不受迟到的旧信标影响。 */
addEventListener('pagehide', (e) => {
  if(e && e.persisted) return;     // bfcache 前进/后退，不是真正关页面
  pageGone = true;                 // 页面真的在卸载了（关成功 / 刷新）→ 别再显示收尾页
  if(quitting) return;             // 已经主动关过控制台，不用再发"关标签页=停脚本"的信标
  const url=LiruPoll.pageUrl('/api/bye');
  try{if(navigator.sendBeacon?.(url))return;}catch(e){}
  fetch(url,{method:'POST',keepalive:true}).catch(()=>{});
});
