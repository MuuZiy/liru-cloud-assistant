<#
=====================================================================
 砺儒云课堂 · 课程视频播放辅助脚本   auto_course.ps1
---------------------------------------------------------------------
 工作方式（浏览器由你自己操作）：
   1. 你先打开日常 Edge，允许调试连接，再运行「1-接管Edge.bat」，
      登录后自己点进任意一讲的视频页面，并把左上角的课程索引打开；
   2. 再双击「2-开始刷课.bat」：脚本附着到那个 Edge 窗口，
      自动识别你当前打开的视频，从课程索引里读取本小节的视频列表，
      然后从当前这一讲开始，逐讲播放、读取进度、写完自动切下一讲；
   3. 考勤按配置处理。按钮缺失或不明确时提醒本人确认，页面状态不明时停止本轮。
      弹窗消失后重新核对本讲，不据此判定考勤或课程已通过。

 它不做什么（有意为之）：
   * 不修改页面脚本、不拦截或伪造进度上报、不改 cookie/localStorage；
   * 不倍速、不拖动跳播、不静默后台空跑；
   * 不保存账号密码（登录由你在浏览器里手动完成）。

 运行：
   常规使用：双击 2-开始刷课.bat
   接管浏览器：双击 1-接管Edge.bat（旧文件名也兼容）
   只识别不播放：-ScanOnly（控制台「重新识别」按钮用的就是它：读课程结构 +
               实时核对每讲完成情况，写完 课程结构.json 就退出）
   干跑自检：  powershell -NoProfile -ExecutionPolicy Bypass -File auto_course.ps1 -DryRun
               （只做环境检查、附着、列表读取，不实际播放）
   链路自检：  powershell -NoProfile -ExecutionPolicy Bypass -File auto_course.ps1 -SelfTest
               （只连接现有课堂标签，不登录、不播放、不启动浏览器）

 依赖：PowerShell 5.1 + Microsoft Edge + Python 标准库，无需联网安装组件。
=====================================================================
#>

param(
    [switch]$DryRun,
    [switch]$SelfTest,
    [switch]$AttachEdge,
    [switch]$ScanOnly,      # 只识别：读课程结构 + 实时核对每讲完成情况，写完 课程结构.json 就退出（不播放）
    [string]$ScanHandoff = '',
    [string]$ConfigPath = '',
    [int]$Limit = 0,        # 只处理计划列表的前 N 讲（0 = 按配置/全部）
    [string]$Scope = 'forward',   # forward=从当前讲刷到课程末尾（默认）；current=只刷当前章（从当前讲开始+回绕）；chapter=刷完某一章；all=刷完全部章节
    [string]$Chapter = ''         # Scope=chapter 时的章节名（支持部分匹配）
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# =====================================================================
# 0. 路径与全局状态
# =====================================================================
$ScriptDir = $PSScriptRoot
if ([string]::IsNullOrEmpty($ScriptDir)) {
    $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
}
if ([string]::IsNullOrEmpty($ConfigPath)) { $ConfigPath = Join-Path $ScriptDir '配置.json' }
$LogPath  = Join-Path $ScriptDir '运行日志.txt'
$StopFlag = Join-Path $ScriptDir 'stop.flag'
$PidFile  = Join-Path $ScriptDir 'run.pid'
$PaceStateFile = Join-Path $ScriptDir '请求节奏.json'

# 识别规则单独一个文件：引擎与控制台共用同一套判定，且能被独立测试。
# 用点源加载会受执行策略限制（用户机器默认可能是 Restricted），
# 所以改成"读文本 + Invoke-Expression"—— 等价于把规则内联进来，但不触发策略检查。
$RulesFile = Join-Path $ScriptDir '识别规则.ps1'
if (-not (Test-Path -LiteralPath $RulesFile)) {
    throw "找不到识别规则文件：$RulesFile（它必须和 auto_course.ps1 放在同一目录）"
}
try {
    $rulesText = [System.IO.File]::ReadAllText($RulesFile, [System.Text.Encoding]::UTF8)
    Invoke-Expression $rulesText
} catch {
    throw ("加载识别规则失败：{0}" -f $_.Exception.Message)
}

$script:NotifyIcon = $null
$script:LastMsg    = ''      # 日志限流：上一句日志正文（原始，不含重复计数后缀）
$script:RepeatN    = 0       # 日志限流：同一句连续重复了多少次
$script:LastMsgAt  = $null   # 日志限流：上一句日志的写入时间
# 防休眠：挂机刷课期间保持系统与屏幕唤醒（进程退出后 Windows 自动恢复默认行为）
try {
    Add-Type -Namespace Native -Name Power -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);' -ErrorAction Stop
    $null = [Native.Power]::SetThreadExecutionState(0x80000003)   # CONTINUOUS | SYSTEM | DISPLAY
} catch { }

