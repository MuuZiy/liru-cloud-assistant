function chapterIssueFor(j, scope){
  if(!scope || scope.mode !== 'chapter') return '';
  const chapter = scope.chapter || '';
  const matches = ((j && j.chapters) || []).filter(c => c && c.name === chapter);
  if(!chapter || !matches.length) return '章节已变更，请重新选择范围';
  if(matches.length > 1) return '章节重名，请打开视频并选择从当前讲开始';
  return matches[0].known && !(matches[0].remain > 0) ? '本章已完成，请重新选择范围' : '';
}

// 主按钮、菜单、提示里的快捷操作在显示和点击时共用这些条件。只用原始状态判断能否停止。
function controlDecision(j, runtime){
  const pending = runtime.simplePending;
  const stray = !!(j.strays || []).length;
  const task = !!(j.alive || j.scan_proc || stray);
  const scanning = !!(runtime.simpleScan || pending === 'scan' || j.scan_proc || j.state === 'scanning');
  const connecting = pending === 'edge' || j.state === 'edge' || j.edge_connection?.state === 'connecting';
  const closing = runtime.quitting;
  const offline = runtime.simpleLost;
  const locked = !!(runtime.busy || pending || closing);
  let code = '', reason = '';
  if(closing){code='closing';reason='正在关闭控制台';}
  else if(offline){code='offline';reason=runtime.readWait || '控制台连接已断开，请稍后再试';}
  else if(pending === 'stop'){code='stopping';reason='正在停止，请稍候';}
  else if(j.task_issue){code='record';reason=j.task_issue;}
  else if(stray){code='stray';reason='先点「停止」清掉残留脚本';}
  else if(pending === 'start' || runtime.simpleStartWait || j.state === 'starting'){code='starting';reason='正在启动，请稍候';}
  else if(scanning){code='scanning';reason='正在更新课程清单';}
  else if(j.alive){code='running';reason='请先停止当前任务';}
  else if(connecting){code='connecting';reason='正在接管 Edge，请稍候';}
  else if(locked){code='busy';reason='正在处理当前操作，请稍候';}
  const multi = j.classroom_tabs > 1 ? '检测到多个课堂标签，请只保留要使用的课堂标签' : '';
  const pageBlock = reason || (!j.cdp_up ? '先在 Edge 中打开课程，再点「接管 Edge」' : '') || multi;
  const scan = pageBlock || (!j.caps?.includes('scan') ? '请重新打开控制台，再使用「重新识别」' : '')
    || runtime.scanWait || (!['video','course','activity','unverified'].includes(j.page)
      ? '先登录并打开课程页或一讲视频，再重新识别' : '');
  return {code, reason, multi, scanning, connecting, task, scan,
    edge:reason, stop:locked || offline ? reason : task ? '' : '当前没有可停止的任务',
    quit:locked ? reason : '',
    scope:code === 'scanning' && (!pending || pending === 'scan') ? '' : reason};
}

// 所有瞬态都由调用者传入。服务端仍会重新验证页面和课程。
function startDecision(j, runtime){
  const scope = runtime.scope;
  const chapterIssue = chapterIssueFor(j, scope);
  const needVideo = scope.mode !== 'chapter' && scope.mode !== 'all';
  const pageReady = j.page === 'video' || (!needVideo && j.page === 'course');
  const scopeReason = chapterIssue || (pageReady ? '' : needVideo
    ? '打开一讲视频，或选择章节' : '请先打开课程页或一讲视频');
  const controls = controlDecision(j, runtime);
  const result = (code, reason) => ({
    ok:code === 'ready', code, reason, chapterIssue, scopeReason, pageReady,
    controls, edgeReady:!!j.cdp_up, scanReady:!!j.can_start_from_scan && !controls.scanning
  });
  if(controls.code) return result(controls.code, controls.reason);
  if(controls.multi) return result('multiple', controls.multi);
  if(!j.cdp_up) return result('edge','先在 Edge 中打开课程，再点「接管 Edge」');
  if(j.page === 'login') return result('login','请先登录课堂');
  if(!j.can_start_from_scan) return result('scan',j.start_course_issue || '请先更新课程清单');
  if(chapterIssue) return result('chapter',chapterIssue);
  if(!pageReady) return result('page',scopeReason);
  return result('ready','');
}
