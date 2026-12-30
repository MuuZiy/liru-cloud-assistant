function Get-SiteRisk {
    # 只读当前页面的可见提示，不额外发请求。考勤弹窗不在此列（由自动长按处理）。
    param($Ws, [switch]$RequireObservation, $Handoff)
    try {
        $failure = '课堂提示返回内容无效'
        $raw = Invoke-Js -Ws $Ws -Expression $JsSiteRiskProbe -TimeoutMs 5000
        $o = if ($raw) { ConvertFrom-Json -InputObject $raw }
    } catch {
        $o = $null
        # 仅记录故障类别，不把浏览器返回的原文、地址或课程信息写入日志。
        if ($Ws.State -and $Ws.State -ne 'Open') { $failure = '课堂调试连接已断开' }
        elseif ($_.Exception.Message -match '超时|timed? ?out') { $failure = '读取课堂提示超时' }
        else { $failure = '暂时无法读取课堂页面' }
    }
    if (-not $o -or $o.risk -isnot [string]) {
        if ($RequireObservation) { return @{risk='unreadable'; reason=$failure} }
        return $null
    }
    # 普通同时播放提醒已在页面逐条排除，其他限制立即交给调用方。
    if ($o.risk) { return $o }
    return $null
}

function Pause-ForSiteRisk {
    # 检测到验证码/限流/同时观看/登录失效时暂停等待本人处理；
    # 不自动识别验证码、不自动重试、不提交完成。处理完成后自动继续。
    # 提示已由 Get-SiteRisk 核实，已返回的提示不可再按文案放行。
    # 使用单调计时器与 1 秒分段睡眠：停止标志一到立即退出，不受系统时间调整影响。
    param($Ws, $Risk, [int]$Index = 0, [string]$Title = '', $Cfg = $null, $Handoff)
    if (Test-StopRequested) { return 'stopped' }
    if (-not $Risk) { return 'ok' }
    $maxMin = 10
    if ($Cfg -and [int]$Cfg.risk_pause_max_minutes -gt 0) { $maxMin = [int]$Cfg.risk_pause_max_minutes }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $limitSec = [double]($maxMin * 60)
    $maxRounds = [int][Math]::Ceiling($limitSec / 8) + 4
    $round = 0
    $mode = ''
    while ($round -lt $maxRounds -and $clock.Elapsed.TotalSeconds -lt $limitSec) {
        if (Test-StopRequested) { return 'stopped' }
        $nextMode = 'manual'
        if ($Risk.risk -eq 'network') { $nextMode = 'network' }
        if ($mode -ne $nextMode) {
            $mode = $nextMode
            $reason = [string]$Risk.reason
            if ([string]::IsNullOrWhiteSpace($reason)) { $reason = [string]$Risk.risk }
            if ($mode -eq 'network') {
                Write-Log '网页提示网络异常，等待页面恢复，暂不执行其他操作' '警告'
            } elseif ($ScanOnly) {
                Write-Log ("检测到课堂提示：{0}。已暂停识别，等待你处理" -f $reason) '警告'
            } else {
                Write-Log ("检测到课堂提示：{0}。已暂停播放，等待你处理（不会自动重试、不会提交完成）" -f $reason) '警告'
                if (Test-StopRequested) { return 'stopped' }
                try { $null = Invoke-Js -Ws $Ws -Expression $JsPauseVideo -TimeoutMs 4000 } catch { }
            }
            $notified = $false
        }
        if (-not $notified) {
            Show-Reminder -Title '请检查课堂页面' -Text ("{0}。请查看 Edge 中的提示，脚本最多等待 {1} 分钟。" -f $reason, $maxMin)
            $notified = $true
        }
        $sliceMs = Get-JitterMs -BaseMs 8000 -Percent 20
        $remainMs = [int]$sliceMs
        $sliceMax = [int][Math]::Ceiling($sliceMs / 1000) + 4
        $sliceTick = 0
        while ($remainMs -gt 0 -and $sliceTick -lt $sliceMax -and $clock.Elapsed.TotalSeconds -lt $limitSec) {
            if (Test-StopRequested) { return 'stopped' }
            $nap = [int][Math]::Min(1000, $remainMs)
            Start-Sleep -Milliseconds $nap
            $remainMs -= $nap
            $sliceTick++
        }
        if (Test-StopRequested) { return 'stopped' }
        if ($clock.Elapsed.TotalSeconds -ge $limitSec) { break }
        $again = Get-SiteRisk -Ws $Ws -Handoff $Handoff -RequireObservation
        if (Test-StopRequested) { return 'stopped' }
        if (-not $again) {
            Write-Log '平台提示已消失，继续当前任务' '成功'
            return 'ok'
        }
        if ($mode -ne 'manual' -and $again.risk -ne 'unreadable') { $Risk = $again }
        $round++
        if ($notified -and ($round % 3) -eq 0) { Write-Log ("仍在等待你处理平台提示：{0}" -f [string]$again.reason) '提醒' }
    }
    Write-Log ("平台提示持续存在超过 {0} 分钟，本轮停止，避免继续请求；处理后可重新开始" -f $maxMin) '错误'
    return 'timeout'
}