. (Join-Path $ScriptDir '引擎\日志提醒.ps1')

. (Join-Path $ScriptDir '引擎\配置节奏.ps1')

. (Join-Path $ScriptDir '引擎\页面提示.ps1')

# =====================================================================
# 3. 环境与 Edge
# =====================================================================


function Test-ProcessAlive {
    # 判断某个 PID 是否还活着（用于"已有脚本在跑吗"的单实例保护）
    param([int]$Id)
    if ($Id -le 0) { return $false }
    try {
        $p = [System.Diagnostics.Process]::GetProcessById($Id)
        try { return (-not $p.HasExited) } finally { $p.Dispose() }
    } catch [System.ArgumentException] {
        return $false
    } catch {
        throw '无法核验进程状态，保留原有记录'
    }
}


. (Join-Path $ScriptDir '引擎\通信.ps1')

# =====================================================================
# 5. 页面脚本片段（在页面里执行的 JS）
# =====================================================================
# =====================================================================
# 没有专用进度节点时的完成判定
# 供 Get-PlayerState（当前页面）与批量核对（fetch 各讲页面）共用同一套逻辑。
# 明确的播放进度以 100% 为准，读不到时才检查平台标准标记。
# =====================================================================
$JudgeFnJs = @'
  function judgeCompletion(doc, main) {
    // 返回 true=已完成 / false=未完成 / null=判不出来
    // 有明确的播放进度时，达到 100% 才视为完成。
    var txt = ((main && main.textContent) || '').replace(/\s+/g, ' ');
    // 平台记录的观看进度：百分比必须**紧跟在标签后面**（只允许少量空白/冒号），
    // 否则会跨字符咬到"需要达到90%"里的数字。
    var mProg = txt.match(/我的播放进度[\s:：]{0,4}?(\d{1,3}(?:\.\d+)?)\s*[%％]/);
    if (mProg) { return parseFloat(mProg[1]) >= 100; }
    // 页面没有进度信息时，退回平台标准完成标记（别的插件/主题可能用这套）
    var html = (main && main.innerHTML) || '';
    if (/data-completionstate="(1|2)"/.test(html)) { return true; }
    if (/completion-complete/.test(html) && !/completion-incomplete/.test(html)) { return true; }
    // 判不出来 → null（交给上层回退：课程索引 / 逐讲打开核对）
    return null;
  }
'@

# 所有页面读取脚本在连接前只加载一次，动态活动数据仍在调用处用 JSON 注入。
. (Join-Path $ScriptDir '引擎\页面脚本.ps1')
$pages = Import-PageScripts -Directory (Join-Path $ScriptDir '页面') -Judge $JudgeFnJs
$JsGetState = $pages.GetState
$JsCourseScan = $pages.CourseScan
$JsActivityProbe = $pages.ActivityProbe
$JsBatchCompletion = $pages.BatchCompletion

# 状态读取与 play() 在同一次页面执行中完成，防止检查后切讲、刷新或出现弹窗。
$JsCallPlay = @'
(function (raw, id, href, documentTime) {
  var st = JSON.parse(raw);
  if (!st.hasVideo || st.activityId !== id || st.href !== href || st.documentTime !== documentTime ||
      st.dialog || st.otherPlaying || st.ended || st.completed || st.startDelayMs > 0) return 'blocked';
  var v = document.querySelector('video');
  if (!v) return 'novideo';
  if (!v.paused) return 'already-playing';
  try { var p = v.play(); if (p && p.catch) { p.catch(function () { }); } return 'called'; }
  catch (e) { return 'error'; }
})
'@

# 临执行前在同一份文档中重读进度、活动和提示。只允许原地刷新或在第二次停滞时暂停。
$JsZeroAction = @'
(function (raw, notice, ready, id, href, stamp, current, duration, action) {
  var st = JSON.parse(raw), site = JSON.parse(notice);
  if (ready !== true || st.activityId !== id || st.href !== href || st.documentTime !== stamp ||
      site.href !== href || site.risk !== '' || !st.hasVideo || st.otherPlaying || st.dialog) return 'blocked';
  if (st.zeroCard !== true || st.platPct !== 0 || st.completed || !st.completedKnown ||
      st.paused || st.ended || st.seeking || st.rate !== 1 || st.duration !== duration ||
      st.current < current || st.current > current + 5 || st.current >= duration - 1) return 'changed';
  if (action === 'reload') { location.reload(); return 'reload'; }
  if (action === 'pause') {
    var video = document.querySelector('video');
    video.pause();
    return video.paused === true ? 'paused' : 'blocked';
  }
  return 'blocked';
})
'@

