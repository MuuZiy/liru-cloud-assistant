# 9. 单个视频的播放监控
# =====================================================================
function Test-ZeroProgressStall {
    # 只累计相邻采样之间的实际播放秒数。浏览器单调时钟负责排除拖动、休眠及读数跳变。
    param($Watch, $State, [int]$PollSeconds)
    $prev = $Watch.Previous
    $Watch.Previous = $State
    if (-not $prev -or $prev.documentTime -ne $State.documentTime -or $prev.href -cne $State.href -or
        $prev.activityId -ne $State.activityId -or $prev.duration -ne $State.duration) {
        $Watch.Seconds = 0
        $Watch.Samples = 1
        return $false
    }
    $elapsed = ([double]$State.sampleMs - [double]$prev.sampleMs) / 1000
    $played = [double]$State.current - [double]$prev.current
    if ($elapsed -le 0 -or $elapsed -gt (2 * $PollSeconds + 5) -or
        $played -le 0 -or $played -gt ($elapsed + 1)) {
        $Watch.Seconds = 0
        $Watch.Samples = 1
        return $false
    }
    $Watch.Seconds += [Math]::Min($played,$elapsed)
    $Watch.Samples++
    return ($Watch.Seconds -ge 90 -and $Watch.Samples -ge 4)
}

