# =====================================================================
# 7. 课程结构 / 播放列表 / 完成状态
# ---------------------------------------------------------------------
# 数据流（每一层只做一件事）：
#   ① Get-CourseStructure   抓一次课程页 → 章节 + 每个活动的插件/图标/完成状态
#   ② Update-CourseStructureKinds  按 识别规则.ps1 分类（图标→文件→插件）
#                          只对证据不足的活动串行探测，限时且可停止
#   ③ Get-Playlist          只按分类结果挑视频、按范围排序
#   ④ Get-PendingVideos     按平台完成状态过滤；状态缺失的才实时核对
# 关键：分类只做一次，结果写进 课程快照 和 课程结构.json，
#       下游（含控制台）不再各自重判 —— 这是旧版"同一条活动被判四五次"的根治。
# =====================================================================

function Get-CourseStructure {
    # 读整门课的章节结构 + 每个活动的类型/图标/完成状态。
    # 只发一次 GET（课程页），不点任何链接、不依赖官方 Web Service（本校已禁用）。
    param($Ws, $Cfg, $Handoff)
    $risk = Get-SiteRisk -Ws $Ws -Handoff $Handoff
    if ($risk) {
        $pr = Pause-ForSiteRisk -Ws $Ws -Handoff $Handoff -Risk $risk -Cfg $Cfg
        if ($pr -ne 'ok') { return $null }
    }
    if (Test-StopRequested) { return $null }
    Enter-RequestGuard -Cfg $Cfg

    # 后台标签页会被 Chromium 冻结/降频，fetch 可能卡几十秒甚至不返回。
    # 用 CDP 的焦点模拟临时解除限制；结束后**必须关掉**，否则长按确认那边
    # 会误以为窗口一直可见（它靠 visibilityState 判断要不要把窗口拉到前台）。
    $emu = $false
    try {
        try {
            $null = Send-CdpCommand -Ws $Ws -Method 'Emulation.setFocusEmulationEnabled' `
                -Params @{ enabled = $true } -TimeoutMs 4000
            $emu = $true
        } catch { }

        $raw = $null
        try {
            $raw = Invoke-Js -Ws $Ws -Expression $JsCourseScan -TimeoutMs 90000
        } catch {
            Write-Log ("读取课程结构失败：{0}" -f $_.Exception.Message) '警告'
            return $null
        }
        if ([string]::IsNullOrEmpty($raw)) { return $null }
        $data = $null
        try { $data = ConvertFrom-Json -InputObject $raw } catch { }
        if (-not $data) { return $null }
        if ($data.status -ne 'OK') {
            if ($data.status -eq 'HTTPERR' -and $data.code -in @(403, 429)) {
                throw ("平台限制了本次读取（HTTP {0}）。请在 Edge 查看平台提示，恢复后再点「重新识别」。" -f $data.code)
            }
            $why = [string]$data.status
            if ($why -eq 'NOCOURSE') { $why = '当前页面不属于任何课程' }
            Write-Log ("读取课程结构失败（{0}）：请确认已登录，并停在课程页或任意一讲页面" -f $why) '警告'
            return $null
        }

        $data | Add-Member -NotePropertyName source -NotePropertyValue 'scan' -Force
        Update-CourseStructureKinds -Handoff $Handoff -Data $data -Ws $Ws -Cfg $Cfg
        $n = @($data.sections).Count
        Write-Log ("已读取课程结构：{0} 个章节，共 {1} 个活动" -f $n, (@($data.sections | ForEach-Object { @($_.items).Count }) | Measure-Object -Sum).Sum) '信息'
        return $data
    } finally {
        if ($emu) {
            try {
                $null = Send-CdpCommand -Ws $Ws -Method 'Emulation.setFocusEmulationEnabled' `
                    -Params @{ enabled = $false } -TimeoutMs 4000
            } catch { }
        }
    }
}

