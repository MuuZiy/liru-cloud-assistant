/* ---------- 岛的绘制 ---------- */
let lastDomBig = null;
function islandNotice(){ return (notice && Date.now() < notice.until) ? notice : null; }
/* 需要用户处理、岛必须**持续展开**的状态：返回该状态的键（空串 = 没有）。
   这类条件不会自己消失（残留脚本 / 需要留意的警告 / 刷课途中登录过期）：
   notify 的几秒到期后岛不能缩回去，要一直敞到条件解除，
   或用户点掉（压制到条件再次变化为止）—— 以前它只收缩态挂一句小字，
   该看到的时候恰恰看不到。 */
function needsAttention(j){
  if(!j) return '';
  if(!j.alive && (j.strays || []).length) return 'stray';
  if(j.warn && j.warn.text)return j.warn.text;
  if(j.state === 'attention') return 'attention';
  if(j.alive && j.page === 'login') return 'login-while-run';
  return '';
}
let attentionKey = '';   /* 已被用户压制的注意键：同键不再自动展开 */
function islandWantBig(){
  if(islandNotice() || manualOpen) return true;
  const k = needsAttention(lastStatus);
  return !!k && k !== attentionKey;
}
function closeIslandManual(){
  clearTimeout(manualCloseTimer);
  manualOpen = false;
}
let lastIdent = '';
let lastActsHtml = null;

$('iText').addEventListener('animationend', (e) => {
  const t = e.target;
  if(!t || !t.classList) return;
  if(t.classList.contains('tick')) t.classList.remove('tick');
  if(t.classList.contains('swap')) t.classList.remove('swap');
});

let lastIslandView='', lastIslandLayout='';
function drawIsland(force){
  const el=$('island');
  if(!needsAttention(lastStatus))attentionKey='';
  const big=islandWantBig();
  const j=simpleView(lastStatus || {}),current=islandNotice();
  const d=islandData(j);
  const mood=current ? current.cls : d.cls;
  const segs=current ? [S('txt',current.text)] : big ? (d.segsFull || d.segs) : d.segs;
  const options=!big ? [] : current ? current.actions || [] : d.actions || [];
  const acts=options.filter(a=>!['start','stop','scan','edge','quit'].includes(a.k) || !actionReason(a.k))
    .map(a=>a.k==='stop' && stopArm ? {...a,label:'确认停止'} : a);
  const actsHtml=acts.map(a=>'<button class="mini'+(a.ghost ? ' ghost' : '')+
    '" data-k="'+esc(a.k)+'" type="button">'+esc(a.label)+'</button>').join('');
  const bar=!big && d.bar!=null ? d.bar : null;
  const dot=mood==='err' ? 'err' : mood==='att' || mood==='warn' ? 'warn' : d.dot || 'off';
  const view=JSON.stringify([big,segs,mood,dot,bar!=null,actsHtml]);
  if(bar!=null)$('iBar').style.width=bar+'%';
  if(view===lastIslandView)return;
  // 时间段使用等宽数字。位数不变时原地更新文字，不重置正在收尾的透明度和位移。
  const layout=JSON.stringify([big,segs.map(s=>s.t ? [s.k,s.v.replace(/[0-9]/g,'0')] : s),
    mood,dot,bar!=null,actsHtml]);
  const ident=[dot,mood,current?.text,j.current?.index,j.current?.name].join('|');
  function renderBody(moving){
    el.classList.toggle('att',mood==='att' || mood==='warn');
    el.classList.toggle('err',mood==='err');
    const txt=$('iText');
    if(moving){
      txt.classList.remove('swap');
      txt.querySelectorAll('.tick').forEach(n=>n.classList.remove('tick'));
    }
    const changed=renderSegs(txt,segs,moving);
    if(changed && !moving && ident!==lastIdent){
      txt.classList.remove('swap');void txt.offsetWidth;txt.classList.add('swap');
    }
    $('iDot').className='idot sdot '+dot;
    $('iBarWrap').style.display=bar==null ? 'none' : '';
    if(actsHtml!==lastActsHtml){
      $('iActs').innerHTML=actsHtml;
      lastActsHtml=actsHtml;
    }
  }
  const resize=big!==lastDomBig || force || islandMotion || (big && lastActsHtml!==actsHtml);
  if(islandMotion && layout===lastIslandLayout && !reduceMotion()){
    renderBody(true);
  }else if(lastDomBig!==null && resize && !reduceMotion() && el.offsetWidth){
    morphIsland(el,big,renderBody);
  }else{
    resetMorph(el);
    el.classList.toggle('big',big);
    renderBody(false);
  }
  lastIslandView=view;lastIslandLayout=layout;lastIdent=ident;lastDomBig=big;
}
function notify(text, ms, cls, actions){
  const detail=LiruInterface.message(text);
  if(detail.detail){text=detail.title;actions=[...(actions || []).filter(a=>a.k!=='details'),{k:'details',label:'详细原因'}];}
  if(!text) return;               /* 空文本不弹提示（act 成功且无 msg 时会传空串） */
  notice = {detail:detail.detail,text:text, until:Date.now() + (ms || 4000), cls:cls || '', actions:actions || null};
  drawIsland(true);
  clearTimeout(notifyTimer);
  notifyTimer = setTimeout(() => { notice = null; drawIsland(); }, (ms || 4000) + 60);
}
$('iActs').addEventListener('click', (e) => {
  const b = e.target.closest('button'); if(!b) return;
  e.stopPropagation();
  const k = b.dataset.k;
  if(k==='details')return LiruInterface.showDetails(notice && notice.detail || lastStatus && lastStatus.warn && lastStatus.warn.text || '');
  if(k === 'dismiss'){
    notice = null;
    /* 同时压住持续注意条件：否则刚点掉又因 needsAttention 弹开，点不掉 */
    attentionKey = needsAttention(lastStatus) || attentionKey;
    closeIslandManual();
    drawIsland();
    return;
  }
  if(k === 'reconnect') return poll(true);
  if(k === 'restart') return restartConsole();
  if(k === 'edge')  return act('/api/attach-edge', $('btnEdge'), '正在连接已有 Edge…');
  if(k === 'start') return act('/api/start', $('btnStart'), '正在启动…', scopeSel);
  if(k === 'scan') return act('/api/scan', $('btnScan'), '正在核对每一讲…');
  if(k === 'stop'){ $('btnStop').click(); drawIsland(); return; }
  if(k === 'review') return LiruInterface.showReview(lastStatus || {});
  if(k === 'quit')  return $('btnQuit').click();
});
$('island').onclick = () => {
  /* 有提示条时，第一下点击先“确认提示”并收起。
     旧逻辑只有 manualUntil，提示本身仍强制 big —— 连点看起来完全没反应。 */
  const ak = needsAttention(lastStatus);
  if(notice){
    notice = null;
    clearTimeout(notifyTimer);
    /* 同时压住持续注意条件：否则刚收下又弹开，等于点不掉 */
    if(ak) attentionKey = ak;
    closeIslandManual();
    drawIsland(true);
    return;
  }
  /* 展开是"需要注意"顶起来的（既非手动、也非提示条）：第一下 = 收起并压制，
     不能当手动展开翻回去 —— 否则这个展开永远收不掉。 */
  if(ak && !manualOpen && $('island').classList.contains('big')){
    attentionKey = ak;
    drawIsland(true);
    return;
  }
  manualOpen = !manualOpen;
  clearTimeout(manualCloseTimer);
  if(manualOpen){
    manualCloseTimer = setTimeout(() => {
      manualOpen = false;
      drawIsland(true);
    }, 9000);
  }
  drawIsland(true);
};