# 从头重播本讲（用于"播完了但平台进度仍没满"的情况，见 Invoke-WatchVideo 里的说明）
$JsReplay = @'
(function () {
  var v = document.querySelector('video');
  if (!v) { return 'novideo'; }
  try { v.currentTime = 0; } catch (e) { }
  try { var p = v.play(); if (p && p.catch) { p.catch(function () { }); } return 'replayed'; }
  catch (e) { return 'error'; }
})()
'@

# 停止/退出时把页面里的视频暂停（脚本不跑了，视频也不该在后台继续播）
$JsPauseVideo = @'
(function () {
  var v = document.querySelector('video');
  if (!v) { return 'novideo'; }
  if (v.paused) { return 'already-paused'; }
  try { v.pause(); return 'paused'; } catch (e) { return 'error'; }
})()
'@

$JsReleaseMedia = @'
(async function () {
  var failed=false, media=[];
  function collect(doc) {
    var vs=doc.querySelectorAll('video,audio');
    for(var i=0;i<vs.length;i++) media.push(vs[i]);
    var frames=doc.querySelectorAll('iframe');
    for(var f=0;f<frames.length;f++) {
      try {
        var child=frames[f].contentDocument;
        if(child) collect(child); else failed=true;
      } catch(e) { failed=true; }
    }
  }
  function pause(v) {
    if (v.paused) return true;
    return new Promise(function(resolve) {
      function finish(ok) {
        clearTimeout(timer);
        v.removeEventListener('pause', afterPause);
        resolve(ok);
      }
      function onPause() { finish(v.paused); }
      var timer=setTimeout(function(){finish(false);}, 800);
      // 等 pause 的所有处理器都走完，再从下一次任务继续。
      function afterPause() {
        clearTimeout(timer);
        setTimeout(onPause, 0);
      }
      v.addEventListener('pause', afterPause, {once:true});
      try { v.pause(); } catch(e) { finish(false); }
    });
  }
  collect(document);
  // 先让播放器正常分发 pause。立即 load() 会重置媒体并清掉排队的媒体事件。
  var paused=await Promise.all(media.map(pause));
  if (paused.some(function(ok){return !ok;}) || media.some(function(v){return !v.paused;})) {
    return JSON.stringify({ok:false,total:media.length});
  }
  media.forEach(function(v){
    try {
      v.autoplay=false;
      v.removeAttribute('autoplay');
      if(v.srcObject) v.srcObject=null;
      v.querySelectorAll('source').forEach(function(n){n.removeAttribute('src');n.removeAttribute('srcset');});
      v.removeAttribute('src');
      v.load();
    } catch(e) { failed=true; }
  });
  var released=false;
  for(var attempt=0;attempt<10;attempt++) {
    released=media.every(function(v){return v.paused && !v.srcObject && !v.hasAttribute('src') && !v.querySelector('source[src]') && v.readyState===0 && (v.networkState===0 || v.networkState===3) && v.buffered.length===0;});
    if(released) break;
    await new Promise(function(resolve){setTimeout(resolve,100);});
  }
  if(!released) failed=true;
  return JSON.stringify({ok:!failed,total:media.length});
})()
'@

