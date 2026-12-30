function Get-ReadyJsForId {
    # 读取地址与 readyState 必须在同一份文档中完成，防止旧讲的完成标记串到下一讲。
    param([string]$Id, [string]$Url)
    if ($Id -notmatch '^[0-9]+$') { return 'false' }
    $wanted = if ($Url) { 'new URL(' + (ConvertTo-Json -InputObject $Url -Compress) + ')' } else { 'u' }
    return "(function(){var u=new URL(location.href),t=$wanted;return document.readyState==='complete' && /^\/mod\/[a-z][a-z0-9_]*\/view\.php`$/.test(u.pathname) && u.origin===t.origin && u.pathname===t.pathname && u.searchParams.getAll('id').length===1 && u.searchParams.get('id')==='$Id';})()"
}

# =====================================================================
# 6. 页面操作
# =====================================================================
function Get-PlayerState {
    # 超时缩短到 8 秒：偶发读不到时能快速重试，不会一卡就是 30 秒
    param($Ws, [int]$TimeoutMs = 8000)
    $raw = Invoke-Js -Ws $Ws -Expression $JsGetState -TimeoutMs $TimeoutMs
    if ([string]::IsNullOrEmpty($raw)) { return $null }
    try { $state = ConvertFrom-Json -InputObject $raw } catch { return $null }
    # PowerShell 会把非空字符串 "false" 转为真，必须在页面边界检查类型。
    if ($state -isnot [pscustomobject]) { return $null }
    foreach ($field in 'hasVideo','visible','otherPlaying','dialog','paused','ended','completed','completedKnown') {
        if ($state.$field -isnot [bool]) { return $null }
    }
    if ($state.completed -and -not $state.completedKnown) { return $null }
    foreach ($key in 'zeroCard','seeking') {
        if ($null -ne $state.$key -and $state.$key -isnot [bool]) { return $null }
    }
    foreach ($key in 'sampleMs','startDelayMs','platPct') {
        $number = $state.$key
        # Windows PowerShell 5.1 的 ConvertFrom-Json 通常把小数读作 Decimal。
        if ($null -ne $number -and (($number -isnot [int] -and $number -isnot [long] -and
            $number -isnot [decimal] -and $number -isnot [double]) -or
            $number -lt 0 -or [double]::IsNaN($number) -or [double]::IsInfinity($number))) { return $null }
    }
    if ($state.platPct -gt 100 -or $state.startDelayMs -gt 2500 -or
        ($state.zeroCard -and ($null -eq $state.platPct -or $state.platPct -ne 0 -or
            -not $state.completedKnown -or $state.completed))) { return $null }
    foreach ($key in 'holdX','holdY') {
        if ($null -ne $state.$key -and ($state.$key -isnot [int] -and $state.$key -isnot [long] -or
            $state.$key -lt 0 -or $state.$key -gt 100000)) { return $null }
    }
    return $state
}

function Test-StopRequested {
    if (Test-Path -LiteralPath $StopFlag) { return $true }
    return $false
}

function Write-StopSource {
    # 仅记录预定义的来源，不把标记文件原文写入日志。未知来源不能推断为本人点击。
    $source = ''
    try { $source = Get-Content -LiteralPath $StopFlag -TotalCount 1 -Encoding ASCII -ErrorAction Stop } catch { }
    switch -CaseSensitive ([string]$source) {
        'button' { Write-Log '停止来源为控制台的停止按钮' '提醒' }
        'tab'    { Write-Log '控制台关页后宽限期内未恢复连接，已请求停止' '提醒' }
        'close'  { Write-Log '关闭控制台时请求停止任务' '提醒' }
        default  { Write-Log '检测到停止标记，来源未确认' '提醒' }
    }
}

function Stop-PageVideo {
    # 仅为历史媒体释放测试保留。正常播放、停止和切讲均不得调用。
    param($Ws, [ref]$MediaCount)
    if (Test-StopRequested) { return $false }
    $raw = Invoke-Js -Ws $Ws -Expression $JsReleaseMedia -TimeoutMs 6000
    $facts = $null
    try { $facts = ConvertFrom-Json -InputObject $raw } catch { }
    if (-not $facts -or $facts.ok -isnot [bool] -or -not $facts.ok) {
        Write-Log '未能确认上一讲媒体已完全停止，等待后重试一次' '警告'
        Start-Sleep -Milliseconds (Get-JitterMs -BaseMs 1200 -Percent 30)
        if (Test-StopRequested) { return $false }
        $raw = Invoke-Js -Ws $Ws -Expression $JsReleaseMedia -TimeoutMs 6000
        try { $facts = ConvertFrom-Json -InputObject $raw } catch { }
    }
    if (-not $facts -or $facts.ok -isnot [bool] -or -not $facts.ok) { return $false }
    if ($MediaCount) { $MediaCount.Value = [int]$facts.total }
    return $true
}