function Update-CourseStructureKinds {
    # 分类保留 unknown；只有有证据的视频才进入自动播放。
    param($Data, $Ws, $Cfg, $Handoff)
    $cached = @{}
    try {
        $old = Get-Content -LiteralPath (Join-Path $ScriptDir '课程结构.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($old.classificationVersion -eq 1 -and $Data.courseid -and $Data.origin -and
            [string]$old.courseid -eq [string]$Data.courseid -and [string]$old.origin -eq [string]$Data.origin) {
            foreach ($s in @($old.sections)) { foreach ($it in @($s.items)) { $cached[[string]$it.id] = $it } }
        }
    } catch { }
    $need = New-Object 'System.Collections.Generic.List[object]'; $hits = 0
    foreach ($s in @($Data.sections)) {
        foreach ($it in @($s.items)) {
            $k = Get-ActivityKind -Item $it
            if (Test-NeedsProbe -Item $it -Kind $k) {
                $hit = Get-CachedActivityKind -Item $it -CachedItem $cached[[string]$it.id]
                if ($hit) {
                    $k = $hit; $hits++
                    foreach ($n in @('probeAt', 'probeKey')) { $it | Add-Member -NotePropertyName $n -NotePropertyValue $hit.$n -Force }
                } else {
                    $need.Add($it)
                    $k = [pscustomobject]@{kind='unknown'; by='none'; confident=$false; confidence='low'}
                }
            }
            $it | Add-Member -NotePropertyName kind -NotePropertyValue $k.kind -Force
            $it | Add-Member -NotePropertyName kindBy -NotePropertyValue $k.by -Force
            $it | Add-Member -NotePropertyName kindConfident -NotePropertyValue ([bool]$k.confident) -Force
            $it | Add-Member -NotePropertyName kindConfidence -NotePropertyValue $k.confidence -Force
        }
    }
    if ($hits) { Write-Log ("复用 {0} 个仍有效的页面分类证据（完成状态仍实时核对）" -f $hits) '信息' }
    if ($need.Count) {
        Write-Log ("有 {0} 个活动需要页面证据，正在逐个只读核对…" -f $need.Count) '信息'
        $probe = Invoke-ActivityProbe -Handoff $Handoff -Ws $Ws -Items $need.ToArray() -Cfg $Cfg
        foreach ($it in $need) {
            $p = $probe[[string]$it.id]
            if ($p -and $p.kind -in @('video', 'doc') -and $p.confidence -in @('high', 'medium')) {
                $it | Add-Member -NotePropertyName kind -NotePropertyValue ([string]$p.kind) -Force
                $it | Add-Member -NotePropertyName kindBy -NotePropertyValue ('probe-' + [string]$p.by) -Force
                $it | Add-Member -NotePropertyName kindConfident -NotePropertyValue $true -Force
                $it | Add-Member -NotePropertyName kindConfidence -NotePropertyValue ([string]$p.confidence) -Force
                $it | Add-Member -NotePropertyName probeKey -NotePropertyValue (Get-ActivityFingerprint -Item $it) -Force
                $it | Add-Member -NotePropertyName probeAt -NotePropertyValue ([DateTimeOffset]::UtcNow.ToString('o')) -Force
            }
        }
    }
    $vidN = 0; $docN = 0; $unknownN = 0
    foreach ($s in @($Data.sections)) {
        foreach ($it in @($s.items)) {
            $isVid = ($it.kind -eq 'video' -and $it.kindConfident)
            $it | Add-Member -NotePropertyName video -NotePropertyValue ([bool]$isVid) -Force
            $it | Add-Member -NotePropertyName videoBy -NotePropertyValue ([string]$it.kindBy) -Force
            if ($isVid) { $vidN++ } elseif ($it.kind -eq 'doc') { $docN++ } else { $unknownN++ }
        }
    }
    Write-Log ("已排除 {0} 个非视频活动（文档/课件/压缩包/讨论等），{1} 个按视频处理" -f $docN, $vidN) '信息'
    if ($unknownN) { Write-Log ("还有 {0} 个活动证据不足，保留为待确认，暂不加入播放清单" -f $unknownN) '提醒' }
}