# 风控信号探测（只读 DOM；不把考勤弹窗当风险，考勤由自动长按处理）
$JsSiteRiskProbe = @'
(function () {
  var href = location.href || '';
  function vis(n) {
    if (!n) return false;
    var r = n.getBoundingClientRect(), s = getComputedStyle(n);
    return r.width > 0 && r.height > 0 && s.display !== 'none' && s.visibility !== 'hidden' && s.opacity !== '0';
  }
  function notices() {
    var out = [], ns = document.querySelectorAll('[role="alert"],[role="dialog"],.toast,.alert-warning,.alert-danger,.layui-layer-content,.el-message,.modal.show,.moodle-dialogue');
    for (var i = 0; i < ns.length; i++) {
      if (vis(ns[i])) out.push((ns[i].innerText || ns[i].textContent || '').replace(/\s+/g, ' ').trim());
    }
    return out;
  }
  function simultaneous(s) {
    return /(?:禁止|不可|不能|不允许|请勿)\s*同时\s*(?:观看|播放)(?:[^。！？；\n]{0,12}视频|(?=\s*[。！!，,；;]|$))/.test(s)
      || /(?:检测到|发现)[^。！？；\n]{0,12}同时\s*(?:观看|播放)\s*(?:多个|两个|两段)\s*视频/.test(s)
      || /(?:请(?:先)?|须先|需要先)\s*(?:关闭|暂停|停止(?:播放)?)\s*(?:上一个|上一讲(?:的)?|其他|其它|正在播放的)\s*视频/.test(s)
      || /视频\s*(?:禁止|不可|不能|不允许)\s*同时\s*(?:观看|播放)/.test(s);
  }
  var handoffPattern = /^[×✕\s]*禁止\s*同时\s*(?:观看|播放)\s*多个\s*视频\s*[，,]\s*(?:其他|其它)视频\s*【[^】]{1,200}】\s*将暂停[。！!\s×✕]*$/;
  // 所有阶段都忽略这两种普通黄条。只过滤整条匹配的消息，保留同屏的其他要求。
  var reminderPattern = /^[×✕\s]*(?:您\s*)?(?:视频\s*)?(?:禁止|不可|不能|不允许|请勿)\s*同时\s*(?:观看|播放)(?:\s*(?:多个|两个|两段)?\s*视频)?[。！!\s×✕]*$/;
  function hasConcurrentMedia(doc) {
    var active = 0;
    function count(page) {
      page.querySelectorAll('video,audio').forEach(function(media){
        if (!media.paused && !media.ended) active++;
      });
      page.querySelectorAll('iframe').forEach(function(frame){
        try { if (frame.contentDocument) count(frame.contentDocument); } catch(e) {}
      });
    }
    count(doc);
    return active > 1;
  }
  var risk = '', reason = '';
  var caps = document.querySelectorAll('input[name*="captcha" i],input[id*="captcha" i],iframe[src*="recaptcha"],iframe[src*="hcaptcha"],.geetest_panel,.geetest_holder,.nc-container,.g-recaptcha,.h-captcha,.cf-turnstile');
  for (var i = 0; i < caps.length; i++) { if (vis(caps[i])) { risk = 'captcha'; reason = '网站要求验证码或安全验证'; break; } }
  if (!risk && /captcha|challenge|security[-_]?check|\/verify(?:\/|\.)/i.test(href)) { risk = 'captcha'; reason = '网站要求安全验证'; }
  if (!risk) {
    var texts = notices();
    var remaining = texts.filter(function(text){
      return !handoffPattern.test(text) && !reminderPattern.test(text);
    });
    var s = remaining.join(' ');
    if (/(?:访问|请求)(?:过于|太|过度)?频繁|访问频率.{0,8}(?:限制|超)|too many requests|rate limit/i.test(s)) { risk = 'rate'; reason = '网站限制访问频率'; }
    else if (/(?:请输入|请完成|需要通过).{0,12}(?:验证码|安全验证|人机验证)|verify (?:you are|that you are) human|checking your browser/i.test(s)) { risk = 'captcha'; reason = '网站要求验证或安全验证'; }
    else if (/服务(?:暂时)?不可用|系统(?:繁忙|异常)|internal server error|bad gateway|service unavailable/i.test(s)) { risk = 'server'; reason = '网站返回异常服务提示'; }
    else if (/当前视频已被禁止播放/.test(s)) { risk = 'blocked'; reason = '当前视频已被禁止播放'; }
    else if (simultaneous(s) ||
             (remaining.length < texts.length && hasConcurrentMedia(document))) {
      risk = 'simultaneous'; reason = '平台提示同时观看多个视频';
    }
  }
  if (!risk && /网络(?:连接)?(?:异常|中断|失败|超时|不稳定)|请检查网络(?:连接)?|network error/i.test(s)) {
    risk = 'network'; reason = '网页提示网络异常';
  }
  if ((!risk || risk === 'network') && /\/login\/index\.php|\/login\?|\/auth\/|\/sso\//i.test(href)) {
    var pw = document.querySelector('input[type="password"]');
    if (pw && vis(pw)) { risk = 'login'; reason = '登录已失效，需要重新登录'; }
  }
  return JSON.stringify({ risk: risk, reason: reason, href: href });
})()
'@

# 当前活动编号
$JsCurrentId = @'
(function () {
  // 只认活动页 /mod/<插件>/view.php?id=N；课程首页的 course/view.php?id=N 是课程 id，
  // 不能当成当前活动 id（否则 current 范围会静默退化成整门课）。
  var u = new URL(location.href), id = u.searchParams.get('id') || '';
  return /\/mod\/[^/]+\/view\.php$/.test(u.pathname) && /^\d+$/.test(id) ? id : '';
})()
'@

# 当前页所属章节名（面包屑里那个 course/section.php 链接的文字，例如「第一周-教学视频」）
$JsSectionName = @'
(function () {
  var a = document.querySelector('.breadcrumb a[href*="course/section.php"]');
  if (a) { var t = (a.textContent || '').replace(/\s+/g, ' ').trim(); if (t) { return t; } }
  a = document.querySelector('a[href*="course/section.php"]');
  if (a) { var t2 = (a.textContent || '').replace(/\s+/g, ' ').trim(); if (t2) { return t2; } }
  return '';
})()
'@

