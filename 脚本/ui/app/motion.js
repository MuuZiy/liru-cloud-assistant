/* 让内容只排版一次。外沿和裁切框同帧开合，正文、圆点和操作行只平移，不缩放。 */
function reduceMotion(){
  return !!(window.matchMedia && window.matchMedia('(prefers-reduced-motion:reduce)').matches);
}

let islandMotion = null;
function islandParts(el){
  return [$('iDot'),el.querySelector('.itexts'),$('iBarWrap'),$('iActs')];
}
function islandSnapshot(node,index){
  const box=node.getBoundingClientRect();
  if(!box.width || !box.height)return null;
  const css=getComputedStyle(node);
  const text=index===1 && node.querySelector('.itext');
  return {node,index,box,key:index===0 ? 'dot' : node.textContent,opacity:+css.opacity,
    whiteSpace:text && getComputedStyle(text).whiteSpace,display:css.display};
}
function resetMorph(el){
  if(!islandMotion)return;
  cancelAnimationFrame(islandMotion.frame);
  for(const item of islandMotion.echoes)item.node.remove();
  for(const node of islandParts(el)){
    node.style.transform=node.style.opacity=node.style.pointerEvents='';
  }
  for(const prop of ['--cut-l','--cut-r','--cut-b','--curve'])el.style.removeProperty(prop);
  islandMotion=null;
}

// 回弹只借用岛内的留白。位移很小时按比例减弱，长文案也不会挤到旁边的控件。
function islandRebound(distance,limit){
  return Math.sign(distance)*Math.min(Math.abs(distance)*.12,limit);
}

function morphIsland(el,open,renderBody){
  const glass=el.querySelector('.island-glass'),body=el.querySelector('.island-body');
  const toggling=el.classList.contains('big')!==open;
  const before=glass.getBoundingClientRect();
  const radius=()=>parseFloat(getComputedStyle(glass).borderTopLeftRadius);
  const oldRadius=Math.min(radius(),before.height/2);
  const nodes=islandParts(el);
  // 快速改向时，仍在淡出的那一行也可以重新成为正文。
  const old=nodes.map(islandSnapshot);
  for(const item of islandMotion?.echoes || [])old.push(islandSnapshot(item.node,item.index));
  const visible=old.filter(item=>item && item.opacity>.001);
  for(const item of visible){
    if(item.index!==0)item.copy=item.node.cloneNode(true);
  }
  resetMorph(el);
  el.classList.toggle('big',open);
  renderBody(true);
  const after=glass.getBoundingClientRect();
  if(!after.width || !before.width || reduceMotion())return;
  const newRadius=Math.min(radius(),after.height/2);
  const dx=before.left-after.left,dr=before.right-after.right,dh=before.height-after.height;
  const layers=[],echoes=[];
  nodes.map(islandSnapshot).forEach(item=>{
    if(!item)return;
    const {node,index,box,key}=item;
    const match=visible.findIndex(a=>a.index===index && a.key===key &&
      (index!==1 || Math.abs(a.box.height-box.height)<.1));
    const prev=match<0 ? null : visible.splice(match,1)[0];
    const anchor=index<2 ? dx : dr;
    const prior=old[index];
    layers.push({node,index,x:prev ? prev.box.left-box.left : anchor,
      y:prev ? prev.box.top-box.top : index===1 && prior ? prior.box.top-box.top : 0,
      opacity:prev ? prev.opacity : 0});
  });
  // 旧内容只保留一个短淡出的快照，不参与布局，也不能截获键盘或鼠标。
  for(const item of visible){
    if(!item.copy || echoes.some(e=>e.index===item.index))continue;
    const {copy:node,box,index,opacity}=item;
    node.removeAttribute('id');
    node.querySelectorAll('[id]').forEach(child=>child.removeAttribute('id'));
    node.querySelectorAll('.tick,.swap').forEach(child=>child.classList.remove('tick','swap'));
    node.classList.add('island-echo');node.inert=true;node.setAttribute('aria-hidden','true');
    if(index===1)node.querySelector('.itext').style.whiteSpace=item.whiteSpace;
    const anchor=index<2 ? dx : dr;
    Object.assign(node.style,{display:item.display,top:(box.top-after.top)+'px',
      left:(box.left-after.left-anchor)+'px',width:box.width+'px',height:box.height+'px',
      justifyContent:'flex-end',flexWrap:'wrap'});
    body.appendChild(node);
    const echo={node,index,x:anchor,y:0,opacity,leaving:true};
    echoes.push(echo);layers.push(echo);
  }
  if(!echoes.length && Math.abs(dx)+Math.abs(dr)+Math.abs(dh)<.01 &&
      layers.every(l=>!l.x && !l.y && (l.index===0 || l.opacity===1)))return;
  const duration=toggling ? (open ? 440 : 400) : 240;
  const left=islandRebound(dx,8),right=islandRebound(dr,8);
  const bottom=islandRebound(dh,dh>0 ? 3 : 6);
  const motion=islandMotion={frame:0,echoes};
  const start=performance.now();
  function paint(now){
    if(islandMotion!==motion)return;
    const time=Math.max(0,now-start);
    if(time>=duration || reduceMotion()){resetMorph(el);return;}
    // 前半程内容平移到位，外框和裁切边缘多走一点，后半程只让边缘回落。
    // 两段共用一个时钟。中点和终点速度都为零，原地换提示不额外回弹。
    const t=time/duration,u=toggling ? Math.min(1,2*t) : t;
    const remaining=(1-u)**3*(1+3*u);
    const bounce=toggling ? (4*t*(1-t))**3 : 0;
    el.style.setProperty('--cut-l',(dx*remaining-left*bounce)+'px');
    el.style.setProperty('--cut-r',(-dr*remaining+right*bounce)+'px');
    el.style.setProperty('--cut-b',(-dh*remaining+bottom*bounce)+'px');
    el.style.setProperty('--curve',(newRadius+(oldRadius-newRadius)*remaining)+'px');
    for(const layer of layers){
      const {node,index,x,y,opacity,leaving}=layer;
      node.style.transform='translate3d('+x*remaining+'px,'+y*remaining+'px,0)';
      if(index===0)continue; // 保留运行状态圆点自身的呼吸节奏
      const fade=Math.max(0,Math.min(1,leaving ? time/135 : (time-(opacity ? 0 : 30))/175));
      const mix=fade*fade*(3-2*fade);
      const alpha=opacity+((leaving ? 0 : 1)-opacity)*mix;
      node.style.opacity=String(alpha);
      if(index===3){
        const moving=Math.max(Math.abs(x),Math.abs(y))*remaining>2;
        node.style.pointerEvents=leaving || alpha<.7 || moving ? 'none' : '';
      }
    }
    motion.frame=requestAnimationFrame(paint);
  }
  paint(start);
}
window.addEventListener('resize',()=>resetMorph($('island')));