function Navigate-ByLink {
    # 使用浏览器解析后的实际链接。只改本次点击的目标，点击取消或脚本异常也要恢复属性。
    param($Ws, [string]$Id, [Uri]$Target, [string]$FromUrl)
    if ($Id -notmatch '^[0-9]+$') { return 'notfound' }
    if (-not $Target -or $Target.AbsolutePath -cnotmatch '^/mod/[a-z][a-z0-9_]*/view\.php$') { return 'error' }
    $js = @'
(function () {
  var id = '__ID__', path = '__PATH__', origin = '__ORIGIN__';
  if (location.origin !== origin || location.href !== __FROM_URL__) return JSON.stringify({status:'blocked'});
  var roots = document.querySelectorAll('#courseindex, .courseindex, [data-region="courseindex"]');
  var scope = roots.length ? Array.from(roots) : [document];
  for (var root of scope) {
    for (var a of root.querySelectorAll('a[href*="/mod/"][href*="view.php"]')) {
      var u;
      try { u = new URL(a.href || a.getAttribute('href'), document.baseURI || location.origin); }
      catch (e) { continue; }
      if (u.origin !== origin || u.username || u.password || u.pathname !== path ||
          u.searchParams.getAll('id').length !== 1 || u.searchParams.get('id') !== id) continue;
      if (a.hasAttribute('download') || a.getAttribute('aria-disabled') === 'true')
        return JSON.stringify({status:'blocked'});
      var old = a.getAttribute('target');
      var base = old === null && document.querySelector('base[target]');
      var target = base ? base.getAttribute('target') : old;
      if (!target || target.toLowerCase() === '_self') {
        a.click();
      } else {
        // 只在链接本来会另开标签或窗口时临时指定当前页。
        try {
          a.setAttribute('target','_self');
          a.click();
        } finally {
          if (old === null) a.removeAttribute('target');
          else a.setAttribute('target',old);
        }
      }
      return JSON.stringify({status:'clicked'});
    }
  }
  return JSON.stringify({status:'notfound'});
})()
'@
    $js = $js.Replace('__ID__', $Id).Replace('__PATH__', $Target.AbsolutePath).Replace('__ORIGIN__', $Target.GetLeftPart([UriPartial]::Authority))
    $js = $js.Replace('__FROM_URL__', (ConvertTo-Json -InputObject $FromUrl -Compress))
    try {
        $raw = Invoke-Js -Ws $Ws -Expression $js -TimeoutMs 5000
        if ([string]::IsNullOrWhiteSpace([string]$raw)) { return 'error' }
        $info = $null
        try { $info = ConvertFrom-Json -InputObject ([string]$raw) } catch { return 'error' }
        if ($null -eq $info) { return 'error' }
        $st = [string]$info.status
        if ($st -eq 'blocked') { return 'blocked' }
        if ($st -eq 'clicked') { return 'clicked' }
        if ($st -eq 'notfound') { return 'notfound' }
    } catch { }
    return 'error'
}