function Invoke-WatchVideo {
    param($Ws, $Video, $Cfg, [int]$Index, [int]$Total, $Run = @{})

    $title = $Video.title
    if ([string]::IsNullOrEmpty($title)) { $title = '活动 ' + $Video.id }
    # 按**活动自己的插件类型**拼 URL（别硬编码 fsresource —— resource/H5P 等会 404）
    $vt = Get-ActivityMod -Item $Video
    if ([string]::IsNullOrWhiteSpace($vt)) { $vt = 'fsresource' }
    $url = "https://moodle.scnu.edu.cn/mod/$vt/view.php?id=$($Video.id)"
    $pollSeconds = [int]$Cfg.poll_seconds
    if ($pollSeconds -lt 3) { $pollSeconds = 3 }
    $logEvery   = [int]$Cfg.progress_log_seconds
    if ($logEvery -lt 10) { $logEvery = 30 }
    $maxRetry   = [int]$Cfg.max_retries
    if ($maxRetry -lt 1) { $maxRetry = 3 }

    $result = [pscustomobject]@{
        序号 = $Index
        标题 = $title
        活动 = $Video.id
        状态 = '未开始'
        观看进度 = '0%'
        弹窗次数 = 0
        备注 = ''
    }

    Write-Log ("--- 第 {0}/{1} 讲：{2}（活动 {3}）---" -f $Index, $Total, $title, $Video.id) '信息'

    # 切讲前、页面加载后和播放器出现后都核对提示，避免跳过验证、登录或并发播放限制。
    $canContinue = {
        param([ref]$MonitorSocket)
        if (Test-StopRequested) { $result.状态 = '已停止'; return $false }
        $risk = Get-SiteRisk -Ws $Ws -Handoff $Run.Handoff -RequireObservation
        # 仅播放巡检容忍瞬时故障。复查期间只读，不重发播放、切讲或提交命令。
        $rebound = $false
        for ($retryRead = 1; $MonitorSocket -and $retryRead -le 2; $retryRead++) {
            if ((Test-StopRequested) -or $risk.risk -notin 'unreadable','network') { break }
            if ($retryRead -eq 1) {
                Write-Log ('{0}，正在复查课堂页面' -f $risk.reason) '信息'
            }
            for ($tick = 0; $tick -lt 2 * $retryRead; $tick++) {
                if (Test-StopRequested) { $result.状态 = '已停止'; return $false }
                Start-Sleep -Milliseconds 500
            }
            if (Test-StopRequested) { $result.状态 = '已停止'; return $false }
            if ($Ws.State -ne 'Open') {
                if ($rebound -or -not $Cfg.debug_port) { break }
                $newSocket = Reset-NavSocket -Ws $Ws -Port $Cfg.debug_port -Run $Run -BudgetSec 4
                if (-not $newSocket) { break }
                $rebound = $true
                $Ws = $newSocket
                $MonitorSocket.Value = $newSocket
                if (Test-StopRequested) { $result.状态 = '已停止'; return $false }
            }
            $risk = Get-SiteRisk -Ws $Ws -Handoff $Run.Handoff -RequireObservation
        }
        if (Test-StopRequested) { $result.状态 = '已停止'; return $false }
        if (-not $risk) { return $true }
        if ($risk.risk -eq 'unreadable') {
            $Run.StopReason = 'unreadable'
            $result.状态 = '已停止'
            $result.备注 = '无法核对课堂提示'
            Write-Log '无法读取课堂提示，已停止本轮，请检查 Edge 连接和课堂页面' '错误'
            return $false
        }
        $pr = Pause-ForSiteRisk -Ws $Ws -Handoff $Run.Handoff -Risk $risk -Index $Index -Title $title -Cfg $Cfg
        if ($pr -eq 'stopped' -or (Test-StopRequested)) {
            $result.状态 = '已停止'
            $result.备注 = '等待课堂提示期间被停止'
            return $false
        }
        if ($pr -ne 'ok') {
            $Run.StopReason = 'risk'
            $result.状态 = '已停止'
            $result.备注 = '平台提示未解除'
            return $false
        }
        return $true
    }
    if (-not (& $canContinue)) { return $result }

    # 在当前标签页点一次目录链接，由网站自行切换讲次。
    # 有些活动（论坛/实验/资源）页面里根本没有视频，所以就绪条件只等"页面加载完"，
    # 而不是"必须有 video"（后者会让这类活动白等 90 秒）。
    if (-not (Navigate-ToVideo -Ws $Ws -Cfg $Cfg -Run $Run -Id ([string]$Video.id) -Url $url -ReadyJs $JsLoaded)) {
        if (Test-StopRequested) {
            $result.状态 = '已停止'
            $result.备注 = '切讲期间被停止'
        } elseif ($Run.StopReason -eq 'link') {
            $result.状态 = '已停止'
            $result.备注 = '目录中没有可用的目标讲次链接'
        } elseif ($Run -and $Run.StopReason) {
            $result.状态 = '已停止'
            $result.备注 = '切讲期间连接或平台状态异常，已停止本轮'
        } else {
            $Run.StopReason = 'unreadable'
            $result.状态 = '已停止'
            $result.备注 = '页面打开失败或未就绪'
        }
        return $result
    }
    if ($Run -and $Run.Ws -and $Run.Ws.State -eq 'Open') { $Ws = $Run.Ws }
    if (-not (& $canContinue)) { return $result }
    # 区分已核实的无视频页、异步加载、断线和无效响应。后两者不能改写为“非视频”。
    $load = [Diagnostics.Stopwatch]::StartNew()
    $st = $null
    $readErrors = 0
    $reconnects = 0
    for ($attempt = 0; $attempt -le 20 -and $load.Elapsed.TotalSeconds -lt 20; $attempt++) {
        if ($attempt) {
            for ($q = 0; $q -lt 4; $q++) {
                if (Test-StopRequested) { $result.状态 = '已停止'; return $result }
                Start-Sleep -Milliseconds 250
            }
        }
        if (Test-StopRequested) { $result.状态 = '已停止'; return $result }
        $st = $null
        if (-not $Ws -or $Ws.State -ne 'Open') {
            if (++$reconnects -gt 3 -or -not $Cfg.debug_port) { break }
            $re = Reset-NavSocket -Ws $Ws -Port $Cfg.debug_port -Run $Run -BudgetSec 4
            if (-not $re) { continue }
            $Ws = $re
        }
        try { $st = Get-PlayerState -Ws $Ws -TimeoutMs 3500 } catch { }
        if (-not $st -or $st.activityId -ne [string]$Video.id) {
            $st = $null
            if (++$readErrors -ge 3) { break }
            continue
        }
        $readErrors = 0
        if ($st.hasVideo -or $st.otherPlaying) { break }
        if (($attempt % 5) -eq 4 -and -not (& $canContinue)) { return $result }
    }
    if (Test-StopRequested) { $result.状态 = '已停止'; return $result }
    if (-not $st) {
        $Run.StopReason = 'unreadable'
        Write-Log '无法核实当前视频页面，已停止本轮，请检查 Edge 的课堂标签' '错误'
        $result.状态 = '已停止'
        $result.备注 = '未读到目标页面'
        return $result
    }
    if ($st.otherPlaying) {
        $Run.StopReason = 'multiple'
        Write-Log '检测到其他媒体正在播放，已停止本轮，请在 Edge 核对播放器' '错误'
        $result.状态 = '已停止'
        $result.备注 = '同页其他媒体正在播放'
        return $result
    }
    if (-not $st.hasVideo) {
        Write-Log ("《{0}》这个页面里没有视频（可能是论坛/实验/资源类活动），本轮跳过" -f $title) '提醒'
        $result.状态 = '非视频跳过'
        $result.备注 = '页面里没有可播放的视频'
        return $result
    }

    # 页面重绘可能让播放器短暂消失。只在同一讲、同一地址和同一文档内复查，不发送播放命令。
    $recheckPlayer = {
        param($Known, $Observed)
        if (-not $Known.href -or -not $Known.documentTime -or $Known.activityId -ne [string]$Video.id) { return $null }
        for ($n = 0; $n -le 2; $n++) {
            if (Test-StopRequested) { return $null }
            if ($Observed) {
                if ($Observed.activityId -ne $Known.activityId -or $Observed.href -cne $Known.href -or
                    $Observed.documentTime -ne $Known.documentTime) { return $null }
                if ($Observed.otherPlaying -or $Observed.hasVideo -or $Observed.dialog) { return $Observed }
            }
            if ($n -ge 2 -or $Ws.State -ne 'Open') { return $null }
            Start-Sleep -Milliseconds 400
            if (Test-StopRequested) { return $null }
            $Observed = $null
            try { $Observed = Get-PlayerState -Ws $Ws -TimeoutMs 2000 } catch { }
        }
    }

    # 记录本讲所属章节（面包屑里的「第X周-教学视频」），供控制台显示
    try {
        $secName = [string](Invoke-Js -Ws $Ws -Expression $JsSectionName -TimeoutMs 3000)
        if (-not [string]::IsNullOrWhiteSpace($secName)) {
            Write-Log ("本讲章节：{0}" -f $secName.Trim()) '信息'
        }
    } catch { }

    if (-not (& $canContinue)) { return $result }
    $knownPlayer = $st
    $st = $null
    try { $st = Get-PlayerState -Ws $Ws } catch { }
    if (-not $st -or -not $st.hasVideo) {
        $st = & $recheckPlayer $knownPlayer $st
        if (Test-StopRequested) { $result.状态 = '已停止'; return $result }
        if ($st.hasVideo -and -not $st.otherPlaying -and -not (& $canContinue)) { return $result }
    }
    if (-not $st -or -not $st.hasVideo -or $st.otherPlaying -or $st.activityId -ne [string]$Video.id) {
        $Run.StopReason = 'unreadable'
        Write-Log '无法核实当前视频页面，已停止本轮，请检查 Edge 的课堂标签' '错误'
        $result.状态 = '已停止'
        $result.备注 = '无法核对当前讲次'
        return $result
    }
    if (-not $st.dialog -and $st.completed) {
        # 显示实际读到的进度，缺失时不推算为 100%。
        $seen = '—'
        if ($null -ne $st.platPct) { $seen = "$($st.platPct)%" }
        Write-Log ("该讲此前已完成，跳过播放（平台记录进度 {0}）" -f $seen) '成功'
        $result.状态 = '已完成（跳过）'
        $result.观看进度 = $seen
        $result.备注 = '平台已记账完成'
        return $result
    }

    if (-not $st.dialog -and -not (Start-Playback -Ws $Ws -ActivityId $Video.id -Handoff $Run.Handoff -Expected $st)) {
        Write-Log '无法开始播放，稍后重试' '警告'
    }

    $knownPlayer    = $st
    $lastLogAt      = Get-Date
    $readFail       = 0
    $reconnectN     = 0
    $pausedSince    = $null
    $retry          = 0
    $endedNotDoneAt = $null
    $everStarted    = $false   # 是否成功开播过（切换讲次后若一直没播起来，用更短的重试间隔）
    $replayCount    = 0        # 已"重播补时长"的次数
    $maxReplay      = 1        # 播完仍未达标时最多重播几次（补平台记账所需的时长）
    if ($null -ne $Cfg.replay_max -and [int]$Cfg.replay_max -ge 0) { $maxReplay = [int]$Cfg.replay_max }
    $replayBasePct  = 0        # 重播开始时的平台进度（用来判断"重播到底有没有用"）
    $replayCheckAt  = $null    # 重播后何时回头检查"进度涨了没有"
    $escapeN        = 0        # 连续检测到"页面不是这一讲"的次数
    $escapeTotal    = 0        # 本讲只允许从无活动页恢复一次
    $pollN          = 0        # 轮询计数（定期检查平台风控提示）
    $lastPct        = -1       # 上一个进度百分比（用于"长时间没有进展"看门狗）
    $zeroWatch = @{}
    $refreshed = $false
    $credited = $st.platPct -gt 0
    $idleSince      = Get-Date # 进度最后一次推进的时间
    $stuckMinutes   = 20       # 本讲多久没有任何进展就放弃它
    if ([int]$Cfg.stuck_minutes -gt 0) { $stuckMinutes = [int]$Cfg.stuck_minutes }

    while ($true) {
        if (Test-StopRequested) {
            Write-Log '收到停止指令，保存当前进度并退出' '提醒'
            try {
                $pr = Invoke-Js -Ws $Ws -Expression $JsPauseVideo -TimeoutMs 5000
                if ($pr -eq 'paused') { Write-Log '已暂停页面中的视频' '信息' }
            } catch { }
            $result.状态 = '已停止'
            $result.备注 = '收到停止指令'
            return $result
        }

        $pollN++
        if (($pollN % 6) -eq 1 -and $Ws.State -eq 'Open' -and -not (& $canContinue ([ref]$Ws))) { return $result }
        $sleepMs = $pollSeconds * 1000
        if ($Cfg.pacing_jitter) { $sleepMs = Get-JitterMs -BaseMs $sleepMs -Percent 20 }
        while ($sleepMs -gt 0 -and -not (Test-StopRequested)) {
            Start-Sleep -Milliseconds ([Math]::Min(500, $sleepMs))
            $sleepMs -= 500
        }
        if (Test-StopRequested) { continue }
        $st = $null
        $stErr = $false
        try { $st = Get-PlayerState -Ws $Ws } catch {
            # 偶发读不到（页面刚跳转/正忙）时立刻再试一次
            Start-Sleep -Milliseconds 900
            try { $st = Get-PlayerState -Ws $Ws } catch { $stErr = $true }
        }
        if ($stErr -or -not $st) {
            $zeroWatch.Clear()
            # 读不到状态有两种情况：抛异常、或返回空(null)。
            # 原来只统计异常，返回 null 时会把计数清零再 continue ——
            # 于是页面卡住（如标签页被换成空白页）时会静默空转：不记日志、永不退出。
            $readFail++
            if ($readFail -eq 3) {
                Write-Log '偶尔读不到播放状态，脚本会自动重试（不影响播放）' '提醒'
            }
            if ($readFail -ge 6) {
                # 连续半分钟读不到：多半是浏览器连接断了（页面刷新/标签关闭），尝试重新附着
                $reconnectN++
                if ($reconnectN -gt 3) {
                    Write-Log '多次重连都没成功，本讲中止，避免无限重连' '错误'
                    $result.状态 = '失败'
                    $Run.StopReason = 'connection'
                    $result.备注 = '浏览器连接反复断开'
                    return $result
                }
                Write-Log ('浏览器连接似乎断开了，正在尝试重新附着（第 {0}/3 次）…' -f $reconnectN) '警告'
                $re = $null
                try {
                    $oldWs = $Ws
                    $re = Connect-Cdp -Port ([int]$Cfg.debug_port)
                    if ($oldWs -and $oldWs -ne $re) { try { $oldWs.Dispose() } catch { } }
                } catch { }
                if (Test-StopRequested) {
                    if ($re) { try { $re.Dispose() } catch {} }
                    $result.状态 = '已停止'
                    $result.备注 = '重新连接期间被停止'
                    return $result
                }
                if ($re) {
                    $Run.Ws = $re
                    $Ws = $re          # 函数参数也要换；否则 continue 后还在用断开的旧连接
                    $readFail = 0
                    Write-Log '已重新连接浏览器，继续监控本讲' '成功'
                    continue
                }
                Write-Log '无法重新连接浏览器，本讲中止。可重新点「开始刷课」继续' '错误'
                $result.状态 = '失败'
                $Run.StopReason = 'connection'
                $result.备注 = '浏览器连接断开'
                return $result
            }
            continue
        }
        $readFail = 0

        if (-not $st.hasVideo -and -not $st.otherPlaying -and -not $st.dialog -and $st.activityId -eq [string]$Video.id) {
            $retryState = & $recheckPlayer $knownPlayer $st
            if (Test-StopRequested) { $result.状态 = '已停止'; return $result }
            if ($retryState) {
                $st = $retryState
                if ($st.hasVideo -and -not $st.otherPlaying -and -not (& $canContinue)) { return $result }
            }
        }
        if ($st.otherPlaying) {
            $Run.StopReason = 'multiple'
            Write-Log '检测到其他媒体正在播放，已停止本轮，请在 Edge 核对播放器' '错误'
            $result.状态 = '已停止'
            $result.备注 = '同页其他媒体正在播放'
            return $result
        }

        # 每次弹窗都核对同一讲、同一文档和当前按钮。上一轮已关闭的弹窗不影响下一轮。
        if ($st.dialog) {
            $zeroWatch.Clear()
            try {
                if (-not $st.hasVideo -or $st.activityId -ne [string]$Video.id -or -not $st.documentTime) {
                    throw '无法核实当前讲次'
                }
                do {
                    $result.弹窗次数++
                    $confirmed = Invoke-AutoConfirm -Ws $Ws -Handoff $Run.Handoff -Index $Index -Title $title -Cfg $Cfg `
                        -PollSeconds $pollSeconds -Original $st
                    if ($confirmed -eq 'stopped' -or (Test-StopRequested)) {
                        $result.状态 = '已停止'
                        $result.备注 = '等待确认期间被停止'
                        return $result
                    }
                    if ($confirmed -eq 'timeout') { $Run.StopReason = 'timeout'; throw '已到考勤确认等待上限' }
                    if ($confirmed -ne 'clear') { throw '没有收到可用的确认状态' }
                    $risk = Get-SiteRisk -Ws $Ws -Handoff $Run.Handoff -RequireObservation
                    if ($risk) { throw ([string]$risk.reason) }
                    $st2 = Read-ConfirmState -Ws $Ws -Original $st
                    if (-not $st2 -or (Test-StopRequested)) { $result.状态 = '已停止'; return $result }
                    $hasDialog = $st2.dialog
                    if (-not $hasDialog -and $st2.paused -and -not $st2.ended) {
                        $resumed = Start-Playback -Ws $Ws -ActivityId $Video.id -Handoff $Run.Handoff `
                            -Expected $st2 -DialogFound ([ref]$hasDialog)
                        if (Test-StopRequested) { $result.状态 = '已停止'; return $result }
                        if (-not $resumed -and -not $hasDialog) { throw '当前讲未恢复播放' }
                    }
                } while ($hasDialog)
                Write-Log '考勤弹窗已关闭，恢复播放监控' '信息'
                $lastLogAt = Get-Date
                $idleSince = $lastLogAt
                $pausedSince = $null
                $endedNotDoneAt = $null
            } catch {
                if (-not $Run.StopReason) { $Run.StopReason = 'confirm' }
                $result.状态 = '已停止'
                $result.备注 = '确认中断，请检查 Edge'
                Write-Log ("确认中断，已停止本轮：{0}。请查看 Edge 中的课堂页面，处理后再开始" -f $_.Exception.Message) '错误'
                return $result
            }
            continue
        }

        # 连续两次不匹配才处理。用户已切到其他讲时不把他强行导航回来。
        $aid = [string]$st.activityId
        if ($aid -ne [string]$Video.id) {
            $zeroWatch.Clear()
            $escapeN++
            if ($escapeN -lt 2) { continue }
            $escapeTotal++
            if ($aid -or $escapeTotal -gt 1) {
                $Run.StopReason = 'unreadable'
                $result.状态 = '已停止'
                $result.备注 = '当前标签已离开目标讲次'
                Write-Log '课堂标签已离开目标讲次，已停止本轮，请在 Edge 核对页面' '错误'
                return $result
            }
            if (-not (& $canContinue)) { return $result }
            Write-Log '课堂页面已跳转，正在核对并尝试恢复当前讲次' '提醒'
            $backOk = Navigate-ToVideo -Ws $Ws -Cfg $Cfg -Run $Run -Id ([string]$Video.id) -Url $url -TimeoutSec 60
            if ($Run.Ws -and $Run.Ws.State -eq 'Open') { $Ws = $Run.Ws }
            if ((Test-StopRequested) -or $Run.StopReason -or -not $backOk) {
                if (-not $Run.StopReason -and -not (Test-StopRequested)) { $Run.StopReason = 'unreadable' }
                $result.状态 = '已停止'
                $result.备注 = '页面未恢复到目标讲次'
                return $result
            }
            if (-not (& $canContinue)) { return $result }
            $escapeN = 0
            $lastPct = -1
            $idleSince = Get-Date
            $pausedSince = $null
            $endedNotDoneAt = $null
            $everStarted = $false
            continue
        } else {
            $escapeN = 0
        }

        if (-not $st.hasVideo) {
            $Run.StopReason = 'unreadable'
            Write-Log '无法核实当前视频页面，已停止本轮，请检查 Edge 的课堂标签' '错误'
            $result.状态 = '已停止'
            $result.备注 = '播放途中未找到播放器'
            return $result
        }
        $knownPlayer = $st
        $pct = 0
        if ($st.duration -gt 0) { $pct = [math]::Round(($st.current / $st.duration) * 100, 1) }
        # 汇报给控制台的进度**优先用平台记的那个**（它才是"能不能算完成"的依据，
        # 也和用户在平台上看到的一致；两者算法不同：播放位置 vs 平台累计观看时长）。
        # 平台读不到时才退回按播放位置算的值。
        if ($null -ne $st.platPct) { $result.观看进度 = "$($st.platPct)%" } else { $result.观看进度 = "$pct%" }

        # 播放位置与平台计时分别监控。已见过累计进度的讲次、补时重播不走零进度恢复。
        if (-not $credited -and $st.platPct -gt 0) {
            $credited = $true
            if ($refreshed) {
                Write-Log '刷新后网站进度已开始增加，继续监控本讲' '成功'
                $lastLogAt = (Get-Date).AddSeconds(-$logEvery)
            }
        }
        if ($credited -or $replayCount -or -not $st.zeroCard -or $null -eq $st.platPct -or $st.platPct -ne 0 -or
            -not $st.completedKnown -or $st.completed -or $st.paused -or $st.ended -or $st.seeking -or
            $st.rate -ne 1 -or -not $st.documentTime -or -not $st.href -or $st.current -ge ($st.duration - 1)) {
            $zeroWatch.Clear()
        } elseif (Test-ZeroProgressStall -Watch $zeroWatch -State $st -PollSeconds $pollSeconds) {
            $zeroWatch.Clear()
            if (-not (& $canContinue)) { return $result }
            $outcome = Invoke-ZeroProgressAction -Ws $Ws -State $st -Id $Video.id -Url $url -Run $Run -Cfg $Cfg -Pause:$refreshed
            if (Test-StopRequested) { $result.状态 = '已停止'; return $result }
            if ($outcome -eq 'changed') { continue }
            if ($outcome -eq 'paused') {
                $Run.StopReason = 'progress'
                $result.状态 = '已停止'
                $result.备注 = '刷新后网站进度仍为 0%'
                Write-Log '刷新后网站进度仍为 0%，已暂停当前视频并停止本轮，请检查课堂页面' '错误'
                return $result
            }
            $fresh = $null
            if ($outcome -eq 'reload') {
                if ($Run.Ws) { $Ws = $Run.Ws }
                if (-not (& $canContinue)) { return $result }
                try { $fresh = Get-PlayerState -Ws $Ws -TimeoutMs 3500 } catch { }
            }
            if (Test-StopRequested) { $result.状态 = '已停止'; return $result }
            if (-not $fresh -or $fresh.activityId -ne [string]$Video.id -or $fresh.href -cne $st.href -or
                -not $fresh.documentTime -or $fresh.documentTime -eq $st.documentTime -or
                -not $fresh.hasVideo -or $fresh.otherPlaying) {
                if (-not $Run.StopReason) { $Run.StopReason = 'progress' }
                $result.状态 = '已停止'
                $result.备注 = '无法核实零进度讲次'
                Write-Log '无法核实零进度讲次的页面状态，已停止本轮，请检查课堂页面' '错误'
                return $result
            }
            $refreshed = $true
            $knownPlayer = $fresh
            $credited = $fresh.platPct -gt 0
            if ($credited) { Write-Log '刷新后网站进度已开始增加，继续监控本讲' '成功' }
            $lastLogAt = (Get-Date).AddSeconds(-$logEvery)
            $lastPct = -1
            $idleSince = Get-Date
            $pausedSince = $endedNotDoneAt = $null
            $everStarted = $false
            $retry = 0
            if (-not $fresh.dialog -and -not $fresh.completed -and -not $fresh.ended) {
                if (-not (Start-Playback -Ws $Ws -ActivityId $Video.id -Handoff $Run.Handoff -Expected $fresh) -and
                    -not (Test-StopRequested)) { Write-Log '无法开始播放，稍后重试' '警告' }
            }
            continue
        }

        # 看门狗：进度只要还在推进就重置计时；长时间原地不动（播放器坏了/页面卡住）
        # 就跳过着走，避免整夜耗在同一个视频上
        if ($pct -gt $lastPct) {
            $lastPct = $pct
            $idleSince = Get-Date
        } elseif (((Get-Date) - $idleSince).TotalSeconds -ge ($stuckMinutes * 60)) {
            Write-Log ("本讲已经 {0} 分钟没有任何播放进展，跳过它（后面可在汇总里看到）" -f $stuckMinutes) '提醒'
            $result.状态 = '异常跳过'
            $result.备注 = '长时间没有任何播放进展'
            return $result
        }

        if (((Get-Date) - $lastLogAt).TotalSeconds -ge $logEvery) {
            # 展示用平台记录值：视频位置只代表“这一遍播到哪”，平台上可能早已累计到
            # 58%（换过设备/之前看过），拿视频位置当总进度会严重低估。
            # 平台读不到时才退回视频位置；秒数仍用本遍的 current/duration（算本遍剩余）。
            $showPct = $pct
            if ($null -ne $st.platPct) { $showPct = [double]$st.platPct }
            Write-Log ("进度 {0}%（{1:N0}/{2:N0} 秒）" -f $showPct, $st.current, $st.duration) '信息'
            $lastLogAt = Get-Date
        }

        if ($st.rate -ne 1) {
            Write-Log ("注意：当前播放速率为 {0}x，请保持 1 倍速播放" -f $st.rate) '警告'
        }

        # 重播补时长的"有效性观察"：重播 1 分钟后回头看平台进度有没有涨。
        # 没涨 → 这门课不是按累计观看时长记账，重播没用 —— 立即收手，
        # 别再白播一整段（这类课的视频动辄几十分钟）。
        if ($replayCheckAt -and (Get-Date) -ge $replayCheckAt) {
            $replayCheckAt = $null
            if ($null -ne $st.platPct) {
                $nowPlat = [double]$st.platPct
                if ($nowPlat -le $replayBasePct) {
                    Write-Log ("重播了 1 分钟、平台进度仍停在 {0}%（没涨）—— 说明这门课重播补时长没用，先跳过这一讲" -f $nowPlat) '提醒'
                    $result.状态 = '已播完（未确认完成）'
                    $result.观看进度 = "$nowPlat%"
                    $result.备注 = '视频已播完、平台进度未满，且重播无效（建议人工核对）'
                    return $result
                }
            }
        }

        $reachedEnd = $st.ended -or ($st.duration -gt 0 -and $st.current -ge ($st.duration - 1))
        if ($reachedEnd) {
            if ($st.completed -and ([string]$st.activityId -eq [string]$Video.id)) {
                $finTxt = ''
                if ($null -ne $st.platPct) { $finTxt = ("（平台进度 {0}%）" -f $st.platPct) }
                Write-Log ("页面显示已完成，本讲结束{0}" -f $finTxt) '成功'
                $result.状态 = '已完成'
                if ($null -ne $st.platPct) { $result.观看进度 = "$($st.platPct)%" } else { $result.观看进度 = "$pct%" }
                return $result
            }
            if (-not $endedNotDoneAt) {
                Write-Log '视频已播放到结尾，等待平台记账（最长 90 秒）' '信息'
                $endedNotDoneAt = Get-Date
            }
            if (((Get-Date) - $endedNotDoneAt).TotalSeconds -ge 90) {
                # 视频播完后，平台的累计观看时间可能仍然不足。
                # 最多补 $maxReplay 次，未达标时如实报告。
                if ($replayCount -lt $maxReplay) {
                    if (-not (& $canContinue)) { return $result }
                    $replayCount++
                    Write-Log ("视频播完了但平台进度还没满（它可能要求 100%、而记的时长比视频长）—— 重播一遍补时长（第 {0}/{1} 次）" -f $replayCount, $maxReplay) '信息'
                    $rp = ''
                    try { $rp = Invoke-Js -Ws $Ws -Expression $JsReplay -TimeoutMs 6000 } catch { }
                    if ($rp -eq 'replayed' -or $rp -eq 'already-playing') {
                        $endedNotDoneAt = $null
                        $lastPct = -1            # 重置看门狗：进度要从 0 重新走
                        $idleSince = Get-Date
                        $pausedSince = $null
                        $everStarted = $true
                        # 记下重播前的平台进度，60 秒后回来核对"涨了没有"（见循环里的观察点）
                        if ($null -ne $st.platPct) { $replayBasePct = [double]$st.platPct }
                        $replayCheckAt = (Get-Date).AddSeconds(60)
                        continue
                    }
                    Write-Log '重播没能开始（播放器状态异常），按"已播完"处理' '提醒'
                }
                Write-Log '已播完、平台仍未标记完成，先跳过这一讲（建议稍后人工核对）' '提醒'
                $result.状态 = '已播完（未确认完成）'
                if ($null -ne $st.platPct) { $result.观看进度 = "$($st.platPct)%" } else { $result.观看进度 = "$pct%" }
                $result.备注 = '视频已播完，但平台进度未满（可能平台记的时长比视频长）'
                return $result
            }
            continue
        }

        if ($st.completed -and ([string]$st.activityId -eq [string]$Video.id)) {
            # 按页面的完成判定结束本讲，无需等播放器到达结尾。
            $finTxt = ''
            if ($null -ne $st.platPct) { $finTxt = ("（平台进度 {0}%）" -f $st.platPct) }
            Write-Log ("平台已记账完成，本讲结束{0}" -f $finTxt) '成功'
            $result.状态 = '已完成'
            if ($null -ne $st.platPct) { $result.观看进度 = "$($st.platPct)%" } else { $result.观看进度 = "$pct%" }
            return $result
        }

        if ($st.paused) {
            if (-not $pausedSince) { $pausedSince = Get-Date }
            $stuckSeconds = ((Get-Date) - $pausedSince).TotalSeconds
            # 从未开播：10 秒就重试（切讲后常需多点一两次）；播放中暂停：按配置慢恢复。
            $retryGap = 60
            if ([int]$Cfg.paused_stuck_seconds -gt 0) { $retryGap = [int]$Cfg.paused_stuck_seconds }
            if (-not $everStarted) { $retryGap = 10 }
            if ($stuckSeconds -ge $retryGap) {
                $retry++
                if ($retry -gt $maxRetry) {
                    Write-Log "连续 $maxRetry 次无法恢复播放，跳过本讲" '提醒'
                    $result.状态 = '异常跳过'
                    $result.备注 = '多次重试后仍未恢复播放'
                    return $result
                }
                if (-not $everStarted) {
                    Write-Log ("尚未开始播放，第 {0} 次尝试开始" -f $retry) '提醒'
                } else {
                    Write-Log ("视频暂停已超过 {0:N0} 秒，第 {1} 次尝试恢复播放" -f $stuckSeconds, $retry) '警告'
                }
                if (-not (& $canContinue)) { return $result }
                $null = Start-Playback -Ws $Ws -ActivityId $Video.id -Handoff $Run.Handoff
                $pausedSince = $null
            }
        } else {
            $everStarted = $true
            $pausedSince = $null
            if ($retry -gt 0) { $retry = 0 }
        }
    }
}

# =====================================================================
