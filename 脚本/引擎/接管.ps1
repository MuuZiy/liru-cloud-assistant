function Get-EdgeAttachState {
    param([int]$Port)
    $req = [System.Net.HttpWebRequest]::Create("http://127.0.0.1:$Port/liru/status")
    $req.Proxy = $null
    $req.Timeout = 1500
    $resp = $null
    $reader = $null
    try {
        $resp = $req.GetResponse()
        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $state = ConvertFrom-Json -InputObject $reader.ReadToEnd()
        if ($state.service -ne 'LiruEdgeAttach/1') { throw '接管端口不属于本工具，已拒绝操作未知服务' }
        return $state
    } finally {
        if ($reader) { $reader.Close() }
        if ($resp) { $resp.Close() }
    }
}

function Wait-EdgeAttachConnection {
    param([int]$Port, [int]$TimeoutSeconds = 20)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($clock.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        $state = Get-EdgeAttachState -Port $Port
        if ($state.connected -and $state.state -eq 'connected') { return $state }
        if ($state.state -eq 'error') { throw ([string]$state.message) }
        if ($state.state -ne 'connecting') { throw ([string]$state.message) }
        Start-Sleep -Milliseconds 200
    }
    throw '接管尚未完成：请在 Edge 中点击允许远程控制，然后重新运行本入口或再点一次「接管 Edge」'
}

function Invoke-AttachEdge {
    param($Cfg)
    Write-Log '接管 Edge 模式：只连接本人授权的现有浏览器' '信息'
    $python = Join-Path $ScriptDir 'runtime\python\python.exe'
    if (-not (Test-Path -LiteralPath $python)) {
        $command = Get-Command python.exe -ErrorAction SilentlyContinue
        if (-not $command) { $command = Get-Command python -ErrorAction SilentlyContinue }
        if (-not $command) { throw '找不到 Python，请使用完整发行目录或先打开控制台' }
        $python = $command.Source
    }
    $bridge = Join-Path $ScriptDir 'edge_attach.py'
    if (-not (Test-Path -LiteralPath $bridge)) { throw '缺少 edge_attach.py，请恢复完整程序文件' }
    $result = & $python -X utf8 $bridge --connect --port ([int]$Cfg.debug_port)
    if ($LASTEXITCODE -ne 0) { throw ([string]($result -join "`n")) }
    $state = Wait-EdgeAttachConnection -Port ([int]$Cfg.debug_port)
    Write-Host '已接管，请在日常 Edge 中打开一个课堂标签。' -ForegroundColor Cyan
}