function Reset-NavSocket {
    # 页面跳转途中读状态超时会把引擎的 WebSocket 置为 Aborted；本机适配器接管本身仍在。
    # 只在适配器端口上重连已绑定的课堂标签：单次最多 $BudgetSec 秒（硬次数上限双保险），每步都查停止标志。
    param($Ws, [int]$Port, $Run, [int]$BudgetSec = 6)
    if (-not $Port -or (Test-StopRequested)) { return $null }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $budgetMs = [Math]::Max(500, $BudgetSec * 1000)
    $maxAttempts = [Math]::Max(2, [int][Math]::Ceiling($budgetMs / 250) + 2)
    for ($attempt = 0; $attempt -lt $maxAttempts -and $sw.ElapsedMilliseconds -lt $budgetMs; $attempt++) {
        if (Test-StopRequested) { return $null }
        $target = $null
        try { $target = Get-CdpTarget -Port $Port } catch {
            if ($_.Exception.Message -like '*多个课堂标签*') { return $null }
            $target = $null
        }
        if (Test-StopRequested) { return $null }
        if ($target -and $target.webSocketDebuggerUrl) {
            $wsNew = $null
            $cts = $null
            try {
                $wsNew = New-Object System.Net.WebSockets.ClientWebSocket
                $wsNew.Options.Proxy = $null
                $cts = New-Object System.Threading.CancellationTokenSource
                $remainingMs = [int]($budgetMs - $sw.ElapsedMilliseconds)
                $waitMs = [Math]::Min(3000, [Math]::Max(200, $remainingMs))
                $okConnect = $wsNew.ConnectAsync([Uri]$target.webSocketDebuggerUrl, $cts.Token).Wait($waitMs)
                if (-not $okConnect -or $wsNew.State -ne 'Open') {
                    try { $cts.Cancel() } catch { }
                    throw '连接超时或未打开'
                }
            } catch {
                if ($wsNew) {
                    try { $wsNew.Abort() } catch { }
                    try { $wsNew.Dispose() } catch { }
                }
                $wsNew = $null
            } finally {
                if ($cts) { $cts.Dispose() }
            }
            if ($wsNew -and $wsNew.State -eq 'Open') {
                if (Test-StopRequested) {
                    try { $wsNew.Dispose() } catch { }
                    return $null
                }
                if ($Ws -and $Ws -ne $wsNew) { try { $Ws.Abort(); $Ws.Dispose() } catch { } }
                if ($Run) { try { $Run.Ws = $wsNew } catch { } }
                return $wsNew
            }
        }
        for ($k = 0; $k -lt 2 -and $sw.ElapsedMilliseconds -lt $budgetMs; $k++) {
            if (Test-StopRequested) { return $null }
            Start-Sleep -Milliseconds 250
        }
    }
    return $null
}

function Navigate-ToVideo {
    # 一次切讲只点一次目录链接。点完连同卸载、读超时都交给同一个就绪等待，绝不补发导航。
    param($Ws, [string]$Id, [string]$Url, [string]$ReadyJs = $JsLoaded, [int]$TimeoutSec = 90, $Cfg, $Run = @{})
    $previous = $Run.Handoff
    if ($Run) { try { $Run.Handoff = $null } catch { } }
    if ($Id -notmatch '^[0-9]+$' -or (Test-StopRequested)) { return $false }
    $ready = Get-ReadyJsForId -Id $Id -Url $Url
    $curWs = $Ws
    $here = ''
    $hereOk = $false
    for ($attempt = 0; $attempt -lt 2 -and -not $hereOk; $attempt++) {
        if (Test-StopRequested) { return $false }
        try {
            $rawHere = Invoke-Js -Ws $curWs -Expression $JsHref -TimeoutMs 5000
            if ($null -ne $rawHere -and -not [string]::IsNullOrWhiteSpace([string]$rawHere)) {
                $here = [string]$rawHere
                $hereOk = $true
                break
            }
        } catch { }
        if ($attempt -eq 0) {
            Start-Sleep -Milliseconds 500
            if (Test-StopRequested) { return $false }
        }
    }
    if (Test-StopRequested) { return $false }

    $from = $null
    $to = $null
    $tmpUri = $null
    if ($hereOk -and [Uri]::TryCreate($here, [UriKind]::Absolute, [ref]$tmpUri) -and $tmpUri.Scheme -in @('http', 'https')) { $from = $tmpUri }
    $tmpUri = $null
    if ([Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$tmpUri) -and $tmpUri.Scheme -in @('http', 'https')) { $to = $tmpUri }
    if (-not $to -or $to.UserInfo -or $to.AbsolutePath -cnotmatch '^/mod/[a-z][a-z0-9_]*/view\.php$' -or
        $to.Query -cne "?id=$Id") { return $false }
    if ($hereOk -and (-not $from -or $from.UserInfo -or
        $from.GetLeftPart([UriPartial]::Authority) -ne $to.GetLeftPart([UriPartial]::Authority))) {
        $Run.StopReason = 'unreadable'
        return $false
    }
    if ($from -and ([regex]::Matches($from.Query, '(?:^\?|&)id=')).Count -gt 1) {
        $Run.StopReason = 'unreadable'
        return $false
    }
    $samePage = $from -and $from.AbsolutePath -ceq $to.AbsolutePath -and $from.Query -cmatch "(?:^\?|&)id=$Id(?:&|$)"
    if ($samePage) {
        try {
            $verified = Invoke-Js -Ws $curWs -Expression $ready -TimeoutMs 5000
            if ($verified -is [bool] -and $verified) {
                if ($previous -and $previous.url -ceq $here) { $Run.Handoff = $previous }
                return $true
            }
        } catch { }
    }
    $isClassroomActivityFrom = $from -and $from.AbsolutePath -match '^/mod/[^/]+/view\.php$' -and
        $from.Query -notmatch "(?:^\?|&)id=$Id(?:&|$)"
    if ($from -and -not $samePage) {
        if (Test-StopRequested) { return $false }
        $linkState = Navigate-ByLink -Ws $curWs -Id $Id -Target $to -FromUrl $here
        if (Test-StopRequested) { return $false }
        if ($linkState -in 'notfound','blocked') {
            $Run.StopReason = 'link'
            Write-Log '未找到可用的目标讲次链接，已停止本轮，请在 Edge 检查课程目录' '错误'
            return $false
        }
        if ($linkState -eq 'clicked') {
            Write-Log ("已点击当前标签页的课程目录链接，等待活动 {0} 加载" -f $Id) '信息'
        } else {
            Write-Log '未收到目录点击结果，只核对目标讲次，不重复点击' '信息'
        }
    }
    if (Test-StopRequested) { return $false }

    if ($isClassroomActivityFrom -and $Run) {
        try { $Run.Handoff = @{url=$Url; notice=''; document=$null} } catch { }
    }
    return (Wait-PageReady -Ws $curWs -Cfg $Cfg -Run $Run -Url $Url -ReadyJs $ready -TimeoutSec $TimeoutSec -NoRelax)
}