# 页面就绪判断
$JsReady      = 'document.readyState === "complete" && !!document.querySelector("video")'
$JsLoaded     = 'document.readyState === "complete"'
$JsHref       = 'location.href'

. (Join-Path $ScriptDir '引擎\页面导航.ps1')

. (Join-Path $ScriptDir '引擎\课程采集.ps1')
. (Join-Path $ScriptDir '引擎\播放计划.ps1')

. (Join-Path $ScriptDir '引擎\确认等待.ps1')

. (Join-Path $ScriptDir '引擎\播放监控.ps1')

# 10. 编码自检与链路自检
# =====================================================================
function Test-ScriptEncoding {
    # 防线：脚本里的中文常量必须能从文件正确读出。
    # 若文件编码被改动（例如用会改写编码的编辑器保存成 ANSI），
    # 中文会变成乱码，导致「已完成/播放/学习确认」等判断全部失效，这里提前拦下。
    $expect = ([string][char]0x5DF2) + ([string][char]0x5B8C) + ([string][char]0x6210)   # 已完成
    if ('已完成' -ne $expect) {
        Write-Host ''
        Write-Host '[致命错误] 脚本文件编码异常：中文常量读取错误。' -ForegroundColor Red
        Write-Host '           请用原始文件重新覆盖 auto_course.ps1，' -ForegroundColor Red
        Write-Host '           不要用会改变文件编码的编辑器另存。' -ForegroundColor Red
        return $false
    }
    return $true
}

function Invoke-SelfTest {
    param($Run)
    # 只验证现有课堂标签的连接和只读脚本，不创建浏览器、不点击、不播放。
    $cfg = Read-Config -Path $ConfigPath
    $state = Get-EdgeAttachState -Port ([int]$cfg.debug_port)
    if (-not $state.connected) { throw '尚未接管 Edge，请先在控制台连接' }
    $ws = Connect-Cdp -Port ([int]$cfg.debug_port)
    $Run.Ws = $ws
    if ((Invoke-Js -Ws $ws -Expression '1 + 1') -ne 2) { throw '只读脚本自检失败' }
    $title = Invoke-Js -Ws $ws -Expression 'document.title'
    Write-Host ('接管链路只读自检通过：' + $title) -ForegroundColor Green
}

# =====================================================================
# 11. 主流程
# =====================================================================


. (Join-Path $ScriptDir '引擎\接管.ps1')

