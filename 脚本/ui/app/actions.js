/* ---------- 动作（防重入） ---------- */
let busy = false, simplePending = '', simpleScan = null, simpleLost = false;
let simpleStartWait=false, simpleStartError=0, simpleStartResultTimer=0;
let actionEpoch=0; // 动作前发出的状态请求不能覆盖本次回执。
/* r75 按钮文案换值：与 setNum 的 numTick 同一语言 —— 只在真的变了时播一次
   320ms 的"上移对焦"，「停止 → 确认停止」这类切换不再硬跳。 */
function swapText(el, txt){
  if(el)el=el.querySelector('.lbl') || el;
  txt = String(txt == null ? '' : txt);
  if(!el || el.textContent === txt) return;
  el.textContent = txt;
  el.classList.remove('numTick'); void el.offsetWidth; el.classList.add('numTick');
}
function simpleView(j){
  return LiruPoll.presentation(j, simplePending || (simpleScan ? 'scan' : ''));
}
function clearReceipts(){
  simpleScan=null;simpleStartWait=false;simpleStartError=0;
  clearTimeout(simpleStartResultTimer);
  $('btnStart').classList.remove('ok','error');
  for(const id of ['btnStart','btnScan']) LiruFeedback.clear($(id),true);
}
function simpleStartResult(ok){
  const b=$('btnStart');clearTimeout(simpleStartResultTimer);simpleStartWait=false;
  simpleStartError=ok ? 0 : Date.now()+2000;
  b.classList.toggle('ok',ok);LiruFeedback.receipt(b,ok ? 'ok' : 'error');
  b.querySelectorAll('.ck path,.ec path').forEach(p=>{p.style.strokeDashoffset=reduceMotion() ? '0' : '';});
  simpleStartResultTimer=setTimeout(()=>{b.classList.remove('ok');simpleStartError=0;if(lastStatus)render(lastStatus);},ok ? 1400 : 2000);
}
function updateSimpleStart(j){
  if(!simpleStartWait)return;
  // 受理后第一次新采样已能看到引擎句柄。退出立即释放按钮，启动中仍可停止。
  if(j.alive && j.state==='starting')return;
  simpleStartWait=false;
  if(j.alive && j.state==='running')simpleStartResult(true);
  else if(!j.alive && !j.scan_proc)notify(j.task_issue || j.warn?.text || '任务已退出，请查看最近动态',6500,'att');
}
function renderSimpleStart(j, start){
  const b=$('btnStart'),scanning=j.state==='scanning' || !!j.scan_proc;
  const transient=simpleLost ? '' : simplePending==='stop' ? 'stopping' : scanning ? 'scanning'
    : j.state==='starting' ? 'starting' : start.code==='connecting' ? 'connecting' : '';
  const running=!simpleLost && !!j.alive && !transient;
  const phase=simpleLost ? 'offline' : transient || (running ? (j.state==='attention' ? 'waiting' : b.classList.contains('ok') ? 'success' : 'running')
    : start.ok ? (simpleStartError>Date.now() ? 'error' : 'ready') : 'disabled');
  b.dataset.phase=phase;
  b.classList.toggle('running',running);b.classList.toggle('loading',!!transient);
  b.classList.toggle('error',phase==='error');
  if(!running && !simpleStartWait)b.classList.remove('ok');
  b.setAttribute('aria-busy',String(!!transient));
  const labels={offline:'连接中断',stopping:'正在停止…',scanning:'正在识别…',starting:'正在启动…',connecting:'正在连接…',
    waiting:j.state_text || '等待处理',running:'正在刷课',success:'已开始',error:'启动失败，重试',ready:'开始刷课',disabled:'开始刷课'};
  swapText(b,labels[phase]);
}
function updateSimpleScan(j){
  if(!simpleScan) return;
  const a=simpleScan;
  if(j.scan_proc || j.state==='scanning'){a.seen=true;return;}
  simpleScan=null;
  // 新采样已无识别进程。上一次的清单和已结束时间不能充当这一次的成功回执。
  const result=LiruPoll.scanResult(j,a.before,a.seen);
  if(result==='success'){
    // 结果写入最近动态，待查看资料保留在范围菜单下方。
    LiruFeedback.receipt($('btnScan'),'ok');
  } else if(!j.alive){
    LiruFeedback.receipt($('btnScan'),'error');
    notify('识别没完成：'+((j.warn && j.warn.text)||'课程清单没有更新，请确认已登录并打开课程页。'),7000,'att');
  }
}
const actionNames={'/api/start':'start','/api/scan':'scan','/api/attach-edge':'edge','/api/stop':'stop'};
function actionReason(action){
  if(!lastStatus)return '正在读取课堂状态，请稍候';
  const start=startDecision(lastStatus,startRuntime());
  return action==='start' ? start.reason : start.controls[action];
}
function stopTargets(j){
  if(!j)return [];
  const ids=(j.strays || []).map(e=>e.pid);
  if(j.alive || j.scan_proc)ids.push(j.pid);
  return [...new Set(ids.filter(pid=>Number.isInteger(pid) && pid>0))].sort((a,b)=>a-b);
}
async function act(url, btn, busyText, body){
  const action=actionNames[url];
  if(!action || busy || simpleLost || quitting || simplePending)return;
  const reason=actionReason(action);
  if(reason){notify(reason,5000,'att');return;}
  if(action==='stop'){
    const targets=stopTargets(lastStatus);
    body=targets.length ? {targets} : {};
  }
  const before=lastStatus;
  busy=true;simplePending=action;actionEpoch++;
  const ctrl=new AbortController(),timer=setTimeout(()=>ctrl.abort(),25000);
  const label=btn.querySelector('.lbl') || btn,old=label.textContent;
  try{
    resetConfirmations();
    clearReceipts();
    LiruFeedback.clear(btn,true);
    render(before);
    btn.classList.add('loading');btn.setAttribute('aria-busy','true');
    swapText(label,busyText);
    const r=await fetch(LiruPoll.pageUrl(url),{method:'POST',headers:{'Content-Type':'application/json'},
      body:JSON.stringify(body || {}),signal:ctrl.signal});
    const j=await r.json();
    if(quitting)return;
    if(!j.ok){
      if(action==='start')simpleStartResult(false);
      else LiruFeedback.receipt(btn,'error');
      notify(j.msg || '操作失败',8000,'err');
    }else if(action==='scan')simpleScan={before,seen:false};
    else if(action==='start')simpleStartWait=true;
    else {
      LiruFeedback.receipt(btn,'ok');
      if(action==='stop' && j.msg && j.msg!=='已停止')notify(j.msg,6000,'att');
    }
  }catch(e){
    LiruFeedback.receipt(btn,'error');
    notify('操作结果待核对，正在刷新状态。'+e.message,8000,'err');
  }finally{
    clearTimeout(timer);
    busy=false;
    // 保持按钮互斥，直到新一轮 GET 完成。不能先按上轮空闲状态重新启用。
    btn.classList.remove('loading');btn.removeAttribute('aria-busy');
    swapText(label,old);
    await poll(true);
  }
}
$('btnEdge').onclick  = () => act('/api/attach-edge', $('btnEdge'), '正在连接已有 Edge…');
$('btnStart').onclick = () => act('/api/start', $('btnStart'), '正在启动…', scopeSel);
/* 停止：两步确认（防误触），4 秒内再点一次才真的停 */
let stopArm = 0, stopTimer = null;
$('btnStop').onclick = () => {
  const btn = $('btnStop');
  if(btn.disabled || actionReason('stop'))return;
  quitReset();
  if(!stopArm || Date.now() > stopArm){
    stopArm = Date.now()+4000;
    btn.classList.add('arm');swapText(btn,'确认停止');
    clearTimeout(stopTimer);
    stopTimer=setTimeout(stopReset,4100);
    return;
  }
  stopReset();
  return act('/api/stop',btn,'正在停止…');
};
function stopReset(){
  if(!stopArm)return;
  clearTimeout(stopTimer);stopArm=0;
  $('btnStop').classList.remove('arm');swapText($('btnStop'),'停止');
}
function resetConfirmations(){stopReset();quitReset();}
let confirmationKey='';
function syncConfirmations(j){
  const next=JSON.stringify([simpleLost, !!j.alive, !!j.scan_proc, stopTargets(j), j.task_issue, j.console_tabs]);
  if(next!==confirmationKey)resetConfirmations();
  confirmationKey=next;
}