function Wait-PageReady {
    # 等页面就绪；登录时给本人留出时间（最多 10 分钟，每秒查停止），登录成功后重新计算页面超时。
    # 跳转途中读状态导致 WebSocket 中止时，用短预算的 Reset-NavSocket 自动重新绑定课堂标签（最多 3 次），
    # 绝不拿死连接空等，也绝不自己补发 Page.navigate。所有等待同时受 Stopwatch 和硬轮数双重上限约束。
    param($Ws, [string]$Url, [string]$ReadyJs = $JsLoaded, [int]$TimeoutSec = 90, $Cfg, $Run = @{}, [switch]$NoRelax)
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $budgetSec = [double][Math]::Max(1, $TimeoutSec)
    $loginNotified = $false
    $curWs = $Ws
    $reconnects = 0
    $loginMaxSec = 600
    $cfgPort = 0
    try { if ($Cfg) { $cfgPort = [int]$Cfg.debug_port } } catch { $cfgPort = 0 }
    $ticks = 0
    $maxTicks = [Math]::Max(8, [int][Math]::Ceiling($budgetSec * 3) + 16)
    while ($ticks -lt $maxTicks -and $timer.Elapsed.TotalSeconds -lt $budgetSec) {
        if (Test-StopRequested) { return $false }
        $ticks++
        if (-not $curWs -or ($curWs -is [System.Net.WebSockets.WebSocket] -and $curWs.State -ne 'Open')) {
            if ($reconnects -ge 3 -or $cfgPort -le 0) { $Run.StopReason = 'connection'; return $false }
            $reconnects++
            $re = Reset-NavSocket -Ws $curWs -Port $cfgPort -Run $Run -BudgetSec 5
            if (Test-StopRequested) { return $false }
            if ($re) { $curWs = $re }
            if (-not $curWs -or ($curWs -is [System.Net.WebSockets.WebSocket] -and $curWs.State -ne 'Open')) {
                $leftMs = [int](($budgetSec - $timer.Elapsed.TotalSeconds) * 1000)
                if ($leftMs -le 0) { break }
                Start-Sleep -Milliseconds ([Math]::Min(500, $leftMs))
                if (Test-StopRequested) { return $false }
                continue
            }
        }
        $sleepMs = Get-JitterMs -BaseMs 900 -Percent 25
        $leftMs = [int](($budgetSec - $timer.Elapsed.TotalSeconds) * 1000)
        if ($leftMs -le 0) { break }
        Start-Sleep -Milliseconds ([Math]::Min($sleepMs, $leftMs))
        if (Test-StopRequested) { return $false }
        $jsTimeout = [int][Math]::Max(600, [Math]::Min(6000, ($budgetSec - $timer.Elapsed.TotalSeconds) * 1000))
        $href = $null
        try { $href = Invoke-Js -Ws $curWs -Expression $JsHref -TimeoutMs $jsTimeout } catch {
            # 所有断线统一在下一次循环开头恢复，共用同一份重连预算。
            continue
        }
        if ([string]::IsNullOrEmpty($href)) { continue }
        $current = $null
        if (-not [Uri]::TryCreate([string]$href,[UriKind]::Absolute,[ref]$current)) { continue }
        if ($current.AbsolutePath -match '/(?:login|auth|sso)(?:[./]|$)' -or $current.Host -match '^(?:sso|login|auth)\.') {
            if ($loginNotified) { $Run.StopReason = 'risk'; return $false }
            Write-Log '当前处于未登录状态，请在 Edge 窗口中完成登录（脚本会自动等待，最长 10 分钟）' '提醒'
            $loginNotified = $true
            $loggedIn = $false
            $loginSw = [Diagnostics.Stopwatch]::StartNew()
            $loginTicks = 0
            $maxLoginTicks = [int][Math]::Ceiling($loginMaxSec / 2.4) + 16
            while ($loginTicks -lt $maxLoginTicks -and $loginSw.Elapsed.TotalSeconds -lt $loginMaxSec) {
                if (Test-StopRequested) { return $false }
                $loginSleep = Get-JitterMs -BaseMs 3000 -Percent 20
                $loginLeftMs = [int](($loginMaxSec - $loginSw.Elapsed.TotalSeconds) * 1000)
                $delay = [Math]::Min($loginSleep, [Math]::Max(100, $loginLeftMs))
                while ($delay -gt 0) {
                    if (Test-StopRequested) { return $false }
                    Start-Sleep -Milliseconds ([Math]::Min(500,$delay))
                    $delay -= 500
                }
                $loginTicks++
                if (Test-StopRequested) { return $false }
                if (-not $curWs -or ($curWs -is [System.Net.WebSockets.WebSocket] -and $curWs.State -ne 'Open')) { break }
                try { $href = Invoke-Js -Ws $curWs -Expression $JsHref -TimeoutMs 6000 } catch {
                    if ($curWs -is [System.Net.WebSockets.WebSocket] -and $curWs.State -ne 'Open') { break }
                    continue
                }
                $back = $null
                if ($Url -and [Uri]::TryCreate([string]$href,[UriKind]::Absolute,[ref]$back) -and
                    $back.GetLeftPart([UriPartial]::Authority) -eq ([Uri]$Url).GetLeftPart([UriPartial]::Authority) -and
                    $back.AbsolutePath -match '^/(course|mod/[^/]+)/view\.php$') { $loggedIn = $true; break }
            }
            if ($loggedIn) {
                Write-Log '登录已完成，继续执行' '成功'
                $timer.Restart()
                $ticks = 0
            } else {
                $Run.StopReason = 'risk'
                break
            }
            continue
        }
        # 就绪后由播放监控先核对新页提示，未就绪时每五次检查一次。
        $ready = $null
        try { $ready = Invoke-Js -Ws $curWs -Expression $ReadyJs -TimeoutMs $jsTimeout } catch {
            # 所有断线统一在下一次循环开头恢复，共用同一份重连预算。
            continue
        }
        if ($ready -is [bool] -and $ready) {
            if (Test-StopRequested) { return $false }
            $Run.Ws = $curWs
            # 目录有时附带锚点或额外查询字段。严格就绪后使用同一目标的实际 URL。
            if ($NoRelax -and $Run.Handoff -and $Url) {
                $dest = [Uri]$Url
                $wantedId = [regex]::Match($dest.Query, '^\?id=([0-9]+)$').Groups[1].Value
                if ($wantedId -and $current.GetLeftPart([UriPartial]::Authority) -eq $dest.GetLeftPart([UriPartial]::Authority) -and
                    $current.AbsolutePath -ceq $dest.AbsolutePath -and $current.Query -cmatch "(?:^\?|&)id=$wantedId(?:&|$)" -and
                    ([regex]::Matches($current.Query, '(?:^\?|&)id=')).Count -eq 1) { $Run.Handoff.url = $href }
            }
            return $true
        }
        if (($ticks % 5) -eq 0 -and $timer.Elapsed.TotalSeconds -lt $budgetSec) {
            $risk = Get-SiteRisk -Ws $curWs -Handoff $Run.Handoff
            if ($risk) {
                $pr = Pause-ForSiteRisk -Ws $curWs -Handoff $Run.Handoff -Risk $risk -Cfg $Cfg
                if ((Test-StopRequested) -or $pr -eq 'stopped') { return $false }
                if ($pr -ne 'ok') { $Run.StopReason = 'risk'; return $false }
            }
        }
        if (-not $NoRelax -and $ReadyJs -ne $JsLoaded -and $budgetSec -gt 15 -and $timer.Elapsed.TotalSeconds -gt ($budgetSec - 15) -and $href -and $Url) {
            $relaxTimeout = [int][Math]::Max(500, [Math]::Min(3000, ($budgetSec - $timer.Elapsed.TotalSeconds) * 1000))
            try {
                $relax = Invoke-Js -Ws $curWs -Expression $JsLoaded -TimeoutMs $relaxTimeout
                if ($relax -is [bool] -and $relax) {
                    $uCur = [Uri]$href
                    $uWant = [Uri]$Url
                    if ($uCur.GetLeftPart([UriPartial]::Authority) -eq $uWant.GetLeftPart([UriPartial]::Authority) -and $uCur.AbsolutePath -eq $uWant.AbsolutePath) {
                        $curId = [regex]::Match($uCur.Query, '(?:^\?|&)id=([^&]*)').Groups[1].Value
                        $wantId = [regex]::Match($uWant.Query, '(?:^\?|&)id=([^&]*)').Groups[1].Value
                        if (-not $wantId -or $curId -eq $wantId) {
                            Write-Log '没能确认已切到目标讲（页面地址不含活动 id？），按页面就绪继续' '警告'
                            if ($Run) { try { $Run.Ws = $curWs } catch { } }
                            return $true
                        }
                    }
                }
            }
            catch { }
        }
    }
    Write-Log "页面在 $TimeoutSec 秒内未就绪：$Url" '警告'
    return $false
}