function Invoke-ActivityProbe {
    # 一次仅核对一个活动，间隔限速；每个活动边界响应停止。
    param($Ws, [array]$Items, $Cfg, $Handoff)
    $map = @{}
    $probeN = 0
    foreach ($it in @($Items)) {
        if (Test-StopRequested) { break }
        $probeN++
        if (($probeN % 3) -eq 1) {
            $risk = Get-SiteRisk -Ws $Ws -Handoff $Handoff
            if ($risk) {
                $pr = Pause-ForSiteRisk -Ws $Ws -Handoff $Handoff -Risk $risk -Cfg $Cfg
                if ($pr -eq 'timeout') { throw '平台提示未解除，本轮重新识别已停止。请在 Edge 处理后再试。' }
                if ($pr -ne 'ok') { break }
            }
        }
        $id = [string]$it.id; $mod = Get-ActivityMod -Item $it
        if ($id -notmatch '^\d+$' -or $mod -notmatch '^[a-z][a-z0-9_]*$') { continue }
        $entry = @([ordered]@{ id = $id; mod = $mod })
        $js = $JsActivityProbe.Replace('__ITEMS__', (ConvertTo-Json -InputObject $entry -Compress))
        $obj = $null
        try {
            $raw = Invoke-Js -Ws $Ws -Expression $js -TimeoutMs 25000
            $obj = ConvertFrom-Json -InputObject $raw
        } catch { }
        if ($obj.restricted -in @(403, 429)) {
            throw ("平台限制了本次读取（HTTP {0}）。请在 Edge 查看平台提示，恢复后再点「重新识别」。" -f $obj.restricted)
        }
        if ($obj) {
            foreach ($p in @($obj.PSObject.Properties)) { if ($p.Value) { $map[[string]$p.Name] = $p.Value } }
        }
        if (Test-StopRequested) { break }
        Start-Sleep -Milliseconds (Get-JitterMs -BaseMs 900 -Percent 35)
    }
    return $map
}

function Get-ScanDocumentKey {
    # 指纹只识别本次打开的文档。持久文件中不额外保存页面地址。
    param($Ws)
    try {
        $identity = Invoke-Js -Ws $Ws -TimeoutMs 3000 -Expression "(Number.isFinite(performance.timeOrigin) ? location.href.split('#')[0] + ' ' + performance.timeOrigin : '')"
        if (-not $identity) { return '' }
        $sha = [Security.Cryptography.SHA256]::Create()
        try { return [Convert]::ToBase64String($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes([string]$identity))) }
        finally { $sha.Dispose() }
    } catch { return '' }
}

function Read-IdentifiedCourse {
    param([string]$Href)
    $path = Join-Path $ScriptDir '课程结构.json'
    try {
        $data = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json
    } catch { $data = $null }
    if ($data.identified -isnot [bool] -or -not $data.identified -or -not $data.sections -or $data.classificationVersion -ne 1 -or $data.source -ne 'scan') {
        throw '还没有课程清单。请先到控制台点「重新识别」，等清单更新后再开始。'
    }
    $url = [Uri]$Href
    $id = [regex]::Match($url.Query, '(?:^\?|&)id=(\d+)(?:&|$)').Groups[1].Value
    if ($id -and $url.GetLeftPart([UriPartial]::Authority) -ceq $data.origin) {
        if ($url.AbsolutePath -match '/course/view\.php$' -and $id -eq [string]$data.courseid) { return $data }
        if ($url.AbsolutePath -match '/course/section\.php$' -and $id -in @($data.sections.id)) { return $data }
        if ($url.AbsolutePath -match '/mod/([a-z][a-z0-9_]*)/view\.php$') {
            $mod = $Matches[1]
            foreach ($item in $data.sections.items) {
                if ($id -eq [string]$item.id -and $mod -eq (Get-ActivityMod -Item $item) -and $item.video -is [bool] -and $item.video) { return $data }
            }
        }
    }
    throw '当前页面和课程清单不一致。请回到已识别的课程，或点「重新识别」更新清单。'
}