function Invoke-Main {
    param($Run = @{})
    Write-Host ''
    Write-Host '==============================================================' -ForegroundColor Cyan
    Write-Host '  砺儒云课堂 · 课程视频播放辅助脚本' -ForegroundColor Cyan
    Write-Host '  说明：1 倍速真实播放；考勤按配置处理，请留意 Edge 中的提示。' -ForegroundColor Cyan
    Write-Host '==============================================================' -ForegroundColor Cyan
    Write-Host ''

    Write-Log '脚本启动' '信息'
    # 这行是给控制台认的：它据此把界面切成"正在重新识别"，
    # 而不是误报成"正在刷课"（识别会附着浏览器、也会跑几十秒）。
    if ($ScanOnly) {
        $Scope = 'all'
        Write-Log '重新识别模式：只核对每一讲的完成情况，不播放视频' '信息'
    }

    $psv = $PSVersionTable.PSVersion
    Write-Log ("PowerShell 版本：{0}" -f $psv.ToString()) '信息'
    if ($psv.Major -lt 5) { throw '需要 PowerShell 5.1 或更高版本' }

    $cfg = Read-Config -Path $ConfigPath
    $port = [int]$cfg.debug_port

    if ($AttachEdge) {
        Invoke-AttachEdge -Cfg $cfg
        Write-Log '脚本结束' '信息'
        return
    }

    # 只连接经本人授权的接管适配器。
    try { $attachState = Get-EdgeAttachState -Port $port }
    catch { throw '尚未接管 Edge。请先点控制台的「接管 Edge」，或运行「1-接管Edge.bat」' }
    if (-not $attachState.connected) { throw ([string]$attachState.message) }

    Initialize-Notification
    $ws = Connect-Cdp -Port $port
    $Run.Ws = $ws
    if (-not $ws -or (Test-StopRequested)) { return }
    $null = Send-CdpCommand -Ws $ws -Method 'Page.enable' -TimeoutMs 5000
    if (Test-StopRequested) { return }
    $null = Send-CdpCommand -Ws $ws -Method 'Runtime.enable' -TimeoutMs 5000
    if (Test-StopRequested) { return }

    $href = Invoke-Js -Ws $ws -Expression $JsHref -TimeoutMs 5000
    if (-not ($href -and $href -match '(?:/mod/[^/]+/view\.php|/course/(?:view|section)\.php)(?:[?#]|$)')) {
        throw '请在 Edge 中打开课程页或一讲视频，再回到控制台操作。'
    }
    Write-Log ("已识别到课程页面：{0}" -f $href) '成功'

    # 重新识别绑定本次读取的页面，开始播放仍只认唯一活动。两者都不沿用旧的播放证据。
    $Run.Handoff = $null
    if ($ScanOnly -and $href -cmatch '^https://[a-zA-Z0-9.-]+/course/(?:view|section)\.php(?:[?#]|$)') {
        $Run.Handoff = @{url=$href; notice=''; document=$null}
    } elseif ($href -cmatch '^https://[a-zA-Z0-9.-]+/mod/[a-z][a-z0-9_]*/view\.php\?([^#]*)') {
        $query = $Matches[1]
        if ($query -cmatch '(?:^|&)id=[0-9]+(?:&|$)' -and ([regex]::Matches($query, '(?:^|&)id=')).Count -eq 1) {
            $Run.Handoff = @{url=$href; notice=''; document=$null}
        }
    }
    $useScannedProgress = $false
    $scanDocument = ''
    if ($ScanOnly) {
        if ($ScanHandoff) { $scanDocument = Get-ScanDocumentKey -Ws $ws }
        $courseStruct = Get-CourseStructure -Ws $ws -Cfg $cfg -Handoff $Run.Handoff
        if (-not $courseStruct) { throw '未能读取课程清单。请确认 Edge 中已登录、课程页能正常打开，再点「重新识别」。' }
    } else {
        $warning = Get-SiteRisk -Ws $ws -Handoff $Run.Handoff -RequireObservation
        if (Test-StopRequested) { return }
        if ($warning) {
            if ($warning.risk -in 'network','unreadable') { $Run.StopReason = 'unreadable' }
            throw ("课堂页面出现异常提示：{0}。请在 Edge 中处理后再开始。" -f $warning.reason)
        }
        $courseStruct = Read-IdentifiedCourse -Href $href
        if ($ScanHandoff -and $courseStruct.scan_handoff -ceq $ScanHandoff -and $courseStruct.scan_document) {
            $file = Join-Path $ScriptDir '课程结构.json'
            $age = ([DateTime]::UtcNow - [IO.File]::GetLastWriteTimeUtc($file)).TotalSeconds
            $useScannedProgress = $age -ge 0 -and $age -lt 120 -and
                $courseStruct.scan_document -ceq (Get-ScanDocumentKey -Ws $ws)
        }
    }

    $videos = @(Get-Playlist -Ws $ws -Data $courseStruct -Cfg $cfg -Scope $Scope -Chapter $Chapter)
    $scanResults = @{}
    if ($ScanOnly) {
        $scan = Get-PendingVideos -Ws $ws -Cfg $cfg -Handoff $Run.Handoff -Videos $videos
        if ($null -eq $scan -or (Test-StopRequested)) {
            Write-Log '识别过程被停止' '提醒'
            return
        }
        $courseStruct = Set-StructDone -Struct $courseStruct -Results $scan.results
        $courseStruct | Add-Member -NotePropertyName identified -NotePropertyValue $true -Force
        $sameDocument = $scanDocument -and $scanDocument -ceq (Get-ScanDocumentKey -Ws $ws)
        $saved = if ($sameDocument) {
            Write-CourseStructureFile -Data $courseStruct -HandoffToken $ScanHandoff -DocumentKey $scanDocument
        } else {
            Write-CourseStructureFile -Data $courseStruct
        }
        if (-not $saved) { return }
        Write-Log ("重新识别完成：核对到 {0} 讲还没完成（只识别，不播放）" -f $scan.pending.Count) '成功'
        return
    }

    if ($videos.Count -eq 0) {
        throw '当前范围没有可播放的视频。请改一下刷课范围，或点「重新识别」更新清单。'
    }
    if ($useScannedProgress -and -not $DryRun) {
        $scan = Get-PendingVideos -Ws $ws -Cfg $cfg -Handoff $Run.Handoff -Videos $videos -SkipUnknownProbe
        $scanResults = $scan.results
        $videos = @($scan.pending)
        if ($videos.Count -eq 0) {
            Write-Log '识别结果：这门课的讲都已经完成了，本轮没有需要播放的内容' '成功'
            return
        }
    }

    # auto_next=false：只处理本轮列表的第一讲（给“我只要刷这一讲”的场景）
    if ($null -ne $cfg.auto_next -and -not [bool]$cfg.auto_next -and $videos.Count -gt 1) {
        $videos = @($videos[0])
    }

    $limit = [int]$cfg.limit_videos
    if ($Limit -gt 0) { $limit = $Limit }     # 命令行 -Limit 优先于配置文件
    if ($limit -gt 0 -and $videos.Count -gt $limit) { $videos = @($videos[0..($limit - 1)]) }

    Write-Log ("本次将处理 {0} 个视频：" -f $videos.Count) '成功'
    $i = 0
    foreach ($v in $videos) {
        $i++
        $t = $v.title
        if ([string]::IsNullOrEmpty($t)) { $t = '活动 ' + $v.id }
        Write-Log ("计划 {0}. {1}（活动 {2}）" -f $i, $t, $v.id) '信息'
        Write-Host ("   {0}. {1}（id={2}）" -f $i, $t, $v.id) -ForegroundColor Gray
    }
    Write-Host ''

    if ($DryRun) {
        Write-Log '干跑模式：仅完成环境检查、附着与列表读取，不进行实际播放' '成功'
        return
    }

    $results = @()
    $i = 0
    foreach ($v in $videos) {
        $i++
        if (Test-StopRequested) { break }
        # 每讲开始前确认浏览器连接还活着；断了就重新附着（上一讲可能刷新过页面）
        if (-not (Test-CdpAlive -Ws $ws)) {
            Write-Log '浏览器连接已断开，正在重新附着…' '警告'
            $re = $null
            try { $re = Connect-Cdp -Port ([int]$cfg.debug_port) } catch { }
            if (Test-StopRequested) {
                if ($re) { try { $re.Dispose() } catch {} }
                break
            }
            if ($re) {
                try { $ws.Dispose() } catch { }
                $Run.Ws = $ws = $re
                Write-Log '已重新连接浏览器' '成功'
            }
            else {
                Write-Log '无法重新连接浏览器，脚本停止。可稍后重新点「开始刷课」继续' '错误'
                break
            }
        }
        try {
            $results += Invoke-WatchVideo -Ws $ws -Run $Run -Video $v -Cfg $cfg -Index $i -Total $videos.Count
        } catch {
            # 未确认当前页安全前不可继续跳到下一讲。
            if (-not $Run.StopReason) { $Run.StopReason = 'unreadable' }
            $et = $v.title
            if ([string]::IsNullOrEmpty($et)) { $et = '活动 ' + $v.id }
            Write-Log ("第 {0} 讲《{1}》执行出错：{2}" -f $i, $et, $_.Exception.Message) '错误'
            $results += [pscustomobject]@{
                序号 = $i; 标题 = $et; 活动 = $v.id
                状态 = '失败'; 观看进度 = '—'; 弹窗次数 = 0
                备注 = '单讲异常：' + $_.Exception.Message
            }
        }
        # 监控只可在本讲内恢复连接，连接失败不能改为尝试下一讲。
        $ws = $Run.Ws
        if ($Run.StopReason -eq 'risk') {
            Write-Log '课堂提示未解除，本轮停止；处理后可重新开始' '错误'
        }
        if ($Run.StopReason -or (Test-StopRequested)) { break }
        if (-not $ws -or $ws.State -ne 'Open') {
            $Run.StopReason = 'connection'
            Write-Log '无法重新连接浏览器，本讲中止。可重新点「开始刷课」继续' '错误'
            break
        }
    }

    Write-Host ''
    Write-Host '==================== 汇总 ====================' -ForegroundColor Cyan
    foreach ($r in $results) {
        $note = ''
        if ($r.备注) { $note = '；' + $r.备注 }
        $line = '{0}. {1} —— {2}（进度 {3}{4}）' -f $r.序号, $r.标题, $r.状态, $r.观看进度, $note
        $color = 'Yellow'
        if ($r.状态 -like '已完成*') { $color = 'Green' }
        Write-Host $line -ForegroundColor $color
        Write-Log ("汇总：{0}" -f $line) '信息'
    }
    Write-Host '==============================================' -ForegroundColor Cyan

    # 把本轮的最终结果也写回章节结构：控制台显示的"还剩几讲"用的就是这份实时数据
    try {
        if ($courseStruct -and $results.Count -gt 0) {
            foreach ($r in $results) {
                if ([string]$r.状态 -like '已完成*') { $scanResults[[string]$r.活动] = $true }
            }
            $courseStruct = Set-StructDone -Struct $courseStruct -Results $scanResults
            $null = Write-CourseStructureFile -Data $courseStruct
        }
    } catch { }
    Write-Log '脚本结束' '信息'
}

