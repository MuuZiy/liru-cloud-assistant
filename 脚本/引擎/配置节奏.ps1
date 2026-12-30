# =====================================================================
# 2. 配置
# =====================================================================
function Read-Config {
    param([string]$Path)
    # 发行包不携带本机配置；首次运行直接使用下方内置默认值。
    $cfg = [pscustomobject]@{}
    if (Test-Path -LiteralPath $Path) {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if (-not $raw -or -not $raw.TrimStart().StartsWith('{')) { throw '配置文件必须是 JSON 对象' }
        $cfg = ConvertFrom-Json -InputObject $raw
        if ($null -eq $cfg -or $cfg -isnot [pscustomobject]) { throw '配置文件必须是 JSON 对象' }
    } elseif ($Path -ne (Join-Path $ScriptDir '配置.json')) {
        throw "找不到配置文件：$Path"
    }
    $defaults = @{
        section_url         = ''
        debug_port          = 9222
        edge_attach_port    = 9232  # 本机兼容层端口；真实 Edge 端口自动发现
        poll_seconds        = 5
        progress_log_seconds= 30
        paused_stuck_seconds= 60
        max_retries         = 3
        confirm_hold_seconds = 25
        confirm_max_attempts = 3
        # 视频播完但平台进度还没满时，最多重播几次去补时长（详见 README 的说明）
        replay_max = 1
        auto_next           = $true
        start_from_current  = $true
        wrap_around         = $true
        limit_videos        = 0
        # 安全阀（防止无人看管时无限期卡住；配错或填 0 时用上面的内置默认值）
        wait_confirm_max_minutes = 15   # 考勤弹窗的总等待上限
        stuck_minutes            = 20   # 单个视频多久没有播放进展就跳过
        scan_min_seconds         = 60   # 两次课程读取之间的最小间隔（防重复扫描）
        risk_pause_max_minutes   = 10   # 验证码/限流/同时观看时最多等待多久
        pacing_jitter            = $true # 请求/轮询间隔加入随机抖动
    }
    foreach ($k in $defaults.Keys) {
        $has = @($cfg.PSObject.Properties.Name) -contains $k
        if (-not $has) {
            $cfg | Add-Member -NotePropertyName $k -NotePropertyValue $defaults[$k] -Force
        }
    }
    $cfg.debug_port = [int]$cfg.edge_attach_port
    if ($cfg.debug_port -lt 1 -or $cfg.debug_port -gt 65535) { throw 'edge_attach_port 必须在 1 到 65535 之间' }
    return $cfg
}

# =====================================================================
# 2.1 节奏与请求保护
# =====================================================================
function Get-JitterMs {
    # 给轮询/请求间隔加入 ±Percent 的随机抖动，避免固定节拍过于机械。
    param([int]$BaseMs, [int]$Percent = 20)
    if ($BaseMs -le 0) { return 0 }
    if ($Percent -le 0) { return $BaseMs }
    $d = [int]($BaseMs * $Percent / 100)
    if ($d -lt 1) { $d = 1 }
    return [int]($BaseMs + (Get-Random -Minimum (-$d) -Maximum ($d + 1)))
}

function Read-PaceGuard {
    try {
        if (Test-Path -LiteralPath $PaceStateFile) {
            return [IO.File]::ReadAllText($PaceStateFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
        }
    } catch { }
    return [pscustomobject]@{ lastScanAt = '' }
}

function Save-PaceGuard {
    param($Guard)
    try {
        $json = $Guard | ConvertTo-Json -Compress
        [IO.File]::WriteAllText($PaceStateFile, $json, (New-Object Text.UTF8Encoding($false)))
    } catch { }
}

function Enter-RequestGuard {
    # 真正开始重新识别前记录读取时间，防止短时间重复请求课程。
    param($Cfg)
    $min = 60
    if ($Cfg -and [int]$Cfg.scan_min_seconds -gt 0) { $min = [int]$Cfg.scan_min_seconds }
    $g = Read-PaceGuard
    if (-not $g) { $g = [pscustomobject]@{ lastScanAt = '' } }
    $age = $null
    if ($g.lastScanAt) {
        try { $age = ([DateTimeOffset]::UtcNow - [DateTimeOffset]::Parse([string]$g.lastScanAt)).TotalSeconds } catch { $age = $null }
    }
    if ($null -ne $age -and $age -lt $min) {
        throw ("再次识别还需等 {0} 秒。" -f [math]::Ceiling($min - $age))
    }
    $g | Add-Member lastScanAt ([DateTimeOffset]::UtcNow.ToString('o')) -Force
    Save-PaceGuard -Guard $g
}