function Write-CourseStructureFile {
    # 把章节结构写成 课程结构.json（UTF-8 BOM）。
    # video / kind / kindBy 是**引擎的最终结论**；控制台只读这些字段，不再自己判。
    param($Data, [string]$HandoffToken = '', [string]$DocumentKey = '')
    try {
        $out = [ordered]@{
            updated  = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
            source   = [string]$Data.source
            classificationVersion = 1
            identified = [bool]$Data.identified
            courseid = [string]$Data.courseid
            origin   = [string]$Data.origin
            current  = [string]$Data.current
            sections = New-Object 'System.Collections.Generic.List[object]'
        }
        foreach ($s in @($Data.sections)) {
            $items = New-Object 'System.Collections.Generic.List[object]'
            foreach ($it in @($s.items)) {
                $names = @($it.PSObject.Properties.Name)
                $o = [ordered]@{ id = [string]$it.id; title = [string]$it.title }
                $mod = Get-ActivityMod -Item $it
                if ($mod) { $o['type'] = $mod; $o['mod'] = $mod }
                if ($names -contains 'iconFile' -and $it.iconFile) { $o['icon'] = [string]$it.iconFile }
                foreach ($n in @('iconFile', 'iconPlugin', 'className', 'activityName', 'url', 'doneBy', 'kindConfidence', 'probeKey', 'probeAt')) {
                    if ($names -contains $n) { $o[$n] = [string]$it.$n }
                }
                if ($names -contains 'video' -and $it.video -is [bool]) { $o['video'] = [bool]$it.video }
                if ($names -contains 'kind') { $o['kind'] = [string]$it.kind }
                if ($names -contains 'kindBy') { $o['videoBy'] = [string]$it.kindBy }
                if ($names -contains 'done' -and $it.done -is [bool]) { $o['done'] = [bool]$it.done }
                if ($names -contains 'tracked') { $o['tracked'] = [bool]$it.tracked }
                $items.Add($o)
            }
            $out.sections.Add([ordered]@{ id = [string]$s.id; name = [string]$s.name; url = [string]$s.url; items = $items.ToArray() })
        }
        if ($HandoffToken -and $DocumentKey) {
            $out['scan_handoff'] = $HandoffToken
            $out['scan_document'] = $DocumentKey
        }
        $json = $out | ConvertTo-Json -Depth 6
        # 原子替换：控制台每 3 秒轮询，直接 WriteAllText 会读到半个 JSON。
        $target = Join-Path $ScriptDir '课程结构.json'
        $tmp = $target + '.tmp'
        [System.IO.File]::WriteAllText($tmp, $json,
            (New-Object System.Text.UTF8Encoding($true)))
        if ([System.IO.File]::Exists($target)) {
            [System.IO.File]::Replace($tmp, $target, [NullString]::Value)
        } else {
            [System.IO.File]::Move($tmp, $target)
        }
        return $true
    } catch {
        Write-Log ("保存课程结构失败，已保留原文件：{0}" -f $_.Exception.Message) '警告'
        return $false
    } finally {
        try { if (Test-Path -LiteralPath ($target + '.tmp')) { Remove-Item -LiteralPath ($target + '.tmp') -Force } } catch { }
    }
}

function Set-StructDone {
    # 把实时核对出来的完成状态合并进章节结构（供控制台显示每章剩余讲数）
    param($Struct, $Results)
    if (-not $Struct -or -not $Results) { return $Struct }
    foreach ($s in @($Struct.sections)) {
        foreach ($it in @($s.items)) {
            $id = [string]$it.id
            if ($Results.ContainsKey($id) -and $Results[$id] -is [bool]) {
                $it | Add-Member -NotePropertyName done -NotePropertyValue ([bool]$Results[$id]) -Force
            }
        }
    }
    return $Struct
}