# =====================================================================
# 12. 入口
# =====================================================================
# 只保留跨讲共享的连接、切讲交接和中止原因。由入口负责释放最终连接。
$run = @{ Ws=$null; Handoff=$null; StopReason='' }
try {
    # 单实例保护用命名 Mutex：PID 文件只能“事后判断”，两个进程可以同时通过检查；
    # Mutex 是原子的，进程退出（包括强杀）后内核自动释放。
    $engineMutex = New-Object System.Threading.Mutex($false, 'Local\LiruCourseConsoleEngine')
    $mutexHeld = $false
    try {
        $mutexHeld = $engineMutex.WaitOne(0)
    } catch [System.Threading.AbandonedMutexException] {
        $mutexHeld = $true      # 上一个进程异常退出；锁已经归我们
    }
    if (-not $mutexHeld) {
        $msg = '已经有一个刷课脚本在运行，本次不再重复启动。要重新开始请先点控制台的「停止」或双击 停止刷课.bat'
        Write-Log $msg '警告'
        Write-Host ('  ' + $msg) -ForegroundColor Yellow
        exit 3
    }

    # 保留启动期间的停止信号，先于 run.pid 写入也能取消任务。
    if ((Test-Path -LiteralPath $StopFlag) -and
        [IO.File]::GetLastWriteTimeUtc($StopFlag) -ge [Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime()) {
        try { Write-StopSource } catch { }
        return
    }
    if (Test-Path -LiteralPath $StopFlag) { Remove-Item -LiteralPath $StopFlag -Force }

    # 独占引擎锁后仍需核验 PID，避免覆盖未知进程的记录。
    if (Test-Path -LiteralPath $PidFile) {
        $other = 0
        try { $other = [int]((Get-Content -LiteralPath $PidFile -Raw -ErrorAction Stop).Trim()) } catch { throw '无法核验 run.pid，已保留原记录' }
        if ($other -le 0) { throw '运行记录无效，已保留原记录' }
        if (($other -gt 0) -and ($other -ne $PID) -and (Test-ProcessAlive -Id $other)) {
            throw '运行记录指向仍在运行的进程，已保留记录，请先检查 run.pid'
        }
        Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
    }

    Set-Content -LiteralPath $PidFile -Value $PID -Encoding ASCII
    if (-not (Test-ScriptEncoding)) {
        Write-Log '脚本编码自检未通过，已中止' '错误'
        exit 2
    }
    if ($SelfTest) {
        Invoke-SelfTest -Run $run
    } else {
        Invoke-Main -Run $run
    }
}
catch {
    if ($AttachEdge) { $script:AttachFailed = $true }
    Write-Log ("发生错误：{0}" -f $_.Exception.Message) '错误'
    Write-Log '脚本结束' '信息'
    Write-Host ''
    Write-Host '常见处理办法：' -ForegroundColor Yellow
    Write-Host '  * 尚未接管 → 先在日常 Edge 允许调试，再点控制台「接管 Edge」' -ForegroundColor Yellow

    Write-Host '  * 接管端口冲突 → 修改 edge_attach_port；请勿为此关闭日常 Edge 或重建配置' -ForegroundColor Yellow
    Write-Host '  * 解析不到视频 → 确认课程索引已打开、已登录，或在 配置.json 填写 section_url' -ForegroundColor Yellow
}
finally {
    try { Close-Notification } catch { }
    try {
        if ($run.Ws) {
            # 正常结束或用户停止时尝试暂停。页面、连接、确认或平台状态不明时不再发输入。
            if (-not ($AttachEdge -or $SelfTest -or $ScanOnly -or $DryRun -or $run.StopReason)) {
                try {
                    $pr = Invoke-Js -Ws $run.Ws -Expression $JsPauseVideo -TimeoutMs 5000
                    if ($pr -eq 'paused') { Write-Log '已暂停页面中的视频' '信息' }
                } catch { }
            }
            $run.Ws.Dispose()
        }
    } catch { }
    # 只删属于自己的 pid 文件：万一有多个脚本交替运行，别把还在跑的那个的记录删掉，
    # 否则那个脚本会变成"控制台看不见、也停不掉"的孤儿
    try {
        if (Test-Path -LiteralPath $PidFile) {
            $mine = 0
            try { $mine = [int]((Get-Content -LiteralPath $PidFile -Raw -ErrorAction Stop).Trim()) } catch { $mine = 0 }
            if ($mine -eq $PID) {
                try { if (Test-StopRequested) { Write-StopSource } } catch { }
                Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
            }
        }
    } catch { }
    if ($mutexHeld) { try { $engineMutex.ReleaseMutex() } catch { } }
    if ($engineMutex) { $engineMutex.Dispose() }
}
if ($AttachEdge -and $script:AttachFailed) { exit 1 }