function Navigate-To {
    param($Ws, [string]$Url, [string]$ReadyJs = $JsLoaded, [int]$TimeoutSec = 90, $Cfg, $Run = @{})
    Write-Log "打开页面：$Url" '信息'
    $null = Send-CdpCommand -Ws $Ws -Method 'Page.navigate' -Params @{ url = $Url }
    return (Wait-PageReady -Ws $Ws -Cfg $Cfg -Run $Run -Url $Url -ReadyJs $ReadyJs -TimeoutSec $TimeoutSec)
}

function Test-CdpAlive {
    # 快速检查 WebSocket 是否还活着（1 秒超时的 1+1 求值）
    param($Ws)
    try {
        $r = Invoke-Js -Ws $Ws -Expression '1+1' -TimeoutMs 1200
        return ($r -eq 2)
    } catch { return $false }
}

function Start-Playback {
    param($Ws, [string]$ActivityId, $Handoff, $Expected, [ref]$DialogFound)
    if ($null -ne $DialogFound) { $DialogFound.Value = $false }
    if ($ActivityId -notmatch '^[0-9]+$') { return $false }
    $delay = Get-JitterMs -BaseMs 900 -Percent 50
    $before = $null
    # 一次初读，必要时等新页面装配后复读一次，最多发一次 play() 并复核。
    for ($step = 0; $step -lt 3; $step++) {
        while ($delay -gt 0) {
            if (Test-StopRequested) { return $false }
            Start-Sleep -Milliseconds ([Math]::Min(250,$delay))
            $delay -= 250
        }
        if (Test-StopRequested) { return $false }
        $st = Get-PlayerState -Ws $Ws -TimeoutMs 4000
        if (-not $st -or $st.activityId -ne $ActivityId -or -not $st.hasVideo -or $st.otherPlaying -or
            -not $st.href -or -not $st.documentTime -or (Test-StopRequested)) { return $false }
        if ($Expected -and ($st.href -cne $Expected.href -or $st.documentTime -ne $Expected.documentTime)) { return $false }
        if ($st.dialog) {
            # 恢复播放前后都可能遇到下一次考勤。只报告弹窗，交给播放监控重新核对按钮。
            if ($null -ne $DialogFound) { $DialogFound.Value = $true }
            return $false
        }
        if ($st.ended) { return $false }
        if ($before) {
            return ($st.documentTime -eq $before.documentTime -and $st.href -ceq $before.href -and -not $st.paused)
        }
        if ($st.completed) { return $true }
        $view = if ($st.visible) { '可见' } else { '后台' }
        if (-not $st.paused) {
            if ($st.zeroCard) {
                Write-Log ("开播核对：页面打开 {0:N0} 毫秒，{1}，{2}" -f $st.sampleMs,$view,'已在播放，未调用播放') '信息'
            }
            return $true
        }
        if ($st.startDelayMs -gt 0) {
            if ($step -gt 0) { return $false }
            $delay = [Math]::Min(2500,[int]$st.startDelayMs)
            $Expected = $st
            continue
        }
        if (Get-SiteRisk -Ws $Ws -Handoff $Handoff -RequireObservation) { return $false }

        $before = $st
        $href = ConvertTo-Json -InputObject ([string]$st.href) -Compress
        $stamp = ([double]$st.documentTime).ToString('R', [Globalization.CultureInfo]::InvariantCulture)
        $js = "${JsCallPlay}($JsGetState, '$ActivityId', $href, $stamp)"
        if (Test-StopRequested) { return $false }
        $action = '调用结果未知'
        try {
            $response = Invoke-Js -Ws $Ws -Expression $js -UserGesture -TimeoutMs 5000
            if ($response -eq 'called') { $action = '脚本已调用播放' }
            elseif ($response -eq 'already-playing') { $action = '已在播放，未调用播放' }
        } catch {
            # 超时可能只是回包迟到。连接仍在时只复查一次，不重复发起播放。
            if ($Ws.State -ne 'Open' -or $_.Exception.Message -notin @(
                '调试命令失败：Runtime.evaluate (等待浏览器命令响应超时)',
                '调试命令超时：Runtime.evaluate'
            )) { throw }
        }
        if ($st.zeroCard) {
            Write-Log ("开播核对：页面打开 {0:N0} 毫秒，{1}，{2}" -f $st.sampleMs,$view,$action) '信息'
        }
        $delay = 2000
    }
    return $false
}

