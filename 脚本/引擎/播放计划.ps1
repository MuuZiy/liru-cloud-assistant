function Get-CompletionByProbe {
    # 串行拉取活动页面并解析完成状态。返回 @{ results = 哈希; judged = 已判定数; total = 总数 }，整体失败返回 $null
    param($Ws, [array]$Videos)
    $items = @()
    foreach ($v in $Videos) {
        $id = [string]$v.id
        if ($id -notmatch '^\d+$') { continue }
        $mod = Get-ActivityMod -Item $v
        if (-not $mod) { $mod = 'fsresource' }
        if ($mod -notmatch '^[a-z][a-z0-9_]*$') { continue }
        $items += @{ id = $id; url = "/mod/$mod/view.php?id=$id" }
    }
    if ($items.Count -eq 0) { return $null }
    $js = $JsBatchCompletion.Replace('__ITEMS__', (ConvertTo-Json -InputObject $items -Compress -Depth 4))
    $raw = $null
    try { $raw = Invoke-Js -Ws $Ws -Expression $js -TimeoutMs 60000 } catch { return $null }
    if ([string]::IsNullOrEmpty($raw)) { return $null }
    $obj = $null
    try { $obj = ConvertFrom-Json -InputObject $raw } catch { return $null }
    if (-not $obj) { return $null }
    if ($obj.restricted -in @(403, 429)) {
        throw ("平台限制了本次读取（HTTP {0}）。请在 Edge 查看平台提示，恢复后再点「重新识别」。" -f $obj.restricted)
    }
    $res = @{}
    foreach ($p in @($obj.PSObject.Properties)) {
        if ($null -eq $p.Value) { continue }
        $names = @($p.Value.PSObject.Properties.Name)
        if ($names -contains 'done' -and $p.Value.done -is [bool] -and $p.Name -in $items.id) {
            $res[[string]$p.Name] = [bool]$p.Value.done
        }
    }
    if ($res.Count -eq 0) { return $null }
    return @{ results = $res; judged = $res.Count; total = $items.Count }
}

function Get-PendingVideos {
    # 从视频列表里挑出还没完成的。
    # 完成状态优先用**本次刚抓的课程页**（平台自己的完成标记，最权威）；
    # 只有读不到状态的少数活动才实时核对（串行 fetch），仍未知的留到播放阶段核对。
    # 返回 @{ pending = @(...); results = @{ id = $true/$false } }；被停止时返回 $null。
    param($Ws, [array]$Videos, [switch]$SkipUnknownProbe, $Cfg, $Handoff)

    $results = @{}
    $need = [Collections.Generic.List[object]]::new()
    foreach ($v in $Videos) {
        $id = [string]$v.id
        $names = @($v.PSObject.Properties.Name)
        if ($names -contains 'done' -and $v.done -is [bool]) {
            $results[$id] = [bool]$v.done
        } else {
            $need.Add($v)
        }
    }

    if ($need.Count -gt 0 -and -not $SkipUnknownProbe) {
        Write-Log ("有 {0} 讲读不到平台完成状态，正在实时核对…" -f $need.Count) '信息'
        $probe = $null
        $pStart = Get-Date
        $res = @{}
        foreach ($v in $need) {
            if (Test-StopRequested) { return $null }
            $risk = Get-SiteRisk -Ws $Ws -Handoff $Handoff
            if ($risk) {
                $pr = Pause-ForSiteRisk -Ws $Ws -Handoff $Handoff -Risk $risk -Cfg $Cfg
                if ($pr -eq 'timeout') { throw '平台提示未解除，本轮重新识别已停止。请在 Edge 处理后再试。' }
                if ($pr -ne 'ok') { return $null }
            }
            $one = Get-CompletionByProbe -Ws $Ws -Videos @($v)
            if ($one) { foreach ($id in $one.results.Keys) { $res[$id] = $one.results[$id] } }
            Start-Sleep -Milliseconds (Get-JitterMs -BaseMs 900 -Percent 35)
        }
        if ($res.Count) { $probe = @{results=$res; judged=$res.Count; total=$need.Count} }
        if ($probe) {
            foreach ($v in $need) {
                $id = [string]$v.id
                if ($probe.results.ContainsKey($id)) { $results[$id] = [bool]$probe.results[$id] }
            }
            $secs = [math]::Round(((Get-Date) - $pStart).TotalSeconds, 1)
            Write-Log ("逐项核对完成：{0}/{1} 讲已判定（耗时 {2} 秒）" -f $probe.judged, $need.Count, $secs) '信息'
        }

        # 不再为了未知状态逐页打开活动页（会额外产生大量导航/请求）；
        # 状态未知按未完成处理，播放阶段会从视频页本身再次核对。
        $unknown = @($need | Where-Object { -not $results.ContainsKey([string]$_.id) }).Count
        if ($unknown -gt 0) {
            Write-Log ("还有 {0} 讲读不到平台完成状态；为避免逐页打开产生额外请求，本轮按未完成处理" -f $unknown) '提醒'
        }
    }

    $pending = [Collections.Generic.List[object]]::new()
    $doneN = 0
    foreach ($v in $Videos) {
        $id = [string]$v.id
        $title = [string]$v.title
        if ([string]::IsNullOrEmpty($title)) { $title = '活动 ' + $id }
        if ($results.ContainsKey($id) -and $results[$id]) {
            Write-Log ("《{0}》已完成，本轮跳过" -f $title) '信息'
            $doneN++
        } else {
            Write-Log ("《{0}》还没完成，加入本轮" -f $title) '信息'
            $pending.Add($v)
        }
    }
    Write-Log ("完成情况：{0} 讲已完成、{1} 讲待处理" -f $doneN, $pending.Count) '信息'
    return @{ pending = $pending.ToArray(); results = $results }
}

function Get-Playlist {
    # 读取课程结构 → 交给纯函数 Select-PlaylistItems 选 + 排序 → 写日志。
    param($Ws, $Cfg, [string]$Scope = 'forward', [string]$Chapter = '', $Data)
    if (-not $data -or -not $data.sections) { return @() }

    $curId = ''
    try { $curId = [string](Invoke-Js -Ws $Ws -Expression $JsCurrentId) } catch { }
    if ([string]::IsNullOrEmpty($curId) -and $data.current) { $curId = [string]$data.current }
    # start_from_current=false：forward 从课程第一讲开始，而不是当前讲。
    if ($null -ne $Cfg.start_from_current -and -not [bool]$Cfg.start_from_current -and $Scope -eq 'forward') {
        $curId = ''
    }

    $r = Select-PlaylistItems -Sections @($data.sections) -Scope $Scope -Chapter $Chapter `
                              -CurrentId $curId -WrapAround ([bool]$Cfg.wrap_around)
    if ($r.error) {
        Write-Log $r.error '错误'
        return @()
    }
    $items = @($r.items)

    switch ($Scope) {
        'forward' { Write-Log ("已从当前这一讲开始、按课程顺序排到课程末尾，共 {0} 讲" -f $items.Count) '成功' }
        'current' { Write-Log ("当前章共 {0} 讲" -f $items.Count) '成功' }
        'chapter' { Write-Log ("章节「{1}」共 {0} 讲" -f $items.Count, $Chapter) '成功' }
        default   { Write-Log ("已按全课程章节读取到 {0} 个视频，将按课程顺序播放" -f $items.Count) '成功' }
    }
    return @($items)
}