/* 关闭控制台：两步确认；后端先优雅停刷课，再退出服务自己 */
let quitting = false, quitArm = 0, quitTimer = null;
function quitReset(){
  if($('quitChoice').open)$('quitChoice').close();
  if(quitting || !quitArm) return;
  clearTimeout(quitTimer);quitArm = 0;
  $('btnQuit').classList.remove('arm');
  swapText($('btnQuit'),simpleLost ? '关闭本页' : '关闭控制台');
}

/* 自动关闭：保留 v1.3/v1.4 的 close + self 重试。
   Edge/Chrome 通常允许脚本关闭由脚本创建或只有一条历史的标签页。
   浏览器拦截退出时，显示 Ctrl+W 快捷键。 */
let byeShown = false, pageGone = false;
function showByeScreen(title, note){
  if(byeShown || pageGone) return;
  byeShown = true;
  if(title) $('byeTitle').textContent = title;
  if(note) $('byeNote').textContent = note;
  const b = $('bye');
  if(b) b.hidden = false;
  document.body.style.pointerEvents = '';        // 收尾页上的按钮要能点
}

// 同一实例的页面只在收到成功回执后互相通知。临时掉线仍保留自动重连。
let closeChannel=null, peerClosed=false, pollLoop=null;
function retirePage(changed=false){
  resetConfirmations();
  quitting=true;actionEpoch++;
  pollLoop?.stop();
  closeChannel?.close();
  if(changed)showByeScreen('这是上一次的控制台','请关闭此页，使用新打开的控制台。');
  else closeSelf();
}
if(LiruPoll.instance && window.BroadcastChannel){
  try{
    closeChannel=new BroadcastChannel('liru-console-'+LiruPoll.instance);
    closeChannel.onmessage=e=>{
      if(e.data!=='closed' || pageGone || peerClosed)return;
      peerClosed=true;
      if(!quitting)retirePage();
    };
  }catch(e){ /* 不支持跨页通知时，断线后仍可直接关闭本页。 */ }
}
function closeThisTab(){
  quitReset();
  // 只走浏览器关页，不触发退出接口。被拦截时保持原页面可操作。
  try{window.close();}catch(e){}
  setTimeout(()=>{
    if(!pageGone && !quitting)notify('请按 Ctrl + W 关闭此页',8000);
  },320);
}
async function requestConsoleClose(restart,all=false){
  if(quitting || busy || simplePending)return;
  if(simpleLost || !lastStatus)return closeThisTab();
  resetConfirmations();
  clearReceipts();
  quitting=true;actionEpoch++;
  if(lastStatus)render(lastStatus);
  const opts=restart ? {completeTitle:'请重新打开控制台',completeNote:'双击「打开控制台」继续',
    onClosed:()=>LiruExit.showShortcut()} : {onClosed:closeSelf};
  const onFailed=error=>{
    if(peerClosed)return retirePage();
    quitting=false;$('btnQuit').disabled=false;
    if(lastStatus)render(lastStatus);
    notify('关闭没有完成：'+error.message,7000,'err',restart ? [{k:'restart',label:'再试一次'}] : []);
    poll(true);
  };
  try{
    const targets=stopTargets(lastStatus);
    const onConfirmed=()=>{
      pollLoop?.stop();
      try{closeChannel?.postMessage('closed');}catch(e){}
    };
    await LiruExit.run({...opts,button:$('btnQuit'),targets,all,running:!!targets.length,onConfirmed,onFailed});
  }catch(error){onFailed(error);}
}
function restartConsole(){return requestConsoleClose(true);}
function closeSelf(){
  if(pageGone) return;
  try{ window.close(); }catch(e){}
  // 与 v1.3/v1.4 相同的兼容重试；最终仍留可用的键盘出口。
  setTimeout(() => {
    if(pageGone)return;
    try{window.open('', '_self');window.close();}catch(e){}
    setTimeout(()=>{if(!pageGone){if(LiruExit.active())LiruExit.showShortcut();else showByeScreen();}},320);
  },260);
}