# 该操作与目录切讲相互独立。只刷新已核实的当前文档，回包丢失后也绝不补发。
function Invoke-ZeroProgressAction {
    param($Ws, $State, [string]$Id, [string]$Url, $Run, $Cfg, [switch]$Pause)
    if ($Id -notmatch '^[0-9]+$' -or $State.activityId -ne $Id -or -not $State.href -or
        -not $State.documentTime -or (Test-StopRequested)) { return 'blocked' }
    $ready = Get-ReadyJsForId -Id $Id -Url $Url
    $encodedHref = ConvertTo-Json -InputObject ([string]$State.href) -Compress
    $invariant = [Globalization.CultureInfo]::InvariantCulture
    $stamp = ([double]$State.documentTime).ToString('R',$invariant)
    $position = ([double]$State.current).ToString('R',$invariant)
    $duration = ([double]$State.duration).ToString('R',$invariant)
    $action = if ($Pause) { 'pause' } else { 'reload' }
    $js = "${JsZeroAction}($JsGetState, $JsSiteRiskProbe, $ready, '$Id', $encodedHref, $stamp, $position, $duration, '$action')"
    if (Test-StopRequested) { return 'blocked' }
    try {
        $ack = Invoke-Js -Ws $Ws -Expression $js -TimeoutMs 4000
        if ($ack -in 'blocked','changed') { return $ack }
        if ($Pause) {
            if ($ack -eq 'paused') { return 'paused' }
            return 'blocked'
        }
    } catch {
        # 刷新可能先于 Runtime.evaluate 的回包销毁上下文。能否继续只看新文档。
        if ($Pause) { return 'blocked' }
    }
    if (Test-StopRequested) { return 'blocked' }
    Write-Log '网站进度持续为 0%，已请求刷新当前讲一次，等待进度更新' '警告'
    $Run.Handoff = @{url=$State.href; notice=''; document=$null}
    $newPage = "($ready) && location.href === $encodedHref && performance.timeOrigin !== $stamp && !!document.querySelector('video')"
    if (-not (Wait-PageReady -Ws $Ws -Cfg $Cfg -Run $Run -Url $State.href -ReadyJs $newPage -NoRelax -TimeoutSec 25)) {
        return 'blocked'
    }
    return 'reload'
}

# =====================================================================