$('btnKeep').onclick=quitReset;
$('btnThisTab').onclick=closeThisTab;
$('btnQuitAll').onclick=()=>{
  if(!$('quitChoice').open || simpleLost || !(lastStatus?.console_tabs>1))return;
  return requestConsoleClose(false,true);
};
$('btnQuit').onclick = () => {
  if(quitting || busy || simplePending || $('btnQuit').disabled)return;
  stopReset();
  if(simpleLost || !lastStatus)return closeThisTab();
  if(lastStatus.console_tabs>1){
    const task=stopTargets(lastStatus).length>0;
    $('quitHint').textContent='当前有 '+lastStatus.console_tabs+' 个控制台页面。仅关本页会保留其他页面'
      +(task ? '和正在进行的任务。退出全部会先停止任务。' : '。退出全部会关闭共享的后台服务。');
    $('btnQuitAll').textContent=task ? '停止并退出全部' : '退出全部';
    $('quitChoice').showModal();
    return;
  }
  if(!quitArm || Date.now()>quitArm){
    quitArm=Date.now()+4000;$('btnQuit').classList.add('arm');
    swapText($('btnQuit'),stopTargets(lastStatus).length ? '停止并关闭' : '确认关闭');
    clearTimeout(quitTimer);quitTimer=setTimeout(quitReset,4100);return;
  }
  return requestConsoleClose(false);
};
/* 「重新识别」：只识别、不播放。跑完引擎会重写 课程结构.json，
   下一轮 poll 就把"还剩几讲"和范围菜单刷新成最新的。
   交给用户手动触发而不是定时自动跑 —— 识别会附着你的浏览器、也要几十秒，
   定时偷偷跑会干扰你正在做的事。 */
$('btnScan').onclick = () => act('/api/scan', $('btnScan'), '正在重新识别…');
